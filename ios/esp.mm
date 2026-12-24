// phantom/ios/esp.mm — entity projection + overlay renderer.
//
// Nothing here is address-based. Class, field and method names come from a JSON
// config so a game patch that renames or reorders fields costs a config edit, not
// a rebuild. What the config cannot paper over is a game that stops exposing the
// list at all -- then the entity source has to move to a renderer hook.
//
// Drawing is UIKit on top of the game's CAMetalLayer, not a Metal hook: a CAShape
// overlay composites above the swapchain with zero interference in the render
// pipeline, which is also why it survives most graphics-setting changes.
#import "phantom.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <pthread.h>
#include <math.h>
#include <string.h>

void *ph_class(const char *image, const char *ns, const char *name);
void *ph_method(void *klass, const char *name, int argc);
size_t ph_field_offset(void *klass, const char *name);
void *ph_field(void *klass, const char *name);
int32_t ph_array_len(void *arr);
void *ph_array_at(void *arr, int32_t i);
int PHIL2CPPReady(void);
void *PHIL2CPP(const char *sym);
void ph_field_static_read(void *field, void *out);

typedef struct { float x, y, z; } PHVec3;

// ---------------------------------------------------------------- config
static struct {
    char image[64];
    char ns[64];
    char entity[64];
    char list_class[64];
    char list_field[64];
    char cam_image[64];
    char cam_ns[64];
    char cam_class[64];
    char hp_field[64];
    float head;
    float range;
    int  loaded;
} Cfg;

static void load_config(void) {
    if (Cfg.loaded) return;
    memset(&Cfg, 0, sizeof(Cfg));
    strcpy(Cfg.image, "Assembly-CSharp");
    strcpy(Cfg.entity, "Player");
    strcpy(Cfg.list_class, "");
    strcpy(Cfg.list_field, "");
    strcpy(Cfg.cam_image, "UnityEngine.CoreModule");
    strcpy(Cfg.cam_ns, "UnityEngine");
    strcpy(Cfg.cam_class, "Camera");
    strcpy(Cfg.hp_field, "");
    Cfg.head = 1.75f;
    Cfg.range = 300.0f;

    NSString *raw = [[NSUserDefaults standardUserDefaults] stringForKey:@"ph_target"];
    NSDictionary *d = raw ? [NSJSONSerialization JSONObjectWithData:
                             [raw dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL] : nil;
    if ([d isKindOfClass:[NSDictionary class]]) {
        #define STR(k, dst) if ([d[k] isKindOfClass:[NSString class]]) \
            strncpy(dst, [d[k] UTF8String], sizeof(dst) - 1)
        STR(@"image", Cfg.image);
        STR(@"ns", Cfg.ns);
        STR(@"entity", Cfg.entity);
        STR(@"list_class", Cfg.list_class);
        STR(@"list_field", Cfg.list_field);
        STR(@"cam_image", Cfg.cam_image);
        STR(@"cam_ns", Cfg.cam_ns);
        STR(@"cam_class", Cfg.cam_class);
        STR(@"hp_field", Cfg.hp_field);
        #undef STR
        if ([d[@"head"] isKindOfClass:[NSNumber class]]) Cfg.head = [d[@"head"] floatValue];
        if ([d[@"range"] isKindOfClass:[NSNumber class]]) Cfg.range = [d[@"range"] floatValue];
    }
    Cfg.loaded = 1;
}

// ---------------------------------------------------------------- resolved once
static void *kEntityClass, *kListClass, *kListField, *kCamClass;
static void *m_xform, *m_pos, *m_camMain, *m_w2s;
static size_t kHpOff, kItemsOff;
static int  kResolved;

static int resolve_all(void) {
    if (kResolved) return kResolved > 0;
    if (!PHIL2CPPReady()) { kResolved = -1; return 0; }
    load_config();

    kEntityClass = ph_class(Cfg.image, Cfg.ns, Cfg.entity);
    kCamClass    = ph_class(Cfg.cam_image, Cfg.cam_ns, Cfg.cam_class);
    if (!kEntityClass || !kCamClass) { kResolved = -1; return 0; }

    m_xform   = ph_method(kEntityClass, "get_transform", 0);
    void *xformClass = ph_class("UnityEngine.CoreModule", "UnityEngine", "Transform");
    m_pos     = xformClass ? ph_method(xformClass, "get_position", 0) : NULL;
    m_camMain = ph_method(kCamClass, "get_main", 0);
    m_w2s     = ph_method(kCamClass, "WorldToScreenPoint", 1);

    if (Cfg.list_class[0] && Cfg.list_field[0]) {
        kListClass = ph_class(Cfg.image, Cfg.ns, Cfg.list_class);
        kListField = kListClass ? ph_field(kListClass, Cfg.list_field) : NULL;
    }
    kHpOff = Cfg.hp_field[0] ? ph_field_offset(kEntityClass, Cfg.hp_field) : 0;

    // List<T>: T[] _items is the first field after the object header
    kItemsOff = 0x10;

    kResolved = (m_xform && m_pos && m_camMain && m_w2s) ? 1 : -1;
    if (kResolved < 0) NSLog(@"[phantom] esp: unresolved (entity=%s, camera=%s)", Cfg.entity, Cfg.cam_class);
    return kResolved > 0;
}

// ---------------------------------------------------------------- ABI
// compiled il2cpp methods: (self, args..., const MethodInfo*)
typedef void *(*fn_obj_static)(void *method);
typedef void *(*fn_obj_inst)(void *self, void *method);
typedef PHVec3 (*fn_vec3_inst)(void *self, void *method);
typedef PHVec3 (*fn_w2s)(void *self, PHVec3 world, void *method);

// ---------------------------------------------------------------- shared result
#define PH_MAX_T 64
// one scan feeds both modules: ESP draws the screen box, aim reads the angles.
static PHTarget g_t[PH_MAX_T];
static int g_tn = 0;
static pthread_mutex_t g_tlock = PTHREAD_MUTEX_INITIALIZER;

static volatile int g_esp_on = 0;
static volatile int g_scan_wanted = 0;
static volatile int g_esp_box = 1, g_esp_line = 1, g_esp_dist = 1;
static volatile float g_range = 300.0f;

// cached on the main thread: UIScreen is main-thread-only, the scan queue is not
static volatile float g_scale = 3.0f, g_vw = 390.0f, g_vh = 844.0f;

// ---------------------------------------------------------------- overlay
@interface PHOverlay : UIView
@end

@implementation PHOverlay

- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)e { return NO; }  // never eat input

- (void)drawRect:(CGRect)rect {
    CGContextRef g = UIGraphicsGetCurrentContext();
    if (!g) return;

    PHTarget local[PH_MAX_T];
    int n = 0;
    pthread_mutex_lock(&g_tlock);
    n = g_tn;
    memcpy(local, g_t, sizeof(PHTarget) * n);
    pthread_mutex_unlock(&g_tlock);

    const CGFloat H = self.bounds.size.height;
    CGContextSetLineWidth(g, 1.0);
    CGContextSetStrokeColorWithColor(g, [UIColor colorWithRed:0.78 green:1.0 blue:0.24 alpha:0.9].CGColor);

    for (int i = 0; i < n; i++) {
        float top = local[i].top, bot = local[i].sy;
        if (bot <= top || top < 0 || bot > H) continue;
        const float h = bot - top;
        const float w = h * 0.42f;
        const float cx = local[i].sx;

        if (g_esp_box) {
            CGContextStrokeRect(g, CGRectMake(cx - w / 2, top, w, h));
        }
        if (g_esp_line) {
            CGContextMoveToPoint(g, self.bounds.size.width / 2, H);
            CGContextAddLineToPoint(g, cx, bot);
            CGContextStrokePath(g);
        }
        if (g_esp_dist) {
            NSString *s = [NSString stringWithFormat:@"%.0fm", local[i].dist];
            [s drawAtPoint:CGPointMake(cx - 10, top - 14)
                withAttributes:@{ NSFontAttributeName: [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightBold],
                                  NSForegroundColorAttributeName: [UIColor colorWithRed:0.78 green:1.0 blue:0.24 alpha:1] }];
        }
    }
}
@end

static UIWindow *g_win;
static PHOverlay *g_view;
static CADisplayLink *g_link;

@interface PHESPDriver : NSObject
- (void)frame;
@end

@implementation PHESPDriver
- (void)frame {
    if (!g_esp_on) return;
    [g_view setNeedsDisplay];
}
@end

static PHESPDriver *g_driver;

// ---------------------------------------------------------------- projection tick
static void scan_entities(void) {
    if (!resolve_all()) return;

    void *cam = ((fn_obj_static)m_camMain)(NULL);
    if (!cam) return;

    PHVec3 camPos = ((fn_vec3_inst)m_pos)(
        ((fn_obj_inst)m_xform)(cam, NULL), NULL);

    const float scale = g_scale, vw = g_vw, vh = g_vh;

    void *list = NULL;
    if (kListField) {
        void *items = NULL;
        ph_field_static_read(kListField, &items);
        list = items;
    }
    if (!list) return;

    void *arr = *(void **)((uint8_t *)list + kItemsOff);
    int32_t count = ph_array_len(arr);
    if (count <= 0) return;

    PHTarget out[PH_MAX_T];
    int on = 0;

    for (int32_t i = 0; i < count && on < PH_MAX_T; i++) {
        void *ent = ph_array_at(arr, i);
        if (!ent) continue;
        void *xform = ((fn_obj_inst)m_xform)(ent, NULL);
        if (!xform) continue;
        PHVec3 p = ((fn_vec3_inst)m_pos)(xform, NULL);

        float dx = p.x - camPos.x, dz = p.z - camPos.z;
        float dist = sqrtf(dx * dx + dz * dz);
        if (dist < 0.5f || dist > g_range) continue;

        PHVec3 feet = { p.x, p.y, p.z };
        PHVec3 head = { p.x, p.y + Cfg.head, p.z };
        PHVec3 sf = ((fn_w2s)m_w2s)(cam, feet, NULL);
        PHVec3 sh = ((fn_w2s)m_w2s)(cam, head, NULL);
        if (sf.z <= 0.01f || sh.z <= 0.01f) continue;      // behind the camera

        // Unity screen space is bottom-left origin; UIKit is top-left
        out[on].sx = sf.x / scale;
        out[on].sy = vh - sf.y / scale;
        out[on].top = vh - sh.y / scale;
        out[on].dist = dist;

        // Bone points, in world space, from the entity's own height. A single "aim
        // height" is what makes cheap aimbots always pull toward the same spot;
        // head and chest have to be separate points or the panel's bone selector
        // is decorative.
        const float hHead = p.y + Cfg.head * 0.92f;
        const float hChest = p.y + Cfg.head * 0.62f;

        // Unity yaw around +Y (atan2(x, z)), pitch positive downward
        const float yawDeg = atan2f(dx, dz) * 180.0f / (float)M_PI;
        const float horiz = sqrtf(dx * dx + dz * dz);
        out[on].yaw_head = yawDeg;
        out[on].pitch_head = -atan2f(hHead - camPos.y, horiz) * 180.0f / (float)M_PI;
        out[on].yaw_chest = yawDeg;
        out[on].pitch_chest = -atan2f(hChest - camPos.y, horiz) * 180.0f / (float)M_PI;
        out[on].yaw = out[on].yaw_head;
        out[on].pitch = out[on].pitch_head;

        if (out[on].sx < -100 || out[on].sx > vw + 100) continue;
        on++;
    }

    pthread_mutex_lock(&g_tlock);
    memcpy(g_t, out, sizeof(PHTarget) * on);
    g_tn = on;
    pthread_mutex_unlock(&g_tlock);
}

// ---------------------------------------------------------------- api
static dispatch_source_t g_timer;

void PHESPStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            UIScreen *sc = [UIScreen mainScreen];
            g_scale = (float)sc.scale;
            g_vw = (float)sc.bounds.size.width;
            g_vh = (float)sc.bounds.size.height;

            UIWindow *w = [[UIWindow alloc] initWithFrame:sc.bounds];
            w.windowLevel = UIWindowLevelAlert + 1;
            w.backgroundColor = [UIColor clearColor];
            w.userInteractionEnabled = NO;
            w.rootViewController = [UIViewController new];
            w.rootViewController.view.backgroundColor = [UIColor clearColor];
            g_view = [[PHOverlay alloc] initWithFrame:w.bounds];
            g_view.backgroundColor = [UIColor clearColor];
            g_view.opaque = NO;
            [w.rootViewController.view addSubview:g_view];
            w.hidden = YES;
            g_win = w;

            g_driver = [PHESPDriver new];
            g_link = [CADisplayLink displayLinkWithTarget:g_driver selector:@selector(frame)];
            [g_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        });

        dispatch_queue_t q = dispatch_queue_create("ph.esp.scan", DISPATCH_QUEUE_SERIAL);
        g_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(g_timer, DISPATCH_TIME_NOW, 50ull * NSEC_PER_MSEC,
                                  20ull * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(g_timer, ^{
            PHThreadExemptPush();
            if (g_scan_wanted) scan_entities();
            PHThreadExemptPop();
        });
        dispatch_resume(g_timer);
    });
}

void PHESPApply(const PHConfig *cfg) {
    g_esp_on   = cfg->esp_on;
    g_esp_box  = cfg->esp_box;
    g_esp_line = cfg->esp_line;
    g_esp_dist = cfg->esp_dist;
    g_range    = cfg->esp_range > 0 ? (float)cfg->esp_range : 300.0f;
    g_scan_wanted = cfg->esp_on || cfg->aim_on;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_win) return;
        g_win.hidden = !cfg->esp_on;
        if (cfg->esp_on) [g_view setNeedsDisplay];
    });
}

int PHESPPick(float fovPx, int bone, PHTarget *out) {
    PHTarget local[PH_MAX_T];
    int n;
    pthread_mutex_lock(&g_tlock);
    n = g_tn;
    memcpy(local, g_t, sizeof(PHTarget) * n);
    pthread_mutex_unlock(&g_tlock);

    const float cx = g_vw / 2.0f, cy = g_vh / 2.0f;
    const float fov2 = fovPx * fovPx;
    float best = fov2;
    int found = 0;

    for (int i = 0; i < n; i++) {
        // Score the point actually being aimed at, not the feet: a head inside the
        // FOV belongs to a target whose feet may be outside every box calculation.
        const float h = local[i].sy - local[i].top;
        const float aimY = (bone == 1) ? local[i].top + h * 0.33f : local[i].top;
        const float dx = local[i].sx - cx;
        const float dy = aimY - cy;
        const float d2 = dx * dx + dy * dy;

        if (bone == 2) {
            // "nearest": FOV is the gate for the first candidate, then distance ranks
            if (!found) { if (d2 > fov2) continue; }
            else if (local[i].dist >= out->dist) continue;
        } else if (d2 > best) continue;

        best = d2;
        PHTarget cand = local[i];
        if (bone == 1) {
            cand.yaw = cand.yaw_chest;
            cand.pitch = cand.pitch_chest;
        } else if (bone == 2) {
            // whichever of head/chest sits closer to the crosshair on screen
            const float chestY = cand.top + h * 0.33f;
            const float headD2 = (cand.top - cy) * (cand.top - cy);
            const float chestD2 = (chestY - cy) * (chestY - cy);
            if (chestD2 < headD2) { cand.yaw = cand.yaw_chest; cand.pitch = cand.pitch_chest; }
            else { cand.yaw = cand.yaw_head; cand.pitch = cand.pitch_head; }
        } else {
            cand.yaw = cand.yaw_head;
            cand.pitch = cand.pitch_head;
        }
        *out = cand;
        found = 1;
    }
    return found;
}

void PHESPNeedScan(int on) { g_scan_wanted = on; }

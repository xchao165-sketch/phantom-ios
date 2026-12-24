// phantom/ios/aim.mm — target selection and the two ways to cash it in.
//
//   view aim   : rotate the camera transform toward the target with smoothing
//                (visible, feels like a human drag, easy to notice on replay)
//   silent aim : hand the angles to the packet path and never move the view
//                (needs opcode + yaw/pitch offsets from frida_find_fields.js)
//
// Target picking is screen-space, from the same scan ESP uses, so the "FOV" the
// panel exposes is a real pixel radius on the device, not a made-up angle.
#import "phantom.h"
#import <UIKit/UIKit.h>
#include <math.h>

void *ph_class(const char *image, const char *ns, const char *name);
void *ph_method(void *klass, const char *name, int argc);
int PHIL2CPPReady(void);
void PHNetGateSetSilentAim(int on, float yaw, float pitch);

typedef struct { float x, y, z; } PHVec3;
typedef struct { float x, y, z, w; } PHQuat;
typedef PHQuat (*fn_q_euler)(float, float, float, void *);
typedef void (*fn_set_rot)(void *self, PHQuat q, void *method);
typedef PHVec3 (*fn_get_euler)(void *self, void *method);

static void *kCamClass, *kXformClass, *kQClass;
static void *m_camMain, *m_getXform, *m_setRot, *m_getEuler, *m_qEuler;
static volatile int g_on = 0, g_silent = 0, g_bone = 0, g_smooth = 6;
static volatile float g_fov = 220.0f;
static dispatch_source_t g_timer;

static int resolve(void) {
    static int state = 0;
    if (state) return state > 0;
    if (!PHIL2CPPReady()) { state = -1; return 0; }

    kCamClass   = ph_class("UnityEngine.CoreModule", "UnityEngine", "Camera");
    kXformClass = ph_class("UnityEngine.CoreModule", "UnityEngine", "Transform");
    kQClass     = ph_class("UnityEngine.CoreModule", "UnityEngine", "Quaternion");
    if (!kCamClass || !kXformClass || !kQClass) { state = -1; return 0; }

    m_camMain  = ph_method(kCamClass, "get_main", 0);
    m_getXform = ph_method(kCamClass, "get_transform", 0);
    m_setRot   = ph_method(kXformClass, "set_rotation", 1);
    m_getEuler = ph_method(kXformClass, "get_eulerAngles", 0);
    m_qEuler   = ph_method(kQClass, "Euler", 3);

    state = (m_camMain && m_getXform && m_setRot && m_getEuler && m_qEuler) ? 1 : -1;
    return state > 0;
}

static inline float wrap180(float a) {
    while (a > 180.0f) a -= 360.0f;
    while (a < -180.0f) a += 360.0f;
    return a;
}

static void tick(void) {
    if (!g_on || !resolve()) return;

    PHTarget t;
    if (!PHESPPick(g_fov, g_bone, &t)) return;

    if (g_silent) {
        PHNetGateSetSilentAim(1, t.yaw, t.pitch);
        return;
    }
    PHNetGateSetSilentAim(0, 0, 0);

    void *cam = ((void *(*)(void *))m_camMain)(NULL);
    if (!cam) return;
    void *xform = ((void *(*)(void *, void *))m_getXform)(cam, NULL);
    if (!xform) return;

    PHVec3 cur = ((fn_get_euler)m_getEuler)(xform, NULL);
    float alpha = 1.0f / (float)(g_smooth < 1 ? 1 : g_smooth);

    float dy = wrap180(t.yaw - wrap180(cur.y));
    float dp = wrap180(t.pitch - cur.x);

    float ny = wrap180(cur.y) + dy * alpha;
    float np = cur.x + dp * alpha;

    PHQuat q = ((fn_q_euler)m_qEuler)(np, ny, 0.0f, NULL);
    ((fn_set_rot)m_setRot)(xform, q, NULL);
}

void PHAimStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_t q = dispatch_queue_create("ph.aim", DISPATCH_QUEUE_SERIAL);
        g_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        // 40 Hz: faster than this and the smoothing is invisible anyway; slower
        // and a strafing target outruns the lerp
        dispatch_source_set_timer(g_timer, DISPATCH_TIME_NOW, 25ull * NSEC_PER_MSEC,
                                  10ull * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(g_timer, ^{
            PHThreadExemptPush();
            tick();
            PHThreadExemptPop();
        });
        dispatch_resume(g_timer);
    });
}

void PHAimApply(const PHConfig *cfg) {
    g_on     = cfg->aim_on;
    g_silent = cfg->aim_silent;
    g_bone   = cfg->aim_bone;
    g_fov    = cfg->aim_fov > 0 ? (float)cfg->aim_fov : 220.0f;
    g_smooth = cfg->aim_smooth > 0 ? cfg->aim_smooth : 6;
    if (!cfg->aim_on) PHNetGateSetSilentAim(0, 0, 0);
    PHESPNeedScan(cfg->aim_on || cfg->esp_on);
}

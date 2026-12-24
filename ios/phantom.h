// phantom/ios/phantom.h — module surface shared by the client pieces
#pragma once
#import <Foundation/Foundation.h>

// ---------------------------------------------------------------- panel config
// Server-led: the panel owns truth, the client only mirrors it.
typedef struct {
    BOOL freeze_armed;
    int  hold_ms;        // 0..2000, server-clamped
    BOOL speed_on;
    int  speed_scale;    // 100..150, server-clamped
    BOOL ghost_on;
    int  ghost_yaw;      // -180..180
    BOOL ghost_hide;

    BOOL esp_on;
    BOOL esp_box;
    BOOL esp_line;
    BOOL esp_dist;
    int  esp_range;      // metres, 0..600

    BOOL aim_on;
    int  aim_fov;        // screen radius in px, 20..800
    int  aim_smooth;     // 1..20, higher = softer
    int  aim_bone;       // 0 head, 1 chest, 2 nearest
    BOOL aim_silent;     // write yaw/pitch into the fire packet instead of the view
} PHConfig;

// everything off, sane ranges. Every apply path starts from this, so a field the
// server does not send resets instead of inheriting a stale value.
static inline PHConfig PHConfigDefault(void) {
    PHConfig c = {0};
    c.hold_ms = 250;
    c.speed_scale = 100;
    c.esp_range = 300;
    c.aim_fov = 220;
    c.aim_smooth = 6;
    c.aim_bone = 0;
    return c;
}

#ifdef __cplusplus
extern "C" {
#endif

// netgate.mm  — owns the socket hooks. freeze (hold) + ghost (field rewrite).
void PHNetGateStart(void);
void PHNetGateApply(const PHConfig *cfg);

// thread exemption: our own threads must see real time and real sockets
int  PHThreadIsExempt(void);
void PHThreadExemptPush(void);
void PHThreadExemptPop(void);

// clock.mm    — monotonic clock dilation. No offsets, no il2cpp symbols.
void PHClockStart(void);
void PHClockApply(const PHConfig *cfg);

// il2cpp.mm   — runtime symbol resolver + the handful of API calls needed.
void  *PHIL2CPP(const char *sym);
int    PHIL2CPPReady(void);
void   ph_field_static_read(void *field, void *out);

// esp.mm      — overlay renderer, camera projection, entity enumeration.
// one scan feeds both: ESP draws the box, aim reads the angles.
// yaw/pitch always describe the bone PHESPPick was asked for, so a caller never has
// to know which point the box was drawn from.
typedef struct {
    float sx, sy, top, dist;
    float yaw, pitch;            // resolved for the requested bone
    float yaw_head, pitch_head;  // head
    float yaw_chest, pitch_chest;// chest
} PHTarget;

void PHESPStart(void);
void PHESPApply(const PHConfig *cfg);
int  PHESPPick(float fovPx, int bone, PHTarget *out);
void PHESPNeedScan(int on);

// aim.mm      — target selection + silent-aim field write.
void PHAimStart(void);
void PHAimApply(const PHConfig *cfg);

#ifdef __cplusplus
}
#endif

// license.mm  — key -> config, signed HMAC session against your own panel.
@interface PHLicense : NSObject
+ (instancetype)shared;
- (void)startWithKey:(NSString *)key;
- (void)stop;
// Signed write path: patch is a flat dictionary of panel field -> number/string,
// e.g. @{@"esp_mode": @"on", @"aim_fov": @300}. The panel clamps, stores and answers
// with the full state, so a menu never keeps its own copy of truth.
- (void)setState:(NSDictionary *)patch;
@property (atomic, readonly) PHConfig config;
@property (atomic, readonly) BOOL valid;
@property (atomic, readonly) NSString *status;
@end

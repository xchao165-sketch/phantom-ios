// phantom/ios/clock.mm — speed without a single offset.
//
// The engine integrates movement from a monotonic clock. Dilate that clock and
// everything downstream (movement, physics step, reload, revive timer) follows.
// No il2cpp symbol, no timeScale field hunt, no class layout that breaks on the
// next game patch: only libsystem symbols, which do not move.
//
// Cost: this is honest cheating, not magic. Protections that compare the server
// timestamp against the client clock will see a drift of (scale-1)*elapsed and
// will notice it. Keep the scale low and the window short.
#import "phantom.h"
#import <mach/mach_time.h>
#import <os/lock.h>
#import <dlfcn.h>
#include <stdint.h>

extern "C" int DobbyHook(void *address, void *replace, void **origin);
extern "C" int  PHThreadIsExempt(void);

static uint64_t (*real_mabt)(void);
static uint64_t (*real_mcontinuous)(void);
static uint64_t (*real_cgnp)(clockid_t);

static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static volatile int g_active = 0;
static volatile int g_scale = 1000;      // per-mille

typedef struct { uint64_t last_real; uint64_t virt; int inited; } PHAnchor;
static PHAnchor g_mabt = {0, 0, 0};
static PHAnchor g_cont = {0, 0, 0};
static PHAnchor g_nsec = {0, 0, 0};

// Monotone virtual time: only ever moves forward, and catches up smoothly when
// the scale drops back to 1.0 instead of jumping backwards (a backwards clock
// makes engines divide by a negative delta and blow up).
static uint64_t dilate(PHAnchor *a, uint64_t real) {
    os_unfair_lock_lock(&g_lock);
    if (!a->inited) {
        a->last_real = real;
        a->virt = real;
        a->inited = 1;
    }
    if (real > a->last_real) {
        uint64_t d = real - a->last_real;
        a->virt += d * (uint64_t)g_scale / 1000ull;
        a->last_real = real;
    }
    uint64_t v = a->virt;
    os_unfair_lock_unlock(&g_lock);
    return v;
}

static uint64_t hook_mabt(void) {
    uint64_t r = real_mabt ? real_mabt() : mach_absolute_time();
    if (!g_active || g_scale <= 1000 || PHThreadIsExempt()) return r;
    return dilate(&g_mabt, r);
}

static uint64_t hook_mcontinuous(void) {
    uint64_t r = real_mcontinuous ? real_mcontinuous() : mach_continuous_time();
    if (!g_active || g_scale <= 1000 || PHThreadIsExempt()) return r;
    return dilate(&g_cont, r);
}

static uint64_t hook_cgnp(clockid_t id) {
    uint64_t r = real_cgnp ? real_cgnp(id) : 0;
    if (!g_active || g_scale <= 1000 || PHThreadIsExempt()) return r;
    if (id != CLOCK_UPTIME_RAW && id != CLOCK_MONOTONIC_RAW) return r;
    return dilate(&g_nsec, r);
}

void PHClockStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *a = dlsym(RTLD_DEFAULT, "mach_absolute_time");
        if (a) DobbyHook(a, (void *)hook_mabt, (void **)&real_mabt);
        a = dlsym(RTLD_DEFAULT, "mach_continuous_time");
        if (a) DobbyHook(a, (void *)hook_mcontinuous, (void **)&real_mcontinuous);
        a = dlsym(RTLD_DEFAULT, "clock_gettime_nsec_np");
        if (a) DobbyHook(a, (void *)hook_cgnp, (void **)&real_cgnp);
    });
}

void PHClockApply(const PHConfig *cfg) {
    int s = cfg->speed_scale;
    if (s < 100) s = 100;
    if (s > 150) s = 150;
    g_scale = s * 10;                    // 100..150 -> 1000..1500 per-mille
    g_active = cfg->speed_on ? 1 : 0;
}

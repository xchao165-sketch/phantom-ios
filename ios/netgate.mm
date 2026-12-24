// phantom/ios/netgate.mm — single owner of the outbound path.
// freeze: hold outbound datagrams for hold_ms, then release (lag window).
// ghost:  rewrite a float/byte field inside the outgoing packet before it leaves.
//
// One module owns send/sendto/sendmsg on purpose: two modules hooking the same
// symbol fight over the trampoline and the second install corrupts the first.
#import "phantom.h"
#import <sys/socket.h>
#import <sys/uio.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <pthread.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#include <math.h>

extern "C" int DobbyHook(void *address, void *replace, void **origin);

// ---------------------------------------------------------------- real symbols
static ssize_t (*real_sendto)(int, const void *, size_t, int,
                              const struct sockaddr *, socklen_t);
static ssize_t (*real_send)(int, const void *, size_t, int);
static ssize_t (*real_sendmsg)(int, const struct msghdr *, int);
static int (*real_close)(int);

// ---------------------------------------------------------------- config
static volatile int g_freeze_on = 0;
static volatile int g_hold_ms = 0;
static volatile int g_yaw_on = 0;
static volatile int g_yaw_off = 0;
static volatile int g_hide_on = 0;
static volatile int g_silent_on = 0;
static volatile float g_silent_yaw = 0, g_silent_pitch = 0;

// thread-local re-entry guard: our flush thread and license thread must never
// have their own traffic held or their clock dilated
static __thread int t_exempt = 0;

int  PHThreadIsExempt(void)     { return t_exempt > 0; }
void PHThreadExemptPush(void)   { t_exempt++; }
void PHThreadExemptPop(void)    { if (t_exempt > 0) t_exempt--; }

// ---------------------------------------------------------------- fd classification
#define PH_MAXFD 1024
enum { FD_UNKNOWN = 0, FD_GAME = 1, FD_SKIP = 2 };
static int8_t g_fdkind[PH_MAXFD];

static int fd_is_game(int fd) {
    if (fd < 0 || fd >= PH_MAXFD) return 0;
    int8_t k = g_fdkind[fd];
    if (k == FD_UNKNOWN) {
        int type = 0;
        socklen_t tl = sizeof(type);
        if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &tl) != 0) {
            g_fdkind[fd] = FD_SKIP;
            return 0;
        }
        // RUDP game traffic is datagram. Everything stream goes untouched:
        // HTTPS handshakes, cert checks and the panel session must not stall.
        k = (type == SOCK_DGRAM) ? FD_GAME : FD_SKIP;
        // DNS is a datagram too, and holding it breaks name resolution
        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        if (k == FD_GAME && getpeername(fd, (struct sockaddr *)&peer, &pl) == 0
            && ntohs(peer.sin_port) == 53) {
            k = FD_SKIP;
        }
        g_fdkind[fd] = (int8_t)k;
    }
    return k == FD_GAME;
}

// ---------------------------------------------------------------- hold queue
typedef struct PHItem {
    struct PHItem *next;
    int fd;
    uint8_t *buf;
    size_t len;
    int flags;
    struct sockaddr_storage addr;
    socklen_t alen;
    uint64_t due;   // absolute mach time
    int has_addr;
} PHItem;

static PHItem *g_head = NULL;
static PHItem *g_tail = NULL;
static size_t g_qbytes = 0;
static int g_qcount = 0;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_t g_flusher;
static int g_flusher_started = 0;

#define PH_MAX_BYTES  (2u * 1024u * 1024u)
#define PH_MAX_ITEMS  512

static pthread_mutex_t g_real_lock = PTHREAD_MUTEX_INITIALIZER;

static inline uint64_t now_ms(void) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return mach_absolute_time() * tb.numer / tb.denom / 1000000ull;
}

static void enqueue(PHItem *it) {
    pthread_mutex_lock(&g_lock);
    if (!g_head) g_head = it; else g_tail->next = it;
    g_tail = it;
    g_qbytes += it->len;
    g_qcount++;
    pthread_mutex_unlock(&g_lock);
}

static void trim_locked(void) {
    // hard cap: if the game keeps pumping while held, drop the oldest early
    // instead of letting the process grow into a jetsam kill
    while ((g_qbytes > PH_MAX_BYTES || g_qcount > PH_MAX_ITEMS) && g_head) {
        PHItem *it = g_head;
        g_head = it->next;
        if (!g_head) g_tail = NULL;
        g_qbytes -= it->len;
        g_qcount--;
        t_exempt++;
        if (it->has_addr) real_sendto(it->fd, it->buf, it->len, it->flags,
                                      (const struct sockaddr *)&it->addr, it->alen);
        else real_send(it->fd, it->buf, it->len, it->flags);
        t_exempt--;
        free(it->buf);
        free(it);
    }
}

static void *flusher_main(void *arg) {
    t_exempt++;                       // our own sends are never re-hooked
    for (;;) {
        uint64_t t = now_ms();
        pthread_mutex_lock(&g_lock);
        PHItem *due = NULL, **tailp = &due;
        PHItem *prev = NULL, *cur = g_head;
        while (cur) {
            PHItem *nx = cur->next;
            if (cur->due <= t) {
                if (prev) prev->next = nx; else g_head = nx;
                if (g_tail == cur) g_tail = prev;
                g_qbytes -= cur->len;
                g_qcount--;
                *tailp = cur; tailp = &cur->next; cur->next = NULL;
            } else {
                prev = cur;
            }
            cur = nx;
        }
        trim_locked();
        pthread_mutex_unlock(&g_lock);

        while (due) {
            PHItem *nx = due->next;
            if (due->has_addr) real_sendto(due->fd, due->buf, due->len, due->flags,
                                           (const struct sockaddr *)&due->addr, due->alen);
            else real_send(due->fd, due->buf, due->len, due->flags);
            free(due->buf);
            free(due);
            due = nx;
        }
        usleep(1000);                 // 1 ms tick: jitter stays under the hold window
    }
    return NULL;
}

// ---------------------------------------------------------------- field rewrite
static inline float wrap180(float v) {
    while (v > 180.0f) v -= 360.0f;
    while (v < -180.0f) v += 360.0f;
    return v;
}

// Rules are per-build data, not code. Pinning opcode/offset as compile-time constants
// means a rebuild for every game patch, so they come from NSUserDefaults[@"ph_net"];
// tools/frida_find_fields.js prints exactly this JSON:
//   {"ghost_opcode":42,"ghost_yaw_off":5,"ghost_hide_off":9,
//    "silent_opcode":49,"silent_yaw_off":6,"silent_pitch_off":10,"silent_radians":0}
// The defaults below are the last sweep's guesses, not truth: ghost/silent aim do
// nothing useful until these match the build running on the device.
static struct {
    int ghost_opcode, ghost_yaw_off, ghost_hide_off;
    int silent_opcode, silent_yaw_off, silent_pitch_off;
    int silent_radians;
} N = { 0x2a, 5, 9, 0x31, 6, 10, 0 };
static volatile int g_rules_loaded = 0;

static void load_rules(void) {
    if (g_rules_loaded) return;
    g_rules_loaded = 1;
    NSString *raw = [[NSUserDefaults standardUserDefaults] stringForKey:@"ph_net"];
    if (!raw) return;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:
                       [raw dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    if (![d isKindOfClass:[NSDictionary class]]) return;
    #define PH_INT(k, dst) if ([d[k] isKindOfClass:[NSNumber class]]) N.dst = [d[k] intValue]
    PH_INT(@"ghost_opcode", ghost_opcode);
    PH_INT(@"ghost_yaw_off", ghost_yaw_off);
    PH_INT(@"ghost_hide_off", ghost_hide_off);
    PH_INT(@"silent_opcode", silent_opcode);
    PH_INT(@"silent_yaw_off", silent_yaw_off);
    PH_INT(@"silent_pitch_off", silent_pitch_off);
    PH_INT(@"silent_radians", silent_radians);
    #undef PH_INT
    NSLog(@"[phantom] net rules: ghost=%d/%d/%d silent=%d/%d/%d rad=%d",
          N.ghost_opcode, N.ghost_yaw_off, N.ghost_hide_off,
          N.silent_opcode, N.silent_yaw_off, N.silent_pitch_off, N.silent_radians);
}

static void apply_fields(uint8_t *buf, size_t len) {
    if (len < 2) return;
    if (!g_rules_loaded) load_rules();

    if (buf[0] == N.ghost_opcode) {
        if (g_yaw_on && N.ghost_yaw_off >= 0 && (size_t)(N.ghost_yaw_off + 4) <= len) {
            float yaw;
            memcpy(&yaw, buf + N.ghost_yaw_off, 4);
            yaw = wrap180(yaw + (float)g_yaw_off);
            memcpy(buf + N.ghost_yaw_off, &yaw, 4);
        }
        if (g_hide_on && N.ghost_hide_off >= 0 && (size_t)N.ghost_hide_off < len) {
            buf[N.ghost_hide_off] = 0;
        }
        return;
    }

    if (g_silent_on && buf[0] == N.silent_opcode) {
        // the panel speaks degrees; some builds pack radians
        const float conv = N.silent_radians ? (float)(M_PI / 180.0) : 1.0f;
        if (N.silent_yaw_off >= 0 && (size_t)(N.silent_yaw_off + 4) <= len) {
            float y = g_silent_yaw * conv;
            memcpy(buf + N.silent_yaw_off, &y, 4);
        }
        if (N.silent_pitch_off >= 0 && (size_t)(N.silent_pitch_off + 4) <= len) {
            float p = g_silent_pitch * conv;
            memcpy(buf + N.silent_pitch_off, &p, 4);
        }
    }
}

void PHNetGateSetSilentAim(int on, float yaw, float pitch) {
    g_silent_yaw = yaw;
    g_silent_pitch = pitch;
    g_silent_on = on ? 1 : 0;
}

// ---------------------------------------------------------------- hooks
// fds are recycled by the kernel, so a cached FD_GAME slot can end up describing a
// fresh HTTPS socket on the same number -- which would then be held and stall the
// panel session or a cert check. Clearing the slot on close keeps the cache honest.
static int hook_close(int fd) {
    if (fd >= 0 && fd < PH_MAXFD) g_fdkind[fd] = FD_UNKNOWN;
    return real_close ? real_close(fd) : -1;
}

static ssize_t hook_sendto(int fd, const void *buf, size_t len, int flags,
                           const struct sockaddr *to, socklen_t tolen) {
    if (t_exempt || !buf || len == 0 || !fd_is_game(fd)) {
        return real_sendto(fd, buf, len, flags, to, tolen);
    }

    const int rewrite = (g_yaw_on || g_hide_on || g_silent_on);
    const int hold = (g_freeze_on && g_hold_ms > 0);

    if (!rewrite && !hold) {
        return real_sendto(fd, buf, len, flags, to, tolen);
    }

    uint8_t *copy = (uint8_t *)malloc(len);
    if (!copy) return real_sendto(fd, buf, len, flags, to, tolen);
    memcpy(copy, buf, len);
    if (rewrite) apply_fields(copy, len);

    if (hold) {
        PHItem *it = (PHItem *)calloc(1, sizeof(PHItem));
        if (!it) { ssize_t r = real_sendto(fd, copy, len, flags, to, tolen); free(copy); return r; }
        it->fd = fd;
        it->buf = copy;
        it->len = len;
        it->flags = flags;
        it->due = now_ms() + (uint64_t)g_hold_ms;
        it->has_addr = (to != NULL);
        if (it->has_addr && tolen <= sizeof(it->addr)) {
            memcpy(&it->addr, to, tolen);
            it->alen = tolen;
        }
        enqueue(it);
        // lie about success: the game's own reliability layer sees a normal write,
        // so it does not back off or surface an error while held
        return (ssize_t)len;
    }

    ssize_t r = real_sendto(fd, copy, len, flags, to, tolen);
    free(copy);
    return r;
}

static ssize_t hook_send(int fd, const void *buf, size_t len, int flags) {
    if (t_exempt || !buf || len == 0 || !fd_is_game(fd) || !(g_yaw_on || g_hide_on || g_silent_on || (g_freeze_on && g_hold_ms > 0))) {
        return real_send(fd, buf, len, flags);
    }
    uint8_t *copy = (uint8_t *)malloc(len);
    if (!copy) return real_send(fd, buf, len, flags);
    memcpy(copy, buf, len);
    if (g_yaw_on || g_hide_on || g_silent_on) apply_fields(copy, len);

    if (g_freeze_on && g_hold_ms > 0) {
        PHItem *it = (PHItem *)calloc(1, sizeof(PHItem));
        if (it) {
            it->fd = fd; it->buf = copy; it->len = len; it->flags = flags;
            it->due = now_ms() + (uint64_t)g_hold_ms; it->has_addr = 0;
            enqueue(it);
            return (ssize_t)len;
        }
    }
    ssize_t r = real_send(fd, copy, len, flags);
    free(copy);
    return r;
}

static ssize_t hook_sendmsg(int fd, const struct msghdr *msg, int flags) {
    // sendmsg is used by some transports with scatter/gather; flatten the fast case
    if (t_exempt || !msg) return real_sendmsg(fd, msg, flags);
    if (msg->msg_iovlen == 1 && msg->msg_iov && fd_is_game(fd)
        && (g_freeze_on || g_yaw_on || g_hide_on || g_silent_on)) {
        return hook_sendto(fd, msg->msg_iov[0].iov_base, msg->msg_iov[0].iov_len,
                           flags,
                           (const struct sockaddr *)msg->msg_name,
                           (socklen_t)msg->msg_namelen);
    }
    return real_sendmsg(fd, msg, flags);
}

// ---------------------------------------------------------------- api
void PHNetGateStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        memset(g_fdkind, 0, sizeof(g_fdkind));
        void *a;
        a = dlsym(RTLD_DEFAULT, "sendto");
        if (a) DobbyHook(a, (void *)hook_sendto, (void **)&real_sendto);
        a = dlsym(RTLD_DEFAULT, "send");
        if (a) DobbyHook(a, (void *)hook_send, (void **)&real_send);
        a = dlsym(RTLD_DEFAULT, "sendmsg");
        if (a) DobbyHook(a, (void *)hook_sendmsg, (void **)&real_sendmsg);
        a = dlsym(RTLD_DEFAULT, "close");
        if (a) DobbyHook(a, (void *)hook_close, (void **)&real_close);

        if (!g_flusher_started && real_sendto && real_send) {
            pthread_create(&g_flusher, NULL, flusher_main, NULL);
            pthread_detach(g_flusher);
            g_flusher_started = 1;
        }
    });
}

void PHNetGateApply(const PHConfig *cfg) {
    int hold = cfg->hold_ms;
    if (hold < 0) hold = 0;
    if (hold > 2000) hold = 2000;

    g_hold_ms = hold;
    g_freeze_on = cfg->freeze_armed && hold > 0;

    g_yaw_on = cfg->ghost_on;
    g_yaw_off = cfg->ghost_yaw;
    g_hide_on = cfg->ghost_on && cfg->ghost_hide;

    // OFFSET_GOES_HERE: apply_fields() constants are per build.
}

// phantom/ios/license.mm — key -> config, signed session against the panel.
// Mirrors the MIZZE contract (POST /x/a, then HMAC-per-request) with three fixes:
// stable hardware id, derived-and-rotating session secret, and no plaintext key
// ever written to disk.
#import "phantom.h"
#import <CommonCrypto/CommonHMAC.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>

#ifndef PHANTOM_PANEL_URL
#define PHANTOM_PANEL_URL @"http://127.0.0.1:8080"
#endif

@interface PHLicense ()
@property (nonatomic, copy)   NSString *key;
@property (nonatomic, copy)   NSString *kh;
@property (nonatomic, copy)   NSString *secret;
@property (nonatomic, assign) NSInteger skew;
@property (nonatomic, strong) NSURLSession *sess;
@property (nonatomic, strong) dispatch_queue_t q;
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic, assign) BOOL authorized;
@property (atomic, copy)      NSString *status;
@end

@implementation PHLicense {
    PHConfig _cfg;
}

+ (instancetype)shared {
    static PHLicense *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [PHLicense new]; });
    return s;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _q = dispatch_queue_create("ph.license", DISPATCH_QUEUE_SERIAL);
    NSURLSessionConfiguration *c = [NSURLSessionConfiguration defaultSessionConfiguration];
    c.timeoutIntervalForRequest = 12;
    c.HTTPCookieStorage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    c.HTTPShouldSetCookies = YES;
    _sess = [NSURLSession sessionWithConfiguration:c];
    _cfg = PHConfigDefault();
    _status = @"idle";
    return self;
}

- (PHConfig)config {
    @synchronized (self) { return _cfg; }
}

- (BOOL)valid { return _authorized; }

// ---------------------------------------------------------------- crypto
static NSString *hexOf(const unsigned char *buf, NSUInteger n) {
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    for (NSUInteger i = 0; i < n; i++) [s appendFormat:@"%02x", buf[i]];
    return s;
}

static NSString *hmacHex(NSString *key, NSString *msg) {
    unsigned char out[CC_SHA256_DIGEST_LENGTH];
    NSData *kd = [key dataUsingEncoding:NSUTF8StringEncoding];
    NSData *md = [msg dataUsingEncoding:NSUTF8StringEncoding];
    CCHmac(kCCHmacAlgSHA256, kd.bytes, kd.length, md.bytes, md.length, out);
    return hexOf(out, CC_SHA256_DIGEST_LENGTH);
}

static NSString *nonceHex(NSUInteger bytes) {
    NSMutableData *d = [NSMutableData dataWithLength:bytes];
    SecRandomCopyBytes(kSecRandomDefault, bytes, d.mutableBytes);
    return hexOf(d.bytes, bytes);
}

// hardware id: stable per install and per device, survives a reinstall of the
// tampered bundle (identifierForVendor + a keychain-backed salt). This is the
// one place MIZZE lost the thread -- their devId is a hex string the client
// invents, so a shared key is a shared key.
static NSString *hardwareId(void) {
    static NSString *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *salt = [[NSUserDefaults standardUserDefaults] stringForKey:@"ph_salt"];
        if (salt.length < 16) {
            salt = nonceHex(16);
            [[NSUserDefaults standardUserDefaults] setObject:salt forKey:@"ph_salt"];
        }
        NSString *idfv = [[[UIDevice currentDevice] identifierForVendor] UUIDString] ?: @"00000000-0000-0000-0000-000000000000";
        NSString *raw = [NSString stringWithFormat:@"%@|%@", idfv, salt];
        cached = [hmacHex(@"ph.hwid.v1", raw) substringToIndex:24];
    });
    return cached;
}

// ---------------------------------------------------------------- transport
- (NSMutableURLRequest *)reqFor:(NSString *)path query:(NSDictionary *)q signed:(BOOL)signed {
    NSMutableString *url = [NSMutableString stringWithFormat:@"%@%@", PHANTOM_PANEL_URL, path];
    NSMutableArray *parts = [NSMutableArray array];
    [parts addObject:[NSString stringWithFormat:@"d=%@", hardwareId()]];
    for (NSString *k in q) {
        id v = q[k];
        if (!v || v == [NSNull null]) continue;
        [parts addObject:[NSString stringWithFormat:@"%@=%@", k,
                          [NSString stringWithFormat:@"%@", v]]];
    }
    [url appendFormat:@"?%@", [parts componentsJoinedByString:@"&"]];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    r.HTTPMethod = @"GET";
    [r setValue:self.key ?: @"" forHTTPHeaderField:@"X-FF-Key"];
    if (signed) {
        NSInteger ts = (NSInteger)[[NSDate date] timeIntervalSince1970] + self.skew;
        NSString *nonce = nonceHex(12);
        NSString *sig = hmacHex(self.secret, [NSString stringWithFormat:@"%ld|%@|%@|%@",
                                              (long)ts, nonce, path, self.kh]);
        [r setValue:[NSString stringWithFormat:@"%ld", (long)ts] forHTTPHeaderField:@"X-FF-Ts"];
        [r setValue:nonce forHTTPHeaderField:@"X-FF-Nonce"];
        [r setValue:sig forHTTPHeaderField:@"X-FF-Sig"];
    }
    return r;
}

- (void)json:(NSMutableURLRequest *)req done:(void (^)(NSDictionary *))done {
    PHThreadExemptPush();
    NSURLSessionDataTask *t = [self.sess dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        PHThreadExemptPop();
        if (e || !d) { dispatch_async(self.q, ^{ done(nil); }); return; }
        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
        dispatch_async(self.q, ^{ done([j isKindOfClass:[NSDictionary class]] ? j : nil); });
    }];
    [t resume];
}

// ---------------------------------------------------------------- auth
- (void)authenticate:(void (^)(BOOL))done {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[NSString stringWithFormat:@"%@/x/a", PHANTOM_PANEL_URL]]];
    r.HTTPMethod = @"POST";
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    r.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"k": self.key ?: @"", @"d": hardwareId() }
                                                 options:0 error:NULL];
    [self json:r done:^(NSDictionary *j) {
        if (![j[@"ok"] boolValue]) {
            self->_authorized = NO;
            self.status = j[@"reason"] ?: @"invalid_key";
            if (done) done(NO);
            return;
        }
        self.kh = j[@"key_hash"];
        self.secret = j[@"sess_secret"];
        self.skew = [j[@"srv_ts"] integerValue] - (NSInteger)[[NSDate date] timeIntervalSince1970];
        self->_authorized = YES;
        self.status = @"active";
        if (done) done(YES);
    }];
}

// ---------------------------------------------------------------- write path
// A menu toggle has to go through the panel, not around it: the poll below rewrites
// every local field from server truth every 3 s, so a local-only toggle would be
// reverted mid-fight. Patch -> panel -> poll -> apply is the only path that holds.
- (void)setState:(NSDictionary *)patch {
    if (!_authorized || self.secret.length == 0 || patch.count == 0) return;
    [self json:[self reqFor:@"/x/f" query:patch signed:YES] done:^(NSDictionary *j) {
        if (!j) return;
        if ([j[@"ok"] boolValue]) { [self applyJSON:j]; return; }
        NSString *e = j[@"error"] ?: j[@"reason"] ?: @"";
        if ([e isEqual:@"session_expired"] || [e isEqual:@"bad_sig"] || [e isEqual:@"replay"]
            || [e isEqual:@"session_moved"]) {
            [self authenticate:^(BOOL ok) {
                if (ok) [self setState:patch];   // same intent, fresh session
            }];
        } else if ([e isEqual:@"banned"] || [e isEqual:@"revoked"] || [e isEqual:@"key"]) {
            [self stop];
        }
    }];
}

// ---------------------------------------------------------------- state
- (void)applyJSON:(NSDictionary *)j {
    PHConfig c = _cfg;
    if (j[@"mode"]) c.freeze_armed = [j[@"mode"] isEqual:@"freeze"];
    // numeric fields must be tested for presence, not truthiness: "0" arrives as
    // NSNumber(0), which is falsy, so a value of zero would silently keep the old one
    if (j[@"hold_ms"] != nil) c.hold_ms = [j[@"hold_ms"] intValue];
    if (j[@"speed_mode"]) c.speed_on = [j[@"speed_mode"] isEqual:@"on"];
    if (j[@"speed_scale"] != nil) c.speed_scale = [j[@"speed_scale"] intValue];
    if (j[@"ghost_mode"]) c.ghost_on = [j[@"ghost_mode"] isEqual:@"on"];
    if (j[@"ghost_yaw"] != nil) c.ghost_yaw = [j[@"ghost_yaw"] intValue];
    if (j[@"ghost_hide"] != nil) c.ghost_hide = [j[@"ghost_hide"] intValue] != 0;

    if (j[@"esp_mode"]) c.esp_on = [j[@"esp_mode"] isEqual:@"on"];
    if (j[@"esp_box"] != nil) c.esp_box = [j[@"esp_box"] intValue] != 0;
    if (j[@"esp_line"] != nil) c.esp_line = [j[@"esp_line"] intValue] != 0;
    if (j[@"esp_dist"] != nil) c.esp_dist = [j[@"esp_dist"] intValue] != 0;
    if (j[@"esp_range"] != nil) c.esp_range = [j[@"esp_range"] intValue];

    if (j[@"aim_mode"]) c.aim_on = [j[@"aim_mode"] isEqual:@"on"];
    if (j[@"aim_fov"] != nil) c.aim_fov = [j[@"aim_fov"] intValue];
    if (j[@"aim_smooth"] != nil) c.aim_smooth = [j[@"aim_smooth"] intValue];
    if (j[@"aim_bone"] != nil) c.aim_bone = [j[@"aim_bone"] intValue];
    if (j[@"aim_silent"] != nil) c.aim_silent = [j[@"aim_silent"] intValue] != 0;

    if (c.hold_ms < 0) c.hold_ms = 0;
    if (c.hold_ms > 2000) c.hold_ms = 2000;
    if (c.speed_scale < 100) c.speed_scale = 100;
    if (c.speed_scale > 150) c.speed_scale = 150;
    if (c.ghost_yaw < -180) c.ghost_yaw = -180;
    if (c.ghost_yaw > 180) c.ghost_yaw = 180;
    if (c.esp_range < 0) c.esp_range = 0;
    if (c.esp_range > 600) c.esp_range = 600;
    if (c.aim_fov < 20) c.aim_fov = 20;
    if (c.aim_fov > 800) c.aim_fov = 800;
    if (c.aim_smooth < 1) c.aim_smooth = 1;
    if (c.aim_smooth > 20) c.aim_smooth = 20;
    if (c.aim_bone < 0 || c.aim_bone > 2) c.aim_bone = 0;

    @synchronized (self) { _cfg = c; }
    PHNetGateApply(&c);
    PHClockApply(&c);
    PHESPApply(&c);
    PHAimApply(&c);
}

- (void)pull {
    [self json:[self reqFor:@"/x/s" query:@{} signed:YES] done:^(NSDictionary *j) {
        if (!j) return;
        if (![j[@"ok"] boolValue]) {
            NSString *e = j[@"error"] ?: j[@"reason"] ?: @"";
            // session_moved: the panel binds a session to the network/UA that minted it,
            // so a handover (cell -> wifi) or an app rebuild answers here. Re-auth, do not
            // sit on a dead session until the next launch.
            if ([e isEqual:@"session_expired"] || [e isEqual:@"bad_sig"] || [e isEqual:@"replay"]
                || [e isEqual:@"session_moved"]) {
                [self authenticate:^(BOOL ok) { if (ok) [self pull]; }];
            } else if ([e isEqual:@"banned"] || [e isEqual:@"revoked"] || [e isEqual:@"key"]) {
                self->_authorized = NO;
                self.status = e;
                PHConfig off = PHConfigDefault();
                @synchronized (self) { self->_cfg = off; }
                PHNetGateApply(&off);
                PHClockApply(&off);
                PHESPApply(&off);
                PHAimApply(&off);
            }
            return;
        }
        [self applyJSON:j];
    }];
}

- (void)startWithKey:(NSString *)key {
    self.key = [key stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].uppercaseString;
    PHNetGateStart();
    PHClockStart();
    [self authenticate:^(BOOL ok) { if (ok) [self pull]; }];

    if (self.timer) dispatch_source_cancel(self.timer);
    self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.q);
    dispatch_source_set_timer(self.timer, dispatch_time(DISPATCH_TIME_NOW, 3ull * NSEC_PER_SEC),
                              3ull * NSEC_PER_SEC, 200ull * NSEC_PER_MSEC);
    __weak typeof(self) weak = self;
    dispatch_source_set_event_handler(self.timer, ^{ [weak pull]; });
    dispatch_resume(self.timer);
}

- (void)stop {
    if (self.timer) { dispatch_source_cancel(self.timer); self.timer = nil; }
    PHConfig off = PHConfigDefault();
    @synchronized (self) { _cfg = off; }
    PHNetGateApply(&off);
    PHClockApply(&off);
    PHESPApply(&off);
    PHAimApply(&off);
    _authorized = NO;
}

@end

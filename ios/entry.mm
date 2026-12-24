// phantom/ios/entry.mm — injected entry point.
// Runs inside the target process before main(), installs nothing until the
// license resolves. A build that cheats before it authenticates is a build that
// someone else can run for free by patching one branch.
#import "phantom.h"
#import <UIKit/UIKit.h>
#import <sys/sysctl.h>
#import <sys/ptrace.h>
#import <dlfcn.h>

@interface PHHUD : NSObject
+ (void)show;
@end

static BOOL debugger_attached(void) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    struct kinfo_proc info;
    memset(&info, 0, sizeof(info));
    size_t size = sizeof(info);
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return NO;
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

__attribute__((constructor))
static void ph_init(void) {
    if (debugger_attached()) return;   // debugger on the process: stay dormant

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSString *key = [[NSUserDefaults standardUserDefaults] stringForKey:@"ph_key"];
        if (key.length < 8) return;
        PHESPStart();
        PHAimStart();
        [[PHLicense shared] startWithKey:key];
        [PHHUD show];
    });
}

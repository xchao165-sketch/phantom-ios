// phantom/ios/menu.mm — on-device HUD.
// The panel owns every toggle; the HUD only reports truth and carries a kill
// switch. Two control surfaces writing the same state is how menus end up
// fighting themselves while the player is in a fight.
#import "phantom.h"
#import <UIKit/UIKit.h>

@interface PHHUD : NSObject
+ (void)show;
+ (void)hide;
@end

@interface PHHUDRoot : UIViewController
@property (nonatomic, strong) UILabel *freeze;
@property (nonatomic, strong) UILabel *speed;
@property (nonatomic, strong) UILabel *ghost;
@property (nonatomic, strong) UILabel *status;
@end

static UIWindow *g_win;

@implementation PHHUDRoot

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(12, 96, 208, 148)];
    card.backgroundColor = [UIColor colorWithWhite:0.03 alpha:0.82];
    card.layer.cornerRadius = 10;
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;
    [self.view addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(12, 8, 184, 16)];
    title.text = @"PHANTOM";
    title.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightBold];
    title.textColor = [UIColor colorWithRed:0.78 green:1.0 blue:0.24 alpha:1];
    [card addSubview:title];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)];
    [card addGestureRecognizer:pan];
    card.tag = 7;

    CGFloat y = 30;
    for (NSString *name in @[@"freeze", @"speed", @"ghost"]) {
        UILabel *k = [[UILabel alloc] initWithFrame:CGRectMake(12, y, 96, 14)];
        k.text = name.uppercaseString;
        k.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightMedium];
        k.textColor = [UIColor colorWithWhite:0.55 alpha:1];
        [card addSubview:k];

        UILabel *v = [[UILabel alloc] initWithFrame:CGRectMake(112, y, 84, 14)];
        v.text = @"—";
        v.textAlignment = NSTextAlignmentRight;
        v.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightBold];
        v.textColor = [UIColor colorWithWhite:0.8 alpha:1];
        [card addSubview:v];
        if ([name isEqual:@"freeze"]) self.freeze = v;
        if ([name isEqual:@"speed"])  self.speed = v;
        if ([name isEqual:@"ghost"])  self.ghost = v;
        y += 20;
    }

    self.status = [[UILabel alloc] initWithFrame:CGRectMake(12, y + 2, 184, 14)];
    self.status.text = @"license: idle";
    self.status.font = [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular];
    self.status.textColor = [UIColor colorWithWhite:0.45 alpha:1];
    [card addSubview:self.status];

    UIButton *kill = [UIButton buttonWithType:UIButtonTypeSystem];
    kill.frame = CGRectMake(12, y + 22, 184, 26);
    [kill setTitle:@"KILL" forState:UIControlStateNormal];
    [kill setTitleColor:[UIColor colorWithRed:1 green:0.36 blue:0.36 alpha:1] forState:UIControlStateNormal];
    kill.titleLabel.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightBold];
    kill.layer.borderWidth = 0.5;
    kill.layer.borderColor = [UIColor colorWithRed:1 green:0.36 blue:0.36 alpha:0.5].CGColor;
    kill.layer.cornerRadius = 6;
    [kill addTarget:self action:@selector(killAll) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:kill];

    [NSTimer scheduledTimerWithTimeInterval:0.4 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
}

- (void)drag:(UIPanGestureRecognizer *)g {
    UIView *card = [self.view viewWithTag:7];
    CGPoint d = [g translationInView:self.view];
    card.center = CGPointMake(card.center.x + d.x, card.center.y + d.y);
    [g setTranslation:CGPointZero inView:self.view];
}

- (void)killAll {
    [[PHLicense shared] stop];
    self.status.text = @"license: killed";
}

- (void)refresh {
    PHLicense *lic = [PHLicense shared];
    PHConfig c = lic.config;
    self.freeze.text = c.freeze_armed ? [NSString stringWithFormat:@"HOLD %dms", c.hold_ms] : @"off";
    self.speed.text  = c.speed_on ? [NSString stringWithFormat:@"x%.2f", c.speed_scale / 100.0] : @"off";
    self.ghost.text  = c.ghost_on ? [NSString stringWithFormat:@"yaw %d", c.ghost_yaw] : @"off";
    self.status.text = [NSString stringWithFormat:@"license: %@", lic.status ?: @"?"];
    self.freeze.textColor = c.freeze_armed ? [UIColor colorWithRed:0.78 green:1.0 blue:0.24 alpha:1] : [UIColor colorWithWhite:0.8 alpha:1];
    self.speed.textColor  = c.speed_on ? [UIColor colorWithRed:0.78 green:1.0 blue:0.24 alpha:1] : [UIColor colorWithWhite:0.8 alpha:1];
    self.ghost.textColor  = c.ghost_on ? [UIColor colorWithRed:0.78 green:1.0 blue:0.24 alpha:1] : [UIColor colorWithWhite:0.8 alpha:1];
}

@end

@implementation PHHUD

+ (void)show {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_win) return;
        UIWindow *w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        w.windowLevel = UIWindowLevelAlert + 2;
        w.backgroundColor = [UIColor clearColor];
        w.rootViewController = [PHHUDRoot new];
        w.hidden = NO;
        g_win = w;
    });
}

+ (void)hide {
    dispatch_async(dispatch_get_main_queue(), ^{
        g_win.hidden = YES;
        g_win = nil;
    });
}

@end

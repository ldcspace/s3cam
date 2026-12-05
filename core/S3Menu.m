//
//  S3Menu.m — SpringBoard 侧面板
//
//  SpringBoard 里没有采集管线，所以这里不显示 Pipeline 统计（那是 mediaserverd 的事）。
//  面板只做两件有用的事：
//    1) 让你看到此刻屏幕被采样成什么颜色、发布出去多少条；
//    2) 改配置，写 plist 后 Darwin 通知会把改动推给 mediaserverd 侧。
//

#import "S3Menu.h"
#import "S3Config.h"
#import "S3ScreenProbe.h"
#import "S3Capability.h"
#import <notify.h>

#define S3_PANEL_W 302.0
#define S3_PANEL_H 430.0

#pragma mark - 穿透窗口

// 全屏 UIWindow 默认会把整块屏幕的触摸都吃掉，面板一开就没法操作底下的 App，
// 只能按 Home 键。重写 hitTest：点在面板外就返回 nil，事件继续往下层 window 派发。
@interface S3PassThroughWindow : UIWindow
@end

@implementation S3PassThroughWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self.rootViewController.view) return nil;   // 落在面板外
    return hit;
}
@end

@interface S3Menu () {
    UIWindow *_win;
    UILabel  *_status;
    NSTimer  *_timer;
    UISlider *_gain;
    UISlider *_lat;
    UISlider *_fall;
    UISwitch *_tri;
    UISegmentedControl *_tier;
    BOOL _presented;
}
@end

@implementation S3Menu

- (BOOL)isPresented { return _presented; }

+ (instancetype)shared {
    static S3Menu *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3Menu new]; });
    return s;
}

- (void)toggle {
    if (_win && !_win.hidden) [self dismiss];
    else [self present];
}

- (void)present {
    if (_win) { _win.hidden = NO; [self _startTimer]; return; }

    // SpringBoard 的 connectedScenes 不止一个（CarPlay、外接显示器都在里面），
    // 取第一个是错的。从 keyWindow 反查最稳，再退到 active 场景，最后才用 frame。
    UIWindowScene *scene = nil;
    UIWindow *keyWin = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow) { keyWin = w; break; }
    }
    if (keyWin) scene = keyWin.windowScene;
    if (!scene) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]] &&
                s.activationState == UISceneActivationStateForegroundActive) {
                scene = (UIWindowScene *)s;
                break;
            }
        }
    }
    if (scene) _win = [[S3PassThroughWindow alloc] initWithWindowScene:scene];
    else       _win = [[S3PassThroughWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    NSLog(@"[S3Cam] menu window created, scene=%@ frame=%@",
          scene ? NSStringFromClass([scene class]) : @"nil(fallback)",
          NSStringFromCGRect(_win.bounds));

    _win.windowLevel = UIWindowLevelAlert + 1;
    _win.backgroundColor = [UIColor clearColor];

    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = [UIColor clearColor];

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(10, 60, S3_PANEL_W, S3_PANEL_H)];
    panel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.84];
    panel.layer.cornerRadius = 14;
    panel.layer.masksToBounds = YES;
    [vc.view addSubview:panel];

    CGFloat W = S3_PANEL_W - 28;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, W, 22)];
    title.text = @"S3Cam · 三色注入";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:15];
    [panel addSubview:title];

    _status = [[UILabel alloc] initWithFrame:CGRectMake(14, 32, W, 118)];
    _status.numberOfLines = 0;
    _status.textColor = [UIColor colorWithWhite:0.85 alpha:1];
    _status.font = [UIFont fontWithName:@"Menlo" size:9] ?: [UIFont systemFontOfSize:9];
    [panel addSubview:_status];

    CGFloat y = 158;
    [panel addSubview:[self _label:@"三色应答" y:y + 2]];
    _tri = [[UISwitch alloc] initWithFrame:CGRectMake(S3_PANEL_W - 66, y - 4, 60, 30)];
    _tri.transform = CGAffineTransformMakeScale(0.82, 0.82);
    _tri.on = [S3Config shared].triColor;
    [_tri addTarget:self action:@selector(_triChanged) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:_tri];

    y += 40;
    [panel addSubview:[self _label:@"性能档位" y:y]];
    _tier = [[UISegmentedControl alloc] initWithItems:@[@"自动", @"Lite", @"均衡", @"完整"]];
    _tier.frame = CGRectMake(14, y + 20, W, 30);
    _tier.selectedSegmentIndex = [self _segmentForTier:[S3Config shared].pinnedTier];
    [_tier addTarget:self action:@selector(_tierChanged) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:_tier];

    y += 62;
    _gain = [self _sliderAtY:y min:0 max:1.6 value:[S3Config shared].params.gain
                      action:@selector(_gainChanged) panel:panel title:@"光强 β"];
    y += 54;
    _lat = [self _sliderAtY:y min:0 max:120 value:[S3Config shared].latencyMs
                     action:@selector(_latChanged) panel:panel title:@"相位偏移 ms（一般留 0）"];
    y += 54;
    _fall = [self _sliderAtY:y min:0.3 max:4.0 value:[S3Config shared].params.falloff
                      action:@selector(_fallChanged) panel:panel title:@"近场衰减"];

    y += 52;
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(14, y, 132, 32);
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:13];
    [close addTarget:self action:@selector(dismiss) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];

    UIButton *dump = [UIButton buttonWithType:UIButtonTypeSystem];
    dump.frame = CGRectMake(152, y, 132, 32);
    [dump setTitle:@"导出配置路径" forState:UIControlStateNormal];
    dump.titleLabel.font = [UIFont systemFontOfSize:13];
    [dump addTarget:self action:@selector(_showPath) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:dump];

    _win.rootViewController = vc;
    _win.hidden = NO;
    _presented = YES;
    [self _startTimer];
}

- (UILabel *)_label:(NSString *)text y:(CGFloat)y {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(14, y, S3_PANEL_W - 100, 20)];
    l.text = text;
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:12];
    return l;
}

- (UISlider *)_sliderAtY:(CGFloat)y min:(float)mn max:(float)mx value:(float)v
                  action:(SEL)sel panel:(UIView *)panel title:(NSString *)title {
    UILabel *l = [self _label:[NSString stringWithFormat:@"%@   %.2f", title, v] y:y];
    [panel addSubview:l];
    UISlider *s = [[UISlider alloc] initWithFrame:CGRectMake(14, y + 18, S3_PANEL_W - 28, 28)];
    s.minimumValue = mn; s.maximumValue = mx; s.value = v;
    [s addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    [panel addSubview:s];
    return s;
}

- (NSInteger)_segmentForTier:(NSInteger)t {
    switch (t) {
        case 0: return 1;
        case 1: return 2;
        case 2: return 3;
        default: return 0;
    }
}

- (void)dismiss {
    [_timer invalidate]; _timer = nil;
    _win.hidden = YES;
    _presented = NO;
}

- (void)_startTimer {
    [_timer invalidate];
    __weak typeof(self) weakSelf = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.12 repeats:YES block:^(NSTimer *t) {
        [weakSelf _refresh];
    }];
}

- (void)_refresh {
    S3LightSample s = [[S3ScreenProbe shared] currentSample];
    S3Capability *cap = [S3Capability shared];

    NSMutableString *m = [NSMutableString string];
    [m appendFormat:@"screen  R%5.2f G%5.2f B%5.2f\n", s.r, s.g, s.b];
    [m appendFormat:@"conf     %4.2f   bright %4.2f\n", s.confidence, s.brightness];
    [m appendFormat:@"cfg     β %.2f  lat %.0fms  fall %.2f\n",
                    [S3Config shared].params.gain,
                    [S3Config shared].latencyMs,
                    [S3Config shared].params.falloff];
    [m appendFormat:@"jb      %@  sb=%d\n", [self _jbName:cap.jbType], cap.canInjectSpringBoard];
    [m appendFormat:@"cap     %@ iOS%@\n", cap.machine, cap.systemVersion];
    [m appendFormat:@"note    capture 侧统计见 mediaserverd 日志"];
    _status.text = m;
}

- (NSString *)_jbName:(S3JBType)t {
    switch (t) {
        case S3JBTypeRootful:    return @"rootful";
        case S3JBTypeRootless:   return @"rootless";
        case S3JBTypeRootHide:   return @"roothide";
        case S3JBTypeTrollStore: return @"trollstore";
    }
    return @"?";
}

#pragma mark - 交互

- (void)_triChanged {
    S3Config *c = [S3Config shared];
    c.triColor = _tri.isOn;
    [self _write];
}

- (void)_tierChanged {
    NSInteger newTier;
    switch (_tier.selectedSegmentIndex) {
        case 1: newTier = 0; break;
        case 2: newTier = 1; break;
        case 3: newTier = 2; break;
        default: newTier = -1; break;
    }
    [S3Config shared].pinnedTier = newTier;
    [self _write];
}

- (void)_gainChanged {
    S3Config *c = [S3Config shared];
    S3RenderParams p = c.params;
    p.gain = _gain.value;
    c.params = p;
    [self _write];
}

- (void)_latChanged {
    [S3Config shared].latencyMs = _lat.value;
    [self _write];
}

- (void)_fallChanged {
    S3Config *c = [S3Config shared];
    S3RenderParams p = c.params;
    p.falloff = _fall.value;
    c.params = p;
    [self _write];
}

- (void)_showPath {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"配置路径"
                         message:S3ConfigPath
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [_win.rootViewController presentViewController:a animated:YES completion:nil];
}

/// 写盘 + 通知 mediaserverd 侧重读
- (void)_write {
    S3Config *c = [S3Config shared];
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:S3ConfigPath]
        ?: [NSMutableDictionary dictionary];
    d[@"TriColor"]    = @(c.triColor);
    d[@"Gain"]        = @(c.params.gain);
    d[@"Falloff"]     = @(c.params.falloff);
    d[@"LatencyMs"]   = @(c.latencyMs);
    d[@"PinnedTier"]  = @(c.pinnedTier);
    [d writeToFile:S3ConfigPath atomically:YES];
    notify_post(S3ConfigChangedNotification.UTF8String);
}

@end

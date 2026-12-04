//
//  S3Menu.m — 三指双击呼出的调试/控制面板
//

#import "S3Menu.h"
#import "S3Config.h"
#import "S3ScreenProbe.h"
#import "S3Photometry.h"
#import "S3FrameSource.h"
#import "S3Pipeline.h"
#import "S3Capability.h"
#import "S3Illumination.h"
#import <notify.h>

#define S3_PANEL_W 302.0
#define S3_PANEL_H 490.0

@interface S3Menu () {
    UIWindow *_win;
    UILabel  *_status;
    NSTimer  *_timer;
    UISlider *_gain;
    UISlider *_lat;
    UISlider *_fall;
    UISwitch *_tri;
    UISegmentedControl *_tier;
    UIButton *_fbBtn;
}
@end

@implementation S3Menu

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

    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
    }
    if (scene) _win = [[UIWindow alloc] initWithWindowScene:scene];
    else       _win = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];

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

    _status = [[UILabel alloc] initWithFrame:CGRectMake(14, 32, W, 124)];
    _status.numberOfLines = 0;
    _status.textColor = [UIColor colorWithWhite:0.85 alpha:1];
    _status.font = [UIFont fontWithName:@"Menlo" size:9] ?: [UIFont systemFontOfSize:9];
    [panel addSubview:_status];

    CGFloat y = 162;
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
    UIButton *reload = [UIButton buttonWithType:UIButtonTypeSystem];
    reload.frame = CGRectMake(14, y, 84, 32);
    [reload setTitle:@"重载视频" forState:UIControlStateNormal];
    reload.titleLabel.font = [UIFont systemFontOfSize:12];
    [reload addTarget:self action:@selector(_reload) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:reload];

    _fbBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _fbBtn.frame = CGRectMake(106, y, 84, 32);
    _fbBtn.titleLabel.font = [UIFont systemFontOfSize:12];
    [_fbBtn setTitle:@"缓冲:--" forState:UIControlStateNormal];
    [_fbBtn addTarget:self action:@selector(_fbTapped) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:_fbBtn];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(198, y, 84, 32);
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:12];
    [close addTarget:self action:@selector(dismiss) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];

    _win.rootViewController = vc;
    _win.hidden = NO;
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
    l.tag = 900 + (NSInteger)y;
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
    S3ISPState isp = [[S3Photometry shared] ispState];
    S3PipelineStats st = [[S3Pipeline shared] stats];
    S3Capability *cap = [S3Capability shared];
    S3TierProfile prof = [[S3Pipeline shared] profile];

    NSMutableString *m = [NSMutableString string];
    [m appendFormat:@"screen  R%5.2f G%5.2f B%5.2f\n", s.r, s.g, s.b];
    [m appendFormat:@"conf %4.2f br %4.2f  ev %+4.2f\n", s.confidence, s.brightness,
                    [[S3Photometry shared] exposureEV]];
    [m appendFormat:@"awb  R%4.2f B%4.2f  iso%4.0f\n", isp.awbR, isp.awbB, isp.iso];
    [m appendFormat:@"tier %ld   %4.1fms  avg %4.1f  95%% %4.1f\n",
                    (long)st.tier, st.lastMs, st.avgMs, st.p95Ms];
    [m appendFormat:@"prof illum%d skin%d spc%d ns%d ds%d\n",
                    prof.illumination, prof.skinMask, prof.specular, prof.noise, prof.maskDownscale];
    [m appendFormat:@"cap  %@ iOS%@  budget %.1fms\n", cap.machine, cap.systemVersion, cap.frameBudgetMs];
    [m appendFormat:@"jb   %@  sb=%d  fb=%@\n", [self _jbName:cap.jbType],
                    cap.canInjectSpringBoard, [self _fbName]];
    [m appendFormat:@"f%lu deg%lu up%lu fail%lu",
                    (unsigned long)st.frames, (unsigned long)st.degrades,
                    (unsigned long)st.upgrades, (unsigned long)st.failures];
    _status.text = m;

    [self _updateFBButton];
}

- (NSString *)_fbName {
    switch ([[S3ScreenProbe shared] framebufferStatus]) {
        case S3FBStatusOff:     return @"off";
        case S3FBStatusWaiting: return @"wait";
        case S3FBStatusLive:    return @"live";
        case S3FBStatusStale:   return @"stale";
    }
    return @"?";
}

- (void)_updateFBButton {
    S3FBStatus s = [[S3ScreenProbe shared] framebufferStatus];
    NSString *title;
    UIColor *color;
    switch (s) {
        case S3FBStatusLive:
            title = @"缓冲:live"; color = [UIColor systemGreenColor]; break;
        case S3FBStatusWaiting:
            title = @"缓冲:wait"; color = [UIColor systemOrangeColor]; break;
        case S3FBStatusStale:
            title = @"缓冲:stale"; color = [UIColor systemRedColor]; break;
        default: {
            BOOL want = [[NSUserDefaults standardUserDefaults] boolForKey:@"S3Framebuffer"];
            title = want ? @"缓冲:待respring" : @"缓冲:off";
            color = [UIColor systemGrayColor];
            break;
        }
    }
    [_fbBtn setTitle:title forState:UIControlStateNormal];
    [_fbBtn setTitleColor:color forState:UIControlStateNormal];
}

/// 帧缓冲通道由 SpringBoard 侧启动，App 里只能改 plist 然后等 respring
- (void)_fbTapped {
    BOOL cur = [[NSUserDefaults standardUserDefaults] boolForKey:@"S3Framebuffer"];
    [[NSUserDefaults standardUserDefaults] setBool:!cur forKey:@"S3Framebuffer"];
    [[NSUserDefaults standardUserDefaults] synchronize];

    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"帧缓冲通道"
                         message:(cur ? @"已关闭。respring 生效。"
                                      : @"已开启。respring 后 SpringBoard 侧会开始采样。\n"
                                         @"注意：A10 设备上这条通道默认关（收益低、耗电）。")
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    UIViewController *root = _win.rootViewController;
    if (root) [root presentViewController:a animated:YES completion:nil];

    [self _updateFBButton];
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
    [[S3Illumination shared] invalidateCaches];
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
    S3Config *c = [S3Config shared];
    c.pinnedTier = newTier;
    if (newTier < 0) {
        [[S3Pipeline shared] resetAdaptation];
    } else {
        [[S3Pipeline shared] pinTier:(S3PerfTier)newTier];
    }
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
    S3Config *c = [S3Config shared];
    c.latencyMs = _lat.value;
    [self _write];
}

- (void)_fallChanged {
    S3Config *c = [S3Config shared];
    S3RenderParams p = c.params;
    p.falloff = _fall.value;
    c.params = p;
    [[S3Illumination shared] invalidateCaches];
    [self _write];
}

- (void)_reload {
    [[S3FrameSource shared] reload];
    [[S3Illumination shared] invalidateCaches];
}

/// 面板改动写盘 + 发跨进程通知
- (void)_write {
    S3Config *c = [S3Config shared];
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:S3ConfigPath]
        ?: [NSMutableDictionary dictionary];
    d[@"TriColor"]  = @(c.triColor);
    d[@"Gain"]      = @(c.params.gain);
    d[@"Falloff"]   = @(c.params.falloff);
    d[@"LatencyMs"] = @(c.latencyMs);
    d[@"PinnedTier"] = @(c.pinnedTier);
    [d writeToFile:S3ConfigPath atomically:YES];
    notify_post(S3ConfigChangedNotification.UTF8String);
}

@end

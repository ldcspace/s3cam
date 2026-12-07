#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import "vcam_menu.h"
#import "vcam_shared.h"
#import <AVFoundation/AVFoundation.h>
#import "core/S3MediaGate.h"
#import "core/S3VideoIPC.h"
#ifndef S3_TRICOLOR_OFF
#import "core/S3ScreenProbe.h"
#import "core/S3LightPublisher.h"
#import "core/S3Config.h"
#endif

@interface SBVolumeHardwareButtonActions : NSObject
- (void)volumeIncreasePressDownWithModifiers:(long long)modifiers;
- (void)volumeDecreasePressDownWithModifiers:(long long)modifiers;
- (void)volumeIncreasePressUp;
- (void)volumeDecreasePressUp;
- (void)cancelVolumePress;
@end

typedef NS_ENUM(NSUInteger, VCamVolumeKey) {
    VCamVolumeKeyIncrease = 0,
    VCamVolumeKeyDecrease
};

static const int64_t VCamVolumeHoldDelay = 3 * NSEC_PER_SEC;
static BOOL sVolumeKeyDown[2];
static NSUInteger sVolumePressGeneration[2];
static BOOL sVolumeHoldTriggered = NO;
static NSUInteger sVolumeHookAttempts = 0;
static BOOL sVolumeHooksInstalled = NO;

static void VCamBeginVolumePress(VCamVolumeKey key) {
    NSUInteger generation;
    @synchronized ([VCamMenuPresenter class]) {
        // Ignore hardware repeats while the same key is still held.
        if (sVolumeKeyDown[key]) return;
        sVolumeKeyDown[key] = YES;
        generation = ++sVolumePressGeneration[key];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, VCamVolumeHoldDelay), dispatch_get_main_queue(), ^{
        @synchronized ([VCamMenuPresenter class]) {
            if (!sVolumeKeyDown[key] || sVolumePressGeneration[key] != generation || sVolumeHoldTriggered) return;
            // Two overlapping holds should toggle the menu only once.
            sVolumeHoldTriggered = YES;
        }
        [VCamMenuPresenter toggleMenu];
    });
}

static void VCamEndVolumePress(VCamVolumeKey key) {
    @synchronized ([VCamMenuPresenter class]) {
        sVolumeKeyDown[key] = NO;
        if (!sVolumeKeyDown[VCamVolumeKeyIncrease] && !sVolumeKeyDown[VCamVolumeKeyDecrease]) {
            sVolumeHoldTriggered = NO;
        }
    }
}

static void VCamCancelVolumePresses(void) {
    @synchronized ([VCamMenuPresenter class]) {
        sVolumeKeyDown[VCamVolumeKeyIncrease] = NO;
        sVolumeKeyDown[VCamVolumeKeyDecrease] = NO;
        sVolumeHoldTriggered = NO;
    }
}

%group VCamVolumeHoldHooks
%hook SBVolumeHardwareButtonActions

- (void)volumeIncreasePressDownWithModifiers:(long long)modifiers {
    VCamBeginVolumePress(VCamVolumeKeyIncrease);
    %orig(modifiers);
}

- (void)volumeDecreasePressDownWithModifiers:(long long)modifiers {
    VCamBeginVolumePress(VCamVolumeKeyDecrease);
    %orig(modifiers);
}

- (void)volumeIncreasePressUp {
    VCamEndVolumePress(VCamVolumeKeyIncrease);
    %orig;
}

- (void)volumeDecreasePressUp {
    VCamEndVolumePress(VCamVolumeKeyDecrease);
    %orig;
}

%end
%end

%group VCamVolumeCancelHook
%hook SBVolumeHardwareButtonActions

- (void)cancelVolumePress {
    VCamCancelVolumePresses();
    %orig;
}

%end
%end

static void VCamTryInstallVolumeHoldHooks(void) {
    if (sVolumeHooksInstalled) return;
    sVolumeHookAttempts++;

    Class actionsClass = objc_getClass("SBVolumeHardwareButtonActions");
    if (actionsClass &&
        class_getInstanceMethod(actionsClass, @selector(volumeIncreasePressDownWithModifiers:)) &&
        class_getInstanceMethod(actionsClass, @selector(volumeDecreasePressDownWithModifiers:)) &&
        class_getInstanceMethod(actionsClass, @selector(volumeIncreasePressUp)) &&
        class_getInstanceMethod(actionsClass, @selector(volumeDecreasePressUp))) {
        %init(VCamVolumeHoldHooks);
        if (class_getInstanceMethod(actionsClass, @selector(cancelVolumePress))) {
            %init(VCamVolumeCancelHook);
        }
        sVolumeHooksInstalled = YES;
        NSLog(@"[VCam] Installed three-second volume hold hooks");
        return;
    }

    if (sVolumeHookAttempts < 120) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
            VCamTryInstallVolumeHoldHooks();
        });
    } else {
        NSLog(@"[VCam] Could not install volume hold hooks: press or release methods unavailable");
    }
}

#pragma mark - 帧序列状态

// 设备内解码已经封死：mediaserverd 里 AVAssetReader 一律 -11800，
// SpringBoard 里跑同样的解码会把 SpringBoard 直接带进 Safe Mode。
// 所以这个进程不再解码任何东西，只盯着序列目录里有没有帧。
static NSString *sFeedPath = nil;

#pragma mark - 三色自检激励源

// 三色应答需要一个「屏幕在闪」的源头。真实刷脸 App 会全屏刷色，但那样就看不见
// 相机预览了，没法验证注入画面有没有跟着变。这里铺一层半透明全屏色块：
// 既能被 S3ScreenProbe 采到（面积够大、颜色纯净），又能透过它看到相机画面。
static UIWindow *sTriTestWindow = nil;
static UIView   *sTriTestView = nil;
static NSTimer  *sTriTestTimer = nil;
static NSInteger sTriTestStep = 0;

static void S3TriTestStop(void) {
    [sTriTestTimer invalidate];
    sTriTestTimer = nil;
    sTriTestView.hidden = YES;
    sTriTestWindow.hidden = YES;
    sTriTestWindow = nil;
    sTriTestView = nil;
    sTriTestStep = 0;
}

static void S3TriTestApply(void) {
    // 白 → 红 → 绿 → 蓝，和常见挑战序列一致
    static const CGFloat colors[4][3] = {
        {1.0, 1.0, 1.0},
        {1.0, 0.05, 0.05},
        {0.05, 1.0, 0.05},
        {0.05, 0.05, 1.0},
    };
    NSInteger i = sTriTestStep % 4;
    sTriTestView.backgroundColor = [UIColor colorWithRed:colors[i][0]
                                                   green:colors[i][1]
                                                    blue:colors[i][2]
                                                   alpha:1.0];
    sTriTestStep++;
}

static void S3TriTestStart(void) {
    if (sTriTestWindow) { S3TriTestStop(); return; }

    UIWindowScene *scene = nil;
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)sc; break; }
    }
    sTriTestWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                           : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    // 盖在所有 App 之上，但不抢焦点、不吃触摸
    sTriTestWindow.windowLevel = UIWindowLevelStatusBar + 100;
    sTriTestWindow.userInteractionEnabled = NO;
    sTriTestWindow.backgroundColor = [UIColor clearColor];
    sTriTestWindow.rootViewController = [UIViewController new];

    sTriTestView = [[UIView alloc] initWithFrame:sTriTestWindow.bounds];
    sTriTestView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sTriTestView.userInteractionEnabled = NO;
    // 0.35 alpha：足够让采样器读到颜色，又不至于把相机画面盖死
    sTriTestView.alpha = 0.35;
    [sTriTestWindow addSubview:sTriTestView];
    sTriTestWindow.hidden = NO;

    S3TriTestApply();
    sTriTestTimer = [NSTimer scheduledTimerWithTimeInterval:1.2
                                                    repeats:YES
                                                      block:^(NSTimer *t) { S3TriTestApply(); }];
    NSLog(@"[S3Cam] tri-color self test started");
}

static void VCamSyncVideoFeed(void) {
    NSString *path = VCamCopySetting(VCamMediaPathKey);
    if (![path isEqualToString:sFeedPath]) sFeedPath = [path copy];

    NSString *dir = S3ActiveFrameDir();
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    NSUInteger jpg = 0;
    for (NSString *f in files) if ([f hasSuffix:@".jpg"]) jpg++;

    NSString *src = [dir isEqualToString:S3ExternalFrameDir] ? @"external" : @"internal";
    VCamSetRuntimeStatus(@"frameSeq", [NSString stringWithFormat:@"%@ frames=%lu src=%@",
        jpg ? @"ready" : @"missing", (unsigned long)jpg, src]);
}

%ctor {
    @autoreleasepool {
        NSLog(@"[VCam] SpringBoard menu tweak loaded");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
            [VCamMenuPresenter installOverlay];
            VCamTryInstallVolumeHoldHooks();
#ifndef S3_TRICOLOR_OFF
            // 三色采样端：图层树积分 + 跨进程发布
            [[S3Config shared] reload];
            [[S3ScreenProbe shared] setEnabled:YES];
            [[S3ScreenProbe shared] start];
            [[S3LightPublisher shared] start];
            NSLog(@"[S3Cam] tri-color sampling started in SpringBoard");
#endif
            // 序列状态：每 2 秒扫一次目录，不解码、不碰 AVFoundation。
            // 设备内解码已经证明不可行（mediaserverd -11800，SpringBoard 直接崩），
            // 帧序列由 PC 端预转后放进 /var/mobile/Media/VCamFrames/。
            VCamSyncVideoFeed();
            [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
                VCamSyncVideoFeed();
            }];

            // 三色诊断：把屏幕当前采样到的颜色写出去。
            // 之前三色模块一个 status 都没写，测的时候只能靠猜。
            [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
                S3LightSample s = [[S3ScreenProbe shared] currentSample];
                VCamSetRuntimeStatus(@"screenLight",
                    [NSString stringWithFormat:@"R=%.2f G=%.2f B=%.2f conf=%.2f torch=%.2f",
                     s.r, s.g, s.b, s.confidence, [S3ScreenProbe shared].torchLevel]);
            }];
        });
    }
}

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import "vcam_menu.h"
#import "vcam_shared.h"
#import <AVFoundation/AVFoundation.h>
#import "core/S3VideoFeed.h"
#import "core/S3MediaGate.h"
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

#pragma mark - 解码自检

// mediaserverd 里 AVAssetReader 失败时，分不清是文件问题还是进程问题。
// SpringBoard 有完整 AVFoundation 权限，用同一份文件同一个参数再跑一遍，
// 两个进程的日志一对比就清楚了。
static void VCamProbeVideoDecodeInSpringBoard(void) {
    NSString *path = VCamCopySetting(VCamMediaPathKey);
    NSString *type = VCamCopySetting(VCamMediaTypeKey);
    NSLog(@"[S3Cam][probe] media=%@ type=%@ readable=%d", path, type,
          path.length ? [[NSFileManager defaultManager] isReadableFileAtPath:path] : -1);
    if (path.length == 0) return;

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    NSLog(@"[S3Cam][probe] track=%@ rate=%.2f size=%.0fx%.0f", track ? @"yes" : @"no",
          track.nominalFrameRate, track.naturalSize.width, track.naturalSize.height);
    if (!track) return;

    for (id desc in track.formatDescriptions) {
        FourCharCode c = CMFormatDescriptionGetMediaSubType((__bridge CMFormatDescriptionRef)desc);
        char fcc[5] = { (char)(c >> 24), (char)(c >> 16), (char)(c >> 8), (char)c, 0 };
        NSLog(@"[S3Cam][probe] codec=%s", fcc);
    }

    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
    NSLog(@"[S3Cam][probe] reader=%@ err=%@/%ld %@", reader ? @"ok" : @"nil",
          err.domain, (long)err.code, err.localizedDescription);
    if (!reader) return;

    AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:@{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }];
    out.alwaysCopiesSampleData = NO;
    BOOL added = [reader canAddOutput:out];
    if (added) [reader addOutput:out];
    BOOL started = [reader startReading];
    NSLog(@"[S3Cam][probe] add=%d start=%d status=%ld", added, started, (long)reader.status);
    if (!started) {
        NSLog(@"[S3Cam][probe] startFail err=%@/%ld %@", reader.error.domain,
              (long)reader.error.code, reader.error.localizedDescription);
        return;
    }
    CMSampleBufferRef sb = added ? [out copyNextSampleBuffer] : NULL;
    if (sb) {
        CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
        NSLog(@"[S3Cam][probe] frame=ok %zux%zu fmt=0x%08x", CVPixelBufferGetWidth(pb),
              CVPixelBufferGetHeight(pb), (unsigned)CVPixelBufferGetPixelFormatType(pb));
        CFRelease(sb);
    } else {
        NSLog(@"[S3Cam][probe] frame=nil status=%ld err=%@/%ld %@", (long)reader.status,
              reader.error.domain, (long)reader.error.code, reader.error.localizedDescription);
    }
    if (reader.status == AVAssetReaderStatusReading) [reader cancelReading];
}

#pragma mark - 视频解码同步

// 视频不能在 mediaserverd 里解（AVAssetReader -11800），改由本进程解码后
// 经共享内存送过去。这里只负责盯着用户选的是不是视频，是就起解码器。
static NSString *sFeedPath = nil;

static void VCamSyncVideoFeed(void) {
    // 和 mediaserverd 侧用同一个判定，避免两边结论不一致
    NSString *path = VCamCopySetting(VCamMediaPathKey);
    BOOL wantVideo = S3MediaIsVideo() && path.length > 0;

    if (wantVideo) {
        if (![path isEqualToString:sFeedPath]) {
            sFeedPath = [path copy];
            NSLog(@"[S3Cam] video feed start: %@", path.lastPathComponent);
            [[S3VideoFeed shared] prepareWithPath:path];
        }
    } else if (sFeedPath) {
        sFeedPath = nil;
        NSLog(@"[S3Cam] video feed stop");
        [[S3VideoFeed shared] prepareWithPath:nil];
    }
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
            // 等菜单稳定后跑一次解码自检
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                VCamProbeVideoDecodeInSpringBoard();
            });
            // 视频解码同步：每 1.5 秒看一眼用户选的媒体有没有变
            VCamSyncVideoFeed();
            [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *t) {
                VCamSyncVideoFeed();
                S3VideoFeed *f = [S3VideoFeed shared];
                VCamSetRuntimeStatus(@"frameSeq", [NSString stringWithFormat:@"%@ ready=%d frames=%lu",
                    f.diagnostic, f.ready, (unsigned long)f.frameCount]);
            }];
        });
    }
}

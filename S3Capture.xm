//
//  S3Capture.xm — mediaserverd 侧注入点
//
//  hook 的是 CMCapture 私有框架的 BWNodeOutput -emitSampleBuffer:，
//  也就是采集管线把每一帧往外发的那一个点。在这里覆盖 pixel buffer，
//  下游（所有 App 的 AVCaptureSession）拿到的就已经是替换过的画面，
//  而且 buffer 身份不变 —— 地址、format、timestamps、attachments 全都是原来的。
//
//  为什么必须 dlopen + 重试：
//  CMCapture 不一定在 tweak 加载时已经注册，BWNodeOutput 可能还不存在。
//  必须等相机守护进程把采集框架栈拉起来再装 hook。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>
#import <mach/mach_time.h>

#import "core/S3Config.h"
#import "core/S3Capability.h"
#import "core/S3Pipeline.h"
#import "core/S3FaceMask.h"
#import "core/S3LightFeed.h"
#import "core/S3IPC.h"
#import "core/S3Illumination.h"

static volatile BOOL gS3Verbose = NO;
BOOL s3_log_enabled(void) { return gS3Verbose; }

#pragma mark - 每帧的 output 配额

//  同一次采集往往有多个 BWNodeOutput（预览、录制、分析流各一路）。
//  每一路都渲染一遍在 A10 上直接崩。用 PTS 分组，每组最多处理 N 路。
static uint64_t gFramePTS = 0;
static int      gFrameOutputs = 0;

#pragma mark - hooks

%group S3CaptureHooks

%hook BWNodeOutput

- (void)emitSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    CVPixelBufferRef pb = sampleBuffer ? CMSampleBufferGetImageBuffer(sampleBuffer) : NULL;
    if (!pb) { %orig(sampleBuffer); return; }

    CMFormatDescriptionRef fd = sampleBuffer ? CMSampleBufferGetFormatDescription(sampleBuffer) : NULL;
    if (fd && CMFormatDescriptionGetMediaType(fd) != kCMMediaType_Video) {
        %orig(sampleBuffer);
        return;
    }

    S3Config *cfg = [S3Config shared];
    if (!cfg.enabled) { %orig(sampleBuffer); return; }

    // 同帧多路配额
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    uint64_t ticks = (uint64_t)(CMTimeGetSeconds(pts) * 1e9);
    if (ticks != gFramePTS) {
        gFramePTS = ticks;
        gFrameOutputs = 0;
    }
    if (gFrameOutputs >= 2) {   // 超过两路就只放行原帧
        %orig(sampleBuffer);
        return;
    }
    gFrameOutputs++;

    @autoreleasepool {
        CGRect face = CGRectNull;
        if (cfg.triColor) {
            face = [[S3FaceMask shared] updateWithPixelBuffer:pb
                                                  orientation:(CGImagePropertyOrientation)cfg.faceOrientation];
        }
        [[S3Pipeline shared] processFrameInPlace:sampleBuffer faceBox:face];
    }

    %orig(sampleBuffer);
}

%end
%end

#pragma mark - hook 安装

static void *sCMCaptureHandle = NULL;
static BOOL  sHookInstalled = NO;
static NSUInteger sHookAttempts = 0;

static void S3TryInstallCaptureHook(void);

static void S3ScheduleRetry(void) {
    if (sHookAttempts >= 30) {
        NSLog(@"[S3Cam] BWNodeOutput hook FAILED after %lu attempts", (unsigned long)sHookAttempts);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        S3TryInstallCaptureHook();
    });
}

static void S3TryInstallCaptureHook(void) {
    if (sHookInstalled) return;
    sHookAttempts++;

    if (!sCMCaptureHandle) {
        sCMCaptureHandle = dlopen("/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture",
                                  RTLD_NOW | RTLD_GLOBAL);
        if (!sCMCaptureHandle) {
            sCMCaptureHandle = dlopen("/System/Library/PrivateFrameworks/CMCapture.framework",
                                      RTLD_NOW | RTLD_GLOBAL);
        }
    }

    Class cls = objc_getClass("BWNodeOutput");
    SEL sel = sel_registerName("emitSampleBuffer:");
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;

    if (cls && m) {
        %init(S3CaptureHooks);
        sHookInstalled = YES;
        NSLog(@"[S3Cam] BWNodeOutput hook installed after %lu attempt(s)", (unsigned long)sHookAttempts);
        return;
    }

    if (!cls) {
        const char *err = dlerror();
        NSLog(@"[S3Cam] attempt %lu: BWNodeOutput not registered yet (%s)",
              (unsigned long)sHookAttempts, err ? err : "no dlerror");
    } else {
        NSLog(@"[S3Cam] attempt %lu: BWNodeOutput exists, emitSampleBuffer: missing",
              (unsigned long)sHookAttempts);
    }
    S3ScheduleRetry();
}

#pragma mark - ctor

%ctor {
    @autoreleasepool {
        S3Config *cfg = [S3Config shared];
        [cfg reload];
        gS3Verbose = cfg.verboseLog;

        NSLog(@"[S3Cam] capture side loaded in %@", NSProcessInfo.processInfo.processName);
        NSLog(@"[S3Cam] env:\n%@", [[S3Capability shared] environmentReport]);

        S3Pipeline *pl = [S3Pipeline shared];
        if (cfg.pinnedTier >= 0 && cfg.pinnedTier <= 2) {
            [pl pinTier:(S3PerfTier)cfg.pinnedTier];
        } else {
            [pl resetAdaptation];
        }

        [[S3LightFeed shared] pump];     // 先探一次共享内存
        S3TryInstallCaptureHook();
    }
}

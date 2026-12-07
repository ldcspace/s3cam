#import "image_utils.h"

// 姣忔鏋勫缓鎹竴涓€硷紝鐢ㄦ潵鍒ゆ柇 mediaserverd 閲岀殑 dylib 鍒板簳鏈夋病鏈夋崲鏂?#define S3CAM_BUILD_STAMP @"1.6.5"
#ifndef S3_TRICOLOR_OFF
#import "core/S3TriColor.h"
#endif
#import "core/S3RemoteVideo.h"
#import "core/S3StreamReceiver.h"
#import "vcam_shared.h"
#import <objc/runtime.h>
#include <unistd.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>

// BWNodeOutput is declared by Apple's private CMCapture framework. On some
// iOS builds it is not registered when a camera daemon first loads third-party
// tweaks. Load CMCapture explicitly, then install the Logos group only after
// the class and selector are confirmed to exist.
%group VCamCaptureHooks

%hook BWNodeOutput

- (void)emitSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    static dispatch_once_t firstOutput;
    dispatch_once(&firstOutput, ^{
        VCamSetRuntimeStatus(@"captureOutputSeen", @YES);
    });

    // Some camera outputs do not report 'vide' through BWNodeOutput's
    // mediaType property. Core Media identifies image-backed samples directly.
    CVPixelBufferRef imageBuffer = sampleBuffer ? CMSampleBufferGetImageBuffer(sampleBuffer) : NULL;
    CMFormatDescriptionRef format = sampleBuffer ? CMSampleBufferGetFormatDescription(sampleBuffer) : NULL;
    if (!imageBuffer || (format && CMFormatDescriptionGetMediaType(format) != kCMMediaType_Video)) {
        %orig(sampleBuffer);
        return;
    }

    OSType pixelFormat = CVPixelBufferGetPixelFormatType(imageBuffer);
    if (pixelFormat == kCVPixelFormatType_DepthFloat16 || pixelFormat == kCVPixelFormatType_DepthFloat32 ||
        pixelFormat == kCVPixelFormatType_DisparityFloat16 || pixelFormat == kCVPixelFormatType_DisparityFloat32) {
        %orig(sampleBuffer);
        return;
    }

    static dispatch_once_t firstVideoBuffer;
    dispatch_once(&firstVideoBuffer, ^{
        NSString *dimensions = [NSString stringWithFormat:@"%zux%zu (0x%08x)",
            CVPixelBufferGetWidth(imageBuffer), CVPixelBufferGetHeight(imageBuffer),
            (unsigned int)pixelFormat];
        VCamSetRuntimeStatus(@"cameraFramesSeen", @YES);
        VCamSetRuntimeStatus(@"firstCameraFrameAt", [NSDate date]);
        VCamSetRuntimeStatus(@"cameraFrameSize", dimensions);
    });

    @autoreleasepool {
        VCamNoteCameraFrame();
        drawReplacementOntoBuffer(imageBuffer);
        // vcam 鐨勮棰戣В鐮佸湪鏈繘绋嬮噷浼?-11800锛圴ideoToolbox 鐨?XPC 鎵撳洖鑷繁锛夛紝
        // 甯ф敼鐢?SpringBoard 瑙ｇ爜鍚庣粡鍏变韩鍐呭瓨閫佹潵銆傜収鐗囨ā寮忚繖閲岀洿鎺ヨ烦杩囥€?        S3ApplyRemoteVideoIfNeeded(imageBuffer);
#ifndef S3_TRICOLOR_OFF
        // vcam 宸茬粡鎶婃浛鎹㈠抚鍐欒繘鍘讳簡锛岃繖閲屽湪瀹冧笂闈㈡寜灞忓箷鍏夊啀鐓т寒涓€娆°€?        S3ApplyTriColorToBuffer(imageBuffer, sampleBuffer);
#endif
    }

    %orig(sampleBuffer);
}

%end
%end

static void *sCMCaptureHandle = NULL;
static BOOL sVCamHookInstalled = NO;
static NSUInteger sVCamHookAttempts = 0;

static void VCamTryInstallCaptureHook(void) {
    if (sVCamHookInstalled) return;
    sVCamHookAttempts++;

    if (!sCMCaptureHandle) {
        sCMCaptureHandle = dlopen("/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture", RTLD_NOW | RTLD_GLOBAL);
        if (!sCMCaptureHandle) {
            // Keep the fallback for OS builds exposing the framework through a different dyld path.
            sCMCaptureHandle = dlopen("/System/Library/PrivateFrameworks/CMCapture.framework", RTLD_NOW | RTLD_GLOBAL);
        }
    }

    Class outputClass = objc_getClass("BWNodeOutput");
    SEL outputSelector = sel_registerName("emitSampleBuffer:");
    Method outputMethod = outputClass ? class_getInstanceMethod(outputClass, outputSelector) : NULL;

    if (outputClass && outputMethod) {
        %init(VCamCaptureHooks);
        sVCamHookInstalled = YES;
        VCamSetRuntimeStatus(@"hookState", @"installed");
        VCamSetRuntimeStatus(@"hookInstalledAt", [NSDate date]);
        VCamSetRuntimeStatus(@"hookAttempts", @(sVCamHookAttempts));
        NSLog(@"[VCam] installed BWNodeOutput emitSampleBuffer: hook from CMCapture");
        return;
    }

    NSString *state = outputClass ? @"selector-not-found" : @"class-not-found";
    VCamSetRuntimeStatus(@"hookState", state);
    VCamSetRuntimeStatus(@"hookAttempts", @(sVCamHookAttempts));
    if (!outputClass) {
        const char *error = dlerror();
        VCamSetRuntimeStatus(@"hookDetail", error ? [NSString stringWithUTF8String:error] : @"BWNodeOutput is not registered yet");
    } else {
        VCamSetRuntimeStatus(@"hookDetail", @"BWNodeOutput exists but emitSampleBuffer: is missing");
    }

    // Retry while the camera daemon is still bringing up its capture framework stack.
    if (sVCamHookAttempts < 30) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            VCamTryInstallCaptureHook();
        });
    } else {
        VCamSetRuntimeStatus(@"hookState", @"failed");
    }
}

%ctor {
    @autoreleasepool {
        NSLog(@"[S3Cam] daemon loaded build=%@ pid=%d", S3CAM_BUILD_STAMP, getpid());
        VCamResetRuntimeStatus();
        VCamStartReplacementMedia();

        // 鐩戝惉蹇呴』鍦ㄨ繘绋嬪姞杞芥椂灏辫捣鏉ワ紝涓嶈兘绛夌涓€甯ч噰闆嗗洖璋冦€?        // 涔嬪墠鏀惧湪 emitSampleBuffer 閲岋紝鐩告満涓嶆墦寮€灏辨案杩滀笉鐩戝惉锛?        // PC 閭ｈ竟杩炰笉涓婏紝闈㈡澘涓婂彧鏄剧ず銆屾湭鍚姩銆嶏紝鐪嬩笉鍑轰负浠€涔堛€?        [[S3StreamReceiver shared] start];
        NSString *streamAddr = [S3StreamReceiver localAddress];
        VCamSetRuntimeStatus(@"remoteVideo",
            [NSString stringWithFormat:@"listening %@:5000", streamAddr]);
        NSLog(@"[S3Cam] stream listening on %@:5000", streamAddr);

        NSString *processName = NSProcessInfo.processInfo.processName;
        NSLog(@"[VCam] camera daemon tweak loaded in %@; CMCapture hook installation starting", processName);
        VCamTryInstallCaptureHook();
    }
}

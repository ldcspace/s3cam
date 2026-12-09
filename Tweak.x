#import "image_utils.h"

#define S3CAM_BUILD_STAMP @"1.10.7"
#ifndef S3_TRICOLOR_OFF
#import "core/S3TriColor.h"
#endif
#import "core/S3RemoteVideo.h"
#import "core/S3StreamReceiver.h"
#import "vcam_shared.h"
#import <objc/runtime.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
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

        // 每帧只允许一个画手。
        //
        // 顺序不能反：必须先让流画，它自己记录「这一帧取到了」；然后才用
        // S3StreamHasFreshFrame() 判断这一帧归谁。上一版把判断放在前面，
        // 结果是死锁 —— 流永远没机会被调用，活跃标志永远是假，永远不注入。
        BOOL streamPainted = S3ApplyRemoteVideoIfNeeded(imageBuffer);
        BOOL streamAlive = S3StreamHasFreshFrame();

        if (!streamAlive) {
            // 流没在出帧：整帧交回 vcam，照片/录像走它自己的替换。
            drawReplacementOntoBuffer(imageBuffer);
        } else if (!streamPainted) {
            // 流活着但这一帧没画上（格式/尺寸异常）：保持原画面，绝不退回
            // vcam —— 那又变成两种画面交替，也就是之前的三层叠加。
        }

#ifndef S3_TRICOLOR_OFF
        S3ApplyTriColorToBuffer(imageBuffer, sampleBuffer);
#endif
    }

    %orig(sampleBuffer);
}

%end

// 拍照不经过 BWNodeOutput —— 这是从 VCam 1.1.0 的逆向结果里拿到的关键事实：
//
//   预览 / 录像   BWFigVideoCaptureStream
//                 -sourceNodeWillEmitVideoSampleBuffer:drivesCameraControls:deliversStills:
//   拍照          BWFigVideoCaptureStream
//                 -sourceNodeWillEmitStillImageSampleBuffer:
//
// 两条都在 CMCapture 内部，`BWNodeOutput -emitSampleBuffer:` 只看得见前者。
// 所以之前预览和录像都被替换了，照片却永远是原相机直出——不是画错了，是
// 那条回调我们根本没挂上。
//
// 这里补上 still 那条：拿到 still buffer 的 CVPixelBuffer，把最新流帧原地
// 画进去，再调原函数。PTS、尺寸、像素格式全保持原样。
%hook BWFigVideoCaptureStream

- (void)sourceNodeWillEmitStillImageSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    CVImageBufferRef image = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (image) {
        // 拍照每次只来一帧，走不到「每 30 帧报一次」的通道，
        // 所以把目标尺寸单独记下来，面板的「渲染」那行能看到 still=
        S3NoteStillTarget(CVPixelBufferGetWidth((CVPixelBufferRef)image),
                          CVPixelBufferGetHeight((CVPixelBufferRef)image));
    }
    if (image && S3StreamHasFreshFrame()) {
        S3ApplyRemoteVideoIfNeeded((CVPixelBufferRef)image);
        VCamSetRuntimeStatus(@"stillHook", @"painted");
    } else {
        VCamSetRuntimeStatus(@"stillHook", @"no-stream");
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

        // 拍照那条是独立回调。它必须和 emitSampleBuffer: 一起装上，
        // 否则照片还是原相机直出。这里把结果写进 hookDetail，
        // 菜单里能直接看出 still 钩子到底有没有挂上。
        Class figStream = objc_getClass("BWFigVideoCaptureStream");
        SEL stillSel = sel_registerName("sourceNodeWillEmitStillImageSampleBuffer:");
        BOOL stillReady = (figStream && class_getInstanceMethod(figStream, stillSel));
        VCamSetRuntimeStatus(@"stillHookState", stillReady ? @"installed" : @"missing");
        if (!stillReady) {
            VCamSetRuntimeStatus(@"hookDetail",
                figStream ? @"BWFigVideoCaptureStream without the still selector"
                          : @"BWFigVideoCaptureStream not registered");
        }

        NSLog(@"[VCam] installed BWNodeOutput emitSampleBuffer: hook from CMCapture (still=%@)",
              stillReady ? @"yes" : @"no");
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
        // 面板上的版本号必须跟构建走。以前它是 vcam_shared 里的常量，
        // 停在 1.9.5+s3cam 再没动过，导致装没装新版完全看不出来。
        VCamSetRuntimeVersionOverride([NSString stringWithFormat:@"%@+s3cam", S3CAM_BUILD_STAMP]);
        VCamResetRuntimeStatus();
        VCamStartReplacementMedia();

        [[S3StreamReceiver shared] start];
        NSLog(@"[S3Cam] stream receiver start requested (address %@)",
              [S3StreamReceiver localAddress]);

        NSString *processName = NSProcessInfo.processInfo.processName;
        NSLog(@"[VCam] camera daemon tweak loaded in %@; CMCapture hook installation starting", processName);
        VCamTryInstallCaptureHook();
    }
}

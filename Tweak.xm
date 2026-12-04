//
//  Tweak.xm — 注入点
//
//  核心思路：不碰 App 的业务逻辑，只在“相机输出交给 App”的那一刻把帧换掉。
//  所以 App 看到的是一个 100% 正常的 AVCaptureVideoDataOutput，回调时序、像素格式、
//  时间戳、甚至 format description 都是真的。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <mach/mach_time.h>

#import "core/S3Config.h"
#import "core/S3ScreenProbe.h"
#import "core/S3FramebufferProbe.h"
#import "core/S3Photometry.h"
#import "core/S3FaceMask.h"
#import "core/S3FrameSource.h"
#import "core/S3Pipeline.h"
#import "core/S3Illumination.h"
#import "core/S3Capability.h"
#import "core/S3Menu.h"

static volatile BOOL gS3Verbose = NO;

BOOL s3_log_enabled(void) {
    return gS3Verbose;
}

#pragma mark - 方向映射

static CGImagePropertyOrientation S3OrientationFromAV(AVCaptureVideoOrientation o) {
    switch (o) {
        case AVCaptureVideoOrientationPortrait:           return kCGImagePropertyOrientationRight;
        case AVCaptureVideoOrientationPortraitUpsideDown: return kCGImagePropertyOrientationLeft;
        case AVCaptureVideoOrientationLandscapeRight:     return kCGImagePropertyOrientationUp;
        case AVCaptureVideoOrientationLandscapeLeft:      return kCGImagePropertyOrientationDown;
    }
    return kCGImagePropertyOrientationUp;
}

#pragma mark - 中间人代理

@interface S3VideoTap : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, weak)   id realDelegate;
@property (nonatomic, strong) dispatch_queue_t realQueue;
@property (nonatomic, strong) S3FaceMask *faces;
@property (nonatomic, strong) AVCaptureDevice *device;
@property (nonatomic, assign) CGImagePropertyOrientation orientation;
@property (nonatomic, assign) NSUInteger frameCount;
@property (nonatomic, assign) NSUInteger dropped;
@end

@implementation S3VideoTap

- (instancetype)init {
    if ((self = [super init])) {
        _faces = [S3FaceMask new];
        _orientation = kCGImagePropertyOrientationUp;
    }
    return self;
}

- (void)clear {
    self.realDelegate = nil;
    self.realQueue = nil;
}

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {

    id<AVCaptureVideoDataOutputSampleBufferDelegate> d = self.realDelegate;
    if (!d) return;

    S3Config *cfg = [S3Config shared];
    if (!cfg.enabled) {
        [d captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
        return;
    }

    @autoreleasepool {
        self.frameCount++;

        // 1) 每帧把相机 ISP 的现状拉一次（AWB 增益 / ISO / 曝光）
        AVCaptureDevice *dev = self.device;
        if (!dev) {
            // sourceDevice 是 iOS 16+ 的属性，用 KVC 取，低版本直接跳过
            id port = connection.inputPorts.firstObject;
            if ([port respondsToSelector:NSSelectorFromString(@"sourceDevice")]) {
                dev = (AVCaptureDevice *)[port valueForKey:@"sourceDevice"];
            }
        }
        if (dev) {
            self.device = dev;
            [[S3Photometry shared] sampleDeviceState:dev];
        }

        // 2) 方向
        if (connection.supportsVideoOrientation) {
            self.orientation = S3OrientationFromAV(connection.videoOrientation);
        }

        // 3) 人脸位置（每 4 帧检测一次，内部 EMA 平滑）
        CVPixelBufferRef tpb = CMSampleBufferGetImageBuffer(sampleBuffer);
        CGRect face = [self.faces updateWithPixelBuffer:tpb orientation:self.orientation];

        // 4) 组装替换帧（相位对齐 + 光照应答），Pipeline 内部按性能档位装配
        CMSampleBufferRef fake =
            [[S3Pipeline shared] copyFrameForTemplate:sampleBuffer faceBox:face device:dev];

        if (!fake) {
            self.dropped++;
            [d captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
            return;
        }

        [d captureOutput:output didOutputSampleBuffer:fake fromConnection:connection];
        CFRelease(fake);

        if (gS3Verbose && (self.frameCount % 30) == 0) {
            S3LightSample ls = [[S3ScreenProbe shared] currentSample];
            S3ISPState isp = [[S3Photometry shared] ispState];
            S3PipelineStats st = [[S3Pipeline shared] stats];
            NSLog(@"[S3Cam] f=%lu tier=%ld %.1fms(avg %.1f/95 %.1f) "
                  @"light=%.2f/%.2f/%.2f conf=%.2f awb=%.2f/%.2f ev=%.2f "
                  @"iso=%.0f dur=%.1fms face=%@ drop=%lu deg=%lu",
                  (unsigned long)self.frameCount, (long)st.tier,
                  st.lastMs, st.avgMs, st.p95Ms,
                  ls.r, ls.g, ls.b, ls.confidence,
                  isp.awbR, isp.awbB, [[S3Photometry shared] exposureEV],
                  isp.iso, isp.durationMs,
                  CGRectIsNull(face) ? @"no" : [NSString stringWithFormat:@"%.2f,%.2f",
                                                 face.size.width, face.size.height],
                  (unsigned long)self.dropped, (unsigned long)st.degrades);
        }
    }
}

@end

#pragma mark - 关联对象

static const void *kS3TapKey = &kS3TapKey;

static S3VideoTap *S3TapFor(AVCaptureVideoDataOutput *output) {
    S3VideoTap *tap = objc_getAssociatedObject(output, kS3TapKey);
    if (!tap) {
        tap = [S3VideoTap new];
        objc_setAssociatedObject(output, kS3TapKey, tap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return tap;
}

#pragma mark - hooks

%group S3Main

%hook AVCaptureVideoDataOutput

- (void)setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate
                          queue:(dispatch_queue_t)queue {
    if ([S3Config shared].enabled && delegate != nil) {
        S3VideoTap *tap = S3TapFor(self);
        tap.realDelegate = delegate;
        tap.realQueue = queue;
        [tap.faces reset];
        [[S3Photometry shared] resetBaseline];
        %orig(tap, queue);
        S3Log(@"tap installed for %@ (queue=%s)", NSStringFromClass([delegate class]),
              dispatch_queue_get_label(queue));
        return;
    }
    S3TapFor(self).realDelegate = nil;
    %orig(delegate, queue);
}

// 有些 SDK 会自查 delegate 是不是自己（`if (output.sampleBufferDelegate != self)`），
// 这两个 getter 必须把它们的身份还回去。
- (id<AVCaptureVideoDataOutputSampleBufferDelegate>)sampleBufferDelegate {
    S3VideoTap *tap = objc_getAssociatedObject(self, kS3TapKey);
    if (tap && tap.realDelegate) return tap.realDelegate;
    return %orig;
}

- (dispatch_queue_t)sampleBufferCallbackQueue {
    S3VideoTap *tap = objc_getAssociatedObject(self, kS3TapKey);
    if (tap && tap.realQueue) return tap.realQueue;
    return %orig;
}

%end

%hook AVCaptureDevice

- (BOOL)setTorchModeOnWithLevel:(float)level error:(NSError **)err {
    [[S3ScreenProbe shared] noteTorchLevel:level];
    if ([S3Config shared].enabled) return YES;   // 假装灯已亮，真实灯不亮更安全
    return %orig;
}

- (void)setTorchMode:(AVCaptureTorchMode)mode {
    [[S3ScreenProbe shared] noteTorchLevel:(mode == AVCaptureTorchModeOn) ? 1.0f : 0.0f];
    if ([S3Config shared].enabled) return;
    %orig;
}

- (void)setWhiteBalanceModeLockedWithDeviceWhiteBalanceGains:(AVCaptureWhiteBalanceGains)gains
                                           completionHandler:(void (^)(AVCaptureWhiteBalanceGains))handler {
    [[S3Photometry shared] noteWhiteBalanceGains:gains];   // 三色应答的关键输入
    %orig;
}

- (BOOL)setExposureModeCustomWithDuration:(CMTime)duration
                                      ISO:(float)iso
                        completionHandler:(void (^)(CMTime))handler {
    [[S3Photometry shared] noteExposureDuration:duration ISO:iso];
    return %orig;
}

- (void)setExposureTargetBias:(float)bias completionHandler:(void (^)(CMTime))handler {
    [[S3Photometry shared] noteExposureTargetBias:bias];
    %orig;
}

%end

%hook UIScreen

- (void)setBrightness:(CGFloat)brightness {
    [[S3ScreenProbe shared] noteScreenBrightness:(float)brightness];
    %orig;
}

%end

// 屏幕采样触发点：任何图层改色，都可能是一次三色挑战的色阶切换。
%hook CALayer

- (void)setBackgroundColor:(CGColorRef)color {
    %orig;
    if ([S3Config shared].enabled) {
        [[S3ScreenProbe shared] noteLayerColorChanged:self];
    }
}

%end

// 三指双击呼出面板
%hook UIApplication

- (void)sendEvent:(UIEvent *)event {
    if (event.type == UIEventTypeTouches) {
        NSSet *touches = [event allTouches];
        if (touches.count >= 3) {
            for (UITouch *t in touches) {
                if (t.phase == UITouchPhaseEnded && t.tapCount == 2) {
                    [[S3Menu shared] toggle];
                    break;
                }
            }
        }
    }
    %orig;
}

%end

%end

#pragma mark - 初始化

%ctor {
    @autoreleasepool {
        S3Config *cfg = [S3Config shared];
        [cfg reload];
        gS3Verbose = cfg.verboseLog;

        NSLog(@"[S3Cam] env:\n%@", [[S3Capability shared] environmentReport]);

        // 档位：config 里钉了就用钉的，否则跟着 S3Pipeline 的自适应走
        S3Pipeline *pl = [S3Pipeline shared];
        if (cfg.pinnedTier >= 0 && cfg.pinnedTier <= 2) {
            [pl pinTier:(S3PerfTier)cfg.pinnedTier];
        } else {
            [pl resetAdaptation];
        }

        [[S3ScreenProbe shared] setEnabled:YES];
        [[S3ScreenProbe shared] start];
        [[S3Photometry shared] resetBaseline];
        [[S3Illumination shared] invalidateCaches];
        [[S3FrameSource shared] reload];

        %init(S3Main);

        // SpringBoard 进程：启动帧缓冲采样（可选通道）
        NSString *bid = [NSBundle mainBundle].bundleIdentifier;
        if ([bid isEqualToString:@"com.apple.springboard"]) {
            BOOL wantFB = [S3Capability shared].recommendCustomFramebuffer ||
                          [[NSUserDefaults standardUserDefaults] boolForKey:@"S3Framebuffer"];
            if (wantFB && [S3Capability shared].canInjectSpringBoard) {
                if (![[S3FramebufferProbe shared] start]) {
                    NSLog(@"[S3Cam] framebuffer probe unavailable, layer sampling only");
                }
            } else {
                NSLog(@"[S3Cam] framebuffer probe skipped (want=%d sb=%d)",
                      wantFB, [S3Capability shared].canInjectSpringBoard);
            }
        }

        S3TierProfile prof = pl.profile;
        NSLog(@"[S3Cam] loaded tri=%d gain=%.2f lat=%.0fms integ=%.0fms tier=%ld "
              @"[illum=%d skin=%d spec=%d noise=%d ds=%d refresh=%d]",
              cfg.triColor, cfg.params.gain, cfg.latencyMs, cfg.integrationMs,
              (long)pl.tier,
              prof.illumination, prof.skinMask, prof.specular, prof.noise,
              prof.maskDownscale, prof.maskRefreshEvery);
    }
}

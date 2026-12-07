//
//  S3TriColor.m
//

#import "S3TriColor.h"
#import "S3Config.h"
#import "vcam_shared.h"
#import "S3Capability.h"
#import "S3LightFeed.h"
#import "S3Metadata.h"
#import "S3Photometry.h"
#import "S3Illumination.h"
#import "S3FaceMask.h"
#import <CoreImage/CoreImage.h>
#import <mach/mach_time.h>

static BOOL sRendered = NO;
static BOOL sWarnedFormat = NO;
static BOOL sDumpedMeta = NO;

// 渲染在这里完成，不借 vcam 的 context —— 它关不关色彩管理我们不知道，
// 而三色要在线性光空间算，色彩管理必须可预测。
static CIContext *sCtx = nil;
static CIContext *S3Context(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sCtx = [CIContext contextWithOptions:@{
            kCIContextWorkingColorSpace: [NSNull null],
            kCIContextOutputColorSpace:  [NSNull null],
            kCIContextUseSoftwareRenderer: @NO
        }];
    });
    return sCtx;
}

// 中间缓冲池。原地读写同一块 IOSurface 在 Metal 层面是读写冲突，
// 稳妥做法是先渲染到临时 buffer，再整块拷回去。
static CVPixelBufferPoolRef sPool = NULL;
static size_t sPoolW = 0, sPoolH = 0;
static OSType sPoolFmt = 0;

static CVPixelBufferRef S3Dequeue(size_t w, size_t h, OSType fmt) {
    if (!sPool || sPoolW != w || sPoolH != h || sPoolFmt != fmt) {
        if (sPool) { CVPixelBufferPoolRelease(sPool); sPool = NULL; }
        NSDictionary *attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
            (id)kCVPixelBufferWidthKey:  @(w),
            (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES
        };
        NSDictionary *poolAttrs = @{
            (id)kCVPixelBufferPoolMinimumBufferCountKey: @(3)
        };
        CVReturn r = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                            (__bridge CFDictionaryRef)poolAttrs,
                                            (__bridge CFDictionaryRef)attrs,
                                            &sPool);
        if (r != kCVReturnSuccess) { sPool = NULL; return NULL; }
        sPoolW = w; sPoolH = h; sPoolFmt = fmt;
    }
    CVPixelBufferRef out = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, sPool, &out) != kCVReturnSuccess) return NULL;
    return out;
}

/// 同格式整块拷贝（plane 逐行，对齐 bytesPerRow）
static void S3CopyBuffer(CVPixelBufferRef from, CVPixelBufferRef to) {
    if (!from || !to) return;
    if (CVPixelBufferLockBaseAddress(from, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return;
    if (CVPixelBufferLockBaseAddress(to, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(from, kCVPixelBufferLock_ReadOnly);
        return;
    }

    if (CVPixelBufferIsPlanar(to)) {
        size_t planes = CVPixelBufferGetPlaneCount(to);
        for (size_t p = 0; p < planes; p++) {
            size_t h = CVPixelBufferGetHeightOfPlane(to, p);
            size_t srcRow = CVPixelBufferGetBytesPerRowOfPlane(from, p);
            size_t dstRow = CVPixelBufferGetBytesPerRowOfPlane(to, p);
            const uint8_t *s = CVPixelBufferGetBaseAddressOfPlane(from, p);
            uint8_t *d = CVPixelBufferGetBaseAddressOfPlane(to, p);
            if (!s || !d) continue;
            size_t n = MIN(srcRow, dstRow);
            for (size_t y = 0; y < h; y++) memcpy(d + y * dstRow, s + y * srcRow, n);
        }
    } else {
        size_t h = CVPixelBufferGetHeight(to);
        size_t srcRow = CVPixelBufferGetBytesPerRow(from);
        size_t dstRow = CVPixelBufferGetBytesPerRow(to);
        const uint8_t *s = CVPixelBufferGetBaseAddress(from);
        uint8_t *d = CVPixelBufferGetBaseAddress(to);
        if (s && d) {
            size_t n = MIN(srcRow, dstRow);
            for (size_t y = 0; y < h; y++) memcpy(d + y * dstRow, s + y * srcRow, n);
        }
    }

    CVPixelBufferUnlockBaseAddress(to, 0);
    CVPixelBufferUnlockBaseAddress(from, kCVPixelBufferLock_ReadOnly);
}

BOOL S3TriColorHasRendered(void) { return sRendered; }

void S3ApplyTriColorToBuffer(CVPixelBufferRef pb, CMSampleBufferRef sb) {
    S3Config *cfg = [S3Config shared];
    if (!cfg.enabled || !cfg.triColor) return;
    if (!pb) return;

    size_t w = CVPixelBufferGetWidth(pb);
    size_t h = CVPixelBufferGetHeight(pb);
    if (w < 32 || h < 32) return;

    OSType pf = CVPixelBufferGetPixelFormatType(pb);
    if (pf == kCVPixelFormatType_DepthFloat16 || pf == kCVPixelFormatType_DepthFloat32 ||
        pf == kCVPixelFormatType_DisparityFloat16 || pf == kCVPixelFormatType_DisparityFloat32) {
        return;
    }
    BOOL supported = (pf == kCVPixelFormatType_32BGRA ||
                      pf == kCVPixelFormatType_32RGBA ||
                      pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                      pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    if (!supported) {
        if (!sWarnedFormat) {
            sWarnedFormat = YES;
            char fcc[5] = { (char)(pf >> 24), (char)(pf >> 16), (char)(pf >> 8), (char)pf, 0 };
            NSLog(@"[S3Cam] tri-color: unsupported format '%s' (0x%08x)", fcc, (unsigned)pf);
        }
        return;
    }

    S3LightFeed *feed = [S3LightFeed shared];
    [feed pump];

    // ISP：mediaserverd 里没有 AVCaptureDevice，只能从 attachments 挖
    if (sb) {
        float iso = 0, dur = 0, awbR = 0, awbB = 0;
        BOOL hit = [S3Metadata extractFrom:sb iso:&iso duration:&dur awbR:&awbR awbB:&awbB];
        if (hit) {
            [[S3Photometry shared] noteMetadataISO:iso duration:dur awbR:awbR awbB:awbB didHit:YES];
        } else if (cfg.verboseLog && !sDumpedMeta) {
            sDumpedMeta = YES;
            [S3Metadata dump:sb];
        }
    }

    S3PerfTier tier = [S3Capability shared].recommendedTier;
    if (cfg.pinnedTier >= 0 && cfg.pinnedTier <= 2) tier = (S3PerfTier)cfg.pinnedTier;
    S3TierProfile prof = S3TierProfileFor(tier);

    CGRect face = CGRectNull;
    face = [[S3FaceMask shared] updateWithPixelBuffer:pb
                                          orientation:(CGImagePropertyOrientation)cfg.faceOrientation];

    S3Photometry *ph = [S3Photometry shared];
    ph.latencyMs = cfg.latencyMs;
    ph.integrationMs = cfg.integrationMs;
    CMTime pts = sb ? CMSampleBufferGetPresentationTimeStamp(sb) : kCMTimeInvalid;
    S3LightSample light = [ph lightForPresentationTime:pts];

    float awbR = 1.0f, awbG = 1.0f, awbB = 1.0f, expRatio = 1.0f;
    [ph awbShiftR:&awbR g:&awbG b:&awbB];
    expRatio = [ph exposureRatio];

    CGPoint jit = CGPointZero;
    if (prof.jitter && cfg.jitterPx > 0.01) {
        double sec = CACurrentMediaTime();
        jit.x = sin(sec * 7.13) * cfg.jitterPx;
        jit.y = cos(sec * 5.37 + 1.1) * cfg.jitterPx;
    }

    CVPixelBufferRef scratch = S3Dequeue(w, h, pf);
    if (!scratch) return;

    @autoreleasepool {
        CIImage *src = [CIImage imageWithCVPixelBuffer:pb];
        CGRect ext = CGRectMake(0, 0, w, h);

        static NSUInteger maskID = 0;
        static NSUInteger tick = 0;
        if (++tick >= (NSUInteger)MAX(1, prof.maskRefreshEvery)) { tick = 0; maskID++; }

        CIImage *outImg = [[S3Illumination shared] render:src
                                                    light:light
                                                  faceBox:face
                                                   params:cfg.params
                                                  profile:prof
                                                     awbR:awbR awbG:awbG awbB:awbB
                                                 exposure:expRatio
                                                   maskID:maskID
                                                   jitter:jit];

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        @try {
            [S3Context() render:outImg toCVPixelBuffer:scratch bounds:ext colorSpace:cs];
            S3CopyBuffer(scratch, pb);
            sRendered = YES;
        } @catch (NSException *e) {
            NSLog(@"[S3Cam] tri-color render threw: %@", e.reason);
        }
        CGColorSpaceRelease(cs);
    }

    CVPixelBufferRelease(scratch);

    {
        // 不管 verbose 开没开都把取色结果写进 status —— 测三色的时候
        // 面板必须能看见「屏幕此刻在打什么光」和「feed 有没有在更新」。
        static NSUInteger stFrames = 0;
        if (++stFrames % 15 == 0) {
            S3LightSample stLs = [feed current];
            VCamSetRuntimeStatus(@"triLight",
                [NSString stringWithFormat:@"R=%.2f G=%.2f B=%.2f conf=%.2f feed=%ld",
                 stLs.r, stLs.g, stLs.b, stLs.confidence, (long)[feed status]]);
        }
    }

    if (cfg.verboseLog) {
        static NSUInteger frames = 0;
        if (++frames % 30 == 0) {
            S3LightSample ls = [feed current];
            S3ISPState isp = [ph ispState];
            NSLog(@"[S3Cam] tri f=%lu %zux%zu tier=%ld light=%.2f/%.2f/%.2f conf=%.2f "
                  @"feed=%ld awb=%.2f/%.2f ev=%+.2f iso=%.0f dur=%.1fms face=%@",
                  (unsigned long)frames, w, h, (long)tier,
                  ls.r, ls.g, ls.b, ls.confidence, (long)[feed status],
                  isp.awbR, isp.awbB, [ph exposureEV], isp.iso, isp.durationMs,
                  CGRectIsNull(face) ? @"no" : [NSString stringWithFormat:@"%.2f", face.size.width]);
        }
    }
}

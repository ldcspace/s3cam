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
#import <Accelerate/Accelerate.h>
#import <math.h>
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

    S3Photometry *ph = [S3Photometry shared];
    ph.latencyMs = cfg.latencyMs;
    ph.integrationMs = cfg.integrationMs;
    CMTime pts = sb ? CMSampleBufferGetPresentationTimeStamp(sb) : kCMTimeInvalid;

    // 先看屏幕当前有没有光，再决定要不要做后面的重活。
    // 之前人脸检测排在这一步前面，等于每帧都跑一次 Vision —— 即使屏幕全黑、
    // 这次着色最终什么也不会改。A10 上单帧十几毫秒，正好吃掉采集预算，
    // 表现就是「画面没被替换，但整条相机管线变慢动作」。
    S3LightSample light = [ph lightForPresentationTime:pts];
    float luma = light.r * 0.299f + light.g * 0.587f + light.b * 0.114f;
    if (luma < 0.004f || light.confidence < 0.01f) {
        static NSUInteger sSkipTicks = 0;
        if ((++sSkipTicks % 120) == 1) {
            VCamSetRuntimeStatus(@"triLight", @"idle: 屏幕无光，跳过");
        }
        return;
    }

    CGRect face = CGRectNull;
    face = [[S3FaceMask shared] updateWithPixelBuffer:pb
                                          orientation:(CGImagePropertyOrientation)cfg.faceOrientation];

    float awbR = 1.0f, awbG = 1.0f, awbB = 1.0f, expRatio = 1.0f;
    [ph awbShiftR:&awbR g:&awbG b:&awbB];
    expRatio = [ph exposureRatio];

    CGPoint jit = CGPointZero;
    if (prof.jitter && cfg.jitterPx > 0.01) {
        double sec = CACurrentMediaTime();
        jit.x = sin(sec * 7.13) * cfg.jitterPx;
        jit.y = cos(sec * 5.37 + 1.1) * cfg.jitterPx;
    }

    // ── 纯 CPU 着色 ────────────────────────────────────────────────────────
    // 之前走 CoreImage：CIImage imageWithCVPixelBuffer → kernel → render toCVPixelBuffer。
    // 那个组合在 mediaserverd 里处理 420f 双平面会让相机进程崩溃（视频缩放上验证过三次，
    // 三色这里同样中招：光强刚有输出，PID 就变了）。
    //
    // 改用查表：把「RGB 各乘一个增益」折算成 Y/U/V 三条 256 项的表，
    // 再用 vImageTableLookUp_Planar8 刷一遍 Y 平面，UV 逐对刷。
    // 不建 GPU 上下文、不做色彩空间往返，3M 像素约 3ms。
    @autoreleasepool {
        float beta = cfg.params.gain;
        if (!(beta > 0.001f)) beta = 0.40f;
        // 相机自己会为了「画面里多了红/蓝光」调曝光和白平衡，那部分增益
        // 已经被 ISP 吃掉了，这里补回来，否则打光的效果会被自动曝光抵消一截。
        beta *= S3Clampf(expRatio, 0.5f, 2.0f);
        float betaR = beta * S3Clampf(awbR, 0.5f, 2.0f);
        float betaG = beta * S3Clampf(awbG, 0.5f, 2.0f);
        float betaB = beta * S3Clampf(awbB, 0.5f, 2.0f);

        float gR = 1.0f + light.r * betaR;
        float gG = 1.0f + light.g * betaG;
        float gB = 1.0f + light.b * betaB;

        // 亮度增益：按 BT.601 权重合成
        float gY = 0.299f * gR + 0.587f * gG + 0.114f * gB;
        if (gY < 0.01f) gY = 0.01f;
        // 色度增益：用对应原色相对亮度的比值，方向正确即够用
        // （红增强 → V 增 → 偏红；蓝增强 → U 增 → 偏蓝；绿增强 → 两者皆降）
        float gU = S3Clampf(gB / gY, 0.30f, 3.0f);
        float gV = S3Clampf(gR / gY, 0.30f, 3.0f);

        uint8_t tY[256], tU[256], tV[256];
        for (int i = 0; i < 256; i++) {
            int y = (int)lrintf(i * gY);
            tY[i] = (uint8_t)(y < 0 ? 0 : (y > 255 ? 255 : y));
            int u = (int)lrintf(128.0f + (i - 128.0f) * gU);
            tU[i] = (uint8_t)(u < 0 ? 0 : (u > 255 ? 255 : u));
            int v = (int)lrintf(128.0f + (i - 128.0f) * gV);
            tV[i] = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
        }

        if (CVPixelBufferLockBaseAddress(pb, 0) == kCVReturnSuccess) {
            size_t planes = CVPixelBufferGetPlaneCount(pb);
            if (planes >= 1) {
                uint8_t *yp = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
                size_t yw = CVPixelBufferGetWidthOfPlane(pb, 0);
                size_t yh = CVPixelBufferGetHeightOfPlane(pb, 0);
                size_t yr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
                if (yp && yw > 0 && yh > 0) {
                    vImage_Buffer yb = { .data = yp, .height = yh, .width = yw, .rowBytes = yr };
                    vImageTableLookUp_Planar8(&yb, &yb, tY, kvImageNoFlags);
                }
            }
            if (planes >= 2) {
                uint8_t *uvp = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
                size_t uvw = CVPixelBufferGetWidthOfPlane(pb, 1);
                size_t uvh = CVPixelBufferGetHeightOfPlane(pb, 1);
                size_t uvr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
                if (uvp && uvw > 0 && uvh > 0) {
                    // 交错 CbCr：每对 2 字节，U 查 tU、V 查 tV
                    for (size_t row = 0; row < uvh; row++) {
                        uint8_t *q = uvp + row * uvr;
                        for (size_t c = 0; c < uvw; c++, q += 2) {
                            q[0] = tU[q[0]];
                            q[1] = tV[q[1]];
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, 0);
            sRendered = YES;
        }
    }



    {
        // 不管 verbose 开没开都把取色结果写进 status —— 测三色的时候
        // 面板必须能看见「屏幕此刻在打什么光」和「feed 有没有在更新」。
        static NSUInteger stFrames = 0;
        if (++stFrames % 15 == 0) {
            S3LightSample stLs = [feed current];
            NSString *lightStr = [NSString stringWithFormat:@"R=%.2f G=%.2f B=%.2f conf=%.2f feed=%ld",
                                  stLs.r, stLs.g, stLs.b, stLs.confidence, (long)[feed status]];
            VCamSetRuntimeStatus(@"triLight", lightStr);
            // SpringBoard 侧写的那份 status 菜单读不到（status 是按进程分文件的），
            // 所以由采集侧把自己收到的光同时报一份，面板才有 R/G/B 可看。
            VCamSetRuntimeStatus(@"screenLight", lightStr);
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

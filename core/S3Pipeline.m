//
//  S3Pipeline.m
//

#import "S3Pipeline.h"
#import "S3Config.h"
#import "S3Capability.h"
#import "S3Photometry.h"
#import "S3Illumination.h"
#import "S3FrameSource.h"
#import <os/lock.h>
#import <mach/mach_time.h>

#define S3_WIN 30                 // 自适应评估窗口（帧）
#define S3_LOCK_FRAMES 90         // 升降档后的锁定期，防抖
#define S3_DEGRADE_RATIO 1.15     // 超预算 15% 就降
#define S3_GROW_RATIO 0.55        // 低于预算 55% 才考虑升

@interface S3Pipeline () {
    os_unfair_lock _lock;

    S3PerfTier   _tier;
    BOOL         _autoAdapt;
    double       _budgetMs;

    double       _win[S3_WIN];
    NSUInteger   _winIdx;
    NSUInteger   _winCount;
    NSUInteger   _lockFrames;
    NSInteger    _growStreak;

    NSUInteger   _frames;
    NSUInteger   _degrades;
    NSUInteger   _upgrades;
    NSUInteger   _failures;
    NSUInteger   _fallbacks;
    double       _lastMs;

    NSUInteger   _maskID;
    NSUInteger   _maskTick;
}

- (void)_recordMs:(double)ms;
- (void)_evaluate;
- (void)_bumpFailure;
@end

@implementation S3Pipeline

+ (instancetype)shared {
    static S3Pipeline *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3Pipeline new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _tier = [S3Capability shared].recommendedTier;
        _autoAdapt = YES;
        _budgetMs = [S3Capability shared].frameBudgetMs;
        _maskID = 1;
        NSLog(@"[S3Cam] pipeline init: %@", [[S3Capability shared] summary]);
    }
    return self;
}

#pragma mark - 档位

- (S3PerfTier)tier {
    os_unfair_lock_lock(&_lock);
    S3PerfTier t = _tier;
    os_unfair_lock_unlock(&_lock);
    return t;
}

- (S3TierProfile)profile {
    return S3TierProfileFor([self tier]);
}

- (void)setBudgetMs:(double)v {
    os_unfair_lock_lock(&_lock);
    _budgetMs = MAX(2.0, v);
    os_unfair_lock_unlock(&_lock);
}

- (double)budgetMs {
    os_unfair_lock_lock(&_lock);
    double v = _budgetMs;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)setAutoAdapt:(BOOL)v {
    os_unfair_lock_lock(&_lock);
    _autoAdapt = v;
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)autoAdapt {
    os_unfair_lock_lock(&_lock);
    BOOL v = _autoAdapt;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)pinTier:(S3PerfTier)tier {
    NSInteger clamped = MAX(0, MIN((NSInteger)tier, (NSInteger)S3PerfTierFull));
    os_unfair_lock_lock(&_lock);
    _tier = (S3PerfTier)clamped;
    _autoAdapt = NO;
    _winCount = 0; _winIdx = 0; _growStreak = 0;
    os_unfair_lock_unlock(&_lock);
    [[S3Illumination shared] invalidateCaches];
    S3TierProfile pp = S3TierProfileFor((S3PerfTier)clamped);
    NSLog(@"[S3Cam] tier pinned to %ld (illum=%d skin=%d spec=%d noise=%d ds=%d)",
          (long)clamped, pp.illumination, pp.skinMask, pp.specular, pp.noise, pp.maskDownscale);
}

- (void)resetAdaptation {
    os_unfair_lock_lock(&_lock);
    _winCount = 0; _winIdx = 0; _growStreak = 0; _lockFrames = 0;
    _autoAdapt = YES;
    os_unfair_lock_unlock(&_lock);
}

#pragma mark - 自适应

- (void)_recordMs:(double)ms {
    os_unfair_lock_lock(&_lock);
    _win[_winIdx] = ms;
    _winIdx = (_winIdx + 1) % S3_WIN;
    if (_winCount < S3_WIN) _winCount++;
    os_unfair_lock_unlock(&_lock);
}

- (void)_evaluate {
    os_unfair_lock_lock(&_lock);

    if (!_autoAdapt || _winCount < S3_WIN) {
        os_unfair_lock_unlock(&_lock);
        return;
    }

    if (_lockFrames > 0) {
        _lockFrames--;
        os_unfair_lock_unlock(&_lock);
        return;
    }

    double sum = 0, mx = 0;
    for (NSUInteger i = 0; i < S3_WIN; i++) {
        sum += _win[i];
        if (_win[i] > mx) mx = _win[i];
    }
    double avg = sum / (double)S3_WIN;
    double budget = _budgetMs;
    S3PerfTier t = _tier;
    S3PerfTier cap = [S3Capability shared].recommendedTier;
    S3PerfTier newTier = t;
    BOOL degraded = NO, upgraded = NO;

    if (avg > budget * S3_DEGRADE_RATIO && t > S3PerfTierLite) {
        newTier = (S3PerfTier)(t - 1);
        _lockFrames = S3_LOCK_FRAMES;
        _growStreak = 0;
        _degrades++;
        degraded = YES;
    } else if (avg < budget * S3_GROW_RATIO && t < cap) {
        if (++_growStreak >= 2) {
            newTier = (S3PerfTier)(t + 1);
            _lockFrames = S3_LOCK_FRAMES;
            _growStreak = 0;
            _upgrades++;
            upgraded = YES;
        }
    } else {
        _growStreak = 0;
    }

    if (newTier != t) _tier = newTier;
    _winCount = 0; _winIdx = 0;

    os_unfair_lock_unlock(&_lock);

    if (degraded || upgraded) {
        S3TierProfile p = S3TierProfileFor(newTier);
        NSLog(@"[S3Cam] tier %@ %ld → %ld (avg %.1fms, max %.1fms, budget %.1fms) "
              @"[illum=%d skin=%d spec=%d noise=%d ds=%d]",
              degraded ? @"DOWN" : @"UP", (long)t, (long)newTier,
              avg, mx, budget,
              p.illumination, p.skinMask, p.specular, p.noise, p.maskDownscale);
    }
}

- (S3PipelineStats)stats {
    S3PipelineStats st;
    memset(&st, 0, sizeof(st));
    os_unfair_lock_lock(&_lock);
    st.lastMs = _lastMs;
    st.frames = _frames;
    st.degrades = _degrades;
    st.upgrades = _upgrades;
    st.failures = _failures;
    st.fallbacks = _fallbacks;
    st.tier = (NSInteger)_tier;
    double sum = 0, mx = 0;
    NSUInteger n = _winCount;
    for (NSUInteger i = 0; i < n; i++) {
        sum += _win[i];
        if (_win[i] > mx) mx = _win[i];
    }
    st.avgMs = n ? sum / (double)n : 0;
    st.p95Ms = mx;
    os_unfair_lock_unlock(&_lock);
    return st;
}

#pragma mark - 主路径

- (CMSampleBufferRef)copyFrameForTemplate:(CMSampleBufferRef)tmpl
                                  faceBox:(CGRect)faceBox
                                   device:(AVCaptureDevice *)device {

    uint64_t t0 = mach_absolute_time();

    CVImageBufferRef tImg = CMSampleBufferGetImageBuffer(tmpl);
    if (!tImg) {
        [self _bumpFailure];
        return NULL;
    }

    size_t w = CVPixelBufferGetWidth(tImg);
    size_t h = CVPixelBufferGetHeight(tImg);
    if (w < 16 || h < 16) {
        [self _bumpFailure];
        return NULL;
    }

    // ---- ISP 状态（SDK 可能在两帧之间改曝光/白平衡）----
    if (device) [[S3Photometry shared] sampleDeviceState:device];

    // ---- 源帧 ----
    S3FrameSource *fs = [S3FrameSource shared];
    CVPixelBufferRef src = [fs copyNextPixelBuffer];
    if (!src) {
        [self _bumpFailure];
        return NULL;
    }

    // ---- 目标缓冲 ----
    CMFormatDescriptionRef fmtDesc = CMSampleBufferGetFormatDescription(tmpl);
    if (!fmtDesc) {
        CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, tImg, &fmtDesc);
    }
    OSType pf = fmtDesc ? CMFormatDescriptionGetMediaSubType(fmtDesc) : kCVPixelFormatType_32BGRA;

    // 420f / 420v 由 CIContext 直接渲染；若目标机上出现花屏，把 prefs 的
    // S3ForceBGRA 打开走 BGRA 中转（formatDesc 也随之重建）。
    BOOL forceBGRA = [[NSUserDefaults standardUserDefaults] boolForKey:@"S3ForceBGRA"];
    OSType dstFmt = forceBGRA ? kCVPixelFormatType_32BGRA : pf;

    CVPixelBufferRef dst = [fs dequeueBufferWidth:w height:h format:dstFmt];
    if (!dst) {
        CVPixelBufferRelease(src);
        [self _bumpFailure];
        return NULL;
    }

    S3Config *cfg = [S3Config shared];
    S3TierProfile prof = [self profile];

    // mask 每 maskRefreshEvery 帧重算一次
    os_unfair_lock_lock(&_lock);
    if (++_maskTick >= (NSUInteger)MAX(1, prof.maskRefreshEvery)) {
        _maskTick = 0;
        _maskID++;
    }
    NSUInteger maskID = _maskID;
    os_unfair_lock_unlock(&_lock);

    @autoreleasepool {
        CIImage *ci = [CIImage imageWithCVPixelBuffer:src];
        CGRect ext = CGRectMake(0, 0, w, h);

        // ---- 几何：等比填充 + 旋转 + 镜像 ----
        CGSize ss = ci.extent.size;
        if (ss.width > 1 && ss.height > 1) {
            CGFloat sc = MAX(w / ss.width, h / ss.height);
            CGAffineTransform t = CGAffineTransformIdentity;
            t = CGAffineTransformTranslate(t, w * 0.5, h * 0.5);
            if (fabs(cfg.rotationDeg) > 0.1) {
                t = CGAffineTransformRotate(t, cfg.rotationDeg * (CGFloat)M_PI / 180.0);
            }
            if (cfg.mirror) t = CGAffineTransformScale(t, -1.0, 1.0);
            t = CGAffineTransformScale(t, sc, sc);
            t = CGAffineTransformTranslate(t, -ss.width * 0.5, -ss.height * 0.5);
            ci = [[ci imageByApplyingTransform:t] imageByCroppingToRect:ext];
        }

        // ---- 相位对齐 ----
        S3LightSample light = S3LightSampleZero();
        float awbR = 1.0f, awbG = 1.0f, awbB = 1.0f, expRatio = 1.0f;
        if (cfg.triColor && prof.illumination) {
            S3Photometry *ph = [S3Photometry shared];
            ph.latencyMs = cfg.latencyMs;
            ph.integrationMs = cfg.integrationMs;
            light = [ph lightForPresentationTime:CMSampleBufferGetPresentationTimeStamp(tmpl)];
            [ph awbShiftR:&awbR g:&awbG b:&awbB];
            expRatio = [ph exposureRatio];
        }

        // ---- 抖动相位（时间驱动，不用随机数，便于复现）----
        CGPoint jit = CGPointZero;
        if (prof.jitter && cfg.jitterPx > 0.01) {
            double sec = CACurrentMediaTime();
            jit.x = sin(sec * 7.13) * cfg.jitterPx;
            jit.y = cos(sec * 5.37 + 1.1) * cfg.jitterPx;
        }

        // ---- 渲染 ----
        CIImage *outImg = [[S3Illumination shared] render:ci
                                                    light:light
                                                  faceBox:faceBox
                                                   params:cfg.params
                                                  profile:prof
                                                     awbR:awbR awbG:awbG awbB:awbB
                                                 exposure:expRatio
                                                   maskID:maskID
                                                   jitter:jit];

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        [[[S3Illumination shared] context] render:outImg
                                  toCVPixelBuffer:dst
                                           bounds:ext
                                       colorSpace:cs];
        CGColorSpaceRelease(cs);
    }

    CVPixelBufferRelease(src);

    // ---- 组装：复用模板的 format description ----
    CMTime dur = CMSampleBufferGetDuration(tmpl);
    if (!CMTIME_IS_VALID(dur) || CMTimeCompare(dur, kCMTimeZero) <= 0) dur = CMTimeMake(1, 30);
    CMSampleTimingInfo timing = { dur,
                                  CMSampleBufferGetPresentationTimeStamp(tmpl),
                                  CMSampleBufferGetDecodeTimeStamp(tmpl) };

    CMSampleBufferRef outSB = NULL;
    OSStatus st = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, dst,
                                                           fmtDesc, &timing, &outSB);
    CVPixelBufferRelease(dst);

    if (st != noErr || !outSB) {
        if (outSB) CFRelease(outSB);
        [self _bumpFailure];
        return NULL;
    }

    // ---- 统计 + 自适应 ----
    double ms = (double)(mach_absolute_time() - t0) / 1e6;
    os_unfair_lock_lock(&_lock);
    _frames++;
    _lastMs = ms;
    os_unfair_lock_unlock(&_lock);
    [self _recordMs:ms];
    [self _evaluate];

    return outSB;
}

- (void)_bumpFailure {
    os_unfair_lock_lock(&_lock);
    _failures++;
    _fallbacks++;
    os_unfair_lock_unlock(&_lock);
}

@end

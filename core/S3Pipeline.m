//
//  S3Pipeline.m
//

#import "S3Pipeline.h"
#import "S3Config.h"
#import "S3Capability.h"
#import "S3Photometry.h"
#import "S3Illumination.h"
#import "S3FrameSource.h"
#import "S3LightFeed.h"
#import "S3Metadata.h"
#import <os/lock.h>
#import <mach/mach_time.h>

#define S3_WIN 30
#define S3_LOCK_FRAMES 90
#define S3_DEGRADE_RATIO 1.15
#define S3_GROW_RATIO 0.55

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
    NSUInteger   _skipped;
    NSUInteger   _degrades;
    NSUInteger   _upgrades;
    NSUInteger   _failures;
    double       _lastMs;

    NSUInteger   _maskID;
    NSUInteger   _maskTick;
    BOOL         _dumpedMetadata;
    BOOL         _warnedFormat;
}
- (void)_recordMs:(double)ms;
- (void)_evaluate;
- (void)_bump:(BOOL)skip;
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

- (S3TierProfile)profile { return S3TierProfileFor([self tier]); }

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
    if (!_autoAdapt || _winCount < S3_WIN) { os_unfair_lock_unlock(&_lock); return; }
    if (_lockFrames > 0) { _lockFrames--; os_unfair_lock_unlock(&_lock); return; }

    double sum = 0, mx = 0;
    for (NSUInteger i = 0; i < S3_WIN; i++) { sum += _win[i]; if (_win[i] > mx) mx = _win[i]; }
    double avg = sum / (double)S3_WIN;
    double budget = _budgetMs;
    S3PerfTier t = _tier;
    S3PerfTier cap = [S3Capability shared].recommendedTier;
    S3PerfTier newTier = t;
    BOOL degraded = NO, upgraded = NO;

    if (avg > budget * S3_DEGRADE_RATIO && t > S3PerfTierLite) {
        newTier = (S3PerfTier)(t - 1);
        _lockFrames = S3_LOCK_FRAMES; _growStreak = 0; _degrades++; degraded = YES;
    } else if (avg < budget * S3_GROW_RATIO && t < cap) {
        if (++_growStreak >= 2) {
            newTier = (S3PerfTier)(t + 1);
            _lockFrames = S3_LOCK_FRAMES; _growStreak = 0; _upgrades++; upgraded = YES;
        }
    } else {
        _growStreak = 0;
    }

    if (newTier != t) _tier = newTier;
    _winCount = 0; _winIdx = 0;
    os_unfair_lock_unlock(&_lock);

    if (degraded || upgraded) {
        S3TierProfile p = S3TierProfileFor(newTier);
        NSLog(@"[S3Cam] tier %@ %ld → %ld (avg %.1fms max %.1fms budget %.1fms) "
              @"[illum=%d skin=%d spec=%d ns=%d ds=%d]",
              degraded ? @"DOWN" : @"UP", (long)t, (long)newTier, avg, mx, budget,
              p.illumination, p.skinMask, p.specular, p.noise, p.maskDownscale);
    }
}

- (S3PipelineStats)stats {
    S3PipelineStats st;
    memset(&st, 0, sizeof(st));
    os_unfair_lock_lock(&_lock);
    st.lastMs = _lastMs;
    st.frames = _frames;
    st.skipped = _skipped;
    st.degrades = _degrades;
    st.upgrades = _upgrades;
    st.failures = _failures;
    st.tier = (NSInteger)_tier;
    double sum = 0, mx = 0;
    NSUInteger n = _winCount;
    for (NSUInteger i = 0; i < n; i++) { sum += _win[i]; if (_win[i] > mx) mx = _win[i]; }
    st.avgMs = n ? sum / (double)n : 0;
    st.p95Ms = mx;
    os_unfair_lock_unlock(&_lock);
    return st;
}

- (void)_bump:(BOOL)skip {
    os_unfair_lock_lock(&_lock);
    if (skip) _skipped++; else _failures++;
    os_unfair_lock_unlock(&_lock);
}

#pragma mark - 主路径：原地覆盖

- (BOOL)processFrameInPlace:(CMSampleBufferRef)tmpl faceBox:(CGRect)faceBox {
    uint64_t t0 = mach_absolute_time();

    S3Config *cfg = [S3Config shared];
    if (!cfg.enabled) return NO;

    // 面板改档位是跨进程的：SpringBoard 写 plist + Darwin 通知，这里热应用。
    // 静态量记住上次应用过的值，只在真的变了才动。
    static NSInteger sAppliedPinned = -99;
    if (cfg.pinnedTier != sAppliedPinned) {
        sAppliedPinned = cfg.pinnedTier;
        if (cfg.pinnedTier >= 0 && cfg.pinnedTier <= 2) {
            [self pinTier:(S3PerfTier)cfg.pinnedTier];
        } else {
            [self resetAdaptation];
        }
        [[S3Illumination shared] invalidateCaches];
    }

    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(tmpl);
    if (!pb) return NO;

    size_t w = CVPixelBufferGetWidth(pb);
    size_t h = CVPixelBufferGetHeight(pb);
    if (w < 32 || h < 32) return NO;

    OSType pf = CVPixelBufferGetPixelFormatType(pb);

    // 深度/视差图不能碰，那是结构光/ToF 的数据
    if (pf == kCVPixelFormatType_DepthFloat16 || pf == kCVPixelFormatType_DepthFloat32 ||
        pf == kCVPixelFormatType_DisparityFloat16 || pf == kCVPixelFormatType_DisparityFloat32) {
        return NO;
    }

    // 只处理 8bit 视频格式。10bit HDR（x444 / R10k）跳过。
    BOOL supported = (pf == kCVPixelFormatType_32BGRA ||
                      pf == kCVPixelFormatType_32RGBA ||
                      pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                      pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    if (!supported) {
        if (!_warnedFormat) {
            _warnedFormat = YES;
            char fcc[5] = { (char)(pf >> 24), (char)(pf >> 16), (char)(pf >> 8), (char)pf, 0 };
            NSLog(@"[S3Cam] unsupported pixel format '%s' (0x%08x), skipping", fcc, (unsigned)pf);
        }
        [self _bump:YES];
        return NO;
    }

    // 每帧拉一次跨进程光信号
    S3LightFeed *feed = [S3LightFeed shared];
    [feed pump];

    // ISP：从 attachments 里尽力提取（mediaserverd 没有 AVCaptureDevice）
    if (cfg.triColor) {
        float iso = 0, dur = 0, awbR = 0, awbB = 0;
        BOOL hit = [S3Metadata extractFrom:tmpl iso:&iso duration:&dur awbR:&awbR awbB:&awbB];
        if (hit) {
            [[S3Photometry shared] noteMetadataISO:iso duration:dur awbR:awbR awbB:awbB didHit:YES];
        } else if (cfg.verboseLog && !_dumpedMetadata) {
            _dumpedMetadata = YES;
            [S3Metadata dump:tmpl];
        }
    }

    S3FrameSource *fs = [S3FrameSource shared];
    CVPixelBufferRef src = [fs copyNextPixelBuffer];
    if (!src) {
        [self _bump:YES];
        return NO;
    }

    S3TierProfile prof = [self profile];

    os_unfair_lock_lock(&_lock);
    if (++_maskTick >= (NSUInteger)MAX(1, prof.maskRefreshEvery)) {
        _maskTick = 0;
        _maskID++;
    }
    NSUInteger maskID = _maskID;
    os_unfair_lock_unlock(&_lock);

    BOOL wrote = NO;
    @autoreleasepool {
        CIImage *ci = [CIImage imageWithCVPixelBuffer:src];
        CGRect ext = CGRectMake(0, 0, w, h);

        // 等比填充 + 旋转 + 镜像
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

        // 相位对齐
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

        CGPoint jit = CGPointZero;
        if (prof.jitter && cfg.jitterPx > 0.01) {
            double sec = CACurrentMediaTime();
            jit.x = sin(sec * 7.13) * cfg.jitterPx;
            jit.y = cos(sec * 5.37 + 1.1) * cfg.jitterPx;
        }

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
        @try {
            [[[S3Illumination shared] context] render:outImg
                                      toCVPixelBuffer:pb
                                               bounds:ext
                                           colorSpace:cs];
            wrote = YES;
        } @catch (NSException *e) {
            NSLog(@"[S3Cam] render into capture buffer threw: %@", e.reason);
            wrote = NO;
        }
        CGColorSpaceRelease(cs);
    }

    CVPixelBufferRelease(src);
    if (!wrote) { [self _bump:NO]; return NO; }

    double ms = (double)(mach_absolute_time() - t0) / 1e6;
    os_unfair_lock_lock(&_lock);
    _frames++;
    _lastMs = ms;
    os_unfair_lock_unlock(&_lock);
    [self _recordMs:ms];
    [self _evaluate];

    if (cfg.verboseLog && (_frames % 30) == 0) {
        S3PipelineStats st = [self stats];
        S3LightSample ls = [feed current];
        S3ISPState isp = [[S3Photometry shared] ispState];
        NSLog(@"[S3Cam] f=%lu %zux%zu tier=%ld %.1fms(avg %.1f/95 %.1f) "
              @"light=%.2f/%.2f/%.2f conf=%.2f feed=%ld awb=%.2f/%.2f ev=%+.2f iso=%.0f dur=%.1fms",
              (unsigned long)st.frames, w, h, (long)st.tier, st.lastMs, st.avgMs, st.p95Ms,
              ls.r, ls.g, ls.b, ls.confidence, (long)[feed status],
              isp.awbR, isp.awbB, [[S3Photometry shared] exposureEV], isp.iso, isp.durationMs);
    }

    return YES;
}

@end

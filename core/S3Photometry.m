//
//  S3Photometry.m
//

#import "S3Photometry.h"
#import "S3LightFeed.h"
#import "S3Config.h"
#import <mach/mach_time.h>
#import <os/lock.h>

#pragma mark - 时间换算

static mach_timebase_info_data_t S3Timebase(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    return tb;
}

/// CMTime -> host ticks（mach_absolute_time 单位）
static uint64_t S3HostTicksFromCMTime(CMTime t) {
    mach_timebase_info_data_t tb = S3Timebase();
    if (!CMTIME_IS_VALID(t)) return mach_absolute_time();

    double sec = CMTimeGetSeconds(t);
    if (!isfinite(sec) || sec <= 0.0) return mach_absolute_time();

    // PTS 一般来自 CMClockGetHostTimeClock，其数值就是开机以来的秒数。
    // 若不是（某些自定义源），与当前时间差超过 10s 就退回当前时间。
    uint64_t now = mach_absolute_time();
    double ns = sec * 1e9;
    uint64_t ticks;
    if (tb.numer == 1 && tb.denom == 1) {
        ticks = (uint64_t)ns;
    } else {
        ticks = (uint64_t)ns * (uint64_t)tb.denom / (uint64_t)tb.numer;
    }
    double nowSec = (double)now * (double)tb.numer / (double)tb.denom / 1e9;
    if (fabs(sec - nowSec) > 10.0) return now;
    return ticks;
}

@interface S3Photometry () {
    os_unfair_lock _lock;
    S3ISPState   _isp;
    double       _latencyMs;
    double       _integrationMs;
    float        _awbSmoothedR;
    float        _awbSmoothedG;
    float        _awbSmoothedB;
    BOOL         _awbSmoothedInit;
}
@end

@implementation S3Photometry

+ (instancetype)shared {
    static S3Photometry *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3Photometry new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _isp = S3ISPStateInit();
        _latencyMs = 0.0;        // PTS 已含链路延迟，不要凭空加
        _integrationMs = 0.0;    // 0 = 使用实测曝光时长
        _awbSmoothedR = _awbSmoothedG = _awbSmoothedB = 1.0f;
    }
    return self;
}

- (void)setLatencyMs:(double)v     { _latencyMs = v; }
- (double)latencyMs               { return _latencyMs; }
- (void)setIntegrationMs:(double)v { _integrationMs = v; }
- (double)integrationMs           { return _integrationMs; }

#pragma mark - 相位对齐

- (S3LightSample)lightForPresentationTime:(CMTime)pts {
    mach_timebase_info_data_t tb = S3Timebase();
    uint64_t t = S3HostTicksFromCMTime(pts);

    // 积分窗：优先用相机实测曝光时长——屏幕补光期间 AE 会改曝光，
    // 用固定值会让相位在亮/暗切换时漂掉。
    double integ = _integrationMs;
    if (integ <= 0.01) {
        os_unfair_lock_lock(&_lock);
        float dur = _isp.durationMs;
        os_unfair_lock_unlock(&_lock);
        integ = (dur > 0.5f && dur < 500.0f) ? (double)dur : (1000.0 / 30.0);
    }

    // latencyMs 只用于校正"屏幕采样时钟 vs PTS 时钟"的系统性偏移，默认 0。
    double ticksPerMs = 1e6 * (double)tb.denom / (double)tb.numer;
    uint64_t latencyTicks     = (uint64_t)(MAX(_latencyMs, 0.0) * ticksPerMs);
    uint64_t integrationTicks = (uint64_t)(integ * ticksPerMs);

    uint64_t t1 = (t > latencyTicks) ? (t - latencyTicks) : t;
    uint64_t t0 = (t1 > integrationTicks) ? (t1 - integrationTicks) : 0;

    S3LightSample s = [[S3LightFeed shared] averageFrom:t0 to:t1];
    s.hostTime = t1;
    if (s.confidence < 0.02f) {
        // 完全拿不到屏幕信息：当作没有三色挑战（App 只是普通取景）
        return S3LightSampleZero();
    }
    return s;
}

#pragma mark - ISP

- (void)noteWhiteBalanceGains:(AVCaptureWhiteBalanceGains)g {
    if (!isfinite(g.greenGain) || g.greenGain <= 0.0f) return;
    if (!isfinite(g.redGain) || !isfinite(g.blueGain)) return;

    float r = g.redGain / g.greenGain;
    float b = g.blueGain / g.greenGain;

    os_unfair_lock_lock(&_lock);
    if (!_isp.valid) {
        _isp.awbRRef = r; _isp.awbGRef = 1.0f; _isp.awbBRef = b;
        _isp.awbR = r; _isp.awbB = b;
        _isp.valid = YES;
    } else {
        _isp.awbR = r; _isp.awbB = b;
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)noteExposureDuration:(CMTime)duration ISO:(float)iso {
    double ms = CMTIME_IS_VALID(duration) ? CMTimeGetSeconds(duration) * 1000.0 : 0.0;
    if (ms < 0.05 || ms > 1000.0) return;
    if (!isfinite(iso) || iso <= 0.0f) return;

    os_unfair_lock_lock(&_lock);
    if (_isp.isoRef <= 0.0f) { _isp.isoRef = iso; _isp.durationRefMs = (float)ms; }
    _isp.iso = iso;
    _isp.durationMs = (float)ms;
    os_unfair_lock_unlock(&_lock);
}

- (void)noteExposureTargetBias:(float)bias {
    os_unfair_lock_lock(&_lock);
    _isp.exposureBias = bias;
    os_unfair_lock_unlock(&_lock);
}

- (void)sampleDeviceState:(AVCaptureDevice *)device {
    if (!device) return;
    @try {
        if ([device respondsToSelector:@selector(deviceWhiteBalanceGains)]) {
            [self noteWhiteBalanceGains:device.deviceWhiteBalanceGains];
        }
        if ([device respondsToSelector:@selector(exposureDuration)]) {
            [self noteExposureDuration:device.exposureDuration ISO:device.ISO];
        }
        if ([device respondsToSelector:@selector(exposureTargetBias)]) {
            [self noteExposureTargetBias:device.exposureTargetBias];
        }
    } @catch (__unused NSException *e) {
        // 某些设备/模式读这些属性会抛，忽略
    }
}

/// mediaserverd 侧：ISP 值来自 CMSampleBuffer attachments
- (void)noteMetadataISO:(float)iso
               duration:(float)durationMs
                   awbR:(float)awbR
                   awbB:(float)awbB
                 didHit:(BOOL)didHit {
    if (!didHit) return;

    os_unfair_lock_lock(&_lock);
    if (durationMs > 0.05f && durationMs < 1000.0f) {
        if (_isp.durationRefMs <= 0.0f) _isp.durationRefMs = durationMs;
        _isp.durationMs = durationMs;
    }
    if (iso > 0.1f && iso < 100000.0f) {
        if (_isp.isoRef <= 0.0f) _isp.isoRef = iso;
        _isp.iso = iso;
    }
    if (awbR > 0.01f && awbB > 0.01f) {
        if (!_isp.valid) {
            _isp.awbRRef = awbR;
            _isp.awbBRef = awbB;
            _isp.awbR = awbR;
            _isp.awbB = awbB;
            _isp.valid = YES;
        } else {
            _isp.awbR = awbR;
            _isp.awbB = awbB;
        }
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)resetBaseline {
    os_unfair_lock_lock(&_lock);
    _isp.valid = NO;
    _isp.isoRef = 0.0f;
    _isp.durationRefMs = 0.0f;
    _isp.awbRRef = _isp.awbGRef = _isp.awbBRef = 1.0f;
    _awbSmoothedInit = NO;
    os_unfair_lock_unlock(&_lock);
}

- (void)awbShiftR:(float *)r g:(float *)g b:(float *)b {
    S3ISPState st;
    os_unfair_lock_lock(&_lock);
    st = _isp;
    os_unfair_lock_unlock(&_lock);

    float tr = st.awbRRef > 0.01f ? st.awbR / st.awbRRef : 1.0f;
    float tb = st.awbBRef > 0.01f ? st.awbB / st.awbBRef : 1.0f;

    // AWB 是闭环，有滞后与过冲；用一阶滞后让它看起来像真的在“追”
    if (!_awbSmoothedInit) {
        _awbSmoothedR = tr; _awbSmoothedG = 1.0f; _awbSmoothedB = tb;
        _awbSmoothedInit = YES;
    } else {
        const float k = 0.28f;   // 收敛速度
        _awbSmoothedR += (tr - _awbSmoothedR) * k;
        _awbSmoothedB += (tb - _awbSmoothedB) * k;
    }

    *r = S3Clampf(_awbSmoothedR, 0.60f, 1.70f);
    *g = 1.0f;
    *b = S3Clampf(_awbSmoothedB, 0.60f, 1.70f);
}

- (float)exposureRatio {
    os_unfair_lock_lock(&_lock);
    S3ISPState st = _isp;
    os_unfair_lock_unlock(&_lock);

    if (st.isoRef <= 0.01f || st.durationRefMs <= 0.01f) return 1.0f;
    float r = (st.iso / st.isoRef) * (st.durationMs / st.durationRefMs);
    if (!isfinite(r) || r <= 0.0f) return 1.0f;
    return S3Clampf(r, 0.20f, 5.0f);
}

- (float)exposureEV {
    return log2f([self exposureRatio]);
}

- (S3ISPState)ispState {
    os_unfair_lock_lock(&_lock);
    S3ISPState st = _isp;
    os_unfair_lock_unlock(&_lock);
    return st;
}

@end

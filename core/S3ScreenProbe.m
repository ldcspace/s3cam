//
//  S3ScreenProbe.m
//

#import "S3ScreenProbe.h"
#import "S3Config.h"
#import "S3IPC.h"
#import <os/lock.h>
#import <mach/mach_time.h>

#define S3_RING_CAP 2048u          // 2048 帧 ≈ 34s @60Hz，远超任何延迟窗口
#define S3_SCAN_EVERY 4            // CADisplayLink 每 4 拍做一次全树扫描（~15Hz）
#define S3_MAX_DEPTH 14

#pragma mark - CGColor 拆解

/// 把任意 CGColor 拆成 sRGB 编码值 0..1。返回 NO 表示拿不到分量（图案色/渐进色等）。
static BOOL S3ColorComponents(CGColorRef cg, float *r, float *g, float *b, float *a) {
    if (!cg) return NO;
    size_t n = CGColorGetNumberOfComponents(cg);
    const CGFloat *c = CGColorGetComponents(cg);
    if (!c || n == 0) return NO;
    if (n == 4) { *r = (float)c[0]; *g = (float)c[1]; *b = (float)c[2]; *a = (float)c[3]; return YES; }
    if (n == 2) { *r = *g = *b = (float)c[0]; *a = (float)c[1]; return YES; }
    if (n == 5) {
        float k = (float)c[3], al = (float)c[4];
        *r = (1.0f - (float)c[0]) * (1.0f - k);
        *g = (1.0f - (float)c[1]) * (1.0f - k);
        *b = (1.0f - (float)c[2]) * (1.0f - k);
        *a = al; return YES;
    }
    return NO;
}

@interface S3ScreenProbe () {
    os_unfair_lock  _lock;
    S3LightSample   _ring[S3_RING_CAP];
    uint32_t        _head;          // 下一个写入位置
    uint32_t        _count;         // 有效条数
    S3LightSample   _last;          // 最后一次有效样本（低置信时沿用）
    CADisplayLink  *_link;
    NSUInteger      _tick;
    float           _brightness;    // UIScreen.brightness 当前值
    float           _brightnessRef; // 会话基准亮度
    float           _torchLevel;    // 前置/后置补光灯强度（0..1）
    uint64_t        _lastTransitionTime;
    NSMutableArray *_transitions;
    CGSize          _screenSize;
    BOOL            _hasExternal;   // 帧缓冲通道是否在线
    uint64_t        _lastExternalTime;
    uint64_t        _lastExternalHost;  // 最近一次吃进的外来样本时刻
    uint64_t        _externalStamp;
    BOOL            _externalFresh;
}

- (void)_scanWindows;
- (void)_accumulate:(CALayer *)layer alpha:(float)parentAlpha depth:(int)depth
                  r:(float *)sr g:(float *)sg b:(float *)sb w:(float *)sw;
- (UIWindow *)_referenceWindow;
- (void)_pushSample:(S3LightSample)s confidence:(float)conf;
@end

@implementation S3ScreenProbe

+ (instancetype)shared {
    static S3ScreenProbe *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3ScreenProbe new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _minConfidence = 0.12f;
        _brightness = 1.0f;
        _brightnessRef = 1.0f;
        _transitions = [NSMutableArray array];
        _enabled = NO;
        _last = S3LightSampleZero();
    }
    return self;
}

#pragma mark - 生命周期

- (void)start {
    if (_link) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_brightness = (float)[UIScreen mainScreen].brightness;
        if (self->_brightness < 0.05f) self->_brightness = 0.05f;
        self->_brightnessRef = self->_brightness;

        self->_link = [CADisplayLink displayLinkWithTarget:self selector:@selector(_tick:)];
        // 高刷屏上把采样限制在 ~30Hz 即可，三色挑战的色阶持续 ≥150ms
        self->_link.preferredFrameRateRange =
            CAFrameRateRangeMake(24.0f, 30.0f, 30.0f);
        [self->_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        S3Log(@"probe started, brightness=%.2f", self->_brightness);
    });
}

- (void)stop {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_link invalidate];
        self->_link = nil;
    });
}

- (void)_tick:(CADisplayLink *)link {
    if (!self.enabled) return;
    _tick++;

    // 优先吃掉 SpringBoard 送来的帧缓冲样本（Metal/GL 打光时这是唯一真值）
    S3SharedLight ext;
    if (S3ShmRead(&ext) && ext.hostTime != 0 && ext.confidence > 0.05f) {
        uint64_t now = mach_absolute_time();
        if (now > ext.hostTime && (now - ext.hostTime) < 150ull * 1000000ull) {
            if (ext.hostTime != _lastExternalHost) {
                _lastExternalHost = ext.hostTime;
                _hasExternal = YES;
                _lastExternalTime = ext.hostTime;
                S3LightSample s;
                s.r = ext.r;
                s.g = ext.g;
                s.b = ext.b;
                s.brightness = ext.brightness;
                s.confidence = ext.confidence;
                s.hostTime = ext.hostTime;
                _externalFresh = YES;
                _externalStamp = ext.hostTime;
                [self _pushSample:s confidence:s.confidence];
            }
        }
    }
    if (_externalFresh && (mach_absolute_time() - _externalStamp) > 150ull * 1000000ull) {
        _externalFresh = NO;
    }

    // 帧缓冲通道健康时，图层扫描只做低频兜底
    BOOL externalFresh = _hasExternal &&
        (mach_absolute_time() - _lastExternalTime < 120ull * 1000000ull);
    NSUInteger period = externalFresh ? 15 : S3_SCAN_EVERY;
    if (_tick % period == 0) [self _scanWindows];
}

#pragma mark - 图层树采样

- (UIWindow *)_referenceWindow {
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *best = nil;
    CGFloat bestArea = 0;
    for (UIWindow *w in app.windows) {
        if (w.hidden || w.alpha < 0.01) continue;
        CGFloat a = w.bounds.size.width * w.bounds.size.height;
        if (a > bestArea) { bestArea = a; best = w; }
    }
    return best ?: app.windows.firstObject;
}

- (void)_scanWindows {
    UIWindow *w = [self _referenceWindow];
    if (!w) return;
    _screenSize = w.bounds.size;

    float sr = 0, sg = 0, sb = 0, sw = 0;
    [self _accumulate:w.layer alpha:1.0f depth:0
                    r:&sr g:&sg b:&sb w:&sw];

    // sw 的物理含义：屏幕被“有确定颜色”的图层覆盖的等效面积比例
    float confidence = S3Clampf(sw, 0.0f, 1.0f);
    if (sw < 0.02f) {
        // 完全没有可读颜色层（Metal/图片打光），把置信度打到 0，由帧缓冲通道接管
        [self _pushSample:S3LightSampleZero() confidence:0.0f];
        return;
    }
    if (_externalFresh) return;   // 外来真值优先，别用图层推断去污染它
    float inv = 1.0f / sw;
    float br = _brightnessRef > 0.01f ? (_brightness / _brightnessRef) : 1.0f;
    S3LightSample s;
    s.r = sr * inv * br;
    s.g = sg * inv * br;
    s.b = sb * inv * br;
    s.brightness = _brightness;
    s.confidence = confidence;
    s.hostTime = mach_absolute_time();
    [self _pushSample:s confidence:confidence];
}

- (void)_accumulate:(CALayer *)layer alpha:(float)parentAlpha depth:(int)depth
                  r:(float *)sr g:(float *)sg b:(float *)sb w:(float *)sw {
    if (!layer || layer.hidden || depth > S3_MAX_DEPTH) return;
    float op = (float)layer.opacity;
    if (op <= 0.01f) return;
    float eff = parentAlpha * op;
    if (eff <= 0.01f) return;

    CALayer *p = [layer presentationLayer];
    if (!p) p = layer;

    // 覆盖面积（相对 root layer）
    CGRect b = p.bounds;
    if (!CGRectIsEmpty(b)) {
        CGRect abs = [p convertRect:b toLayer:nil];
        CGFloat area = fabs(abs.size.width * abs.size.height);
        CGFloat total = _screenSize.width * _screenSize.height;
        float cov = total > 1.0f ? (float)(area / total) : 0.0f;

        if (cov > 0.02f) {
            float cr, cg, cb, ca;
            BOOL got = S3ColorComponents((__bridge CGColorRef)p.backgroundColor, &cr, &cg, &cb, &ca);

            // 渐变层：取中点色（活体 SDK 做软过渡常用 CAGradientLayer）
            if (!got && [p isKindOfClass:[CAGradientLayer class]]) {
                NSArray *colors = ((CAGradientLayer *)p).colors;
                if (colors.count) {
                    CGColorRef mid = (__bridge CGColorRef)colors[colors.count / 2];
                    got = S3ColorComponents(mid, &cr, &cg, &cb, &ca);
                }
            }

            if (got && ca > 0.02f) {
                float weight = cov * ca * eff;
                *sr += S3SRGBToLinear(S3Clampf(cr, 0.0f, 1.0f)) * weight;
                *sg += S3SRGBToLinear(S3Clampf(cg, 0.0f, 1.0f)) * weight;
                *sb += S3SRGBToLinear(S3Clampf(cb, 0.0f, 1.0f)) * weight;
                *sw += weight;
            }
        }
    }

    NSArray *subs = p.sublayers;
    if (subs.count) {
        for (CALayer *s in subs) {
            [self _accumulate:s alpha:eff depth:depth + 1
                            r:sr g:sg b:sb w:sw];
        }
    }
}

- (void)noteLayerColorChanged:(CALayer *)layer {
    if (!self.enabled || !layer) return;
    // 只有“大图层”才值得立刻重扫，否则会被海量小 UI 元素打爆
    CGRect abs = [layer convertRect:layer.bounds toLayer:nil];
    CGFloat total = _screenSize.width * _screenSize.height;
    if (total < 1.0f) return;
    CGFloat cov = fabs(abs.size.width * abs.size.height) / total;
    if (cov < 0.25) return;
    [self _scanWindows];
}

- (void)noteScreenBrightness:(float)b {
    _brightness = b < 0.02f ? 0.02f : b;
}

- (void)noteTorchLevel:(float)level {
    _torchLevel = S3Clampf(level, 0.0f, 1.0f);
}

- (float)torchLevel { return _torchLevel; }

#pragma mark - 环形缓冲

- (void)_pushSample:(S3LightSample)s confidence:(float)conf {
    os_unfair_lock_lock(&_lock);

    // 低置信且已有历史时，沿用上一次有效值，避免渲染器在彩色↔黑色之间来回跳
    if (conf < _minConfidence && _last.confidence >= _minConfidence && _last.hostTime != 0) {
        S3LightSample hold = _last;
        hold.hostTime = s.hostTime;
        hold.confidence = _last.confidence * 0.9f;   // 缓慢衰减，提醒上层这是推断值
        s = hold;
    } else if (conf >= _minConfidence) {
        _last = s;
    } else {
        return;
    }

    // 跳变检测（供复盘挑战时序用）
    float dLum = fabsf(S3Luma(s.r, s.g, s.b) - S3Luma(_last.r, _last.g, _last.b));
    float dChroma = fabsf(s.r - _last.r) + fabsf(s.g - _last.g) + fabsf(s.b - _last.b);
    if ((dLum > 0.06f || dChroma > 0.10f) && _last.hostTime != 0) {
        uint64_t now = s.hostTime;
        double heldMs = (double)(now - _lastTransitionTime) / 1e6;
        if (heldMs > 40.0) {
            [_transitions addObject:@{
                @"t": @(now),
                @"ms": @(heldMs),
                @"rgb": @[@(s.r), @(s.g), @(s.b)],
                @"conf": @(s.confidence)
            }];
            if (_transitions.count > 32) [_transitions removeObjectAtIndex:0];
            _lastTransitionTime = now;
        }
    }

    _ring[_head] = s;
    _head = (_head + 1) % S3_RING_CAP;
    if (_count < S3_RING_CAP) _count++;

    os_unfair_lock_unlock(&_lock);
}

- (S3LightSample)currentSample {
    os_unfair_lock_lock(&_lock);
    S3LightSample s = _count ? _ring[(_head + S3_RING_CAP - 1) % S3_RING_CAP] : S3LightSampleZero();
    os_unfair_lock_unlock(&_lock);
    return s;
}

- (S3LightSample)averageFrom:(uint64_t)t0 to:(uint64_t)t1 {
    if (t1 <= t0) return [self currentSample];

    S3LightSample acc = S3LightSampleZero();
    double wsum = 0.0;
    double brSum = 0.0;
    float confSum = 0.0f;

    os_unfair_lock_lock(&_lock);
    uint32_t n = _count;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t idx = (_head + S3_RING_CAP - 1 - i) % S3_RING_CAP;
        S3LightSample s = _ring[idx];
        if (s.hostTime > t1) continue;                 // 未来样本，跳过
        uint64_t end = s.hostTime;
        uint64_t begin = (i + 1 < n) ? _ring[(_head + S3_RING_CAP - 2 - i) % S3_RING_CAP].hostTime : end;
        if (end < t0) break;                            // 已经早于窗口，停止

        // 样本代表的区间 [begin, end]，与窗口 [t0,t1] 求交，按重叠时长加权
        uint64_t lo = begin > t0 ? begin : t0;
        uint64_t hi = end < t1 ? end : t1;
        if (hi <= lo) continue;
        double w = (double)(hi - lo);
        acc.r += s.r * (float)w;
        acc.g += s.g * (float)w;
        acc.b += s.b * (float)w;
        brSum += s.brightness * w;
        confSum += s.confidence * (float)w;
        wsum += w;
    }
    os_unfair_lock_unlock(&_lock);

    if (wsum < 1.0) return [self currentSample];
    float inv = (float)(1.0 / wsum);
    acc.r *= inv; acc.g *= inv; acc.b *= inv;
    acc.brightness = (float)(brSum / wsum);
    acc.confidence = confSum * inv;
    acc.hostTime = t1;
    return acc;
}

#pragma mark - 外部（帧缓冲）样本

- (void)ingestExternalSample:(S3LightSample)s {
    _hasExternal = YES;
    _lastExternalTime = s.hostTime;
    [self _pushSample:s confidence:s.confidence];
}

- (NSArray<NSDictionary *> *)recentTransitions {
    os_unfair_lock_lock(&_lock);
    NSArray *copy = [_transitions copy];
    os_unfair_lock_unlock(&_lock);
    return copy;
}

- (S3FBStatus)framebufferStatus {
    if (!_hasExternal) return S3FBStatusOff;
    uint64_t now = mach_absolute_time();
    if (_lastExternalTime == 0) return S3FBStatusWaiting;
    double ms = (double)(now - _lastExternalTime) / 1e6;
    if (ms > 500.0) return S3FBStatusStale;
    return S3FBStatusLive;
}

@end

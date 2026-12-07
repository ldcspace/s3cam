//
//  S3Types.h — 三色相机公共类型
//
//  平台：jailbroken iOS 15.0+ (rootless / roothide)
//  作者：lead
//
//  设计原则：
//  1) 所有“光”的量一律用线性光值（linear），绝不在 sRGB 编码值上做物理运算。
//  2) 时间一律用 host clock（mach_absolute_time / CACurrentMediaTime 同源），
//     与 CMSampleBuffer 的 PTS 可直接换算，避免 CMTime timescale 带来的相位误差。
//

#ifndef S3Types_h
#define S3Types_h

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

#pragma mark - 日志

/// 统一日志前缀。用 log stream --predicate 'eventMessage CONTAINS "[S3Cam]"' 抓取。
#define S3Log(fmt, ...) \
    do { if (__builtin_expect(s3_log_enabled(), 0)) NSLog(@"[S3Cam] " fmt, ##__VA_ARGS__); } while (0)

/// 定义在各自的 tweak 入口；读 plist 的 Verbose 字段
#ifdef __cplusplus
extern "C" {
#endif
FOUNDATION_EXPORT BOOL s3_log_enabled(void);
#ifdef __cplusplus
}
#endif

#pragma mark - 线性化

/// sRGB 编码值 (0..1) -> 线性光 (0..1)
static inline float S3SRGBToLinear(float c) {
    if (c <= 0.04045f) return c / 12.92f;
    return powf((c + 0.055f) / 1.055f, 2.4f);
}

/// 线性光 -> sRGB 编码值
static inline float S3LinearToSRGB(float c) {
    if (c <= 0.0031308f) return c * 12.92f;
    return 1.055f * powf(c, 1.0f / 2.4f) - 0.055f;
}

static inline float S3Clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

#pragma mark - 光谱采样

/// 一次屏幕光照采样。r/g/b 为线性光值 × 屏幕亮度后的“相对出射强度”。
typedef struct {
    float r;
    float g;
    float b;
    float brightness;   // UIScreen.brightness 0..1
    float confidence;   // 0..1，采样可信度（图层被遮挡/半透明时降低）
    uint64_t hostTime;  // 采样时刻
} S3LightSample;

static inline S3LightSample S3LightSampleZero(void) {
    S3LightSample s = { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0 };
    return s;
}

/// Rec.709 亮度
static inline float S3Luma(float r, float g, float b) {
    return 0.2126f * r + 0.7152f * g + 0.0722f * b;
}

/// 色度（去掉亮度分量后归一化），这是 RGB 活体检测真正比对的东西
static inline void S3Chroma(float r, float g, float b, float *cr, float *cg, float *cb) {
    float sum = r + g + b;
    if (sum < 1e-6f) { *cr = *cg = *cb = 0.0f; return; }
    *cr = r / sum; *cg = g / sum; *cb = b / sum;
}

#pragma mark - 相机 ISP 状态

/// 我们从 AVCaptureDevice 偷到的 ISP 状态，用于模拟“屏幕光被相机处理之后”的样子
typedef struct {
    float awbR, awbG, awbB;      // 设备白平衡增益（已归一化到 G=1）
    float awbRRef, awbGRef, awbBRef; // 进入本次会话时的基准增益
    float iso;                   // 当前 ISO
    float isoRef;                // 基准 ISO（会话开始时）
    float durationMs;            // 曝光时长
    float durationRefMs;         // 基准曝光时长
    float exposureBias;          // exposureTargetBias
    BOOL  valid;
} S3ISPState;

static inline S3ISPState S3ISPStateInit(void) {
    S3ISPState s;
    memset(&s, 0, sizeof(s));
    s.awbR = s.awbG = s.awbB = 1.0f;
    s.awbRRef = s.awbGRef = s.awbBRef = 1.0f;
    s.iso = s.isoRef = 100.0f;
    s.durationMs = s.durationRefMs = 16.6667f;
    s.valid = NO;
    return s;
}

#pragma mark - 渲染参数

typedef struct {
    float gain;          // 光强增益 β
    float falloff;       // 面光源近场衰减强度（越大边缘越暗）
    float specular;      // 镜面高光强度
    float skinBias;      // 肤色 mask 权重
    float noise;         // 传感器噪声增量
    float awbFollow;     // 0..1，跟随 ISP 白平衡漂移的程度
    float exposureFollow;// 0..1，跟随曝光变化的程度
} S3RenderParams;

static inline S3RenderParams S3RenderParamsDefault(void) {
    S3RenderParams p;
    p.gain = 0.55f;
    p.falloff = 1.35f;
    p.specular = 0.22f;
    p.skinBias = 0.75f;
    p.noise = 0.012f;
    p.awbFollow = 1.0f;
    p.exposureFollow = 1.0f;
    return p;
}

#endif /* S3Types_h */

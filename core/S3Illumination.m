//
//  S3Illumination.m
//
//  iOS 15 / A10 上的性能要点：
//    · mask 是低频信号（径向衰减 + 肤色区域），降到 1/4 分辨率算再升回来，
//      视觉上无差异，像素开销省 16 倍。这是 iPhone 7 能稳住 30fps 的关键。
//    · mask 只在 maskID 变化时重算（人脸不逐帧剧变），光色每帧都更新。
//    · Lite 档完全不进 CIKernel，只做一次 CIColorMatrix 或直接直通。
//

#import "S3Illumination.h"
#import <os/lock.h>

static NSString *const kS3SkinKernelSrc =
    @"kernel vec4 s3Skin(__sample s)\n"
    @"{\n"
    @"    float r = s.r, g = s.g, b = s.b;\n"
    @"    float y  = 0.299 * r + 0.587 * g + 0.114 * b;\n"
    @"    float cb = -0.168736 * r - 0.331264 * g + 0.5 * b + 0.5;\n"
    @"    float cr =  0.500000 * r - 0.418688 * g - 0.081312 * b + 0.5;\n"
    @"    float m = 0.0;\n"
    @"    if (y > 0.12 && y < 0.985) {\n"
    @"        float w1 = smoothstep(0.235, 0.300, cb) * (1.0 - smoothstep(0.470, 0.545, cb));\n"
    @"        float w2 = smoothstep(0.500, 0.560, cr) * (1.0 - smoothstep(0.700, 0.780, cr));\n"
    @"        m = w1 * w2;\n"
    @"    }\n"
    @"    m = clamp(m * 1.5, 0.0, 1.0);\n"
    @"    return vec4(m, m, m, m);\n"
    @"}\n";

static NSString *const kS3LightKernelSrc =
    @"kernel vec4 s3Light(__sample src, __sample mask, vec4 lc, float spec, float noiseAmt)\n"
    @"{\n"
    @"    float a  = clamp(mask.a, 0.0, 1.0);\n"
    @"    float hi = a * a * a * spec;\n"
    @"    vec3  add = lc.rgb * (a + hi);\n"
    @"    vec3  o   = src.rgb * (1.0 + add);\n"
    @"    float n   = fract(sin(dot(src.rgb, vec3(12.9898, 78.233, 37.719))) * 43758.5453);\n"
    @"    o += vec3((n - 0.5) * noiseAmt * (0.25 + a));\n"
    @"    return vec4(clamp(o, 0.0, 1.0), src.a);\n"
    @"}\n";

@interface S3Illumination () {
    CIContext     *_ctx;
    CIColorKernel *_skinK;
    CIColorKernel *_lightK;

    // mask 缓存
    os_unfair_lock _maskLock;
    CIImage       *_maskCache;
    NSUInteger     _maskCacheID;
    CGRect         _maskCacheFace;
    CGSize         _maskCacheSize;
    int            _maskCacheScale;
}

- (CIImage *)_maskFor:(CIImage *)src
                light:(S3LightSample)light
              faceBox:(CGRect)faceBox
               params:(S3RenderParams)params
              profile:(S3TierProfile)profile
               extent:(CGRect)ext
               maskID:(NSUInteger)maskID;

- (CIImage *)_applyJitter:(CIImage *)img extent:(CGRect)ext jitter:(CGPoint)j;
@end

@implementation S3Illumination

+ (instancetype)shared {
    static S3Illumination *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3Illumination new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _ctx = [CIContext contextWithOptions:@{
            kCIContextWorkingColorSpace: [NSNull null],
            kCIContextOutputColorSpace:  [NSNull null],
            kCIContextUseSoftwareRenderer: @NO
        }];
        _maskLock = OS_UNFAIR_LOCK_INIT;
        _maskCacheID = (NSUInteger)-1;

        _skinK  = [CIColorKernel kernelWithString:kS3SkinKernelSrc];
        _lightK = [CIColorKernel kernelWithString:kS3LightKernelSrc];
        if (!_skinK || !_lightK) {
            NSLog(@"[S3Cam] CIKernel compile failed (skin=%d light=%d)",
                  _skinK != nil, _lightK != nil);
        }
    }
    return self;
}

- (CIContext *)context { return _ctx; }

- (void)invalidateCaches {
    os_unfair_lock_lock(&_maskLock);
    _maskCache = nil;
    _maskCacheID = (NSUInteger)-1;
    os_unfair_lock_unlock(&_maskLock);
}

#pragma mark - 主合成

- (CIImage *)render:(CIImage *)src
              light:(S3LightSample)light
            faceBox:(CGRect)faceBox
             params:(S3RenderParams)params
            profile:(S3TierProfile)profile
                awbR:(float)awbR awbG:(float)awbG awbB:(float)awbB
           exposure:(float)exposure
             maskID:(NSUInteger)maskID
             jitter:(CGPoint)jitter {

    CGRect ext = src.extent;
    if (CGRectIsEmpty(ext) || CGRectIsInfinite(ext)) return src;

    CGFloat W = ext.size.width; (void)W;

    // ---------- 0. 线性化（只在真的要动光的时候做）----------
    BOOL needGlobal = profile.awbDrift || profile.exposureFollow;
    BOOL needLight  = profile.illumination && _lightK != nil &&
                      (light.r + light.g + light.b) * params.gain > 0.004f;

    if (!needGlobal && !needLight) {
        return [self _applyJitter:src extent:ext jitter:(profile.jitter ? jitter : CGPointZero)];
    }

    CIImage *lin = [src imageByApplyingFilter:@"CISRGBToneCurveToLinear"];
    lin = [lin imageByCroppingToRect:ext];

    // ---------- 1. 全局增益：AWB 漂移 + 曝光跟随 ----------
    float eF = 1.0f;
    if (profile.exposureFollow && exposure > 0.01f) {
        eF = 1.0f + (exposure - 1.0f) * params.exposureFollow;
    }
    float aF = profile.awbDrift ? params.awbFollow : 0.0f;
    float mR = (1.0f + (awbR - 1.0f) * aF) * eF;
    float mG = awbG * eF;
    float mB = (1.0f + (awbB - 1.0f) * aF) * eF;

    CIImage *out;
    if (fabsf(mR - 1.0f) > 0.002f || fabsf(mG - 1.0f) > 0.002f || fabsf(mB - 1.0f) > 0.002f) {
        out = [lin imageByApplyingFilter:@"CIColorMatrix"
                     withInputParameters:@{
            @"inputRVector": [CIVector vectorWithX:mR Y:0 Z:0 W:0],
            @"inputGVector": [CIVector vectorWithX:0 Y:mG Z:0 W:0],
            @"inputBVector": [CIVector vectorWithX:0 Y:0 Z:mB W:0],
            @"inputAVector": [CIVector vectorWithX:0 Y:0 Z:0 W:1],
            @"inputBiasVector": [CIVector vectorWithX:0 Y:0 Z:0 W:0]
        }];
        out = [out imageByCroppingToRect:ext];
    } else {
        out = lin;
    }

    // ---------- 2. 光增量 ----------
    if (needLight) {
        CIImage *mask = [self _maskFor:src
                                 light:light
                               faceBox:faceBox
                                params:params
                               profile:profile
                                extent:ext
                                maskID:maskID];

        if (mask) {
            float lr = light.r * params.gain;
            float lg = light.g * params.gain;
            float lb = light.b * params.gain;
            float spec = profile.specular ? MAX(params.specular, 0.0f) : 0.0f;
            float noise = profile.noise ? MAX(params.noise, 0.0f) : 0.0f;

            @try {
                CIImage *lit = [_lightK applyWithExtent:ext
                                             arguments:@[ out,
                                                          mask,
                                                          [CIVector vectorWithX:lr Y:lg Z:lb W:1.0],
                                                          @(spec),
                                                          @(noise) ]];
                if (lit) out = lit;
            } @catch (NSException *e) {
                NSLog(@"[S3Cam] light kernel threw: %@", e.reason);
            }
            out = [out imageByCroppingToRect:ext];
        }
    }

    // ---------- 3. 回 sRGB + 抖动 ----------
    out = [out imageByApplyingFilter:@"CILinearToSRGBToneCurve"];
    out = [out imageByCroppingToRect:ext];
    return [self _applyJitter:out extent:ext
                       jitter:(profile.jitter ? jitter : CGPointZero)];
}

#pragma mark - mask（带缓存 + 降采样）

- (CIImage *)_maskFor:(CIImage *)src
                light:(S3LightSample)light
              faceBox:(CGRect)faceBox
               params:(S3RenderParams)params
              profile:(S3TierProfile)profile
               extent:(CGRect)ext
               maskID:(NSUInteger)maskID {

    (void)light;   // 光色已烘进 kernel 的 lc 参数，mask 与颜色无关
    CGSize sz = ext.size;
    int ds = MAX(1, profile.maskDownscale);

    // 命中缓存：maskID 没变、尺寸没变、人脸框漂移小于 2%
    os_unfair_lock_lock(&_maskLock);
    BOOL hit = (_maskCache != nil) &&
               (_maskCacheID == maskID) &&
               CGSizeEqualToSize(_maskCacheSize, sz) &&
               (_maskCacheScale == ds);
    if (hit) {
        CGFloat dx = fabs(_maskCacheFace.origin.x - faceBox.origin.x);
        CGFloat dy = fabs(_maskCacheFace.origin.y - faceBox.origin.y);
        if (dx > 0.02 || dy > 0.02) hit = NO;
    }
    if (hit) {
        CIImage *cached = _maskCache;
        os_unfair_lock_unlock(&_maskLock);
        return cached;
    }
    os_unfair_lock_unlock(&_maskLock);

    // ---- 在降采样坐标系里生成 ----
    CGFloat w = MAX(1.0, floor(sz.width  / ds));
    CGFloat h = MAX(1.0, floor(sz.height / ds));
    CGRect sExt = CGRectMake(0, 0, w, h);

    CGFloat cx, cy, R;
    if (!CGRectIsNull(faceBox) && faceBox.size.width > 0.02) {
        cx = CGRectGetMidX(faceBox) * sz.width  / ds;
        cy = CGRectGetMidY(faceBox) * sz.height / ds;
        R  = MAX(CGRectGetWidth(faceBox) * sz.width,
                 CGRectGetHeight(faceBox) * sz.height) * 0.98 / ds;
    } else {
        cx = w * 0.5;
        cy = h * 0.52;
        R  = MAX(w, h) * 0.55;
    }
    if (R < 4.0) R = 4.0;

    CGFloat r0 = R * 0.12;
    CGFloat r1 = R * (1.02 / MAX(params.falloff, 0.3));

    CIFilter *grad = [CIFilter filterWithName:@"CIRadialGradient"];
    [grad setValue:[CIVector vectorWithX:cx Y:cy] forKey:@"inputCenter"];
    [grad setValue:@(r0) forKey:@"inputRadius0"];
    [grad setValue:@(r1) forKey:@"inputRadius1"];
    [grad setValue:[CIColor colorWithRed:1 green:1 blue:1 alpha:1] forKey:@"inputColor0"];
    [grad setValue:[CIColor colorWithRed:1 green:1 blue:1 alpha:0] forKey:@"inputColor1"];
    CIImage *mask = [[grad outputImage] imageByCroppingToRect:sExt];

    // 肤色约束：同样在降采样图上算
    if (profile.skinMask && params.skinBias > 0.01f && _skinK) {
        CIImage *small = src;
        if (ds > 1) {
            small = [src imageByApplyingFilter:@"CILanczosScaleTransform"
                            withInputParameters:@{
                @"inputScale": @(1.0 / (CGFloat)ds),
                @"inputAspectRatio": @(1.0)
            }];
            small = [small imageByCroppingToRect:sExt];
        }

        @try {
            CIImage *skin = [_skinK applyWithExtent:sExt arguments:@[ small ]];
            if (skin) {
                skin = [skin imageByApplyingFilter:@"CIColorMatrix"
                               withInputParameters:@{
                    @"inputRVector": [CIVector vectorWithX:params.skinBias Y:0 Z:0 W:0],
                    @"inputGVector": [CIVector vectorWithX:0 Y:params.skinBias Z:0 W:0],
                    @"inputBVector": [CIVector vectorWithX:0 Y:0 Z:params.skinBias W:0],
                    @"inputAVector": [CIVector vectorWithX:0 Y:0 Z:0 W:1]
                }];
                mask = [skin imageByApplyingFilter:@"CIMaximumCompositing"
                               withInputParameters:@{ @"inputBackgroundImage": mask }];
            }
        } @catch (NSException *e) {
            NSLog(@"[S3Cam] skin kernel threw: %@", e.reason);
        }
    }

    // 小半径模糊去锯齿（换算到降采样尺度）
    CGFloat blur = MAX(1.0, R * 0.03);
    mask = [mask imageByApplyingFilter:@"CIGaussianBlur"
                   withInputParameters:@{ @"inputRadius": @(blur) }];
    mask = [mask imageByCroppingToRect:sExt];

    // ---- 升回全分辨率 ----
    if (ds > 1) {
        CGAffineTransform t = CGAffineTransformMakeScale(ds, ds);
        mask = [[mask imageByApplyingTransform:t] imageByCroppingToRect:ext];
    }

    os_unfair_lock_lock(&_maskLock);
    _maskCache = mask;
    _maskCacheID = maskID;
    _maskCacheFace = faceBox;
    _maskCacheSize = sz;
    _maskCacheScale = ds;
    os_unfair_lock_unlock(&_maskLock);

    return mask;
}

#pragma mark - 亚像素抖动

/// 纯静态视频是"绝对静止"的，运动/噪声分析一眼就能看出来。
/// 放大 1.5% 再亚像素平移，既不露边，又让每帧的采样点都不同。
- (CIImage *)_applyJitter:(CIImage *)img extent:(CGRect)ext jitter:(CGPoint)j {
    if (fabs(j.x) < 0.001 && fabs(j.y) < 0.001) return img;

    CGFloat s = 1.015;
    CGAffineTransform t = CGAffineTransformIdentity;
    t = CGAffineTransformTranslate(t, ext.size.width * 0.5, ext.size.height * 0.5);
    t = CGAffineTransformScale(t, s, s);
    t = CGAffineTransformTranslate(t, -ext.size.width * 0.5, -ext.size.height * 0.5);
    t = CGAffineTransformTranslate(t, j.x, j.y);

    CIImage *moved = [img imageByApplyingTransform:t];
    return [moved imageByCroppingToRect:ext];
}

@end

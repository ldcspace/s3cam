//
//  S3Pipeline.h — 一帧的完整编排（iPhone 7 / iOS 15 主路径）
//
//  职责边界：
//    Input   → S3ScreenProbe / S3FramebufferProbe / ISP hook   （数据进来）
//    Model   → S3Photometry / S3FaceMask                       （变成语义）
//    Render  → S3Illumination                                  （变成图像）
//    Output  → S3FrameSource + 本类的 CMSampleBuffer 组装       （交还给 App）
//
//  本类只做三件事：
//    1) 按固定顺序把上面四层串起来，保证每帧的处理路径可预测；
//    2) 实测每帧耗时，超预算自动降档，闲下来再往回升；
//    3) 所有降级都留日志，出问题能一眼看出当时跑的是哪一档。
//
//  为什么必须有自适应：iPhone 7 的 GPU 是 PowerVR GT7600 Plus，
//  1280×720 全帧跑两个 CIKernel 大约 8~14ms。App 自己还要渲染取景，
//  一旦我们稳定吃满 15ms，30fps 就直接掉成 20fps —— 掉帧本身就是个破绽。
//  宁可降档把光照做粗一点，也不能让帧率抖。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import "S3Types.h"
#import "S3Capability.h"

typedef struct {
    double   lastMs;
    double   avgMs;        // 滑动窗口平均
    double   p95Ms;
    NSUInteger frames;
    NSUInteger degrades;
    NSUInteger upgrades;
    NSUInteger failures;   // 组装失败次数
    NSUInteger fallbacks;  // 降级到直通的次数
    NSInteger  tier;
} S3PipelineStats;

@interface S3Pipeline : NSObject

+ (instancetype)shared;

/// 当前档位与行为矩阵
@property (nonatomic, assign, readonly) S3PerfTier tier;
@property (nonatomic, assign, readonly) S3TierProfile profile;

/// 每帧预算（毫秒）。默认取 S3Capability.frameBudgetMs，面板可覆盖。
@property (nonatomic, assign) double budgetMs;

/// 是否允许自动升降档（调试时可关掉，钉死在某一档）
@property (nonatomic, assign) BOOL autoAdapt;

/// 手动钉档（会同时关掉 autoAdapt）
- (void)pinTier:(S3PerfTier)tier;
- (void)resetAdaptation;

/// 主入口：给模板帧，还一个替换帧。失败返回 NULL（调用方应直通原帧）。
- (CMSampleBufferRef)copyFrameForTemplate:(CMSampleBufferRef)tmpl
                                  faceBox:(CGRect)faceBox
                                   device:(AVCaptureDevice *)device
                        CF_RETURNS_RETAINED;

- (S3PipelineStats)stats;

@end

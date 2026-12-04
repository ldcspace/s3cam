//
//  S3Pipeline.h — 一帧的完整编排（mediaserverd 路径）
//
//  注入点换成 BWNodeOutput 之后，处理方式跟着变：
//  不再"造一个新 CMSampleBuffer 交回去"，而是**直接覆盖采集帧的 pixel buffer**。
//  这样下游拿到的东西在身份上（地址、format、timestamps、attachments）跟原来一模一样，
//  不需要重建 sample buffer，也就没有 420f 渲染、format description 重建、PTS 对齐那一堆坑。
//
//  职责边界：
//    Input   → S3LightFeed（跨进程光信号）/ S3Metadata（ISP）/ 共享内存
//    Model   → S3Photometry / S3FaceMask
//    Render  → S3Illumination
//    Output  → 本类：几何变换 + 渲染进原 buffer
//
//  自适应降档仍然保留：A10 的 GPU 只有 11ms 预算，掉帧本身就是破绽。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import "S3Types.h"
#import "S3Capability.h"

typedef struct {
    double   lastMs;
    double   avgMs;
    double   p95Ms;
    NSUInteger frames;
    NSUInteger skipped;      // 格式不支持 / 不可写
    NSUInteger degrades;
    NSUInteger upgrades;
    NSUInteger failures;
    NSInteger  tier;
} S3PipelineStats;

@interface S3Pipeline : NSObject

+ (instancetype)shared;

@property (nonatomic, assign, readonly) S3PerfTier tier;
@property (nonatomic, assign, readonly) S3TierProfile profile;

@property (nonatomic, assign) double budgetMs;
@property (nonatomic, assign) BOOL autoAdapt;

- (void)pinTier:(S3PerfTier)tier;
- (void)resetAdaptation;

/// 主入口：直接在采集帧的 pixel buffer 上覆盖。
/// 返回 YES 表示这一帧被改过；NO 表示跳过（调用方照常转发原帧即可）。
- (BOOL)processFrameInPlace:(CMSampleBufferRef)tmpl faceBox:(CGRect)faceBox;

- (S3PipelineStats)stats;

@end

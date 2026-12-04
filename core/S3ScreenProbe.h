//
//  S3ScreenProbe.h — 屏幕光采样器（SpringBoard 侧）
//
//  这是三色应答的第一环：App 用整块屏幕当光源，依次打白/红/绿/蓝，
//  我们再统计人脸区域的响应。要让注入的画面"响应"，首先得知道屏幕此刻在打什么光。
//
//  采样方式不是"取某个 layer 的颜色"，而是把整棵图层树按 面积×alpha 加权平均 ——
//  物理上等价于"屏幕这块面光源对人脸的积分照度"，比取单层准得多。
//
//  两个必须注意的点：
//    · 动画中要读 presentationLayer，modelLayer 已经是终值了
//    · Metal/GL 全屏刷色的图层 backgroundColor 是 nil，采不到，置信度会掉到 0
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "S3Types.h"

@interface S3ScreenProbe : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) BOOL enabled;

/// 采样置信度低于该值则沿用上一次有效值（默认 0.12）
@property (nonatomic, assign) float minConfidence;

- (void)start;
- (void)stop;

/// 最近一次采样
- (S3LightSample)currentSample;

/// 时间窗加权平均（模拟传感器曝光积分）。t0/t1 为 host clock。
- (S3LightSample)averageFrom:(uint64_t)t0 to:(uint64_t)t1;

/// 由 hook 调用：某个图层刚被改色。覆盖屏幕的大图层会立即触发一次采样。
- (void)noteLayerColorChanged:(CALayer *)layer;

/// 由 hook -[UIScreen setBrightness:] 调用
- (void)noteScreenBrightness:(float)b;

/// 由 hook -[AVCaptureDevice setTorchModeOnWithLevel:] 调用（补光类活体会用到）
- (void)noteTorchLevel:(float)level;
@property (nonatomic, readonly) float torchLevel;

/// 调试：最近几次跳变（颜色 + 持续时长），用于分析 App 的挑战时序
- (NSArray<NSDictionary *> *)recentTransitions;

@end

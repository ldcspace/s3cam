//
//  S3ScreenProbe.h — 屏幕光照采样器（三色应答的第一环）
//
//  为什么需要它：
//  RGB / 三色 / 炫彩活体检测的做法是——App 把整块屏幕当光源，依次打白/红/绿/蓝，
//  然后只裁人脸区域，统计 RGB 与 luma 的响应曲线，比对“合理的光照响应”。
//  虚拟相机吐的是预录视频，视频里的人脸不会因为屏幕变红而变红，于是第一次跳色就穿帮。
//  要修这个问题，第一步是让注入进程“知道屏幕上此刻在打什么颜色的光，什么时候打的”。
//
//  这里用两条互补通道：
//    1) 图层树采样（本文件）：把每个覆盖屏幕的着色图层按“面积×alpha”加权平均，
//       物理上等价于“整个屏幕这块面光源对人脸的积分照度”，比取单一图层更准。
//    2) 帧缓冲采样（S3FramebufferProbe，SpringBoard 侧）：Metal/GL 全屏打光时，
//       图层树里没有颜色，只能读真实帧缓冲。见该文件。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "S3Types.h"

@class S3ScreenProbe;

/// 帧缓冲通道的活/死状态。roothide 半越狱下 SpringBoard 注入不一定成功，
/// 这个状态决定上层是"等它起来"还是"直接走图层采样"。
typedef NS_ENUM(NSInteger, S3FBStatus) {
    S3FBStatusOff      = 0,   // 没启动
    S3FBStatusWaiting  = 1,   // 已启动，但一直没收到样本（SpringBoard 侧没跑起来）
    S3FBStatusLive     = 2,   // 正常收样本
    S3FBStatusStale    = 3,   // 曾经有，超过 500ms 没更新（SpringBoard 挂了/被挂起）
};

@interface S3ScreenProbe : NSObject

+ (instancetype)shared;

/// 采样开关（关闭时 currentSample 恒为 0）
@property (nonatomic, assign) BOOL enabled;

/// 采样置信度低于该值则沿用上一次有效值（默认 0.12）
@property (nonatomic, assign) float minConfidence;

/// 启动 / 停止 CADisplayLink 与后台扫描
- (void)start;
- (void)stop;

/// 最近一次采样
- (S3LightSample)currentSample;

/// 时间窗加权平均（模拟传感器曝光积分）。
/// t0/t1 为 host clock（mach_absolute_time 单位，即 ARM64 上的纳秒）。
- (S3LightSample)averageFrom:(uint64_t)t0 to:(uint64_t)t1;

/// 由 Tweak 的 hook 调用：某个图层刚被改色。覆盖屏幕的大图层会立即触发一次采样，
/// 让响应延迟不依赖 CADisplayLink 的 vsync 粒度。
- (void)noteLayerColorChanged:(CALayer *)layer;

/// 由 hook -[UIScreen setBrightness:] 调用
- (void)noteScreenBrightness:(float)b;

/// 由 hook -[AVCaptureDevice setTorchModeOnWithLevel:] 调用（补光类活体会用到）
- (void)noteTorchLevel:(float)level;
@property (nonatomic, readonly) float torchLevel;

/// 帧缓冲通道（SpringBoard）送来的样本，优先级高于图层采样
- (void)ingestExternalSample:(S3LightSample)s;

/// 调试：最近 8 次跳变（颜色 + 持续时长），用于分析 App 的挑战时序
- (NSArray<NSDictionary *> *)recentTransitions;

/// 帧缓冲通道状态（App 侧看跨进程是否真的通了）
@property (nonatomic, readonly) S3FBStatus framebufferStatus;

@end

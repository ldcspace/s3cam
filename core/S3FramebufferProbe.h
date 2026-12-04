//
//  S3FramebufferProbe.h — SpringBoard 侧帧缓冲采样（Metal/GL 全屏打光时的唯一可靠来源）
//
//  为什么还需要这条通道：
//  UIKit 打光的 SDK（绝大多数）在全屏 UIView/CAGradientLayer 上改色，组图层采样就够。
//  但高端 SDK 会用 CAMetalLayer 或 GLKView 直接用 shader 刷全屏颜色——这种图层
//  backgroundColor 是 nil，图层树里读不到任何颜色。此时只能读真实帧缓冲。
//
//  读法：IOMobileFramebuffer 私有框架（越狱环境 SpringBoard 有权限）拿到 display surface，
//  IOSurfaceLock 后 CPU 直读像素。采样不取平均，而是取"屏幕主色"——
//  把像素量化到 5bit/通道做直方图，取占比最高的 bin。
//  这样状态栏、预览窗口、iOS 状态图标都不会把颜色带偏。
//

#import <Foundation/Foundation.h>

@interface S3FramebufferProbe : NSObject
+ (instancetype)shared;

/// 返回 NO 表示私有 API 不可用（或不是 SpringBoard 进程），调用方应只依赖图层采样
- (BOOL)start;
- (void)stop;

@property (nonatomic, readonly) BOOL available;
@property (nonatomic, readonly) uint32_t frames;

@end

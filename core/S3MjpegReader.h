//
//  S3MjpegReader.h — MJPEG 视频读取（不依赖 VideoToolbox）
//
//  背景：这个设备上视频解码两条路都断了 ——
//    mediaserverd 里 AVAssetReader 一律 AVFoundationErrorDomain -11800
//    SpringBoard 里跑同样的解码会把 SpringBoard 带进 Safe Mode
//  而 ImageIO 在两个进程里都正常（照片路径从没失败过）。
//
//  所以换编码：MJPEG 的每一帧都是**完整独立的 JPEG**，不需要任何解码器，
//  ImageIO 逐帧解就行。PC 端一条 ffmpeg 命令就能转：
//
//    ffmpeg -i input.mp4 -c:v mjpeg -q:v 3 -an vcam.avi
//
//  好处是单文件：用户像拷普通视频一样拷进手机即可，
//  不用维护 720 张 jpg，也不用在手机上做任何解码。
//
//  实现上不解析 AVI 的 idx1，直接扫 JPEG 的 SOI/EOI 标记建偏移表 ——
//  MJPG 的帧边界就是 JPEG 边界，扫一遍拿全，24 秒素材约 1 秒建好索引。
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@interface S3MjpegReader : NSObject

+ (instancetype)shared;

/// 打开并建索引。返回 YES 表示至少扫到一帧。
- (BOOL)openPath:(NSString *)path;

- (void)close;

@property (nonatomic, readonly) NSUInteger frameCount;
@property (nonatomic, readonly) NSString *path;
@property (nonatomic, readonly) NSString *diagnostic;

/// 取第 index 帧（自动取模循环）。调用方负责 CGImageRelease。
- (CGImageRef)copyImageAtIndex:(NSUInteger)index CF_RETURNS_RETAINED;

@end

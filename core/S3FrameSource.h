//
//  S3FrameSource.h — 帧源 + 像素缓冲池（不含渲染，渲染在 S3Pipeline）
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>

@interface S3FrameSource : NSObject

+ (instancetype)shared;

@property (nonatomic, copy)   NSString *videoPath;
@property (nonatomic, copy)   NSString *streamURL;
@property (nonatomic, assign) BOOL loop;

/// 重新打开媒体（切视频 / 换流时调用）
- (void)reload;

/// 当前是否有可用源
- (BOOL)hasSource;

/// 取下一帧源图（调用方负责 CVPixelBufferRelease）
- (CVPixelBufferRef)copyNextPixelBuffer CF_RETURNS_RETAINED;

/// 从内部池里取一块目标格式的缓冲（调用方负责 CVPixelBufferRelease）
- (CVPixelBufferRef)dequeueBufferWidth:(size_t)w
                                height:(size_t)h
                                format:(OSType)fmt CF_RETURNS_RETAINED;

/// 源视频/流的分辨率（拿不到返回 CGSizeZero）
- (CGSize)sourceSize;

@end

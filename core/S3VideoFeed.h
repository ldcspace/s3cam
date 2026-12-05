//
//  S3VideoFeed.h — SpringBoard 侧视频解码器
//
//  把视频解码从 mediaserverd 里搬出来的那一半。
//  SpringBoard 有完整 AVFoundation 权限，这里循环解码，降采样到 640×480 BGRA，
//  投进共享内存。mediaserverd 侧只取最新一帧。
//

#import <Foundation/Foundation.h>

@interface S3VideoFeed : NSObject

+ (instancetype)shared;

/// 开始/切换素材。path 为空时停止。
- (void)startWithPath:(NSString *)path;
- (void)stop;

@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) NSString *diagnostic;
@property (nonatomic, readonly) uint64_t framesDelivered;

@end

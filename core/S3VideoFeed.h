//
//  S3VideoFeed.h — 视频 → JPEG 序列（SpringBoard 侧）
//
//  为什么不传实时帧：
//  mediaserverd 里 AVAssetReader 一律 -11800，视频解码在那进程里根本起不来。
//  而 ImageIO 在那个进程里是好的（照片路径就是它，一直正常）。
//
//  所以改成：在 SpringBoard 把视频一次性展开成 JPEG 序列落盘，
//  mediaserverd 侧只用 ImageIO 逐帧读文件。整条链路不碰 VideoToolbox。
//
//  代价是首次展开要几秒、占几十 MB 磁盘；换来的是确定性。
//

#import <Foundation/Foundation.h>

extern NSString *const S3FrameStoreDir;      // /tmp/VCamFrames

@interface S3VideoFeed : NSObject

+ (instancetype)shared;

/// 展开成 JPEG 序列。path 为空则清空。重复调用同一路径会直接复用已有序列。
- (void)prepareWithPath:(NSString *)path;
- (void)stop;

/// 序列是否可用（帧数 > 0）
@property (nonatomic, readonly) BOOL ready;
@property (nonatomic, readonly) NSUInteger frameCount;
@property (nonatomic, readonly) NSString *diagnostic;

@end

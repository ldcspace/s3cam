//
//  S3Metadata.h — 从 CMSampleBuffer attachments 里挖 ISP 状态
//
//  mediaserverd 里没有 AVCaptureDevice，拿不到 deviceWhiteBalanceGains / ISO / exposureDuration。
//  但采集链路的 sample buffer 通常带相机元数据，只是 key 名在不同 iOS 版本上不完全一样。
//  所以这里按名字模糊匹配，不钉死具体 key，取到什么算什么。
//
//  实测时把 Verbose 打开，第一帧会把所有 attachments 的 key 打出来，
//  照着日志就能确认这台机器上到底有哪些字段。
//

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>

@interface S3Metadata : NSObject

/// 尽力提取。返回 YES 表示至少命中一个字段；没命中的输出参数保持原值。
+ (BOOL)extractFrom:(CMSampleBufferRef)sb
                iso:(float *)iso
           duration:(float *)durationMs
               awbR:(float *)awbR
               awbB:(float *)awbB;

/// 把所有 attachment key/value 打出来（每进程只打一次，别每帧调）
+ (void)dump:(CMSampleBufferRef)sb;

@end

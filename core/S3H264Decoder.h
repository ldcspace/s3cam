//
//  S3H264Decoder.h — VTDecompressionSession 封装
//
//  为什么不用 AVAssetReader：
//  AVFoundation 的高层解码要过媒体服务 XPC，而我们 hook 在 mediaserverd 内部，
//  请求等于发给自己，init 直接返回 AVFoundationErrorDomain -11800。
//  VideoToolbox 的 VTDecompressionSession 是同一进程内的本地调用，可以工作 ——
//  商业版 VCam 走的正是这条（见 ../VCam-逆向报告/05-音视频管线.md）。
//
//  输入是 H.264 的 AVCC 样本（4 字节长度前缀的 NAL），输出是 CVPixelBuffer。
//

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

@class S3H264Decoder;

@protocol S3H264DecoderDelegate <NSObject>
- (void)decoder:(S3H264Decoder *)d didProduce:(CVPixelBufferRef)px pts:(CMTime)pts;
@end

@interface S3H264Decoder : NSObject

- (instancetype)initWithDelegate:(id<S3H264DecoderDelegate>)delegate;

/// 喂 SPS/PPS（每个参数是裸 NAL，不带起始码/长度前缀）。两者齐了才会建会话。
- (BOOL)setSPS:(NSData *)sps pps:(NSData *)pps;

/// 喂一个 AVCC 样本：每个 NAL 前 4 字节大端长度。返回 NO 表示会话还没准备好。
- (BOOL)decodeAVCC:(NSData *)avcc pts:(CMTime)pts;

- (void)flush;
- (void)close;

@property (nonatomic, readonly) BOOL ready;
@property (nonatomic, readonly) NSUInteger decodedFrames;
@property (nonatomic, readonly) NSUInteger decodeAttempts;
@property (nonatomic, readonly) NSUInteger decodeErrors;

@end

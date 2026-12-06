//
//  S3StreamReceiver.h — TCP:5000 收 MPEG-TS，解出 H.264 交给 VTDecompressionSession
//
//  这条路照商业版 VCam 的实测管线走（../VCam-逆向报告/05-音视频管线.md）：
//
//    PC (ffmpeg / OBS) ──TCP:5000──► TS demux ──► H.264 NAL ──► VT 解码
//
//  本地视频和 OBS 共用同一条管子，区别只在 PC 端：
//    OBS   设置输出 mpegts / libx264，指向 tcp://PHONE_IP:5000
//    ffmpeg  ffmpeg -re -i video.mp4 -c:v libx264 -tune zerolatency -f mpegts tcp://PHONE_IP:5000
//

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

@interface S3StreamReceiver : NSObject

+ (instancetype)shared;

- (void)start;
- (void)stop;

/// 取最新解码出来的帧（调用方不拥有，不要 release）。没有新帧返回 NULL。
- (CVPixelBufferRef)copyLatestFrame CF_RETURNS_RETAINED;

@property (nonatomic, readonly) BOOL listening;
@property (nonatomic, readonly) NSUInteger connections;
@property (nonatomic, readonly) NSUInteger frames;
@property (nonatomic, readonly) NSString *diagnostic;

/// 手机当前局域网地址，面板上显示给用户填到 OBS 里
+ (NSString *)localAddress;

@end

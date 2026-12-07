#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// SpringBoard-only: TCP Annex-B H.264 → VideoToolbox → CVPixelBuffer / CIImage.
// Assembles multi-slice access units before VT (single-NAL decode caused
// soft conceal frames + -12911 BadData pulses). Typical publish on the PC:
//   ffmpeg -i <source> -c:v copy -an -bsf:v h264_mp4toannexb -f h264 \
//     tcp://0.0.0.0:9000?listen=1
// Prefer -bf 0 -g 30. Phone URL: h264://<pc-ip>:9000

typedef void (^VCamH264FrameHandler)(CIImage *image);
typedef void (^VCamH264PixelBufferHandler)(CVPixelBufferRef pixelBuffer);

FOUNDATION_EXPORT BOOL VCamH264URLIsRawStream(NSURL * _Nullable url);
FOUNDATION_EXPORT void VCamH264TCPStart(NSURL *url, VCamH264FrameHandler handler);
FOUNDATION_EXPORT void VCamH264TCPStartPixelBuffer(NSURL *url, VCamH264PixelBufferHandler handler);
FOUNDATION_EXPORT void VCamH264TCPStop(void);
FOUNDATION_EXPORT BOOL VCamH264TCPIsActive(void);

NS_ASSUME_NONNULL_END

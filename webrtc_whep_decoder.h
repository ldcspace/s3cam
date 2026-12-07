#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// SpringBoard-only: MediaMTX WebRTC (WHEP) → libdatachannel (ICE/DTLS/SRTP +
// RFC 6184 H.264 depacketizer + RTCP PLI) → VideoToolbox (32BGRA CVPixelBuffer).
//
// Typical PC setup:
//   OBS (WHIP, H.264, bf=0, GOP=1s, 30fps) -> MediaMTX (:8889)
// Phone URL:
//   whep://<pc-ip>:8889/vcam   (or http://<pc-ip>:8889/vcam/whep)

typedef void (^VCamWHEPFrameHandler)(CVPixelBufferRef pixelBuffer);

FOUNDATION_EXPORT BOOL VCamWHEPURLIsWebRTC(NSURL * _Nullable url);
FOUNDATION_EXPORT void VCamWHEPStart(NSURL *url, VCamWHEPFrameHandler handler);
FOUNDATION_EXPORT void VCamWHEPStop(void);
FOUNDATION_EXPORT BOOL VCamWHEPIsActive(void);

NS_ASSUME_NONNULL_END

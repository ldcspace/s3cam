#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Lock-free double-buffered mmap BGRA frame transport between SpringBoard and
// mediaserverd/cameracaptured. Eliminates per-frame JPEG encode/decode and
// disk rename latency (~45-80 ms -> ~1-3 ms).

#define VCAM_SHM_MAGIC          0x5643414Du /* 'VCAM' */
#define VCAM_SHM_VERSION        1u
#define VCAM_SHM_SLOT_COUNT     2u
#define VCAM_SHM_HEADER_BYTES   4096u
#define VCAM_SHM_SLOT_CAPACITY  (16u * 1024u * 1024u) /* 16 MiB/slot, fits 2304x1728 BGRA (15.19 MiB) */
#define VCAM_SHM_TOTAL_BYTES    (VCAM_SHM_HEADER_BYTES + (VCAM_SHM_SLOT_COUNT * VCAM_SHM_SLOT_CAPACITY))

// Encoded in VCamPublishVideoFrame()'s surfaceID field to distinguish SHM from legacy JPEG.
#define VCAM_FRAME_TRANSPORT_JPEG     1u
#define VCAM_FRAME_TRANSPORT_SHM_BIT  0x80000000u

// SpringBoard writer API:
// Fast path: copies a 32BGRA CVPixelBuffer directly into the inactive SHM slot
// (no CIContext, no CGImage, no JPEG). Returns YES if published via SHM.
FOUNDATION_EXPORT BOOL VCamShmPublishPixelBuffer(CVPixelBufferRef pixelBuffer,
                                                 uint32_t sequence,
                                                 uint32_t * _Nullable outSlotIndex,
                                                 uint32_t * _Nullable outWidth,
                                                 uint32_t * _Nullable outHeight,
                                                 NSString * _Nullable * _Nullable outPath);

// Generic path: renders a CIImage directly as BGRA8 into the inactive SHM slot
// (used when downscaling, rotating local videos, or handling non-BGRA images).
FOUNDATION_EXPORT BOOL VCamShmPublishCIImage(CIImage *image,
                                             CIContext *context,
                                             CGFloat maxLongEdge,
                                             uint32_t sequence,
                                             uint32_t * _Nullable outSlotIndex,
                                             uint32_t * _Nullable outWidth,
                                             uint32_t * _Nullable outHeight,
                                             NSString * _Nullable * _Nullable outPath);

// mediaserverd/cameracaptured reader API:
// Reads the latest committed SHM frame into a CPU-backed CGImageRef with
// seqlock tear protection. Returns NULL if unavailable or no newer sequence.
FOUNDATION_EXPORT CGImageRef _Nullable VCamShmCopyLatestCGImage(uint32_t lastConsumedSequence,
                                                                uint32_t * _Nullable outSequence,
                                                                uint32_t * _Nullable outWidth,
                                                                uint32_t * _Nullable outHeight,
                                                                NSString * _Nullable * _Nullable outPath,
                                                                NSString * _Nullable * _Nullable outError) CF_RETURNS_RETAINED;

FOUNDATION_EXPORT void VCamShmCloseWriter(void);
FOUNDATION_EXPORT void VCamShmCloseReader(void);

// Read-only color probe for the SpringBoard color picker (same process as the
// writer). nx/ny are normalized SCREEN coordinates (0..1, +Y down): the latest
// committed frame is assumed to be shown by the camera app as an aspect-filled
// full-screen preview, so the screen point is mapped into the frame with a
// center crop before sampling. Averages a small square region around the point
// (regionSize pixels, clamped into frame bounds) and returns it as 0..1 RGBA.
// Seqlock-protected; returns NO when no frame has been committed yet.
FOUNDATION_EXPORT BOOL VCamShmSampleLatestColor(CGFloat nx,
                                                CGFloat ny,
                                                float regionSizePixels,
                                                float *rgbaOut,
                                                uint32_t * _Nullable outWidth,
                                                uint32_t * _Nullable outHeight,
                                                uint32_t * _Nullable outSequence);

NS_ASSUME_NONNULL_END

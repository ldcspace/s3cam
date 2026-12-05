#import <Foundation/Foundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

BOOL VCamSupportsPreparedPhotoFormat(OSType format);

// Returns a private, completely rendered buffer owned by the caller.
CVPixelBufferRef _Nullable VCamCreatePreparedPhotoBuffer(CIContext *context,
                                                        CIImage *image,
                                                        size_t width,
                                                        size_t height,
                                                        OSType format,
                                                        CGColorSpaceRef colorSpace,
                                                        NSString * _Nullable ycbcrMatrix,
                                                        NSError * _Nullable * _Nullable error) CF_RETURNS_RETAINED;

// Copies active pixels without changing the destination buffer's attachments.
BOOL VCamCopyPreparedPhotoPixels(CVPixelBufferRef source, CVPixelBufferRef destination);

NS_ASSUME_NONNULL_END

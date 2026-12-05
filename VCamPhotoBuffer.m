#import "VCamPhotoBuffer.h"
#import <VideoToolbox/VideoToolbox.h>
#import <stdint.h>
#import <string.h>

BOOL VCamSupportsPreparedPhotoFormat(OSType format) {
    return format == kCVPixelFormatType_32BGRA ||
           format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
           format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
}

static NSError *VCamPhotoBufferError(NSInteger code, NSString *description) {
    return [NSError errorWithDomain:@"com.tinysweet.vcamios.photo-buffer"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

static CVPixelBufferRef VCamAllocatePhotoBuffer(size_t width, size_t height, OSType format,
                                               NSError **error) {
    NSMutableDictionary *attributes = [@{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}} mutableCopy];
    if (format == kCVPixelFormatType_32BGRA) {
        attributes[(__bridge NSString *)kCVPixelBufferMetalCompatibilityKey] = @YES;
    }

    CVPixelBufferRef buffer = NULL;
    CVReturn status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                                          (__bridge CFDictionaryRef)attributes, &buffer);
    if (status != kCVReturnSuccess || !buffer) {
        if (buffer) CVPixelBufferRelease(buffer);
        if (error) *error = VCamPhotoBufferError(status ?: kCVReturnAllocationFailed,
            [NSString stringWithFormat:@"Could not allocate %zux%zu photo pixels (0x%08x): %d",
                width, height, (unsigned int)format, (int)status]);
        return NULL;
    }
    return buffer;
}

static BOOL VCamRenderPhotoBGRA(CIContext *context, CIImage *image, CVPixelBufferRef buffer,
                               CGColorSpaceRef colorSpace, NSError **error) {
    CGRect rect = CGRectMake(0, 0, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer));
    @try {
        CIRenderDestination *destination = [[CIRenderDestination alloc] initWithPixelBuffer:buffer];
        if (!destination) {
            if (error) *error = VCamPhotoBufferError(1, @"Could not create the photo render destination");
            return NO;
        }
        destination.colorSpace = colorSpace;

        NSError *renderError = nil;
        CIRenderTask *task = [context startTaskToRender:image fromRect:rect toDestination:destination
                                               atPoint:CGPointZero error:&renderError];
        if (task && [task waitUntilCompletedAndReturnError:&renderError]) return YES;
        if (error) *error = renderError ?: VCamPhotoBufferError(2, @"Photo render did not complete");
    } @catch (NSException *exception) {
        if (error) *error = VCamPhotoBufferError(2, exception.reason ?: @"Photo rendering raised an exception");
    }
    return NO;
}

static OSStatus VCamConvertPhotoToYUV(CVPixelBufferRef bgra, CVPixelBufferRef yuv, NSString *matrix) {
    VTPixelTransferSessionRef session = NULL;
    OSStatus status = VTPixelTransferSessionCreate(kCFAllocatorDefault, &session);
    if (status == noErr && !session) return kVTInvalidSessionErr;
    if (status == noErr && matrix.length > 0) {
        status = VTSessionSetProperty(session, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                                      (__bridge CFStringRef)matrix);
        if (status == kVTPropertyNotSupportedErr) status = noErr;
    }
    if (status == noErr) status = VTPixelTransferSessionTransferImage(session, bgra, yuv);
    if (session) {
        VTPixelTransferSessionInvalidate(session);
        CFRelease(session);
    }
    return status;
}

CVPixelBufferRef VCamCreatePreparedPhotoBuffer(CIContext *context, CIImage *image, size_t width,
                                              size_t height, OSType format, CGColorSpaceRef colorSpace,
                                              NSString *ycbcrMatrix, NSError **error) {
    if (!VCamSupportsPreparedPhotoFormat(format) || !width || !height) {
        if (error) *error = VCamPhotoBufferError(3, @"Unsupported photo output format or dimensions");
        return NULL;
    }

    CVPixelBufferRef bgra = VCamAllocatePhotoBuffer(width, height, kCVPixelFormatType_32BGRA, error);
    if (!bgra) return NULL;
    if (!VCamRenderPhotoBGRA(context, image, bgra, colorSpace, error)) {
        CVPixelBufferRelease(bgra);
        return NULL;
    }
    if (format == kCVPixelFormatType_32BGRA) return bgra;

    CVPixelBufferRef yuv = VCamAllocatePhotoBuffer(width, height, format, error);
    if (!yuv) {
        CVPixelBufferRelease(bgra);
        return NULL;
    }

    OSStatus status = VCamConvertPhotoToYUV(bgra, yuv, ycbcrMatrix);
    CVPixelBufferRelease(bgra);
    if (status != noErr) {
        CVPixelBufferRelease(yuv);
        if (error) *error = VCamPhotoBufferError(status,
            [NSString stringWithFormat:@"Could not convert prepared photo to 0x%08x: %d",
                (unsigned int)format, (int)status]);
        return NULL;
    }
    return yuv;
}

typedef struct {
    const uint8_t *source;
    uint8_t *destination;
    size_t sourceStride;
    size_t destinationStride;
    size_t widthBytes;
    size_t height;
} VCamPhotoRows;

static BOOL VCamValidatePhotoRows(VCamPhotoRows rows) {
    if (!rows.source || !rows.destination || !rows.widthBytes || !rows.height ||
        rows.sourceStride < rows.widthBytes || rows.destinationStride < rows.widthBytes) return NO;
    return rows.height - 1 <= (SIZE_MAX - rows.widthBytes) / rows.sourceStride &&
           rows.height - 1 <= (SIZE_MAX - rows.widthBytes) / rows.destinationStride;
}

static BOOL VCamDescribePhotoRows(CVPixelBufferRef source, CVPixelBufferRef destination,
                                  OSType format, size_t width, size_t height, VCamPhotoRows rows[2]) {
    if (format == kCVPixelFormatType_32BGRA) {
        if (CVPixelBufferIsPlanar(source) || CVPixelBufferIsPlanar(destination) || width > SIZE_MAX / 4) return NO;
        rows[0] = (VCamPhotoRows){
            CVPixelBufferGetBaseAddress(source), CVPixelBufferGetBaseAddress(destination),
            CVPixelBufferGetBytesPerRow(source), CVPixelBufferGetBytesPerRow(destination),
            width * 4, height
        };
        return VCamValidatePhotoRows(rows[0]);
    }

    if (CVPixelBufferGetPlaneCount(source) != 2 || CVPixelBufferGetPlaneCount(destination) != 2) return NO;
    for (size_t plane = 0; plane < 2; ++plane) {
        size_t planeWidth = plane == 0 ? width : width / 2 + width % 2;
        size_t planeHeight = plane == 0 ? height : height / 2 + height % 2;
        size_t bytesPerPixel = plane == 0 ? 1 : 2;
        if (CVPixelBufferGetWidthOfPlane(source, plane) != planeWidth ||
            CVPixelBufferGetWidthOfPlane(destination, plane) != planeWidth ||
            CVPixelBufferGetHeightOfPlane(source, plane) != planeHeight ||
            CVPixelBufferGetHeightOfPlane(destination, plane) != planeHeight ||
            planeWidth > SIZE_MAX / bytesPerPixel) return NO;

        rows[plane] = (VCamPhotoRows){
            CVPixelBufferGetBaseAddressOfPlane(source, plane), CVPixelBufferGetBaseAddressOfPlane(destination, plane),
            CVPixelBufferGetBytesPerRowOfPlane(source, plane), CVPixelBufferGetBytesPerRowOfPlane(destination, plane),
            planeWidth * bytesPerPixel, planeHeight
        };
        if (!VCamValidatePhotoRows(rows[plane])) return NO;
    }
    return YES;
}

BOOL VCamCopyPreparedPhotoPixels(CVPixelBufferRef source, CVPixelBufferRef destination) {
    if (!source || !destination) return NO;
    OSType format = CVPixelBufferGetPixelFormatType(source);
    size_t width = CVPixelBufferGetWidth(source);
    size_t height = CVPixelBufferGetHeight(source);
    if (!VCamSupportsPreparedPhotoFormat(format) || format != CVPixelBufferGetPixelFormatType(destination) ||
        !width || !height || width != CVPixelBufferGetWidth(destination) ||
        height != CVPixelBufferGetHeight(destination)) return NO;
    if (source == destination) return YES;

    if (CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;
    if (CVPixelBufferLockBaseAddress(destination, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
        return NO;
    }

    // Verify both planes before writing either one.
    VCamPhotoRows rows[2];
    BOOL canCopy = VCamDescribePhotoRows(source, destination, format, width, height, rows);
    if (canCopy) {
        size_t planeCount = format == kCVPixelFormatType_32BGRA ? 1 : 2;
        for (size_t plane = 0; plane < planeCount; ++plane) {
            VCamPhotoRows area = rows[plane];
            for (size_t row = 0; row < area.height; ++row) {
                memcpy(area.destination + row * area.destinationStride,
                       area.source + row * area.sourceStride, area.widthBytes);
            }
        }
    }

    CVPixelBufferUnlockBaseAddress(destination, 0);
    CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
    return canCopy;
}

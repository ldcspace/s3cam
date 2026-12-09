#import "image_utils.h"
#import "vcam_shared.h"
#import "VCamPhotoBuffer.h"
#import "VCamVideoReader.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <ImageIO/ImageIO.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

// Shared with the SpringBoard menu through settings.plist.
typedef NS_ENUM(NSUInteger, VCamMode) {
    VCamModeNone = 0,
    VCamModeImage,
    VCamModeVideo
};

static NSObject *sLock = nil;
static dispatch_once_t sLockOnce;
static CIContext *sRenderContext = nil;
static CGColorSpaceRef sRenderColorSpace = NULL;
static CIImage *sReplacementImage = nil;
static NSMutableDictionary<NSString *, id> *sPreparedPhotos = nil;
static NSMutableOrderedSet<NSString *> *sPhotoCacheOrder = nil;
static dispatch_queue_t sPhotoRenderQueue = nil;
static dispatch_queue_t sMediaLoadQueue = nil;
static BOOL sPhotoRenderPending = NO;
static NSMutableDictionary<NSString *, NSNumber *> *sPhotoRetryTimes = nil;
static const size_t VCamPhotoCacheLimit = 24 * 1024 * 1024;
static NSUInteger sRenderRevision = 0;
static CFTimeInterval sLastRenderErrorAt = 0.0;
static VCamVideoReader *sVideoReader = nil;
static CVPixelBufferRef sCurrentVideoBuffer = NULL;
static CGAffineTransform sVideoPreferredTransform = {1, 0, 0, 1, 0, 0};
static VCamMode sCurrentMode = VCamModeNone;
static BOOL sEnabled = NO;
static CGFloat sOffsetX = 0.0;
static CGFloat sOffsetY = 0.0;
static CGFloat sZoom = 1.0;
static NSInteger sRotation = 0;
static dispatch_queue_t sSettingsQueue = nil;
static CFTimeInterval sNextSettingsPollAt = 0.0;
static BOOL sSettingsRefreshPending = NO;
static NSUInteger sLoadGeneration = 0;
static BOOL sIsLoading = NO;
static NSString *sRequestedPath = nil;
static NSString *sLoadedPath = nil;
static BOOL sHasLoggedFirstRender = NO;
static dispatch_queue_t sVideoFrameQueue = nil;
static dispatch_source_t sVideoFrameTimer = nil;
static NSUInteger sVideoPumpGeneration = 0;
static CFTimeInterval sNextLoadRetryTime = 0.0;
static NSUInteger sLoadFailureCount = 0;
static CFTimeInterval sLastCameraFrameAt = 0.0;
static BOOL sVideoPlaybackPausedByUser = NO;

static void VCamEnsureState(void) {
    dispatch_once(&sLockOnce, ^{
        sLock = [[NSObject alloc] init];
        sPreparedPhotos = [NSMutableDictionary dictionary];
        sPhotoCacheOrder = [NSMutableOrderedSet orderedSet];
        sPhotoRetryTimes = [NSMutableDictionary dictionary];
        sPhotoRenderQueue = dispatch_queue_create("com.tinysweet.vcam.photo-render", DISPATCH_QUEUE_SERIAL);
        sMediaLoadQueue = dispatch_queue_create("com.tinysweet.vcam.media-load", DISPATCH_QUEUE_SERIAL);
        sSettingsQueue = dispatch_queue_create("com.tinysweet.vcam.media-settings", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_attr_t videoQueueAttributes = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        sVideoFrameQueue = dispatch_queue_create("com.tinysweet.vcam.video-frame-pump", videoQueueAttributes);
    });
}

static void VCamPrepareRenderContext(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sRenderContext = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @NO,
            kCIContextCacheIntermediates: @NO
        }];
        sRenderColorSpace = CGColorSpaceCreateDeviceRGB();
    });
}

static CGFloat VCamNumber(id value, CGFloat fallback) {
    double number = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : fallback;
    return isfinite(number) ? number : fallback;
}

static void VCamStopVideoFramePumpLocked(void);
static void VCamStopVideoPlaybackLocked(void);

static BOOL VCamCameraIsActiveLocked(void) {
    return sLastCameraFrameAt > 0.0 && CACurrentMediaTime() - sLastCameraFrameAt <= 2.0;
}

static void VCamInvalidatePhotoCompositionsLocked(void) {
    sRenderRevision++;
    [sPreparedPhotos removeAllObjects];
    [sPhotoCacheOrder removeAllObjects];
    [sPhotoRetryTimes removeAllObjects];
}

static void VCamStopVideoFramePumpLocked(void) {
    if (sVideoFrameTimer) {
        dispatch_source_cancel(sVideoFrameTimer);
        sVideoFrameTimer = nil;
    }
}

static NSString *VCamFrameSummary(CVPixelBufferRef buffer) {
    return [NSString stringWithFormat:@"%zux%zu (0x%08x)", CVPixelBufferGetWidth(buffer),
            CVPixelBufferGetHeight(buffer), (unsigned int)CVPixelBufferGetPixelFormatType(buffer)];
}

// A headless asset reader and a monotonic clock deliver decoded samples
// without involving the media service's display/player pipeline.
static void VCamStartVideoFramePumpLocked(void) {
    if (sVideoFrameTimer || !sVideoReader || !sEnabled ||
        sVideoPlaybackPausedByUser || !VCamCameraIsActiveLocked()) return;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sVideoFrameQueue);
    if (!timer) return;
    sVideoFrameTimer = timer;
    NSUInteger generation = ++sVideoPumpGeneration;
    VCamVideoReader *reader = sVideoReader;
    __block CMSampleBufferRef pending = NULL;
    __block CMTime firstPTS = kCMTimeInvalid;
    __block CFTimeInterval baseTime = 0.0;
    __block CFTimeInterval pendingAt = 0.0;
    __block CFTimeInterval lastSampleAt = 0.0;
    __block CFTimeInterval lastReportedAt = 0.0;
    __block NSUInteger publishedFrames = 0;

    VCamSetRuntimeStatus(@"videoFramePump", @"starting");
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 30, 2 * NSEC_PER_MSEC);
    dispatch_source_set_cancel_handler(timer, ^{
        if (pending) CFRelease(pending);
    });
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            @synchronized (sLock) {
                if (!sVideoFrameTimer || generation != sVideoPumpGeneration ||
                    sCurrentMode != VCamModeVideo || !sEnabled || sVideoPlaybackPausedByUser) return;
                if (!VCamCameraIsActiveLocked()) {
                    VCamStopVideoFramePumpLocked();
                    VCamSetRuntimeStatus(@"videoFramePump", @"paused-camera-idle");
                    return;
                }
            }

            CFTimeInterval now = CACurrentMediaTime();
            CVPixelBufferRef next = NULL;
            NSError *failure = nil;
            // Deal with high-frame-rate input/catch-up without an unbounded decode burst.
            for (NSUInteger step = 0; step < 4; step++) {
                if (!pending) {
                    BOOL looped = NO;
                    pending = [reader copyNextFrame:&looped error:&failure];
                    if (!pending) break;
                    CMTime time = CMSampleBufferGetPresentationTimeStamp(pending);
                    if (baseTime == 0.0 || looped) {
                        firstPTS = time;
                        baseTime = now + (looped && next ? reader.fallbackFrameInterval : 0.0);
                        lastSampleAt = baseTime - reader.fallbackFrameInterval;
                    }
                    double elapsed = CMTIME_IS_NUMERIC(time) && CMTIME_IS_NUMERIC(firstPTS)
                        ? CMTimeGetSeconds(CMTimeSubtract(time, firstPTS)) : NAN;
                    pendingAt = isfinite(elapsed) && elapsed >= 0.0
                        ? MAX(lastSampleAt, baseTime + elapsed)
                        : lastSampleAt + reader.fallbackFrameInterval;
                    lastSampleAt = pendingAt;
                }
                if (pendingAt > now + 0.002) break;
                CVPixelBufferRef frame = CMSampleBufferGetImageBuffer(pending);
                if (frame) {
                    if (next) CVPixelBufferRelease(next);
                    next = CVPixelBufferRetain(frame);
                }
                CFRelease(pending);
                pending = NULL;
            }

            @synchronized (sLock) {
                if (sVideoFrameTimer && generation == sVideoPumpGeneration &&
                    sVideoReader == reader && sEnabled && !sVideoPlaybackPausedByUser) {
                    if (next) {
                        if (sCurrentVideoBuffer) CVPixelBufferRelease(sCurrentVideoBuffer);
                        sCurrentVideoBuffer = next;
                        next = NULL;
                        publishedFrames++;
                        if (lastReportedAt == 0.0 || now - lastReportedAt >= 1.0) {
                            VCamSetRuntimeStatus(@"videoFrameSize", VCamFrameSummary(sCurrentVideoBuffer));
                            VCamSetRuntimeStatus(@"videoFramesDelivered", @(publishedFrames));
                            VCamSetRuntimeStatus(@"videoFramePump", @"active");
                            VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
                            VCamSetRuntimeStatus(@"mediaDetail", @"Reading the local video track");
                            VCamSetRuntimeStatus(@"videoPlayerError", nil);
                            lastReportedAt = now;
                        }
                    }
                    if (failure) {
                        VCamStopVideoPlaybackLocked();
                        sCurrentMode = VCamModeNone;
                        VCamSetRuntimeStatus(@"videoFramePump", @"reader-failed");
                        VCamSetRuntimeStatus(@"videoPlayerError", failure.localizedDescription);
                        VCamSetRuntimeStatus(@"mediaState", @"video-player-failed");
                        VCamSetRuntimeStatus(@"mediaDetail", failure.localizedDescription);
                        VCamSetRuntimeStatus(@"replacementRendered", @NO);
                    }
                }
            }
            if (next) CVPixelBufferRelease(next);
        }
    });
    dispatch_resume(timer);
}

static void VCamStopVideoPlaybackLocked(void) {
    VCamStopVideoFramePumpLocked();
    sVideoReader = nil;
    if (sCurrentVideoBuffer) {
        CVPixelBufferRelease(sCurrentVideoBuffer);
        sCurrentVideoBuffer = NULL;
    }
    sVideoPreferredTransform = CGAffineTransformIdentity;
    sVideoPlaybackPausedByUser = NO;
    VCamSetRuntimeStatus(@"videoFramePump", @"stopped");
    VCamSetRuntimeStatus(@"videoFramesDelivered", nil);
    VCamSetRuntimeStatus(@"videoFrameSize", nil);
}

static BOOL VCamDecodeImage(NSString *path, UIImage **imageOut) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef imageSource = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!imageSource) {
        VCamSetRuntimeStatus(@"mediaState", @"image-open-failed");
        VCamSetRuntimeStatus(@"mediaDetail", @"ImageIO could not open the selected photo from the shared media folder");
        return NO;
    }

    // The full-size photo can exceed the camera service's memory budget.
    static const NSUInteger VCamPhotoMaxDimension = 1920;

    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(VCamPhotoMaxDimension),
        (__bridge NSString *)kCGImageSourceShouldCache: @YES,
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES
    };
    CGImageRef imageRef = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, (__bridge CFDictionaryRef)options);
    CFRelease(imageSource);
    if (!imageRef) {
        VCamSetRuntimeStatus(@"mediaState", @"image-decode-failed");
        VCamSetRuntimeStatus(@"mediaDetail", @"ImageIO could not decode the selected photo");
        return NO;
    }

    size_t decodedWidth = CGImageGetWidth(imageRef);
    size_t decodedHeight = CGImageGetHeight(imageRef);
    UIImage *image = [UIImage imageWithCGImage:imageRef scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(imageRef);
    if (imageOut) *imageOut = image;

    VCamSetRuntimeStatus(@"mediaState", @"loaded-image");
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"Photo decoded (%zux%zu)", decodedWidth, decodedHeight]);
    return YES;
}

static BOOL VCamOpenSelectedMediaForRead(NSString *path) {
    if (path.length == 0) {
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaState", @"file-not-readable");
        VCamSetRuntimeStatus(@"mediaDetail", @"The selected media path is empty");
        return NO;
    }

    // The selected media is copied by SpringBoard into /tmp/VCamMedia.
    // This intentionally uses the same direct filesystem access pattern as
    // the original working /tmp/test.png implementation, without sandbox tokens.
    errno = 0;
    int descriptor = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (descriptor < 0) {
        int savedErrno = errno;
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaFileOpenErrno", @(savedErrno));
        VCamSetRuntimeStatus(@"mediaState", @"file-not-readable");
        VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"open() failed (errno %d: %s); path %@", savedErrno, strerror(savedErrno), path]);
        return NO;
    }

    struct stat fileInfo;
    BOOL regularFile = fstat(descriptor, &fileInfo) == 0 && S_ISREG(fileInfo.st_mode);
    int statErrno = errno;
    close(descriptor);
    if (!regularFile) {
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaState", @"invalid-file");
        VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"The selected path is not a regular file (errno %d: %s)", statErrno, strerror(statErrno)]);
        return NO;
    }

    VCamSetRuntimeStatus(@"mediaFileAccess", @"readable");
    VCamSetRuntimeStatus(@"mediaFileOpenErrno", @0);
    VCamSetRuntimeStatus(@"mediaFileSize", @((unsigned long long)fileInfo.st_size));
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"File readable by mediaserverd (%llu bytes)", (unsigned long long)fileInfo.st_size]);
    return YES;
}

static BOOL VCamDecodeMedia(NSString *path, NSString *mediaType,
                            UIImage **imageOut, VCamVideoReader **videoOut) {
    *imageOut = nil;
    *videoOut = nil;
    if (!VCamOpenSelectedMediaForRead(path)) return NO;

    NSString *extension = path.pathExtension.lowercaseString;
    NSSet *extensions = [NSSet setWithArray:@[@"mp4", @"mov", @"m4v", @"3gp", @"3g2", @"avi", @"mts", @"m2ts", @"qt"]];
    if ([mediaType isEqualToString:@"video"] || [extensions containsObject:extension]) {
        NSError *error = nil;
        *videoOut = [[VCamVideoReader alloc] initWithPath:path error:&error];
        if (!*videoOut) {
            VCamSetRuntimeStatus(@"videoPlayerError", error.localizedDescription ?: @"Could not open the video track");
            VCamSetRuntimeStatus(@"mediaDetail", error.localizedDescription ?: @"Could not open the video track");
            return NO;
        }
        VCamSetRuntimeStatus(@"mediaState", @"video-starting");
        VCamSetRuntimeStatus(@"mediaDetail", @"Video opened; waiting for the first decoded frame");
        return YES;
    }
    return VCamDecodeImage(path, imageOut);
}

static void VCamRefreshReplacementMedia(void) {
    id enabledValue = VCamCopySetting(VCamEnabledKey);
    CGFloat offsetX = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamOffsetXKey), 0.0)));
    CGFloat offsetY = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamOffsetYKey), 0.0)));
    CGFloat zoom = MAX(0.1, MIN(10.0, VCamNumber(VCamCopySetting(VCamZoomKey), 1.0)));
    NSInteger rotation = (NSInteger)fmod(VCamNumber(VCamCopySetting(VCamRotationKey), 0.0), 360.0);
    BOOL videoPaused = [VCamCopySetting(VCamVideoPausedKey) boolValue];
    id pathValue = VCamCopySetting(VCamMediaPathKey);
    NSString *observedPath = [pathValue isKindOfClass:NSString.class] ? pathValue : nil;
    NSString *observedType = VCamCopySetting(VCamMediaTypeKey);

    NSString *newPath = nil;
    NSUInteger generation = 0;

    @synchronized (sLock) {
        // A transient settings read must preserve the last confirmed state.
        BOOL wasEnabled = sEnabled;
        if (enabledValue) sEnabled = [enabledValue boolValue];
        if (wasEnabled != sEnabled) sHasLoggedFirstRender = NO;
        if (sOffsetX != offsetX || sOffsetY != offsetY || sZoom != zoom || sRotation != rotation) {
            sOffsetX = offsetX;
            sOffsetY = offsetY;
            sZoom = zoom;
            sRotation = rotation;
            VCamInvalidatePhotoCompositionsLocked();
        }
        VCamSetRuntimeStatus(@"replacementEnabled", @(sEnabled));
        VCamSetRuntimeStatus(@"mediaSelectionReceived", @(observedPath.length > 0));
        VCamSetRuntimeStatus(@"mediaSelectionTransport", @"Darwin Notify");
        VCamSetRuntimeStatus(@"mediaSelectionFilename", observedPath.lastPathComponent ?: @"");
        VCamSetRuntimeStatus(@"mediaSelectionType", observedType ?: @"unknown");

        if (!sEnabled) {
            if (wasEnabled) {
                VCamInvalidatePhotoCompositionsLocked();
                // Disabling and re-enabling a failed reader reopens the same clip.
                if (sCurrentMode == VCamModeNone && sLoadedPath.length) sLoadedPath = nil;
            }
            if (sCurrentMode == VCamModeVideo && sVideoFrameTimer) {
                VCamStopVideoFramePumpLocked();
                VCamSetRuntimeStatus(@"videoFramePump", @"paused-replacement-disabled");
            }
            VCamSetRuntimeStatus(@"replacementRendered", @NO);
            VCamSetRuntimeStatus(@"mediaState", @"disabled");
            VCamSetRuntimeStatus(@"mediaDetail", @"Replacement is turned off");
            return;
        }
        if (observedPath.length == 0) {
            VCamSetRuntimeStatus(@"replacementRendered", @NO);
            VCamSetRuntimeStatus(@"mediaState", @"no-selection");
            VCamSetRuntimeStatus(@"mediaDetail", @"mediaserverd has not received a selected media path from SpringBoard");
            return;
        }
        newPath = observedPath;
        if ([newPath isEqualToString:sLoadedPath]) {
            if (!wasEnabled && sCurrentMode == VCamModeImage) {
                VCamSetRuntimeStatus(@"mediaState", @"loaded-image");
                VCamSetRuntimeStatus(@"mediaDetail", @"Photo ready");
            }
            if (sCurrentMode == VCamModeVideo && sVideoReader) {
                if (!wasEnabled && sCurrentVideoBuffer) {
                    VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
                    VCamSetRuntimeStatus(@"mediaDetail", @"Video frame available");
                }
                if (videoPaused) {
                    if (!sVideoPlaybackPausedByUser) {
                        sVideoPlaybackPausedByUser = YES;
                        VCamStopVideoFramePumpLocked();
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                    }
                } else {
                    sVideoPlaybackPausedByUser = NO;
                    if (VCamCameraIsActiveLocked() && !sVideoFrameTimer) {
                        VCamStartVideoFramePumpLocked();
                    }
                }
            }
            return;
        }
        if (sIsLoading && [newPath isEqualToString:sRequestedPath]) return;
        if (sNextLoadRetryTime > CACurrentMediaTime() && [newPath isEqualToString:sRequestedPath]) return;

        sLoadGeneration++;
        generation = sLoadGeneration;
        if (sRequestedPath && ![newPath isEqualToString:sRequestedPath]) {
            sLoadFailureCount = 0;
        }
        sRequestedPath = [newPath copy];
        sLoadedPath = nil;
        sNextLoadRetryTime = 0.0;
        sIsLoading = YES;
        sCurrentMode = VCamModeNone;
        sReplacementImage = nil;
        VCamInvalidatePhotoCompositionsLocked();
        VCamStopVideoPlaybackLocked();
        sHasLoggedFirstRender = NO;
        sLastRenderErrorAt = 0.0;
        VCamSetRuntimeStatus(@"replacementRendered", @NO);
        VCamSetRuntimeStatus(@"replacementRenderedAt", nil);
        VCamSetRuntimeStatus(@"renderError", nil);
        VCamSetRuntimeStatus(@"renderPipeline", nil);
        VCamSetRuntimeStatus(@"videoPlayerError", nil);
        VCamSetRuntimeStatus(@"mediaState", @"loading");
        VCamSetRuntimeStatus(@"mediaDetail", @"Opening selected media in the camera service");
    }

    dispatch_async(sMediaLoadQueue, ^{
        @autoreleasepool {
            @synchronized (sLock) {
                if (generation != sLoadGeneration) return;
            }
            UIImage *image = nil;
            VCamVideoReader *reader = nil;
            BOOL success = VCamDecodeMedia(newPath, observedType, &image, &reader);
            if (success) VCamPrepareRenderContext();
            CIImage *photo = image.CGImage ? [CIImage imageWithCGImage:image.CGImage] : nil;
            BOOL startPaused = [VCamCopySetting(VCamVideoPausedKey) boolValue];

            @synchronized (sLock) {
                if (generation != sLoadGeneration) return;
                sIsLoading = NO;
                if (!success) {
                    sLoadedPath = nil;
                    sRequestedPath = [newPath copy];
                    sLoadFailureCount++;
                    CFTimeInterval retryDelay = MIN(30.0, 3.0 * (double)sLoadFailureCount);
                    sNextLoadRetryTime = CACurrentMediaTime() + retryDelay;
                    VCamSetRuntimeStatus(@"mediaRetryCount", @(sLoadFailureCount));
                    VCamSetRuntimeStatus(@"mediaRetryAfterSeconds", @(retryDelay));
                    VCamSetRuntimeStatus(@"mediaState", @"load-failed");
                    VCamSetRuntimeStatus(@"replacementRendered", @NO);
                    sCurrentMode = VCamModeNone;
                    sReplacementImage = nil;
                    VCamStopVideoPlaybackLocked();
                    return;
                }
                sLoadedPath = [newPath copy];
                sRequestedPath = nil;
                sLoadFailureCount = 0;
                sNextLoadRetryTime = 0.0;
                VCamSetRuntimeStatus(@"mediaRetryCount", @0);
                if (image) {
                    sReplacementImage = photo;
                    sCurrentMode = VCamModeImage;
                    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"Photo ready (%zux%zu)", CGImageGetWidth(image.CGImage), CGImageGetHeight(image.CGImage)]);
                } else {
                    sVideoReader = reader;
                    sVideoPreferredTransform = reader.preferredTransform;
                    sCurrentMode = VCamModeVideo;
                    sReplacementImage = nil;
                    sVideoPlaybackPausedByUser = startPaused;
                    if (sEnabled && !sVideoPlaybackPausedByUser && VCamCameraIsActiveLocked()) {
                        VCamStartVideoFramePumpLocked();
                    } else if (sVideoPlaybackPausedByUser) {
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                    } else {
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-camera-idle");
                    }
                }
            }
        }
    });
}

static void VCamScheduleSettingsRefresh(void) {
    @synchronized (sLock) {
        if (sSettingsRefreshPending) return;
        sSettingsRefreshPending = YES;
    }
    dispatch_async(sSettingsQueue, ^{
        @synchronized (sLock) {
            sSettingsRefreshPending = NO;
        }
        VCamRefreshReplacementMedia();
    });
}

void VCamStartReplacementMedia(void) {
    VCamEnsureState();
    VCamObserveMediaSettings(sSettingsQueue, ^{
        VCamScheduleSettingsRefresh();
    });
    VCamScheduleSettingsRefresh();
}

void VCamNoteCameraFrame(void) {
    CFTimeInterval now = CACurrentMediaTime();
    BOOL poll = NO;
    @synchronized (sLock) {
        sLastCameraFrameAt = now;
        if (now >= sNextSettingsPollAt) {
            sNextSettingsPollAt = now + 0.25;
            poll = YES;
        }
    }
    if (poll) VCamScheduleSettingsRefresh();
}

static CIImage *VCamComposeFrame(CIImage *source, CGRect targetRect, CGFloat offsetX,
                                CGFloat offsetY, CGFloat zoom, NSInteger rotation) {
    CGRect sourceExtent = source.extent;
    if (CGRectIsEmpty(sourceExtent) || CGRectIsInfinite(sourceExtent)) return nil;

    source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-sourceExtent.origin.x,
                                                                                -sourceExtent.origin.y)];
    CGFloat radians = ((CGFloat)rotation) * (CGFloat)M_PI / 180.0;
    if (rotation != 0) {
        source = [source imageByApplyingTransform:CGAffineTransformMakeRotation(radians)];
    }

    CGRect rotatedExtent = source.extent;
    CGFloat width = targetRect.size.width;
    CGFloat height = targetRect.size.height;
    CGFloat fitScale = MAX(width / MAX(rotatedExtent.size.width, 1.0),
                           height / MAX(rotatedExtent.size.height, 1.0));
    CGFloat scale = fitScale * zoom;
    source = [source imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGRect scaledExtent = source.extent;

    CGFloat translateX = (width - scaledExtent.size.width) / 2.0 - scaledExtent.origin.x;
    CGFloat translateY = (height - scaledExtent.size.height) / 2.0 - scaledExtent.origin.y;
    // Offsets use UIKit screen coordinates. Invert Y for Core Image.
    translateX += offsetX * width;
    translateY -= offsetY * height;
    source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(translateX, translateY)];

    CIImage *background = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]]
                          imageByCroppingToRect:targetRect];
    return [[source imageByCompositingOverImage:background] imageByCroppingToRect:targetRect];
}

static void VCamReportRenderError(NSString *message, NSUInteger revision) {
    CFTimeInterval now = CACurrentMediaTime();
    @synchronized (sLock) {
        if (sRenderRevision != revision || (sLastRenderErrorAt && now - sLastRenderErrorAt < 2.0)) return;
        sLastRenderErrorAt = now;
        VCamSetRuntimeStatus(@"renderError", message);
    }
}

static void VCamRecordRender(CVPixelBufferRef target, NSUInteger revision, NSString *renderer) {
    @synchronized (sLock) {
        if (revision != sRenderRevision || sHasLoggedFirstRender) return;
        sHasLoggedFirstRender = YES;
        VCamSetRuntimeStatus(@"replacementRendered", @YES);
        VCamSetRuntimeStatus(@"replacementRenderedAt", [NSDate date]);
        VCamSetRuntimeStatus(@"renderedFrameSize", VCamFrameSummary(target));
        VCamSetRuntimeStatus(@"renderPipeline", renderer);
    }
}

static size_t VCamPreparedPhotoCost(CVPixelBufferRef buffer) {
    if (!CVPixelBufferIsPlanar(buffer)) {
        return CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer);
    }
    size_t bytes = 0;
    for (size_t plane = 0; plane < CVPixelBufferGetPlaneCount(buffer); plane++) {
        bytes += CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane);
    }
    return bytes;
}

static void VCamCachePreparedPhotoLocked(NSString *key, id photo, size_t cost) {
    size_t occupied = 0;
    for (id cached in sPreparedPhotos.objectEnumerator) {
        occupied += VCamPreparedPhotoCost((__bridge CVPixelBufferRef)cached);
    }
    while (sPhotoCacheOrder.count &&
           (sPhotoCacheOrder.count >= 3 || occupied + cost > VCamPhotoCacheLimit)) {
        NSString *oldest = sPhotoCacheOrder.firstObject;
        occupied -= VCamPreparedPhotoCost((__bridge CVPixelBufferRef)sPreparedPhotos[oldest]);
        [sPreparedPhotos removeObjectForKey:oldest];
        [sPhotoCacheOrder removeObjectAtIndex:0];
    }
    sPreparedPhotos[key] = photo;
    [sPhotoCacheOrder addObject:key];
}

// Return YES if this format uses the prepared path, including while it warms up.
// The worker never retains the camera's borrowed target buffer.
static BOOL VCamDrawPreparedPhoto(CVPixelBufferRef target, CIImage *photo, CGRect bounds,
                                  CGFloat offsetX, CGFloat offsetY, CGFloat zoom,
                                  NSInteger rotation, NSUInteger revision) {
    size_t width = CVPixelBufferGetWidth(target);
    size_t height = CVPixelBufferGetHeight(target);
    OSType format = CVPixelBufferGetPixelFormatType(target);
    // YUV preparation briefly owns an RGB scratch buffer and a YUV buffer.
    size_t bytesPerPixel = format == kCVPixelFormatType_32BGRA ? 4 : 6;
    if (!VCamSupportsPreparedPhotoFormat(format) ||
        width > VCamPhotoCacheLimit / bytesPerPixel / height) return NO;

    CFTypeRef matrixValue = CVBufferGetAttachment(target, kCVImageBufferYCbCrMatrixKey, NULL);
    NSString *matrix = matrixValue && CFGetTypeID(matrixValue) == CFStringGetTypeID()
        ? (__bridge NSString *)matrixValue : nil;
    NSString *key = [NSString stringWithFormat:@"%zux%zu-%x-%@", width, height, (unsigned int)format, matrix ?: @""];
    __attribute__((objc_precise_lifetime)) id prepared = nil;

    @synchronized (sLock) {
        if (revision != sRenderRevision || !sEnabled || sCurrentMode != VCamModeImage) return YES;
        prepared = sPreparedPhotos[key];
        if (prepared) {
            if (![sPhotoCacheOrder.lastObject isEqualToString:key]) {
                [sPhotoCacheOrder removeObject:key];
                [sPhotoCacheOrder addObject:key];
            }
        } else if (sPhotoRetryTimes[key].doubleValue > CACurrentMediaTime()) {
            return NO;
        } else if (!sPhotoRenderPending) {
            [sPhotoRetryTimes removeObjectForKey:key];
            sPhotoRenderPending = YES;
            dispatch_async(sPhotoRenderQueue, ^{
                @autoreleasepool {
                    NSString *failure = nil;
                    CVPixelBufferRef pixels = NULL;
                    @try {
                        CIImage *composition = VCamComposeFrame(photo, bounds, offsetX, offsetY, zoom, rotation);
                        NSError *error = nil;
                        if (composition) {
                            pixels = VCamCreatePreparedPhotoBuffer(sRenderContext, composition, width, height,
                                                                  format, sRenderColorSpace, matrix, &error);
                        }
                        if (!pixels) failure = error.localizedDescription ?: @"Could not prepare photo pixels";
                    } @catch (NSException *exception) {
                        failure = exception.reason ?: @"Photo preparation failed";
                    }

                    @synchronized (sLock) {
                        sPhotoRenderPending = NO;
                        if (revision == sRenderRevision) {
                            size_t cost = pixels ? VCamPreparedPhotoCost(pixels) : 0;
                            if (pixels && cost > 0 && cost <= VCamPhotoCacheLimit) {
                                VCamCachePreparedPhotoLocked(key, (__bridge id)pixels, cost);
                            } else {
                                if (sPhotoRetryTimes.count >= 8) [sPhotoRetryTimes removeAllObjects];
                                sPhotoRetryTimes[key] = @(CACurrentMediaTime() + 3.0);
                                VCamSetRuntimeStatus(@"renderError", failure ?: @"Photo output exceeds the cache budget");
                            }
                        }
                    }
                    if (pixels) CVPixelBufferRelease(pixels);
                }
            });
        }
    }

    if (!prepared) return YES;
    if (VCamCopyPreparedPhotoPixels((__bridge CVPixelBufferRef)prepared, target)) {
        VCamRecordRender(target, revision, @"prepared-photo-copy");
        return YES;
    }
    VCamReportRenderError([@"Photo buffer copy unavailable: " stringByAppendingString:VCamFrameSummary(target)], revision);
    return NO;
}

void VCamSubmitVideoFrame(CVPixelBufferRef frame) {
    if (!frame) return;
    @synchronized (sLock) {
        if (sCurrentVideoBuffer == frame) return;
        CVPixelBufferRetain(frame);
        if (sCurrentVideoBuffer) CVPixelBufferRelease(sCurrentVideoBuffer);
        sCurrentVideoBuffer = frame;
        // 实时帧不带 preferredTransform：方向由菜单里的 rotation 决定，
        // 和本地素材走同一套合成，不再分两条几何。
        sVideoPreferredTransform = CGAffineTransformIdentity;
        sCurrentMode = VCamModeVideo;
        sRenderRevision++;
    }
}

void drawReplacementOntoBuffer(CVPixelBufferRef targetBuffer) {
    if (!targetBuffer) return;
    size_t width = CVPixelBufferGetWidth(targetBuffer);
    size_t height = CVPixelBufferGetHeight(targetBuffer);
    if (!width || !height) return;
    CGRect bounds = CGRectMake(0, 0, width, height);
    CIImage *photo = nil;
    CVPixelBufferRef videoBuffer = NULL;
    CGAffineTransform videoTransform = CGAffineTransformIdentity;
    CGFloat offsetX = 0.0, offsetY = 0.0, zoom = 1.0;
    NSInteger rotation = 0;
    NSUInteger revision = 0;

    @synchronized (sLock) {
        if ((sCurrentMode != VCamModeVideo && !sEnabled) || sCurrentMode == VCamModeNone || !sRenderContext) return;
        if (sCurrentMode == VCamModeImage) {
            photo = sReplacementImage;
        } else if (sCurrentVideoBuffer) {
            videoBuffer = CVPixelBufferRetain(sCurrentVideoBuffer);
            videoTransform = sVideoPreferredTransform;
        }
        offsetX = sOffsetX;
        offsetY = sOffsetY;
        zoom = sZoom;
        rotation = sRotation;
        revision = sRenderRevision;
    }

    @try {
        if (photo && VCamDrawPreparedPhoto(targetBuffer, photo, bounds, offsetX, offsetY, zoom, rotation, revision)) return;
        CIImage *source = photo;
        if (videoBuffer) {
            source = [CIImage imageWithCVPixelBuffer:videoBuffer];
            if (!CGAffineTransformIsIdentity(videoTransform)) source = [source imageByApplyingTransform:videoTransform];
        }
        if (!source) return;
        CIImage *composition = VCamComposeFrame(source, bounds, offsetX, offsetY, zoom, rotation);
        if (!composition) return;
        [sRenderContext render:composition toCVPixelBuffer:targetBuffer bounds:bounds colorSpace:sRenderColorSpace];
        VCamRecordRender(targetBuffer, revision, photo ? @"photo-ci-fallback" : @"asset-reader-video");
    } @catch (NSException *exception) {
        VCamReportRenderError([NSString stringWithFormat:@"%@: %@", VCamFrameSummary(targetBuffer),
                                exception.reason ?: @"Unknown render exception"], revision);
    } @finally {
        if (videoBuffer) CVPixelBufferRelease(videoBuffer);
    }
}

#import "image_utils.h"
#import "vcam_shared.h"
#import "vcam_shm.h"
#import <AVFoundation/AVFoundation.h>
#import <notify.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurfaceRef.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Vision/Vision.h>
#import <math.h>
#import <float.h>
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
static UIImage *sReplacementImage = nil;
static AVPlayer *sVideoPlayer = nil;
static AVPlayerItemVideoOutput *sVideoOutput = nil;
static id sVideoEndObserver = nil;
static AVAssetReader *sFileReader = nil;
static AVAssetReaderTrackOutput *sFileReaderOutput = nil;
static AVAsset *sFileReaderAsset = nil;
static AVAssetTrack *sFileReaderTrack = nil;
static NSString *sFileReaderPath = nil;
static BOOL sConsumePublishedFrames = NO;
static uint32_t sLastPublishedSequence = 0;
static NSString *sCachedFramePath = nil;
static NSUInteger sFramePathMisses = 0;
static volatile double sCameraFrameIntervalMs = 0.0;
static volatile double sCameraFrameIntervalAt = 0.0;

void VCamReportCameraFrameInterval(double milliseconds) {
    if (milliseconds <= 0.0 || milliseconds > 10000.0) return;
    sCameraFrameIntervalMs = milliseconds;
    sCameraFrameIntervalAt = CACurrentMediaTime();
}

// A camera that stopped delivering frames looks identical to a very slow one if
// the last measurement is kept forever. 0.1.49 never aged this value out, so a
// single slow stretch disabled video replacement permanently. Report the
// interval only while it is fresh; a stale value means "no evidence of
// slowness", which lets the pump resume on its own.
double VCamCameraFrameInterval(void) {
    double reportedAt = sCameraFrameIntervalAt;
    if (reportedAt <= 0.0) return 0.0;
    if (CACurrentMediaTime() - reportedAt > 2.0) return 0.0;
    return sCameraFrameIntervalMs;
}

static CVPixelBufferRef sCurrentVideoBuffer = NULL;
static CGImageRef sCurrentVideoCGImage = NULL;
static CGAffineTransform sVideoPreferredTransform = {1, 0, 0, 1, 0, 0};
static VCamMode sCurrentMode = VCamModeNone;
static BOOL sEnabled = NO;
static CGFloat sOffsetX = 0.0;
static CGFloat sOffsetY = 0.0;
static CGFloat sZoom = 1.0;
static NSInteger sRotation = 0;
static NSUInteger sRefreshTicks = 0;
static NSUInteger sLoadGeneration = 0;
static BOOL sHasReadSettings = NO;
static BOOL sIsLoading = NO;
static NSString *sRequestedPath = nil;
static NSString *sLoadedPath = nil;
static BOOL sHasLoggedFirstRender = NO;
static dispatch_queue_t sVideoFrameQueue = nil;
static dispatch_source_t sVideoFrameTimer = nil;
static int sFrameNotifyToken = NOTIFY_TOKEN_INVALID;
static BOOL sHasLoggedFirstVideoFrame = NO;
static CFTimeInterval sNextLoadRetryTime = 0.0;
static NSUInteger sLoadFailureCount = 0;
static CFTimeInterval sLastCameraFrameAt = 0.0;
static BOOL sVideoPlaybackPausedByUser = NO;
static BOOL sVideoPausedForCameraIdle = NO;
static BOOL sIsLiveStream = NO;
static CFTimeInterval sStreamStartedAt = 0.0;
static CFTimeInterval sLastVideoFrameAt = 0.0;
static NSUInteger sLiveStreamFailureCount = 0;
static id sStreamFailureObserver = nil;
static id sStreamStallObserver = nil;

// ---- Prepared frame pipeline -------------------------------------------
// Rendering Core Image inside BWNodeOutput's emitSampleBuffer: blocks the
// camera's real-time thread until the GPU submission completes. That work now
// runs on sRenderQueue; the camera callback only copies an already finished
// frame into the buffer the pipeline handed us.
//
// A camera pipeline can hand out several buffer geometries: a preview stream and
// a full-resolution stream, the front and rear nodes, or a different format
// after a session restart. A single ring was torn down whenever the geometry
// changed, so with two alternating geometries nearly every frame lost its
// replacement and the preview flickered between the video and the live camera.
// Keep one small ring per geometry instead.
#define VCAM_MAX_GEOMETRIES 5
#define VCAM_SLOTS_PER_GEOMETRY 2
#define VCAM_GEOMETRY_IDLE_SECONDS 5.0
// Secondary (less recently seen) geometries share the same GPU. Cap them at
// ~15 fps so a preview+full-res pair cannot push renderCostMs past one frame.
#define VCAM_SECONDARY_RENDER_INTERVAL 0.066
// Ultra-high-res still-capture buffers (e.g. 4224x3168 = 13.4 MP) take ~400 ms
// per GPU render and stall the serial render queue. Throttle them to 1 Hz and
// never let them preempt an active preview geometry (<= 2304x1728).
#define VCAM_HIGHRES_PIXEL_THRESHOLD (2600u * 2000u)
// 高分辨率几何（4K 录像 3840x2160、12 MP 拍照）的重渲染间隔。
// 原来写 1.0 秒：改完旋转/偏移，录像和拍照那条几何要整整一秒才跟上，
// 观感就是「录像一直是转错的」。预览不受影响（它每分钟有新帧驱动）。
// 降到 0.15 秒，和 VCAM_SECONDARY_RENDER_INTERVAL 同量级 ——
// 代价是 4K 缓冲的合成频率上去了，所以下面那条 still-capture 的节流保留。
#define VCAM_HIGHRES_RENDER_INTERVAL 0.15
// Render thread synchronously flushes the destination IOSurface via
// CVPixelBufferLockBaseAddress/UnlockBaseAddress before publishing, so 0.0 s
// publish delay avoids missing the next camera frame by <4 ms.
#define VCAM_PUBLISH_DELAY 0.0

typedef struct {
    CVPixelBufferRef buffer;
    BOOL rendering;
    NSUInteger blitCount;
} VCamPreparedSlot;

typedef struct {
    BOOL active;
    BOOL preparing;
    uint64_t epoch;
    size_t width;
    size_t height;
    OSType format;
    VCamPreparedSlot slots[VCAM_SLOTS_PER_GEOMETRY];
    NSUInteger slotCount;
    NSInteger publishedSlot;
    NSInteger pendingSlot;
    CFTimeInterval pendingSince;
    uint64_t preparedGeneration;
    CFTimeInterval lastSeenAt;
    CFTimeInterval lastRenderedAt;
    CFTimeInterval nextPrepareAt;
    uint64_t replacedFrames;
    uint64_t skippedFrames;
    char nodeTag[24];
} VCamGeometry;

static VCamGeometry sGeometries[VCAM_MAX_GEOMETRIES];
static uint64_t sGeometryEpoch = 0;
static NSUInteger sGeometrySwitches = 0;
static NSUInteger sGeometryRefused = 0;
static NSString *sLastGeometryDescription = nil;
static NSString *sCurrentGeometryDescription = nil;
static uint64_t sSourceGeneration = 0;
static uint64_t sMediaContentGeneration = 0;
static BOOL sRenderInFlight = NO;
static BOOL sRenderRequested = NO;
static CFTimeInterval sLastRenderCostMs = 0.0;
static double sRenderCostAvgMs = 0.0;
static double sRenderCostPeakMs = 0.0;
static CFTimeInterval sLastBlitCostMs = 0.0;
static double sBlitCostAvgMs = 0.0;
static double sBlitCostPeakMs = 0.0;
static uint64_t sTelemetryPrevReplaced = 0;
static double sSubmitFps = 0.0;
static CFTimeInterval sLastTelemetryAt = 0.0;
static NSUInteger sPumpTick = 0;
static NSUInteger sLastPacingStride = 0;
static BOOL sCameraIdleReported = NO;
static uint64_t sBlitFailures = 0;
static NSString *sLastBlitFailDetail = nil;
static NSString *sLastRefusedGeometryDetail = nil;
static NSString *sCameraClientAppID = nil;
static int sTelemetryResetNotifyToken = NOTIFY_TOKEN_INVALID;
static dispatch_queue_t sRenderQueue = nil;
static dispatch_queue_t sFastFaceLightQueue = nil;
static dispatch_queue_t sPlayerQueue = nil;
static dispatch_queue_t sFaceScanQueue = nil;
static dispatch_source_t sFaceScanTimer = nil;

// Face light (0.1.75) state. Written by the 10 Hz scan on sFaceScanQueue,
// read by the render thread; everything is swapped under sLock so the camera
// callback never observes a half-updated track.
#define VCAM_MAX_FACES 3
#define VCAM_FACE_SCAN_INTERVAL 0.1
#define VCAM_FACE_WORK_MAX_EDGE 560.0
#define VCAM_FACE_HIT_TTL 0.9
#define VCAM_FACE_EXPIRE_AFTER 1.2
#define VCAM_FACE_EXTRAPOLATE_CAP 0.2

typedef struct {
    BOOL used;
    CGFloat cx, cy;   // EMA-smoothed center, normalized (0..1), +Y up (Vision)
    CGFloat w, h;     // EMA-smoothed size, normalized
    CGFloat vx, vy;   // normalized units/second, for gap extrapolation
    CGFloat roll;     // EMA-smoothed head roll (radians, Vision CCW +)
    CGFloat yaw;      // EMA-smoothed head yaw (radians, left/right turn)
    CGFloat pitch;    // EMA-smoothed head pitch (radians, up/down tilt)
    CFTimeInterval lastSeenAt;
} VCamFaceTrack;

static VCamFaceTrack sFaceTracks[VCAM_MAX_FACES];
static BOOL sFaceLightEnabled = NO;
static CGFloat sFaceLightIntensity = 1.0;
static uint32_t sFaceLightColorRGB = 0xFFFFFFu;  // pure neutral white default
static BOOL sFaceLightHasColor = NO;
static CGPoint sFaceLightPickerPoint = { 0.5, 0.35 };
static CGFloat sExposureEV = 0.0;
static CGFloat sBrightness = 0.0;
static CGFloat sContrast = 1.0;
static CGFloat sSaturation = 1.0;
static CGFloat sWarmth = 0.0;
static uint64_t sFaceScannedGeneration = 0;
static NSUInteger sFaceScanMisses = 0;
static CFTimeInterval sLastFaceScanCostMs = 0.0;
static CFTimeInterval sLastFaceTelemetryAt = 0.0;
static NSString *sFaceScanError = nil;
static dispatch_source_t sRenderWatchdog = nil;
static BOOL sReaderOpenRequested = NO;
static int sFastFaceLightNotifyToken = NOTIFY_TOKEN_INVALID;

static void VCamRequestPreparedRenderLocked(void);
static void VCamBumpSourceGenerationLocked(void);
static void VCamPrepareGeometrySlots(size_t width, size_t height, OSType format);

static BOOL VCamFaceLightIsActiveLocked(void) {
    return sFaceLightEnabled && sFaceLightIntensity > 0.001;
}

static BOOL VCamFaceLightAppearanceChangedLocked(BOOL wasActive, CGFloat oldIntensity,
                                                 uint32_t oldColor, CGPoint oldPicker) {
    BOOL active = VCamFaceLightIsActiveLocked();
    return wasActive != active ||
           (active && (fabs(oldIntensity - sFaceLightIntensity) > 0.004 ||
                       oldColor != sFaceLightColorRGB ||
                       hypot(oldPicker.x - sFaceLightPickerPoint.x, oldPicker.y - sFaceLightPickerPoint.y) > 0.008));
}

static BOOL VCamSyncFastFaceLightStateLocked(void) {
    BOOL fastEnabled = NO;
    uint32_t fastColor = 0;
    CGFloat fastIntensity = 1.0;
    CGFloat fastX = 0.5;
    CGFloat fastY = 0.35;
    if (!VCamReadFastFaceLightState(&fastEnabled, &fastColor, &fastIntensity, &fastX, &fastY)) {
        return NO;
    }
    BOOL wasActive = VCamFaceLightIsActiveLocked();
    CGFloat oldIntensity = sFaceLightIntensity;
    uint32_t oldColor = sFaceLightColorRGB;
    CGPoint oldPicker = sFaceLightPickerPoint;
    sFaceLightEnabled = fastEnabled;
    sFaceLightColorRGB = fastColor & 0xFFFFFFu;
    sFaceLightHasColor = YES;
    sFaceLightIntensity = MAX(0.0, MIN(2.0, fastIntensity));
    sFaceLightPickerPoint = CGPointMake(fastX, fastY);
    return VCamFaceLightAppearanceChangedLocked(wasActive, oldIntensity, oldColor, oldPicker);
}

// Face light & color enhancement (0.1.75): tracks live in this file's tail; the
// compositor above only needs the overlay helpers.
static CIImage *VCamApplyColorEnhancementsToImage(CIImage *image, CGRect targetRect);
static CIImage *VCamApplyFaceLightToImage(CIImage *image,
                                          CGRect targetRect,
                                          CGSize contentSize,
                                          CGFloat uniformScale,
                                          CGAffineTransform contentToRing);
static void VCamScanFaces(void);

static NSUInteger VCamActiveGeometryCountLocked(void) {
    NSUInteger count = 0;
    for (NSUInteger index = 0; index < VCAM_MAX_GEOMETRIES; index++) {
        if (sGeometries[index].active) count++;
    }
    return count;
}

static BOOL VCamGeometryNeedsRenderLocked(const VCamGeometry *geometry) {
    if (!geometry->active || geometry->slotCount == 0) return NO;
    return geometry->preparedGeneration != sSourceGeneration;
}

static BOOL VCamGeometryIsHighRes(const VCamGeometry *geometry) {
    if (!geometry) return NO;
    return ((uint64_t)geometry->width * (uint64_t)geometry->height) > (uint64_t)VCAM_HIGHRES_PIXEL_THRESHOLD;
}


// 补光要不要做，取决于「这个几何会不会被送去远端」，不是「它是不是预览」。
// 原判据是 geometryIndex == newestIndex，而 VCamNewestGeometryIndexLocked 刻意
// 偏向低分辨率预览缓冲区（避免 12-13 MP 拍照缓冲拖慢预览）。后果：录像走另一条
// 几何，永远拿不到补光 —— 而远端拿到的恰恰是录像帧，三色等于失效。
// 现在只要不是超大缓冲区就补光；上限保留，因为全尺寸照片缓冲跑 CI kernel
// 一帧要几十毫秒，那是真会把相机拖垮。
#define VCAM_FACELIGHT_MAX_PIXELS (2600u * 2000u)

static BOOL VCamGeometryWantsFaceLight(const VCamGeometry *geometry) {
    if (!geometry || !geometry->active) return NO;
    if (geometry->width == 0 || geometry->height == 0) return NO;
    uint64_t pixels = (uint64_t)geometry->width * (uint64_t)geometry->height;
    return pixels <= (uint64_t)VCAM_FACELIGHT_MAX_PIXELS;
}

static NSInteger VCamNewestGeometryIndexLocked(void) {
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval newestPreviewSeen = -1.0;
    NSInteger newestPreviewIndex = -1;
    CFTimeInterval newestAnySeen = -1.0;
    NSInteger newestAnyIndex = -1;
    for (NSUInteger index = 0; index < VCAM_MAX_GEOMETRIES; index++) {
        const VCamGeometry *g = &sGeometries[index];
        if (!g->active) continue;
        if (g->lastSeenAt >= newestAnySeen) {
            newestAnySeen = g->lastSeenAt;
            newestAnyIndex = (NSInteger)index;
        }
        // 原实现把高分辨率缓冲排除在 newest 之外（避免 12-13 MP 拍照缓冲拖慢预览），
        // 后果是录像/拍照永远被当成副流，走最慢的渲染路径：
        // 改旋转要等一个节流周期，切换素材时先输出原相机再慢慢跳回注入画面。
        // 改成「谁最近活跃谁就是主几何」，让正在录制/拍照的那条拿到全速渲染。
        if ((now - g->lastSeenAt) <= 1.5 && g->lastSeenAt >= newestPreviewSeen) {
            newestPreviewSeen = g->lastSeenAt;
            newestPreviewIndex = (NSInteger)index;
        }
    }
    return newestPreviewIndex >= 0 ? newestPreviewIndex : newestAnyIndex;
}

static BOOL VCamGeometryIsDueForRenderLocked(const VCamGeometry *geometry,
                                             NSInteger geometryIndex,
                                             NSInteger newestIndex,
                                             CFTimeInterval now) {
    if (!VCamGeometryNeedsRenderLocked(geometry)) return NO;
    if (geometryIndex == newestIndex) {
        // Even if only a high-res geometry is active, avoid saturating GPU.
        if (VCamGeometryIsHighRes(geometry)) {
            return (now - geometry->lastRenderedAt) >= 0.20;
        }
        return YES;
    }
    // Promote all standard preview/capture streams (<= 5.2 MP, e.g. 480x640 + 1504x1128)
    // to full-speed primary streams; only throttle >5.2 MP still-capture buffers.
    if (!VCamGeometryIsHighRes(geometry)) {
        return YES;
    }
    return (now - geometry->lastRenderedAt) >= VCAM_HIGHRES_RENDER_INTERVAL;
}

static BOOL VCamAnyGeometryDueForRenderLocked(void) {
    CFTimeInterval now = CACurrentMediaTime();
    NSInteger newestIndex = VCamNewestGeometryIndexLocked();
    for (NSUInteger index = 0; index < VCAM_MAX_GEOMETRIES; index++) {
        if (VCamGeometryIsDueForRenderLocked(&sGeometries[index], (NSInteger)index, newestIndex, now)) {
            return YES;
        }
    }
    return NO;
}

// FourCC of the buffer format, so the log screen can show what the camera uses.
static NSString *VCamGeometryDescription(size_t width, size_t height, OSType format) {
    char code[5] = {
        (char)((format >> 24) & 0xff),
        (char)((format >> 16) & 0xff),
        (char)((format >> 8) & 0xff),
        (char)(format & 0xff),
        0
    };
    for (int i = 0; i < 4; i++) {
        if (code[i] < 32 || code[i] > 126) code[i] = '?';
    }
    return [NSString stringWithFormat:@"%zux%zu/%s", width, height, code];
}

static void VCamStartRenderWatchdog(void) {
    sRenderWatchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sRenderQueue);
    if (!sRenderWatchdog) return;
    dispatch_source_set_timer(sRenderWatchdog,
                              dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                              250 * NSEC_PER_MSEC,
                              50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(sRenderWatchdog, ^{
        @autoreleasepool {
            @synchronized (sLock) {
                if (!sEnabled || sCurrentMode == VCamModeNone) return;
                if (sRenderInFlight || sRenderRequested) return;
                if (!VCamAnyGeometryDueForRenderLocked()) return;
                VCamRequestPreparedRenderLocked();
            }
        }
    });
    dispatch_resume(sRenderWatchdog);
}

static void VCamEnsureState(void) {
    dispatch_once(&sLockOnce, ^{
        sLock = [[NSObject alloc] init];
        sRenderContext = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @NO,
            kCIContextCacheIntermediates: @NO,
            kCIContextPriorityRequestLow: @NO
        }];
        sRenderColorSpace = CGColorSpaceCreateDeviceRGB();
        // Both helper queues deliberately run below the camera pipeline: the
        // camera daemon's real-time threads must always win, and these queues
        // drop work rather than block when they fall behind.
        dispatch_queue_attr_t videoQueueAttributes = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        dispatch_queue_attr_t renderQueueAttributes = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        sVideoFrameQueue = dispatch_queue_create("com.tinysweet.vcam.video-frame-pump", videoQueueAttributes);
        sRenderQueue = dispatch_queue_create("com.tinysweet.vcam.frame-render", renderQueueAttributes);
        sFastFaceLightQueue = dispatch_queue_create("com.tinysweet.vcam.face-light-fast", renderQueueAttributes);
        sPlayerQueue = dispatch_queue_create("com.tinysweet.vcam.player-control", videoQueueAttributes);
        sFaceScanQueue = dispatch_queue_create("com.tinysweet.vcam.face-scan", videoQueueAttributes);
        VCamStartRenderWatchdog();
        sFastFaceLightNotifyToken = VCamRegisterFastFaceLightHandler(sFastFaceLightQueue, ^{
            @autoreleasepool {
                @synchronized (sLock) {
                    if (VCamSyncFastFaceLightStateLocked() && sEnabled && sCurrentMode != VCamModeNone) {
                        VCamBumpSourceGenerationLocked();
                    }
                }
            }
        });
        sTelemetryResetNotifyToken = VCamRegisterTelemetryResetHandler(sFastFaceLightQueue, ^{
            @autoreleasepool {
                @synchronized (sLock) {
                    for (NSUInteger idx = 0; idx < VCAM_MAX_GEOMETRIES; idx++) {
                        sGeometries[idx].replacedFrames = 0;
                        sGeometries[idx].skippedFrames = 0;
                    }
                    sBlitFailures = 0;
                    sLastBlitFailDetail = nil;
                    sGeometryRefused = 0;
                    sLastRefusedGeometryDetail = nil;
                    sGeometrySwitches = 0;
                    sCameraClientAppID = nil;
                    sLastRenderCostMs = 0.0;
                    sRenderCostAvgMs = 0.0;
                    sRenderCostPeakMs = 0.0;
                    sLastBlitCostMs = 0.0;
                    sBlitCostAvgMs = 0.0;
                    sBlitCostPeakMs = 0.0;
                    sTelemetryPrevReplaced = 0;
                    sSubmitFps = 0.0;
                    sLastTelemetryAt = 0.0;
                    sFaceScanError = nil;
                    sFaceScanMisses = 0;
                }
                VCamSetRuntimeStatus(@"renderCostMs", @0.0);
                VCamSetRuntimeStatus(@"renderAvgMs", @0.0);
                VCamSetRuntimeStatus(@"renderPeakMs", @0.0);
                VCamSetRuntimeStatus(@"blitCostMs", @0.0);
                VCamSetRuntimeStatus(@"blitAvgMs", @0.0);
                VCamSetRuntimeStatus(@"blitPeakMs", @0.0);
                VCamSetRuntimeStatus(@"cameraFps", @0.0);
                VCamSetRuntimeStatus(@"submitFps", @0.0);
                VCamSetRuntimeStatus(@"preparedFrames", @0);
                VCamSetRuntimeStatus(@"skippedFrames", @0);
                VCamSetRuntimeStatus(@"blitFailures", @0);
                VCamSetRuntimeStatus(@"blitFailDetail", nil);
                VCamSetRuntimeStatus(@"geometryRefused", @0);
                VCamSetRuntimeStatus(@"refusedDetail", nil);
                VCamSetRuntimeStatus(@"geometrySwitches", @0);
                VCamSetRuntimeStatus(@"geometryRings", @[]);
                VCamSetRuntimeStatus(@"clientAppID", nil);
                VCamSetRuntimeStatus(@"renderError", nil);
                VCamSetRuntimeStatus(@"videoPlayerError", nil);
                VCamSetRuntimeStatus(@"streamError", nil);
                VCamSetRuntimeStatus(@"faceScanError", nil);
                VCamSetRuntimeStatus(@"focusLockError", nil);
            }
        });
        sFaceScanTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sFaceScanQueue);
        dispatch_source_set_timer(sFaceScanTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                                  (int64_t)(VCAM_FACE_SCAN_INTERVAL * NSEC_PER_SEC),
                                  20 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(sFaceScanTimer, ^{
            VCamScanFaces();
        });
        dispatch_resume(sFaceScanTimer);
    });
}

static CGFloat VCamNumber(id value, CGFloat fallback) {
    return [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : fallback;
}

static void VCamStopVideoFramePumpLocked(void);
static void VCamStopVideoPlaybackLocked(void);
static void VCamScheduleLiveStreamReconnect(NSString *reason);
static void VCamOpenFileReader(void);

// Decoder frames are IOSurface-backed. The GPU CIContext inside mediaserverd
// samples those surfaces as black, while the photo path works because it draws
// a CPU CGImage. Copy each frame to a CGImage before the camera callback.
static CGImageRef VCamCreateCGImageFromVideoBuffer(CVPixelBufferRef buffer) {
    if (!buffer) return NULL;

    OSType format = CVPixelBufferGetPixelFormatType(buffer);
    if (format == kCVPixelFormatType_32BGRA &&
        CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
        void *base = CVPixelBufferGetBaseAddress(buffer);
        size_t width = CVPixelBufferGetWidth(buffer);
        size_t height = CVPixelBufferGetHeight(buffer);
        size_t bytesPerRow = CVPixelBufferGetBytesPerRow(buffer);
        CGImageRef copied = NULL;
        if (base && width > 0 && height > 0 && bytesPerRow >= width * 4) {
            CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
            CGContextRef bitmap = CGBitmapContextCreate(base,
                                                         width,
                                                         height,
                                                         8,
                                                         bytesPerRow,
                                                         colorSpace,
                                                         kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
            if (bitmap) {
                copied = CGBitmapContextCreateImage(bitmap);
                CGContextRelease(bitmap);
            }
            CGColorSpaceRelease(colorSpace);
        }
        CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        if (copied) return copied;
    }

    CIImage *frame = [CIImage imageWithCVPixelBuffer:buffer];
    CGRect extent = frame.extent;
    if (!frame || CGRectIsEmpty(extent) || CGRectIsInfinite(extent)) return NULL;
    static CIContext *cpuContext = nil;
    static dispatch_once_t cpuOnce;
    dispatch_once(&cpuOnce, ^{
        cpuContext = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @YES,
            kCIContextCacheIntermediates: @NO
        }];
    });
    return [cpuContext createCGImage:frame fromRect:extent];
}

static void VCamRemoveNotificationObserver(__strong id *observer) {
    if (!observer || !*observer) return;
    [[NSNotificationCenter defaultCenter] removeObserver:*observer];
    *observer = nil;
}

// Uncompressed CPU-lockable pixel formats that VCamCopyPixelBuffer can safely
// memcpy. Internal FigCapture BWNodeOutput nodes also emit Apple hardware-
// compressed formats ('&8f ', '&8v ', 'q8f ', 'q8v ', etc.) and depth maps
// whose IOSurfaces cannot be CPU-locked; skipping them early prevents wasting
// ring slots, GPU renders, and 90+ Hz blit-failure storms.
static BOOL VCamIsCopyablePixelFormat(OSType format) {
    switch (format) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:     // '420f'
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:    // '420v'
        case kCVPixelFormatType_32BGRA:                          // 'BGRA'
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:    // 'xf20'
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:   // 'x420'
        case '2vuy':
        case 'yuvs':
        case 'y420':
        case 'f420':
        case '422f':
        case '422v':
            return YES;
        default:
            return NO;
    }
}

// ---- Prepared frame pipeline: geometry rings, copy, off-thread render ----

static NSInteger VCamGeometryFindLocked(size_t width, size_t height, OSType format) {
    for (NSUInteger index = 0; index < VCAM_MAX_GEOMETRIES; index++) {
        VCamGeometry *geometry = &sGeometries[index];
        if (geometry->active && geometry->width == width && geometry->height == height && geometry->format == format) {
            return (NSInteger)index;
        }
    }
    return -1;
}

// Finds or registers the ring for one buffer geometry. Buffers taken from an
// evicted ring are handed back so the caller can release them after unlocking.
// Returns -1 when every slot is occupied by a ring that was seen within
// VCAM_GEOMETRY_IDLE_SECONDS: refuse rather than tear down a live preview ring
// (that teardown is what reintroduced the replacement/camera flicker).
static void VCamUpdateGeometryNodeTagLocked(VCamGeometry *geometry, NSString *nodeTag) {
    if (!geometry || nodeTag.length == 0) return;
    // Prefer downstream sink names (RemoteQ/Preview/Still) over upstream generic nodes.
    BOOL incomingIsSink = [nodeTag isEqualToString:@"RemoteQ"] ||
                          [nodeTag isEqualToString:@"Preview"] ||
                          [nodeTag isEqualToString:@"Still"];
    if (geometry->nodeTag[0] == '\0' || incomingIsSink) {
        strlcpy(geometry->nodeTag, nodeTag.UTF8String, sizeof(geometry->nodeTag));
    }
}

static NSInteger VCamGeometryRegisterLocked(size_t width,
                                            size_t height,
                                            OSType format,
                                            NSString *nodeTag,
                                            CVPixelBufferRef *orphans,
                                            NSUInteger *orphanCount,
                                            NSUInteger orphanCapacity) {
    NSInteger index = -1;
    for (NSUInteger candidate = 0; candidate < VCAM_MAX_GEOMETRIES; candidate++) {
        if (!sGeometries[candidate].active) { index = (NSInteger)candidate; break; }
    }
    if (index < 0) {
        // Only recycle a ring that has been silent long enough. 0.1.50 recycled
        // the oldest ring unconditionally, so three hot geometries plus one new
        // key still destroyed an active ring every few frames.
        CFTimeInterval now = CACurrentMediaTime();
        CFTimeInterval oldest = DBL_MAX;
        for (NSUInteger candidate = 0; candidate < VCAM_MAX_GEOMETRIES; candidate++) {
            VCamGeometry *candidateGeometry = &sGeometries[candidate];
            if (!candidateGeometry->active) continue;
            CFTimeInterval idleFor = now - candidateGeometry->lastSeenAt;
            if (idleFor < VCAM_GEOMETRY_IDLE_SECONDS) continue;
            if (candidateGeometry->lastSeenAt < oldest) {
                oldest = candidateGeometry->lastSeenAt;
                index = (NSInteger)candidate;
            }
        }
        if (index < 0) {
            sGeometryRefused++;
            sLastRefusedGeometryDetail = [NSString stringWithFormat:@"%@ · %@",
                                          VCamGeometryDescription(width, height, format),
                                          nodeTag.length ? nodeTag : @"Node"];
            return -1;
        }
        VCamGeometry *victim = &sGeometries[index];
        for (NSUInteger slot = 0; slot < VCAM_SLOTS_PER_GEOMETRY; slot++) {
            if (victim->slots[slot].buffer && orphans && orphanCount && *orphanCount < orphanCapacity) {
                orphans[(*orphanCount)++] = victim->slots[slot].buffer;
                victim->slots[slot].buffer = NULL;
            }
        }
    }

    VCamGeometry *geometry = &sGeometries[index];
    memset(geometry, 0, sizeof(*geometry));
    geometry->active = YES;
    geometry->epoch = ++sGeometryEpoch;
    geometry->width = width;
    geometry->height = height;
    geometry->format = format;
    geometry->publishedSlot = -1;
    geometry->pendingSlot = -1;
    geometry->lastSeenAt = CACurrentMediaTime();
    geometry->lastRenderedAt = 0.0;
    geometry->preparedGeneration = 0;
    VCamUpdateGeometryNodeTagLocked(geometry, nodeTag);

    sGeometrySwitches++;
    sLastGeometryDescription = sCurrentGeometryDescription;
    sCurrentGeometryDescription = [VCamGeometryDescription(width, height, format) copy];
    NSLog(@"[VCam] camera buffer geometry %@ (variants %lu, switches %lu, refused %lu)",
          sCurrentGeometryDescription,
          (unsigned long)VCamActiveGeometryCountLocked(),
          (unsigned long)sGeometrySwitches,
          (unsigned long)sGeometryRefused);

    // Do not bump sSourceGeneration here. Sibling rings still hold valid frames
    // for their own sizes; forcing them to re-render doubled GPU load whenever a
    // second geometry appeared and pushed renderCostMs toward the 33 ms budget.
    return index;
}

// Allocates the ring for one geometry. Runs outside sLock because creating an
// IOSurface can take a while, and installs the result only if the geometry is
// still wanted. All-or-nothing, with a retry backoff so a failing allocation
// cannot turn into a per-frame allocation storm.
static void VCamPrepareGeometrySlots(size_t width, size_t height, OSType format) {
    if (width == 0 || height == 0 || format == 0) return;

    size_t bytesPerPixel = 4;
    if (format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
        format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
        bytesPerPixel = 2;  // 1.5 Bpp rounded up safely
    } else if (format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
               format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) {
        bytesPerPixel = 3;
    }
    size_t slotsWanted = VCAM_SLOTS_PER_GEOMETRY;
    while (slotsWanted > 1 && width * height * bytesPerPixel * slotsWanted > 32u * 1024u * 1024u) {
        slotsWanted--;
    }

    uint64_t expectedEpoch = 0;
    @synchronized (sLock) {
        NSInteger index = VCamGeometryFindLocked(width, height, format);
        if (index < 0) return;
        VCamGeometry *geometry = &sGeometries[index];
        if (geometry->slotCount > 0 || geometry->preparing) return;
        if (geometry->nextPrepareAt > CACurrentMediaTime()) return;
        geometry->preparing = YES;
        expectedEpoch = geometry->epoch;
    }

    NSDictionary *attributes = (format == kCVPixelFormatType_32BGRA)
        ? @{
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
            (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES
        }
        : @{
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES
        };
    CVPixelBufferRef created[VCAM_SLOTS_PER_GEOMETRY] = {NULL};
    BOOL complete = YES;
    for (size_t slot = 0; slot < slotsWanted; slot++) {
        if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                                (__bridge CFDictionaryRef)attributes, &created[slot]) != kCVReturnSuccess) {
            created[slot] = NULL;
            complete = NO;
            break;
        }
    }

    @synchronized (sLock) {
        NSInteger index = VCamGeometryFindLocked(width, height, format);
        if (index >= 0 && sGeometries[index].epoch == expectedEpoch) {
            VCamGeometry *geometry = &sGeometries[index];
            geometry->preparing = NO;
            if (complete && geometry->slotCount == 0) {
                for (size_t slot = 0; slot < slotsWanted; slot++) {
                    geometry->slots[slot].buffer = created[slot];
                    geometry->slots[slot].rendering = NO;
                    geometry->slots[slot].blitCount = 0;
                    created[slot] = NULL;
                }
                geometry->slotCount = slotsWanted;
                geometry->publishedSlot = -1;
                geometry->pendingSlot = -1;
                geometry->preparedGeneration = 0;
            } else if (!complete) {
                geometry->nextPrepareAt = CACurrentMediaTime() + 1.0;
            }
        }
    }

    for (size_t slot = 0; slot < VCAM_SLOTS_PER_GEOMETRY; slot++) {
        if (created[slot]) CVPixelBufferRelease(created[slot]);
    }
}

static BOOL VCamCopyPixelBufferPlanes(CVPixelBufferRef source, CVPixelBufferRef destination) {
    BOOL ok = YES;
    if (CVPixelBufferIsPlanar(source)) {
        size_t planes = CVPixelBufferGetPlaneCount(source);
        for (size_t plane = 0; plane < planes && ok; plane++) {
            uint8_t *from = CVPixelBufferGetBaseAddressOfPlane(source, plane);
            uint8_t *to = CVPixelBufferGetBaseAddressOfPlane(destination, plane);
            size_t fromStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane);
            size_t toStride = CVPixelBufferGetBytesPerRowOfPlane(destination, plane);
            size_t rows = CVPixelBufferGetHeightOfPlane(source, plane);
            if (!from || !to) { ok = NO; break; }
            if (fromStride == toStride) {
                memcpy(to, from, fromStride * rows);
            } else {
                size_t bytes = MIN(fromStride, toStride);
                for (size_t row = 0; row < rows; row++) {
                    memcpy(to + row * toStride, from + row * fromStride, bytes);
                }
            }
        }
        return ok;
    }

    uint8_t *from = CVPixelBufferGetBaseAddress(source);
    uint8_t *to = CVPixelBufferGetBaseAddress(destination);
    size_t fromStride = CVPixelBufferGetBytesPerRow(source);
    size_t toStride = CVPixelBufferGetBytesPerRow(destination);
    size_t rows = CVPixelBufferGetHeight(source);
    if (!from || !to) return NO;
    if (fromStride == toStride) {
        memcpy(to, from, fromStride * rows);
    } else {
        size_t bytes = MIN(fromStride, toStride);
        for (size_t row = 0; row < rows; row++) {
            memcpy(to + row * toStride, from + row * fromStride, bytes);
        }
    }
    return YES;
}

// The camera callback's only copy step. Bounded work: one plane memcpy per
// frame, no Core Image, no allocation, no filesystem.
static BOOL VCamCopyPixelBuffer(CVPixelBufferRef source, CVPixelBufferRef destination, NSString **failReasonOut) {
    if (!source || !destination) {
        if (failReasonOut) *failReasonOut = @"null-buf";
        return NO;
    }
    if (CVPixelBufferGetWidth(source) != CVPixelBufferGetWidth(destination) ||
        CVPixelBufferGetHeight(source) != CVPixelBufferGetHeight(destination) ||
        CVPixelBufferGetPixelFormatType(source) != CVPixelBufferGetPixelFormatType(destination)) {
        if (failReasonOut) *failReasonOut = @"geom-mismatch";
        return NO;
    }
    CVReturn srcRet = CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
    if (srcRet != kCVReturnSuccess) {
        if (failReasonOut) *failReasonOut = [NSString stringWithFormat:@"src-lock=%d", (int)srcRet];
        return NO;
    }
    CVReturn dstRet = CVPixelBufferLockBaseAddress(destination, 0);
    if (dstRet != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
        if (failReasonOut) *failReasonOut = [NSString stringWithFormat:@"dst-lock=%d", (int)dstRet];
        return NO;
    }
    BOOL ok = VCamCopyPixelBufferPlanes(source, destination);
    CVPixelBufferUnlockBaseAddress(destination, 0);
    CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
    if (!ok && failReasonOut) *failReasonOut = @"null-plane";
    return ok;
}

static CIImage *VCamCreateCompositedImage(VCamMode mode,
                                          UIImage *replacementImage,
                                          CGImageRef videoCGImage,
                                          CVPixelBufferRef videoBuffer,
                                          CGAffineTransform videoTransform,
                                          size_t targetWidth,
                                          size_t targetHeight,
                                          CGFloat offsetXValue,
                                          CGFloat offsetYValue,
                                          CGFloat zoomValue,
                                          NSInteger rotationValue,
                                          BOOL allowFaceLight,
                                          CGRect targetRect) {
    CIImage *source = nil;
    if (mode == VCamModeImage && replacementImage.CGImage) {
        source = [CIImage imageWithCGImage:replacementImage.CGImage];
    } else if (mode == VCamModeVideo) {
        // Only CPU CGImage. Feeding an AVPlayer IOSurface CVPixelBuffer into the
        // mediaserverd GPU CIContext composites as solid black (OBS 黑屏).
        if (videoCGImage) {
            source = [CIImage imageWithCGImage:videoCGImage];
        }
        (void)videoBuffer;
        if (source && !CGAffineTransformIsIdentity(videoTransform)) {
            source = [source imageByApplyingTransform:videoTransform];
        }
        if (source) {
            CGRect videoExtent = source.extent;
            if (CGRectIsEmpty(videoExtent) || CGRectIsInfinite(videoExtent)) return nil;
            source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-videoExtent.origin.x, -videoExtent.origin.y)];
        }
    }
    if (!source) return nil;

    CGSize contentSize = source.extent.size;
    CGRect sourceExtent = source.extent;
    source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-sourceExtent.origin.x,
                                                                                -sourceExtent.origin.y)];
    CGFloat radians = ((CGFloat)(rotationValue % 360)) * (CGFloat)M_PI / 180.0;
    if (fabs(radians) > 0.0001) source = [source imageByApplyingTransform:CGAffineTransformMakeRotation(radians)];

    CGRect rotatedExtent = source.extent;
    // 等比「装进画面」，不用 MAX 铺满。
    // MAX 会按目标尺寸把素材放大到填满，预览和录像目标尺寸不同就放大不同倍数，
    // 观感是「录像里被放大了」。MIN 保证整幅可见、比例一致，代价是四周留边。
    CGFloat fitScale = MIN((CGFloat)targetWidth / MAX(rotatedExtent.size.width, 1.0),
                           (CGFloat)targetHeight / MAX(rotatedExtent.size.height, 1.0));
    if (fitScale > 1.0) fitScale = 1.0;      // 小图不放大
    CGFloat scale = fitScale * zoomValue;
    source = [source imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGRect scaledExtent = source.extent;

    CGFloat translateX = ((CGFloat)targetWidth - scaledExtent.size.width) / 2.0 - scaledExtent.origin.x;
    CGFloat translateY = ((CGFloat)targetHeight - scaledExtent.size.height) / 2.0 - scaledExtent.origin.y;
    // Offsets are stored in screen coordinates (UIKit: +X right, +Y down).
    // Core Image uses a Y-up coordinate system, so invert only Y at render time.
    translateX += offsetXValue * (CGFloat)targetWidth;
    translateY -= offsetYValue * (CGFloat)targetHeight;
    source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(translateX, translateY)];

    // 每条几何合成时把自己实际用的参数报出来。
    // 录像转错方向这件事，缺的一直是这组运行时数值：素材自身的
    // preferredTransform 和用户设的 rotation 会叠加，只有看到真实值
    // 才能判断是叠加了两次，还是根本没叠加。
    {
        static NSUInteger sDiagTick = 0;
        if ((sDiagTick++ % 20) == 0) {
            VCamSetRuntimeStatus(@"geomDiag",
                [NSString stringWithFormat:@"%zux%zu rot=%ld content=%.0fx%.0f scale=%.3f off=%.2f/%.2f tf=%d",
                 targetWidth, targetHeight, (long)rotationValue,
                 rotatedExtent.size.width, rotatedExtent.size.height,
                 scale, offsetXValue, offsetYValue,
                 CGAffineTransformIsIdentity(videoTransform) ? 0 : 1]);
        }
    }

    CGRect placedExtent = source.extent;
    if (CGRectIsEmpty(placedExtent) || CGRectIsInfinite(placedExtent) || !CGRectIntersectsRect(placedExtent, targetRect)) {
        return nil;
    }

    CIImage *background = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]]
                          imageByCroppingToRect:targetRect];
    CIImage *composited = [[source imageByCompositingOverImage:background] imageByCroppingToRect:targetRect];
    composited = VCamApplyColorEnhancementsToImage(composited, targetRect);

    // Face light overlay (0.1.75): the same transform chain that placed the
    // content maps detected face boxes (normalized in content space) into the
    // ring buffer, so the light follows offset/zoom/rotation settings.
    CGAffineTransform contentToRing = CGAffineTransformConcat(
        CGAffineTransformConcat(
            CGAffineTransformConcat(CGAffineTransformMakeTranslation(-sourceExtent.origin.x,
                                                                     -sourceExtent.origin.y),
                                    CGAffineTransformMakeRotation(radians)),
            CGAffineTransformMakeScale(scale, scale)),
        CGAffineTransformMakeTranslation(translateX, translateY));
    // Only the newest (preview) geometry pays for the face-light kernel.
    // Photo/video side streams get the plain composite, which cuts the
    // per-frame GPU cost roughly by the number of active geometries.
    if (!allowFaceLight) return composited;
    return VCamApplyFaceLightToImage(composited, targetRect, contentSize, scale, contentToRing);
}

// Runs on sRenderQueue at utility QoS, i.e. below the camera pipeline.
static void VCamRenderPreparedFrame(void) {
    @autoreleasepool {
        size_t width = 0;
        size_t height = 0;
        OSType format = 0;
        uint64_t generation = 0;
        uint64_t epoch = 0;
        NSInteger geometryIndex = -1;
        NSInteger slotIndex = -1;
        VCamMode mode = VCamModeNone;
        UIImage *replacementImage = nil;
        CGImageRef videoCGImage = NULL;
        CVPixelBufferRef videoBuffer = NULL;
        CVPixelBufferRef destination = NULL;
        CGAffineTransform videoTransform = CGAffineTransformIdentity;
        CGFloat offsetXValue = 0.0;
        CGFloat offsetYValue = 0.0;
        CGFloat zoomValue = 1.0;
        NSInteger rotationValue = 0;
        CIContext *renderContext = nil;
        CGColorSpaceRef renderColorSpace = NULL;
        // 提到函数级：合成调用在 @synchronized 块之外，需要这个值判断
        // 「当前几何是不是最新的那条」（决定要不要叠人脸光）。
        NSInteger newestIndex = -1;

        @synchronized (sLock) {
            sRenderRequested = NO;
            if (!sEnabled || sCurrentMode == VCamModeNone) return;

            // Primary = most recently seen geometry: always paint when dirty.
            // Secondary rings share the GPU — only paint them every
            // VCAM_SECONDARY_RENDER_INTERVAL so dual-stream cameras stay under
            // one frame of render budget.
            // Pick a renderable slot for a geometry: prefer an idle slot, fall back to
            // reusing an unpromoted pendingSlot (eliminates 2-slot face-light stall),
            // and for single-slot ultra-high-res rings allow overwrite when not blitting.
            NSInteger (^pickSlot)(VCamGeometry *) = ^NSInteger(VCamGeometry *g) {
                for (NSUInteger s = 0; s < g->slotCount; s++) {
                    if ((NSInteger)s == g->publishedSlot) continue;
                    if ((NSInteger)s == g->pendingSlot) continue;
                    if (g->slots[s].blitCount > 0 || g->slots[s].rendering || !g->slots[s].buffer) continue;
                    return (NSInteger)s;
                }
                if (g->pendingSlot >= 0 && g->pendingSlot < (NSInteger)g->slotCount &&
                    g->pendingSlot != g->publishedSlot &&
                    g->slots[g->pendingSlot].blitCount == 0 &&
                    !g->slots[g->pendingSlot].rendering &&
                    g->slots[g->pendingSlot].buffer) {
                    return g->pendingSlot;
                }
                if (g->slotCount == 1 &&
                    g->slots[0].blitCount == 0 &&
                    !g->slots[0].rendering &&
                    g->slots[0].buffer) {
                    return 0;
                }
                return -1;
            };

            CFTimeInterval now = CACurrentMediaTime();
            newestIndex = VCamNewestGeometryIndexLocked();
            if (newestIndex >= 0 &&
                VCamGeometryIsDueForRenderLocked(&sGeometries[newestIndex], newestIndex, newestIndex, now)) {
                NSInteger candidateSlot = pickSlot(&sGeometries[newestIndex]);
                if (candidateSlot >= 0) {
                    geometryIndex = newestIndex;
                    slotIndex = candidateSlot;
                }
            }
            if (geometryIndex < 0) {
                CFTimeInterval bestSeen = -1.0;
                for (NSUInteger index = 0; index < VCAM_MAX_GEOMETRIES; index++) {
                    if ((NSInteger)index == newestIndex) continue;
                    if (!VCamGeometryIsDueForRenderLocked(&sGeometries[index], (NSInteger)index, newestIndex, now)) {
                        continue;
                    }
                    NSInteger candidateSlot = pickSlot(&sGeometries[index]);
                    if (candidateSlot < 0) continue;
                    if (sGeometries[index].lastSeenAt < bestSeen) continue;
                    bestSeen = sGeometries[index].lastSeenAt;
                    geometryIndex = (NSInteger)index;
                    slotIndex = candidateSlot;
                }
            }
            if (geometryIndex < 0 || slotIndex < 0) return;

            VCamGeometry *geometry = &sGeometries[geometryIndex];
            if (geometry->pendingSlot == slotIndex) {
                geometry->pendingSlot = -1;
                geometry->pendingSince = 0.0;
            }
            if (geometry->slotCount == 1 && geometry->publishedSlot == slotIndex) {
                geometry->publishedSlot = -1;
            }

            geometry->slots[slotIndex].rendering = YES;
            sRenderInFlight = YES;
            width = geometry->width;
            height = geometry->height;
            format = geometry->format;
            epoch = geometry->epoch;
            generation = sSourceGeneration;
            destination = (CVPixelBufferRef)CFRetain(geometry->slots[slotIndex].buffer);
            mode = sCurrentMode;
            replacementImage = sReplacementImage;
            videoTransform = sVideoPreferredTransform;
            offsetXValue = sOffsetX;
            offsetYValue = sOffsetY;
            zoomValue = sZoom;
            rotationValue = sRotation;
            if (sCurrentVideoCGImage) videoCGImage = CGImageRetain(sCurrentVideoCGImage);
            // Intentionally do not retain sCurrentVideoBuffer for compositing —
            // GPU CIContext sampling of that IOSurface is the OBS black-screen path.
            videoBuffer = NULL;
            renderContext = sRenderContext;
            renderColorSpace = sRenderColorSpace;
        }

        CFTimeInterval startedAt = CACurrentMediaTime();
        CGRect targetRect = CGRectMake(0, 0, (CGFloat)width, (CGFloat)height);
        BOOL rendered = NO;
        @try {
            CIImage *composited = VCamCreateCompositedImage(mode,
                                                            replacementImage,
                                                            videoCGImage,
                                                            videoBuffer,
                                                            videoTransform,
                                                            width,
                                                            height,
                                                            offsetXValue,
                                                            offsetYValue,
                                                            zoomValue,
                                                            rotationValue,
                                                            (VCamGeometryWantsFaceLight(&sGeometries[geometryIndex])),
                                                            targetRect);
            if (composited && renderContext && destination) {
                [renderContext render:composited
                     toCVPixelBuffer:destination
                               bounds:targetRect
                           colorSpace:renderColorSpace];
                // Force the GPU write to land before the camera thread can blit this
                // IOSurface. Without this, pending slots looked like a soft/blurred
                // copy of the same letterboxed desktop (see IMG_1914).
                if (CVPixelBufferLockBaseAddress(destination, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
                    CVPixelBufferUnlockBaseAddress(destination, kCVPixelBufferLock_ReadOnly);
                }
                rendered = YES;
            }
        } @catch (NSException *exception) {
            NSLog(@"[VCam] render exception: %@ (%@)", exception.name, exception.reason);
        }
        CFTimeInterval renderCostMs = (CACurrentMediaTime() - startedAt) * 1000.0;
        if (destination) CVPixelBufferRelease(destination);
        if (videoCGImage) CGImageRelease(videoCGImage);
        if (videoBuffer) CVPixelBufferRelease(videoBuffer);

        @synchronized (sLock) {
            sRenderInFlight = NO;
            NSInteger current = VCamGeometryFindLocked(width, height, format);
            if (current >= 0 && sGeometries[current].epoch == epoch) {
                VCamGeometry *geometry = &sGeometries[current];
                if (slotIndex < (NSInteger)geometry->slotCount) {
                    geometry->slots[slotIndex].rendering = NO;
                }
                if (rendered) {
                    // Held back briefly: the GPU may still be writing this frame,
                    // and the camera thread must never wait for that.
                    geometry->pendingSlot = slotIndex;
                    geometry->pendingSince = CACurrentMediaTime();
                    geometry->lastRenderedAt = geometry->pendingSince;
                    geometry->preparedGeneration = generation;
                    if (!VCamGeometryIsHighRes(geometry) || sLastRenderCostMs <= 0.0) {
                        sLastRenderCostMs = renderCostMs;
                        sRenderCostAvgMs = (sRenderCostAvgMs <= 0.001) ? renderCostMs : (sRenderCostAvgMs * 0.85 + renderCostMs * 0.15);
                        if (renderCostMs > sRenderCostPeakMs) sRenderCostPeakMs = renderCostMs;
                    }
                } else {
                    // Do not mark the ring clean on a failed composite. OBS/HLS
                    // often reaches the render queue before the first decoded
                    // frame exists; claiming success here froze a blank ring
                    // forever when the AVPlayer path forgot to bump generation.
                    geometry->lastRenderedAt = CACurrentMediaTime();
                }
            }
            // Re-queue only after a real paint. An empty composite must wait for
            // VCamBumpSourceGenerationLocked (new OBS frame) or the 250 ms
            // watchdog — immediate retry would spin the utility queue.
            if (rendered && VCamAnyGeometryDueForRenderLocked()) {
                VCamRequestPreparedRenderLocked();
            }
        }
    }
}

static void VCamRequestPreparedRenderLocked(void) {
    if (sRenderInFlight || sRenderRequested) return;
    if (!VCamAnyGeometryDueForRenderLocked()) return;
    sRenderRequested = YES;
    dispatch_async(sRenderQueue, ^{
        VCamRenderPreparedFrame();
    });
}

// Any change to what should appear on screen. The render thread coalesces
// bursts, so the camera callback never waits for it.
static void VCamBumpSourceGenerationLocked(void) {
    sSourceGeneration++;
    VCamRequestPreparedRenderLocked();
}

static void VCamStopVideoFramePumpLocked(void) {
    if (sFrameNotifyToken != NOTIFY_TOKEN_INVALID) {
        VCamCancelNotifyToken(sFrameNotifyToken);
        sFrameNotifyToken = NOTIFY_TOKEN_INVALID;
    }
    if (sVideoFrameTimer) {
        dispatch_source_cancel(sVideoFrameTimer);
        sVideoFrameTimer = nil;
    }
}

// cancelReading can block inside mediaserverd, so it never runs while holding
// sLock. The reader is detached here and cancelled on the player queue; the
// camera callback needs that lock on every single frame.
static void VCamReleaseFileReaderLocked(void) {
    AVAssetReader *reader = sFileReader;
    sFileReader = nil;
    sFileReaderOutput = nil;
    sReaderOpenRequested = NO;
    if (!reader) return;
    dispatch_async(sPlayerQueue, ^{
        @autoreleasepool {
            if (reader.status == AVAssetReaderStatusReading) [reader cancelReading];
        }
    });
}

// Local files are decoded with AVAssetReader. AVPlayer's synchronous track load
// never returns on a GCD thread inside mediaserverd, which left imports stuck at
// "正在加载" after the file itself had already opened. Opening the reader can
// block the same way, so this runs on the pump queue with no lock held and only
// installs the result if the request is still current.
static void VCamOpenFileReader(void) {
    AVAsset *asset = nil;
    AVAssetTrack *track = nil;
    NSString *path = nil;
    @synchronized (sLock) {
        if (sFileReader) return;
        if (sFileReaderPath.length == 0 || !sFileReaderAsset || !sFileReaderTrack) return;
        asset = sFileReaderAsset;
        track = sFileReaderTrack;
        path = sFileReaderPath;
    }

    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    NSDictionary *settings = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)
    };
    AVAssetReaderTrackOutput *output = reader ? [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:settings] : nil;
    output.alwaysCopiesSampleData = YES;
    if (!reader || !output || ![reader canAddOutput:output]) {
        VCamSetRuntimeStatus(@"videoPlayerError", error.localizedDescription ?: @"无法创建视频读取器");
        return;
    }
    [reader addOutput:output];
    if (![reader startReading]) {
        VCamSetRuntimeStatus(@"videoPlayerError", reader.error.localizedDescription ?: @"视频读取器无法开始");
        return;
    }

    BOOL installed = NO;
    @synchronized (sLock) {
        if ([path isEqualToString:sFileReaderPath] && sCurrentMode == VCamModeVideo && !sFileReader) {
            sFileReader = reader;
            sFileReaderOutput = output;
            installed = YES;
        }
    }
    if (!installed) {
        dispatch_async(sPlayerQueue, ^{
            @autoreleasepool {
                if (reader.status == AVAssetReaderStatusReading) [reader cancelReading];
            }
        });
    }
}

// Runs outside sLock. Reading and JPEG-decoding here while holding the shared
// lock starved the camera callback, which showed up as stutter and then a
// frozen preview.
static CGImageRef VCamDecodePublishedFrame(NSString **usedPathOut, NSString **errorOut) {
    if (usedPathOut) *usedPathOut = nil;
    if (errorOut) *errorOut = nil;

    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    if (sCachedFramePath.length && sFramePathMisses == 0) [paths addObject:sCachedFramePath];
    id publishedPaths = VCamCopySetting(@"FramePaths");
    if ([publishedPaths isKindOfClass:NSString.class]) {
        for (NSString *line in [(NSString *)publishedPaths componentsSeparatedByString:@"\n"]) {
            if (line.length) [paths addObject:line];
        }
    }
    [paths addObjectsFromArray:@[
        @"/var/mobile/Media/VCam/live-frame.jpg",
        @"/tmp/VCamMedia/live-frame.jpg",
        @"/private/var/mobile/Media/VCam/live-frame.jpg",
        @"/private/tmp/VCamMedia/live-frame.jpg"
    ]];

    NSMutableString *attempts = [NSMutableString string];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *framePath in paths) {
        if ([seen containsObject:framePath]) continue;
        [seen addObject:framePath];
        errno = 0;
        NSData *fileData = [NSData dataWithContentsOfFile:framePath options:NSDataReadingUncached error:nil];
        CGImageSourceRef imageSource = fileData ? CGImageSourceCreateWithData((__bridge CFDataRef)fileData, NULL) : NULL;
        CGImageRef image = imageSource ? CGImageSourceCreateImageAtIndex(imageSource, 0, NULL) : NULL;
        if (imageSource) CFRelease(imageSource);
        if (image) {
            sCachedFramePath = [framePath copy];
            sFramePathMisses = 0;
            if (usedPathOut) *usedPathOut = framePath;
            return image;
        }
        if (attempts.length < 240) [attempts appendFormat:@"%d %@; ", errno, framePath];
    }

    sFramePathMisses++;
    if (errorOut) *errorOut = attempts.length ? attempts : @"视频帧文件暂时不可读";
    return NULL;
}

// Event-driven consumer for SpringBoard-published frames (mmap SHM primary,
// legacy JPEG file fallback). Called both immediately on Darwin notify wakeup
// and periodically by the backup pump timer.
static void VCamConsumePublishedFrameOnPumpQueue(void) {
    uint32_t publishedSurface = 0, publishedWidth = 0, publishedHeight = 0, publishedSequence = 0;
    uint32_t lastPublishedSequence = 0;
    @synchronized (sLock) {
        if (sCurrentMode != VCamModeVideo || !sEnabled || !sConsumePublishedFrames) return;
        VCamCopyVideoFrame(&publishedSurface, &publishedWidth, &publishedHeight, &publishedSequence);
        lastPublishedSequence = sLastPublishedSequence;
    }

    if (publishedSequence == 0 || publishedSequence == lastPublishedSequence) {
        NSString *detail = VCamCopyDecoderDetail();
        if (detail.length) VCamSetRuntimeStatus(@"mediaDetail", detail);
        return;
    }

    BOOL useShm = (publishedSurface & VCAM_FRAME_TRANSPORT_SHM_BIT) != 0;
    NSString *usedPath = nil;
    NSString *readError = nil;
    uint32_t actualSeq = publishedSequence;
    uint32_t actualW = publishedWidth;
    uint32_t actualH = publishedHeight;
    CGImageRef frame = NULL;

    if (useShm) {
        frame = VCamShmCopyLatestCGImage(lastPublishedSequence, &actualSeq, &actualW, &actualH, &usedPath, &readError);
        if (!frame) {
            if (readError.length) {
                VCamSetRuntimeStatus(@"mediaDetail", readError);
            }
            return;
        }
    } else {
        frame = VCamDecodePublishedFrame(&usedPath, &readError);
        if (!frame) {
            VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
            VCamSetRuntimeStatus(@"mediaDetail", readError ?: @"视频帧文件暂时不可读");
            return;
        }
    }

    BOOL accepted = NO;
    @synchronized (sLock) {
        if (sCurrentMode == VCamModeVideo && sEnabled && sConsumePublishedFrames) {
            CGImageRef previousImage = sCurrentVideoCGImage;
            sCurrentVideoCGImage = frame;
            frame = NULL;
            if (previousImage) CGImageRelease(previousImage);
            sLastPublishedSequence = actualSeq;
            sLastVideoFrameAt = CACurrentMediaTime();
            sCameraIdleReported = NO;
            sMediaContentGeneration++;
            // The render thread, not this queue, turns it into camera frames.
            VCamBumpSourceGenerationLocked();
            accepted = YES;
        }
    }
    if (frame) CGImageRelease(frame);
    if (!accepted) return;

    if (!sHasLoggedFirstVideoFrame) {
        BOOL liveStream = NO;
        @synchronized (sLock) {
            liveStream = sIsLiveStream;
            if (liveStream) sLiveStreamFailureCount = 0;
        }
        sHasLoggedFirstVideoFrame = YES;
        VCamSetRuntimeStatus(@"videoFramePump", @"active");
        VCamSetRuntimeStatus(@"videoFrameSize", [NSString stringWithFormat:@"%ux%u", actualW, actualH]);
        VCamSetRuntimeStatus(@"videoFrameCopy", useShm ? @"shm-bgra" : @"jpeg-file");
        VCamSetRuntimeStatus(@"videoPlayerError", nil);
        if (liveStream) {
            VCamSetRuntimeStatus(@"streamState", @"active");
            VCamSetRuntimeStatus(@"streamError", nil);
            VCamSetRuntimeStatus(@"mediaState", @"loaded-stream");
            VCamSetRuntimeStatus(@"mediaDetail", useShm ? @"实时流已接入（SHM 零 JPEG 直传）" : @"OBS/HLS 已接入");
        } else {
            VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
            VCamSetRuntimeStatus(@"mediaDetail", [@"已接入 " stringByAppendingString:usedPath ?: (useShm ? @"共享内存" : @"视频帧文件")]);
        }
    }
}

// Pull decoded frames away from BWNodeOutput's real-time camera callback.
// The camera callback only consumes the newest cached pixel buffer; it never
// asks AVPlayer to decode or synchronize a frame itself.
static void VCamStartVideoFramePumpLocked(void) {
    if (sVideoFrameTimer || !sEnabled) return;
    BOOL hasPlayer = sVideoPlayer != nil && sVideoOutput != nil;
    BOOL hasReader = sFileReader != nil && sFileReaderOutput != nil;
    if (!hasPlayer && !hasReader && !sConsumePublishedFrames) return;
    if ([VCamCopySetting(VCamVideoPausedKey) boolValue]) return;

    if (sConsumePublishedFrames && sFrameNotifyToken == NOTIFY_TOKEN_INVALID) {
        sFrameNotifyToken = VCamRegisterFrameSequenceHandler(sVideoFrameQueue, ^{
            @autoreleasepool {
                VCamConsumePublishedFrameOnPumpQueue();
            }
        });
    }

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sVideoFrameQueue);
    if (!timer) return;
    sVideoFrameTimer = timer;
    VCamSetRuntimeStatus(@"videoFramePump", @"starting");
    // Match the ~30 Hz publish pace. Faster polling only burns JPEG decode
    // attempts when the sequence has not advanced.
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              NSEC_PER_SEC / 30,
                              2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
        // Real preview frames arrive every ~16-33 ms. When they slow to hundreds
        // of milliseconds, video work is competing with the camera pipeline.
        // 0.1.49 cancelled this source at that point, which made the backoff
        // permanent (the measurement never aged out) and forced a restart/cancel
        // cycle every ten camera frames. Keep the timer alive and simply service
        // every Nth tick: it recovers by itself as soon as the camera is fast
        // again, and no timer churn runs on the camera callback.
        // SpringBoard already rate-limits published JPEGs. Throttling the consume
        // side made OBS look stuttery whenever the camera callback briefly slowed
        // (often from JPEG decode itself). Only pace mediaserverd-local decode.
        BOOL consumePublishedEarly = NO;
        @synchronized (sLock) {
            consumePublishedEarly = sConsumePublishedFrames;
        }

        double cameraInterval = VCamCameraFrameInterval();
        NSUInteger stride = 1;
        NSString *pacingState = @"active";
        if (!consumePublishedEarly) {
            if (cameraInterval > 700.0) {
                stride = 15;                      // ~2 Hz while the camera is slow
                pacingState = @"throttled-camera-slow";
            } else if (cameraInterval > 120.0) {
                stride = 3;                       // ~10 Hz
                pacingState = @"throttled";
            }
        }
        sPumpTick++;
        if (stride > 1 && (sPumpTick % stride) != 0) return;
        if (sLastPacingStride != stride) {
            sLastPacingStride = stride;
            VCamSetRuntimeStatus(@"videoFramePump", pacingState);
            if (stride == 15) {
                VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
                VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"相机预览变慢（%.0f 毫秒/帧），视频抽帧已降到约 2 FPS；相机恢复后会自动提速", cameraInterval]);
            } else if (stride == 3) {
                VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"相机预览偏慢（%.0f 毫秒/帧），视频抽帧已降到约 10 FPS", cameraInterval]);
            }
        }

        AVPlayer *player = nil;
        AVPlayerItemVideoOutput *output = nil;
        AVAssetReader *reader = nil;
        AVAssetReaderTrackOutput *readerOutput = nil;
        BOOL useReader = NO;
        BOOL consumePublished = NO;
        BOOL cameraIdle = NO;
        BOOL justWentIdle = NO;
        BOOL reopenReader = NO;
        BOOL needStreamReconnect = NO;
        @synchronized (sLock) {
            if (sCurrentMode != VCamModeVideo || !sEnabled) return;
            if (sConsumePublishedFrames) {
                consumePublished = YES;
            }
            useReader = sConsumePublishedFrames ? NO : (sFileReaderOutput != nil);
            if (!consumePublished && !useReader && (sVideoPlayer == nil || sVideoOutput == nil)) return;
            // mediaserverd can keep the player alive after Camera is dismissed.
            // Stop *local* AV decode while no camera frames are flowing. For the
            // SpringBoard JPEG path, keep consuming — pausing here left OBS stuck
            // on "相机空闲，已暂停" even though preview frames were still arriving
            // intermittently, and soft-reconnect spam followed.
            if (!consumePublished &&
                sLastCameraFrameAt > 0.0 &&
                CACurrentMediaTime() - sLastCameraFrameAt > 2.0) {
                cameraIdle = YES;
                if (!sVideoPausedForCameraIdle) justWentIdle = YES;
                sVideoPausedForCameraIdle = YES;
                sHasLoggedFirstVideoFrame = NO;
                if (!sCameraIdleReported) {
                    sCameraIdleReported = YES;
                    VCamSetRuntimeStatus(@"videoFramePump", @"paused-camera-idle");
                }
            }
            if (!cameraIdle && sIsLiveStream) {
                CFTimeInterval now = CACurrentMediaTime();
                CFTimeInterval reference = sLastVideoFrameAt > 0.0 ? sLastVideoFrameAt : sStreamStartedAt;
                // Match SpringBoard's longer first-buffer window (25s).
                CFTimeInterval limit = consumePublished ? 25.0 : 12.0;
                if (reference > 0.0 && now - reference > limit) {
                    needStreamReconnect = YES;
                }
            }
            if (sReaderOpenRequested) {
                sReaderOpenRequested = NO;
                reopenReader = YES;
            }
            if (useReader) {
                reader = sFileReader;
                readerOutput = sFileReaderOutput;
            } else {
                player = sVideoPlayer;
                output = sVideoOutput;
            }
        }

        // Everything that talks to AVFoundation happens here, outside sLock.
        // The camera callback needs this same lock on every frame, and an
        // AVFoundation call that blocks inside mediaserverd would freeze the
        // whole camera while holding it.
        if (needStreamReconnect) {
            VCamScheduleLiveStreamReconnect(@"直播流超过 12 秒没有新画面");
            return;
        }
        if (cameraIdle) {
            if (justWentIdle && player) {
                dispatch_async(sPlayerQueue, ^{
                    @autoreleasepool {
                        [player pause];
                    }
                });
            }
            return;
        }
        if (reopenReader) VCamOpenFileReader();

        if (consumePublished) {
            VCamConsumePublishedFrameOnPumpQueue();
            return;
        }

        if (useReader) {
            CMSampleBufferRef sample = [readerOutput copyNextSampleBuffer];
            if (!sample) {
                BOOL restartReader = NO;
                @synchronized (sLock) {
                    if (sFileReader == reader && reader.status == AVAssetReaderStatusCompleted) {
                        // Detach the finished reader here; opening the next one
                        // happens outside the lock further down.
                        VCamReleaseFileReaderLocked();
                        restartReader = YES;
                    } else if (sFileReader == reader && reader.status == AVAssetReaderStatusFailed) {
                        VCamSetRuntimeStatus(@"videoFramePump", @"player-failed");
                        VCamSetRuntimeStatus(@"videoPlayerError", reader.error.localizedDescription ?: @"视频读取失败");
                        VCamSetRuntimeStatus(@"mediaState", @"video-player-failed");
                    }
                }
                if (restartReader) VCamOpenFileReader();
                return;
            }
            CVPixelBufferRef decoded = CMSampleBufferGetImageBuffer(sample);
            CGImageRef copiedFrame = decoded ? VCamCreateCGImageFromVideoBuffer(decoded) : NULL;
            CFRelease(sample);
            if (!copiedFrame) return;
            BOOL accepted = NO;
            @synchronized (sLock) {
                if (sCurrentMode == VCamModeVideo && sEnabled && sFileReaderOutput == readerOutput) {
                    CGImageRef previousImage = sCurrentVideoCGImage;
                    sCurrentVideoCGImage = copiedFrame;
                    copiedFrame = NULL;
                    if (previousImage) CGImageRelease(previousImage);
                    sLastVideoFrameAt = CACurrentMediaTime();
                    sMediaContentGeneration++;
                    VCamBumpSourceGenerationLocked();
                    accepted = YES;
                    if (!sHasLoggedFirstVideoFrame) {
                        sHasLoggedFirstVideoFrame = YES;
                        size_t width = CGImageGetWidth(sCurrentVideoCGImage);
                        size_t height = CGImageGetHeight(sCurrentVideoCGImage);
                        VCamSetRuntimeStatus(@"videoFramePump", @"active");
                        VCamSetRuntimeStatus(@"videoFrameSize", [NSString stringWithFormat:@"%zux%zu", width, height]);
                        VCamSetRuntimeStatus(@"videoFrameCopy", @"cpu-cgimage");
                    }
                }
            }
            if (copiedFrame) CGImageRelease(copiedFrame);
            (void)accepted;
            return;
        }

        AVPlayerItem *activeItem = player.currentItem;
        if (player.status == AVPlayerStatusFailed || activeItem.status == AVPlayerItemStatusFailed) {
            NSString *failureDetail = activeItem.error.localizedDescription ?: player.error.localizedDescription ?: @"AVPlayer reported a playback failure";
            BOOL reconnectStream = NO;
            @synchronized (sLock) {
                if (sVideoPlayer == player) {
                    if (sIsLiveStream) {
                        reconnectStream = YES;
                    } else {
                        NSString *failedPath = [sLoadedPath copy];
                        VCamStopVideoPlaybackLocked();
                        sCurrentMode = VCamModeNone;
                        // Keep this path marked as handled so a failing codec does not
                        // trigger an endless reload loop on every camera frame.
                        sLoadedPath = failedPath;
                        VCamSetRuntimeStatus(@"videoFramePump", @"player-failed");
                        VCamSetRuntimeStatus(@"videoPlayerError", failureDetail);
                        VCamSetRuntimeStatus(@"mediaState", @"video-player-failed");
                        VCamSetRuntimeStatus(@"mediaDetail", failureDetail);
                        VCamSetRuntimeStatus(@"replacementRendered", @NO);
                    }
                }
            }
            if (reconnectStream) VCamScheduleLiveStreamReconnect(failureDetail);
            return;
        }

        CMTime itemTime = [output itemTimeForHostTime:CACurrentMediaTime()];
        if (!CMTIME_IS_VALID(itemTime) || !CMTIME_IS_NUMERIC(itemTime)) itemTime = player.currentTime;
        if (![output hasNewPixelBufferForItemTime:itemTime]) return;

        CVPixelBufferRef nextBuffer = [output copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
        if (!nextBuffer) return;
        // mediaserverd's GPU CIContext samples AVPlayer IOSurface frames as
        // black. Always stage a CPU CGImage for the render thread; never hand
        // the raw pixel buffer through alone.
        CGImageRef copiedFrame = VCamCreateCGImageFromVideoBuffer(nextBuffer);
        if (!copiedFrame) {
            CVPixelBufferRelease(nextBuffer);
            return;
        }

        BOOL accepted = NO;
        size_t acceptedWidth = 0;
        size_t acceptedHeight = 0;
        @synchronized (sLock) {
            if (sCurrentMode == VCamModeVideo && sEnabled && sVideoPlayer == player && sVideoOutput == output) {
                CVPixelBufferRef previousBuffer = sCurrentVideoBuffer;
                sCurrentVideoBuffer = nextBuffer; // transfer the +1 reference returned by AVPlayerItemVideoOutput
                nextBuffer = NULL;
                if (previousBuffer) CVPixelBufferRelease(previousBuffer);
                CGImageRef previousImage = sCurrentVideoCGImage;
                sCurrentVideoCGImage = copiedFrame;
                copiedFrame = NULL;
                if (previousImage) CGImageRelease(previousImage);
                sLastVideoFrameAt = CACurrentMediaTime();
                sMediaContentGeneration++;
                // Same bump the JPEG / AVAssetReader paths already did. Without
                // it the prepared rings never learn that OBS delivered a new
                // frame, so the camera keeps showing the first (often black)
                // composite forever.
                VCamBumpSourceGenerationLocked();
                if (sIsLiveStream) {
                    sLiveStreamFailureCount = 0;
                    VCamSetRuntimeStatus(@"streamState", @"active");
                    VCamSetRuntimeStatus(@"streamError", nil);
                }
                acceptedWidth = CVPixelBufferGetWidth(sCurrentVideoBuffer);
                acceptedHeight = CVPixelBufferGetHeight(sCurrentVideoBuffer);
                accepted = YES;
            }
        }
        if (nextBuffer) CVPixelBufferRelease(nextBuffer);
        if (copiedFrame) CGImageRelease(copiedFrame);

        if (accepted && !sHasLoggedFirstVideoFrame) {
            sHasLoggedFirstVideoFrame = YES;
            VCamSetRuntimeStatus(@"videoFramePump", @"active");
            VCamSetRuntimeStatus(@"videoFrameSize", [NSString stringWithFormat:@"%zux%zu", acceptedWidth, acceptedHeight]);
            VCamSetRuntimeStatus(@"videoFrameCopy", @"cpu-cgimage");
            if (sIsLiveStream) {
                VCamSetRuntimeStatus(@"mediaState", @"loaded-stream");
                VCamSetRuntimeStatus(@"mediaDetail", @"OBS/HLS 首帧已解码并送入渲染线程");
            }
        }
        }
    });
    dispatch_resume(timer);
}

// Tears down the media state. Must be called with sLock held, and it never
// talks to AVFoundation: pausing a player or cancelling a reader can block
// inside mediaserverd, and the camera callback needs this lock every frame.
// The detached objects are parked on a release list and finished on
// sPlayerQueue after the lock is dropped.
static void VCamStopVideoPlaybackLocked(void) {
    VCamStopVideoFramePumpLocked();
    VCamRemoveNotificationObserver(&sVideoEndObserver);
    VCamRemoveNotificationObserver(&sStreamFailureObserver);
    VCamRemoveNotificationObserver(&sStreamStallObserver);
    if (sVideoPlayer) {
        AVPlayer *detachedPlayer = sVideoPlayer;
        dispatch_async(sPlayerQueue, ^{
            @autoreleasepool {
                [detachedPlayer pause];
                [detachedPlayer replaceCurrentItemWithPlayerItem:nil];
            }
        });
    }
    sVideoPlayer = nil;
    sVideoOutput = nil;
    VCamReleaseFileReaderLocked();
    sFileReaderAsset = nil;
    sFileReaderTrack = nil;
    sFileReaderPath = nil;
    sConsumePublishedFrames = NO;
    sLastPublishedSequence = 0;
    if (sCurrentVideoBuffer) {
        CVPixelBufferRelease(sCurrentVideoBuffer);
        sCurrentVideoBuffer = NULL;
    }
    if (sCurrentVideoCGImage) {
        CGImageRelease(sCurrentVideoCGImage);
        sCurrentVideoCGImage = NULL;
    }
    sVideoPreferredTransform = CGAffineTransformIdentity;
    sHasLoggedFirstVideoFrame = NO;
    sVideoPlaybackPausedByUser = NO;
    sVideoPausedForCameraIdle = NO;
    sIsLiveStream = NO;
    sStreamStartedAt = 0.0;
    sLastVideoFrameAt = 0.0;
    sCameraIdleReported = NO;
    sLastPacingStride = 0;
    VCamSetRuntimeStatus(@"videoFramePump", @"stopped");
}

// Takes the lock itself and does its AVFoundation work after dropping it. It is
// called from the pump queue, from notification callbacks, and from the camera
// callback (loadReplacementMedia), so it must never assume the lock is held.
// Soft reconnect for the SpringBoard JPEG path: keep mediaserverd state and
// the frame pump alive. SpringBoard owns AVPlayer and rebuilds itself.
static void VCamSoftReconnectPublishedStream(NSString *reason) {
    NSUInteger failureCount = 0;
    @synchronized (sLock) {
        if (!sIsLiveStream || !sConsumePublishedFrames) return;
        sLiveStreamFailureCount++;
        failureCount = sLiveStreamFailureCount;
        // Reset the stall window so we do not spam status every pump tick.
        sStreamStartedAt = CACurrentMediaTime();
        sLastVideoFrameAt = 0.0;
        sHasLoggedFirstVideoFrame = NO;
    }
    VCamSetRuntimeStatus(@"streamState", @"reconnecting");
    VCamSetRuntimeStatus(@"streamError", reason ?: @"等待 SpringBoard 首帧");
    VCamSetRuntimeStatus(@"streamRetryCount", @(failureCount));
    VCamSetRuntimeStatus(@"mediaState", @"stream-reconnecting");
    VCamSetRuntimeStatus(@"mediaDetail", reason ?: @"等待 SpringBoard 输出 OBS 帧（请保持 MediaMTX/OBS 推流）");
    // Keep the pump marked active so the UI does not look "相机空闲".
    VCamSetRuntimeStatus(@"videoFramePump", @"waiting-springboard");
    NSLog(@"[VCam] published stream soft reconnect: %@", reason);
}

static void VCamScheduleLiveStreamReconnect(NSString *reason) {
    // When frames come from SpringBoard, never tear down mediaserverd state —
    // SpringBoard's publisher reconnects the HLS player on its own.
    BOOL consumePublished = NO;
    @synchronized (sLock) {
        consumePublished = sConsumePublishedFrames && sIsLiveStream;
    }
    if (consumePublished) {
        VCamSoftReconnectPublishedStream(reason);
        return;
    }

    NSString *retryURL = nil;
    CFTimeInterval retryDelay = 0.0;
    NSUInteger failureCount = 0;

    @synchronized (sLock) {
        if (!sIsLiveStream) return;

        retryURL = [sLoadedPath copy];
        if (retryURL.length == 0) {
            id storedURL = VCamCopySetting(VCamStreamURLKey);
            retryURL = [storedURL isKindOfClass:[NSString class]] ? [storedURL copy] : @"";
        }

        VCamStopVideoPlaybackLocked();
        sCurrentMode = VCamModeNone;
        sReplacementImage = nil;
        sLoadedPath = nil;
        sRequestedPath = retryURL.length ? [retryURL copy] : nil;
        sIsLoading = NO;
        sLiveStreamFailureCount++;
        failureCount = sLiveStreamFailureCount;
        retryDelay = MIN(10.0, 1.5 * (double)sLiveStreamFailureCount);
        sNextLoadRetryTime = CACurrentMediaTime() + retryDelay;
    }

    VCamSetRuntimeStatus(@"replacementRendered", @NO);
    VCamSetRuntimeStatus(@"streamState", @"reconnecting");
    VCamSetRuntimeStatus(@"streamError", reason ?: @"直播播放器中断");
    VCamSetRuntimeStatus(@"streamRetryCount", @(failureCount));
    VCamSetRuntimeStatus(@"streamRetryAfterSeconds", @(retryDelay));
    VCamSetRuntimeStatus(@"mediaState", @"stream-reconnecting");
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"OBS 直播流中断，%.1f 秒后重连", retryDelay]);
    NSLog(@"[VCam] live stream reconnect scheduled in %.1fs: %@", retryDelay, reason);
}

static void VCamHandleLiveStreamInterruption(AVPlayer *expectedPlayer, NSString *reason) {
    if (!expectedPlayer) return;
    // Notifications arrive on an arbitrary thread. Only react when the player
    // that failed is still the active one; the lock is used for the comparison
    // only, and the reconnect takes it again on its own.
    BOOL matches = NO;
    @synchronized (sLock) {
        matches = sIsLiveStream && sVideoPlayer == expectedPlayer;
    }
    if (matches) VCamScheduleLiveStreamReconnect(reason ?: @"OBS 直播播放中断");
}

static BOOL VCamDecodeImage(NSString *path, UIImage **imageOut) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef imageSource = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!imageSource) {
        VCamSetRuntimeStatus(@"mediaState", @"image-open-failed");
        VCamSetRuntimeStatus(@"mediaDetail", @"ImageIO 无法打开共享目录中的照片");
        return NO;
    }

    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, NULL));
    NSUInteger width = [properties[(NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    NSUInteger height = [properties[(NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    NSUInteger maxDimension = MAX(width, height);
    if (maxDimension == 0) maxDimension = 32768;

    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxDimension),
        (__bridge NSString *)kCGImageSourceShouldCache: @YES,
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES
    };
    CGImageRef imageRef = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, (__bridge CFDictionaryRef)options);
    CFRelease(imageSource);
    if (!imageRef) {
        VCamSetRuntimeStatus(@"mediaState", @"image-decode-failed");
        VCamSetRuntimeStatus(@"mediaDetail", @"ImageIO 无法按原始像素尺寸解码照片");
        return NO;
    }

    size_t decodedWidth = CGImageGetWidth(imageRef);
    size_t decodedHeight = CGImageGetHeight(imageRef);
    UIImage *image = [UIImage imageWithCGImage:imageRef scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(imageRef);
    if (imageOut) *imageOut = image;

    VCamSetRuntimeStatus(@"mediaState", @"loaded-image");
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"照片已解码（%zux%zu，原始像素尺寸）", decodedWidth, decodedHeight]);
    return YES;
}

static BOOL VCamPrepareLiveStream(NSString *urlString,
                                  AVPlayer **playerOut,
                                  AVPlayerItemVideoOutput **outputOut,
                                  id *failureObserverOut,
                                  id *stallObserverOut) {
    if (playerOut) *playerOut = nil;
    if (outputOut) *outputOut = nil;
    if (failureObserverOut) *failureObserverOut = nil;
    if (stallObserverOut) *stallObserverOut = nil;

    NSURL *url = [NSURL URLWithString:urlString];
    NSString *scheme = url.scheme.lowercaseString;
    BOOL supportedScheme = [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"] ||
        [scheme isEqualToString:@"h264"] || [scheme isEqualToString:@"tcp"];
    if (!url || !supportedScheme || url.host.length == 0) {
        VCamSetRuntimeStatus(@"streamState", @"invalid-url");
        VCamSetRuntimeStatus(@"streamError", @"请输入 h264://IP:9000 或 HTTP/HTTPS HLS 地址");
        VCamSetRuntimeStatus(@"mediaState", @"stream-invalid-url");
        VCamSetRuntimeStatus(@"mediaDetail", @"OBS 输入支持裸 H.264（h264/tcp/:9000）或 HLS HTTP URL");
        return NO;
    }

    NSDictionary *pixelAttributes = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (NSString *)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES
    };
    AVPlayerItemVideoOutput *videoOutput =
        [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:pixelAttributes];
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    [item addOutput:videoOutput];
    // HLS is inherently buffered. This small preference avoids asking AVPlayer
    // for a large reserved window while still allowing the server to recover.
    item.preferredForwardBufferDuration = 0.5;

    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    player.muted = YES;
    player.volume = 0.0;
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    player.automaticallyWaitsToMinimizeStalling = YES;

    __weak AVPlayer *weakPlayer = player;
    id failureObserver =
        [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification
                                                          object:item
                                                           queue:nil
                                                      usingBlock:^(NSNotification *notification) {
        NSError *error = notification.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
        NSString *reason = error.localizedDescription ?: @"OBS 直播播放中断";
        VCamHandleLiveStreamInterruption(weakPlayer, reason);
    }];
    id stallObserver =
        [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemPlaybackStalledNotification
                                                          object:item
                                                           queue:nil
                                                      usingBlock:^(NSNotification *notification) {
        (void)notification;
        VCamHandleLiveStreamInterruption(weakPlayer, @"OBS 直播出现缓冲停顿");
    }];

    if (playerOut) *playerOut = player;
    if (outputOut) *outputOut = videoOutput;
    if (failureObserverOut) *failureObserverOut = failureObserver;
    if (stallObserverOut) *stallObserverOut = stallObserver;

    VCamSetRuntimeStatus(@"streamState", @"connecting");
    VCamSetRuntimeStatus(@"streamURL", url.absoluteString);
    VCamSetRuntimeStatus(@"streamError", nil);
    VCamSetRuntimeStatus(@"streamRetryCount", @0);
    VCamSetRuntimeStatus(@"videoPlayerError", nil);
    VCamSetRuntimeStatus(@"mediaState", @"loaded-stream");
    VCamSetRuntimeStatus(@"mediaDetail", @"正在连接 OBS/HLS 实时视频源");
    return YES;
}

static BOOL VCamPrepareVideo(NSString *path,
                             AVPlayer **playerOut,
                             AVPlayerItemVideoOutput **outputOut,
                             id *observerOut,
                             CGAffineTransform *preferredTransformOut) {
    if (playerOut) *playerOut = nil;
    if (outputOut) *outputOut = nil;
    if (observerOut) *observerOut = nil;
    if (preferredTransformOut) *preferredTransformOut = CGAffineTransformIdentity;

    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @NO }];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *videoTrack = tracks.firstObject;
    if (!videoTrack) {
        VCamSetRuntimeStatus(@"mediaState", @"video-track-missing");
        VCamSetRuntimeStatus(@"mediaDetail", @"所选文件不包含可读取的视频轨道");
        return NO;
    }

    NSDictionary *pixelAttributes = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (NSString *)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES
    };
    AVPlayerItemVideoOutput *videoOutput = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:pixelAttributes];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    [item addOutput:videoOutput];
    // Keep a small decode-ahead window. The camera render callback consumes
    // cached frames from a separate queue, so AVPlayer can use normal stall recovery.
    item.preferredForwardBufferDuration = 0.25;

    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    player.muted = YES;
    player.volume = 0.0;
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    player.automaticallyWaitsToMinimizeStalling = YES;

    __weak AVPlayer *weakPlayer = player;
    id endObserver = [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                                        object:item
                                                                         queue:nil
                                                                    usingBlock:^(NSNotification *notification) {
        AVPlayer *activePlayer = weakPlayer;
        if (!activePlayer || activePlayer.currentItem != notification.object) return;
        [activePlayer seekToTime:kCMTimeZero
                 toleranceBefore:kCMTimeZero
                  toleranceAfter:kCMTimeZero
               completionHandler:^(BOOL finished) {
            if ((finished || activePlayer.currentItem) && ![VCamCopySetting(VCamVideoPausedKey) boolValue]) {
                [activePlayer play];
            }
        }];
    }];

    if (playerOut) *playerOut = player;
    if (outputOut) *outputOut = videoOutput;
    if (observerOut) *observerOut = endObserver;
    if (preferredTransformOut) *preferredTransformOut = videoTrack.preferredTransform;

    VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
    VCamSetRuntimeStatus(@"mediaDetail", @"视频播放器已就绪；支持的视频会归一化为适合相机的 1080p/30 FPS 流");
    return YES;
}

static BOOL VCamOpenSelectedMediaForRead(NSString *path) {
    if (path.length == 0) {
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaState", @"file-not-readable");
        VCamSetRuntimeStatus(@"mediaDetail", @"素材路径为空");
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
        VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"open() 失败（errno %d：%s）；路径 %@", savedErrno, strerror(savedErrno), path]);
        return NO;
    }

    struct stat fileInfo;
    BOOL regularFile = fstat(descriptor, &fileInfo) == 0 && S_ISREG(fileInfo.st_mode);
    int statErrno = errno;
    close(descriptor);
    if (!regularFile) {
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaState", @"invalid-file");
        VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"所选路径不是普通文件（errno %d：%s）", statErrno, strerror(statErrno)]);
        return NO;
    }

    VCamSetRuntimeStatus(@"mediaFileAccess", @"readable");
    VCamSetRuntimeStatus(@"mediaFileOpenErrno", @0);
    VCamSetRuntimeStatus(@"mediaFileSize", @((unsigned long long)fileInfo.st_size));
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"相机服务可读取该文件（%llu 字节）", (unsigned long long)fileInfo.st_size]);
    return YES;
}

static BOOL VCamDecodeMedia(NSString *path,
                            NSString *mediaType,
                            UIImage **imageOut,
                            AVPlayer **playerOut,
                            AVPlayerItemVideoOutput **videoOutputOut,
                            id *observerOut,
                            id *streamFailureObserverOut,
                            id *streamStallObserverOut,
                            CGAffineTransform *preferredTransformOut) {
    if (imageOut) *imageOut = nil;
    if (playerOut) *playerOut = nil;
    if (videoOutputOut) *videoOutputOut = nil;
    if (observerOut) *observerOut = nil;
    if (streamFailureObserverOut) *streamFailureObserverOut = nil;
    if (streamStallObserverOut) *streamStallObserverOut = nil;
    if (preferredTransformOut) *preferredTransformOut = CGAffineTransformIdentity;

    if ([mediaType isEqualToString:@"stream"]) {
        return VCamPrepareLiveStream(path,
                                     playerOut,
                                     videoOutputOut,
                                     streamFailureObserverOut,
                                     streamStallObserverOut);
    }

    if (!VCamOpenSelectedMediaForRead(path)) return NO;

    NSString *extension = path.pathExtension.lowercaseString;
    NSSet *videoExtensions = [NSSet setWithArray:@[@"mp4", @"mov", @"m4v", @"3gp", @"3g2", @"avi", @"mts", @"m2ts", @"qt"]];
    if ([mediaType isEqualToString:@"video"] || [videoExtensions containsObject:extension]) {
        return VCamPrepareVideo(path, playerOut, videoOutputOut, observerOut, preferredTransformOut);
    }
    return VCamDecodeImage(path, imageOut);
}

void loadReplacementMedia(void) {
    VCamEnsureState();

    NSString *newPath = nil;
    NSString *requestedMediaType = nil;
    BOOL requestedStream = NO;
    BOOL reconnectStream = NO;
    NSUInteger generation = 0;
    BOOL shouldStartLoad = NO;

    @synchronized (sLock) {
        sLastCameraFrameAt = CACurrentMediaTime();
        sRefreshTicks++;
        if (sHasReadSettings && (sRefreshTicks % 10) != 0) return;
        sHasReadSettings = YES;

        id enabledValue = VCamCopySetting(VCamEnabledKey);
        if (enabledValue) {
            sEnabled = [enabledValue boolValue];
            VCamSetRuntimeStatus(@"enabledSettingRead", @"confirmed");
        } else {
            // notify_get_state can briefly fail while SpringBoard is publishing
            // the value. A transient miss must not restore the live camera feed.
            // Preserve the last confirmed Enabled value instead of defaulting OFF.
            VCamSetRuntimeStatus(@"enabledSettingRead", @"transient-miss-kept-last-value");
        }
        VCamSetRuntimeStatus(@"replacementEnabled", @(sEnabled));
        CGFloat previousOffsetX = sOffsetX;
        CGFloat previousOffsetY = sOffsetY;
        CGFloat previousZoom = sZoom;
        NSInteger previousRotation = sRotation;
        // Preserve last confirmed values on transient Darwin notify misses.
        sOffsetX = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamOffsetXKey), previousOffsetX)));
        sOffsetY = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamOffsetYKey), previousOffsetY)));
        sZoom = MAX(0.1, MIN(10.0, VCamNumber(VCamCopySetting(VCamZoomKey), previousZoom)));
        sRotation = (NSInteger)VCamNumber(VCamCopySetting(VCamRotationKey), (CGFloat)previousRotation);
        BOOL geometryChanged = (previousOffsetX != sOffsetX || previousOffsetY != sOffsetY ||
                                previousZoom != sZoom || previousRotation != sRotation);
        BOOL videoPaused = [VCamCopySetting(VCamVideoPausedKey) boolValue];

        id storedPath = VCamCopySetting(VCamMediaPathKey);
        id storedStreamURL = VCamCopySetting(VCamStreamURLKey);
        id storedMediaType = VCamCopySetting(VCamMediaTypeKey);
        NSString *mediaPath = [storedPath isKindOfClass:[NSString class]] ? [(NSString *)storedPath copy] : nil;
        NSString *streamURL = [storedStreamURL isKindOfClass:[NSString class]] ? [(NSString *)storedStreamURL copy] : nil;
        NSString *observedType = [storedMediaType isKindOfClass:[NSString class]] ? [(NSString *)storedMediaType copy] : nil;
        BOOL streamSelected = [observedType isEqualToString:@"stream"];
        NSString *observedPath = streamSelected ? streamURL : mediaPath;
        requestedMediaType = [observedType copy];
        requestedStream = streamSelected;
        VCamSetRuntimeStatus(@"mediaSelectionReceived", @(observedPath.length > 0));
        VCamSetRuntimeStatus(@"mediaSelectionTransport", @"Darwin Notify");
        NSString *selectionName = observedPath.lastPathComponent ?: @"";
        if (streamSelected) {
            NSURL *streamSelectionURL = [NSURL URLWithString:observedPath];
            selectionName = streamSelectionURL.host ?: selectionName;
        }
        VCamSetRuntimeStatus(@"mediaSelectionFilename", selectionName);
        VCamSetRuntimeStatus(@"mediaSelectionType", observedType ?: @"unknown");

        if (!sEnabled) {
            if (sCurrentMode == VCamModeVideo) {
                // Never pause the player while holding sLock: it can block in
                // mediaserverd and the camera callback needs this lock per frame.
                AVPlayer *playerToPause = sVideoPlayer;
                if (playerToPause) {
                    dispatch_async(sPlayerQueue, ^{
                        @autoreleasepool {
                            [playerToPause pause];
                        }
                    });
                }
                VCamStopVideoFramePumpLocked();
                VCamSetRuntimeStatus(@"videoFramePump", @"paused-replacement-disabled");
                if (sIsLiveStream) VCamSetRuntimeStatus(@"streamState", @"paused-disabled");
            }
            sHasLoggedFirstRender = NO;
            VCamSetRuntimeStatus(@"replacementRendered", @NO);
            VCamSetRuntimeStatus(@"mediaState", @"disabled");
            VCamSetRuntimeStatus(@"mediaDetail", @"画面替换已关闭");
            return;
        }
        if (observedPath.length == 0) {
            sHasLoggedFirstRender = NO;
            VCamSetRuntimeStatus(@"replacementRendered", @NO);
            VCamSetRuntimeStatus(@"mediaState", @"no-selection");
            VCamSetRuntimeStatus(@"mediaDetail", @"请选择照片、视频，或在菜单中连接 OBS 直播源");
            return;
        }
        newPath = observedPath;
        if ([newPath isEqualToString:sLoadedPath]) {
            if (geometryChanged) VCamBumpSourceGenerationLocked();
            if (sCurrentMode == VCamModeImage) {
                VCamSetRuntimeStatus(@"mediaState", @"loaded-image");
            } else if (sCurrentMode == VCamModeVideo) {
                VCamSetRuntimeStatus(@"mediaState", sIsLiveStream ? @"loaded-stream" : @"loaded-video");
            }
            if (sCurrentMode == VCamModeVideo && (sVideoPlayer || sFileReaderTrack || sConsumePublishedFrames)) {
                if (videoPaused) {
                    if (!sVideoPlaybackPausedByUser) {
                        sVideoPlaybackPausedByUser = YES;
                        AVPlayer *playerToPause = sVideoPlayer;
                        if (playerToPause) {
                            dispatch_async(sPlayerQueue, ^{
                                @autoreleasepool {
                                    [playerToPause pause];
                                }
                            });
                        }
                        VCamStopVideoFramePumpLocked();
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                    }
                } else if (sVideoPlaybackPausedByUser || sVideoPausedForCameraIdle || !sVideoFrameTimer) {
                    sVideoPlaybackPausedByUser = NO;
                    sVideoPausedForCameraIdle = NO;
                    if (sConsumePublishedFrames) {
                        // Local video and OBS both consume SpringBoard JPEGs —
                        // just restart the pump; do not rebuild an AVPlayer here.
                        VCamStartVideoFramePumpLocked();
                        if (sIsLiveStream) {
                            VCamSetRuntimeStatus(@"streamState", @"connecting");
                            VCamSetRuntimeStatus(@"mediaDetail", @"等待 SpringBoard 恢复 OBS/HLS 帧");
                        }
                    } else if (sIsLiveStream) {
                        reconnectStream = YES;
                    } else if (sVideoPlayer) {
                        AVPlayer *playerToResume = sVideoPlayer;
                        dispatch_async(sPlayerQueue, ^{
                            @autoreleasepool {
                                [playerToResume play];
                            }
                        });
                        VCamStartVideoFramePumpLocked();
                    } else if (sFileReader) {
                        VCamStartVideoFramePumpLocked();
                    } else if (sFileReaderTrack) {
                        sReaderOpenRequested = YES;
                        VCamStartVideoFramePumpLocked();
                    }
                }
            }
            // @synchronized is recursive and this routine only defers its
            // AVFoundation work to sPlayerQueue, so calling it here is safe.
            if (reconnectStream) VCamScheduleLiveStreamReconnect(@"恢复直播时重新连接最新画面");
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
        sNextLoadRetryTime = 0.0;
        sIsLoading = YES;
        sCurrentMode = VCamModeNone;
        sReplacementImage = nil;
        VCamStopVideoPlaybackLocked();
        for (NSUInteger i = 0; i < VCAM_MAX_FACES; i++) sFaceTracks[i].used = NO;
        for (NSUInteger i = 0; i < VCAM_MAX_GEOMETRIES; i++) {
            if (!sGeometries[i].active) continue;
            sGeometries[i].publishedSlot = -1;
            sGeometries[i].pendingSlot = -1;
            sGeometries[i].pendingSince = 0.0;
            sGeometries[i].preparedGeneration = 0;
        }
        if (streamSelected) {
            sLiveStreamFailureCount = 0;
            VCamSetRuntimeStatus(@"streamState", @"starting");
        }
        sHasLoggedFirstRender = NO;
        VCamSetRuntimeStatus(@"replacementRendered", @NO);
        VCamSetRuntimeStatus(@"replacementRenderedAt", nil);
        VCamSetRuntimeStatus(@"renderError", nil);
        VCamSetRuntimeStatus(@"mediaState", @"loading");
        VCamSetRuntimeStatus(@"mediaDetail", @"相机服务正在打开所选素材");
        shouldStartLoad = YES;
    }

    if (!shouldStartLoad) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSString *extension = newPath.pathExtension.lowercaseString;
            NSSet *videoExtensions = [NSSet setWithArray:@[@"mp4", @"mov", @"m4v", @"3gp", @"3g2", @"avi", @"mts", @"m2ts", @"qt"]];
            BOOL localVideo = ![requestedMediaType isEqualToString:@"stream"] &&
                ([requestedMediaType isEqualToString:@"video"] || [videoExtensions containsObject:extension]);
            if (localVideo) {
                // The source file may exist only in SpringBoard's filesystem view.
                // Playback uses the JPEG SpringBoard writes, so a missing mp4 here is not fatal.
                (void)VCamOpenSelectedMediaForRead(newPath);
                VCamSetRuntimeStatus(@"mediaDetail", @"正在等待 SpringBoard 解码");
                @synchronized (sLock) {
                    if (generation != sLoadGeneration) return;
                    sIsLoading = NO;
                    sConsumePublishedFrames = YES;
                    sLastPublishedSequence = 0;
                    sLoadedPath = [newPath copy];
                    sRequestedPath = nil;
                    sLoadFailureCount = 0;
                    sNextLoadRetryTime = 0.0;
                    sCurrentMode = VCamModeVideo;
                    sReplacementImage = nil;
                    sIsLiveStream = NO;
                    sVideoPreferredTransform = CGAffineTransformIdentity;
                    sVideoPlaybackPausedByUser = [VCamCopySetting(VCamVideoPausedKey) boolValue];
                    VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
                    VCamSetRuntimeStatus(@"mediaDetail", VCamCopyDecoderDetail() ?: @"等待 SpringBoard 解码视频");
                    VCamSetRuntimeStatus(@"videoPlayerError", nil);
                    if (sEnabled && !sVideoPlaybackPausedByUser) VCamStartVideoFramePumpLocked();
                }
                return;
            }

            // OBS/HLS must NOT create AVPlayer inside mediaserverd — it hangs
            // forever at「正在加载 / 正在启动」. SpringBoard publishes JPEGs;
            // this process only consumes them, same as local video.
            if (requestedStream) {
                NSURL *url = [NSURL URLWithString:newPath];
                NSString *scheme = url.scheme.lowercaseString;
                BOOL supportedScheme = [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"] ||
                    [scheme isEqualToString:@"whep"] || [scheme isEqualToString:@"wheps"] ||
                    [scheme isEqualToString:@"h264"] || [scheme isEqualToString:@"tcp"];
                if (!url || !supportedScheme || url.host.length == 0) {
                    @synchronized (sLock) {
                        if (generation != sLoadGeneration) return;
                        sIsLoading = NO;
                        sLoadedPath = nil;
                        sRequestedPath = [newPath copy];
                        sLoadFailureCount++;
                        CFTimeInterval retryDelay = MIN(30.0, 3.0 * (double)sLoadFailureCount);
                        sNextLoadRetryTime = CACurrentMediaTime() + retryDelay;
                        sCurrentMode = VCamModeNone;
                        VCamSetRuntimeStatus(@"streamState", @"invalid-url");
                        VCamSetRuntimeStatus(@"streamError", @"请输入 whep://IP:8889/vcam、h264://IP:9000 或 HLS 地址");
                        VCamSetRuntimeStatus(@"mediaState", @"stream-invalid-url");
                        VCamSetRuntimeStatus(@"mediaDetail", @"支持 WebRTC WHEP（whep://）、裸 H.264（h264://）或 HLS");
                        VCamSetRuntimeStatus(@"replacementRendered", @NO);
                    }
                    return;
                }

                NSString *lowerPath = url.path.lowercaseString ?: @"";
                BOOL isWHEP = [scheme isEqualToString:@"whep"] || [scheme isEqualToString:@"wheps"] ||
                    (([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) &&
                     ([lowerPath hasSuffix:@"/whep"] || (url.port.unsignedIntegerValue == 8889 && ![lowerPath hasSuffix:@".m3u8"])));
                BOOL rawH264 = [scheme isEqualToString:@"h264"] || [scheme isEqualToString:@"tcp"] ||
                    (([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) &&
                     url.port.unsignedIntegerValue == 9000 &&
                     (url.path.length == 0 || [url.path isEqualToString:@"/"]));
                VCamSetRuntimeStatus(@"streamURL", url.absoluteString);
                VCamSetRuntimeStatus(@"streamError", nil);
                VCamSetRuntimeStatus(@"streamRetryCount", @0);
                VCamSetRuntimeStatus(@"mediaDetail",
                                     isWHEP ? @"正在等待 SpringBoard 接入 WebRTC WHEP"
                                            : (rawH264 ? @"正在等待 SpringBoard 接入裸 H.264"
                                                       : @"正在等待 SpringBoard 接入 OBS/HLS"));
                @synchronized (sLock) {
                    if (generation != sLoadGeneration) return;
                    sIsLoading = NO;
                    sConsumePublishedFrames = YES;
                    sLastPublishedSequence = 0;
                    sLoadedPath = [newPath copy];
                    sRequestedPath = nil;
                    sLoadFailureCount = 0;
                    sLiveStreamFailureCount = 0;
                    sNextLoadRetryTime = 0.0;
                    sCurrentMode = VCamModeVideo;
                    sReplacementImage = nil;
                    sIsLiveStream = YES;
                    sStreamStartedAt = CACurrentMediaTime();
                    sLastVideoFrameAt = 0.0;
                    sVideoPreferredTransform = CGAffineTransformIdentity;
                    sVideoPlaybackPausedByUser = [VCamCopySetting(VCamVideoPausedKey) boolValue];
                    sVideoPausedForCameraIdle = NO;
                    sHasLoggedFirstVideoFrame = NO;
                    VCamSetRuntimeStatus(@"mediaState", @"loaded-stream");
                    VCamSetRuntimeStatus(@"streamState", @"connecting");
                    VCamSetRuntimeStatus(@"mediaDetail", VCamCopyDecoderDetail() ?: @"等待 SpringBoard 解码 OBS/HLS");
                    VCamSetRuntimeStatus(@"videoPlayerError", nil);
                    if (sEnabled && !sVideoPlaybackPausedByUser) {
                        VCamStartVideoFramePumpLocked();
                    } else if (sVideoPlaybackPausedByUser) {
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                        VCamSetRuntimeStatus(@"streamState", @"paused-by-user");
                    }
                    VCamBumpSourceGenerationLocked();
                }
                return;
            }

            UIImage *image = nil;
            AVPlayer *player = nil;
            AVPlayerItemVideoOutput *videoOutput = nil;
            id endObserver = nil;
            id streamFailureObserver = nil;
            id streamStallObserver = nil;
            CGAffineTransform preferredTransform = CGAffineTransformIdentity;
            BOOL success = VCamDecodeMedia(newPath,
                                           requestedMediaType,
                                           &image,
                                           &player,
                                           &videoOutput,
                                           &endObserver,
                                           &streamFailureObserver,
                                           &streamStallObserver,
                                           &preferredTransform);

            BOOL staleLoad = NO;
            @synchronized (sLock) {
                if (generation != sLoadGeneration) {
                    staleLoad = YES;
                } else {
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
                    if (requestedStream) {
                        VCamSetRuntimeStatus(@"streamState", @"failed");
                        VCamSetRuntimeStatus(@"streamError", @"无法打开 OBS/HLS 直播地址");
                    }
                    return;
                }
                sLoadedPath = [newPath copy];
                sRequestedPath = nil;
                sLoadFailureCount = 0;
                sNextLoadRetryTime = 0.0;
                VCamSetRuntimeStatus(@"mediaRetryCount", @0);
                if (image) {
                    sReplacementImage = image;
                    sCurrentMode = VCamModeImage;
                    for (NSUInteger i = 0; i < VCAM_MAX_FACES; i++) sFaceTracks[i].used = NO;
                    sMediaContentGeneration++;
                    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"照片已就绪（%zux%zu）", CGImageGetWidth(image.CGImage), CGImageGetHeight(image.CGImage)]);
                } else {
                    sVideoPlayer = player;
                    sVideoOutput = videoOutput;
                    sVideoEndObserver = endObserver;
                    sStreamFailureObserver = streamFailureObserver;
                    sStreamStallObserver = streamStallObserver;
                    sVideoPreferredTransform = preferredTransform;
                    sCurrentMode = VCamModeVideo;
                    sReplacementImage = nil;
                    sIsLiveStream = requestedStream;
                    sStreamStartedAt = CACurrentMediaTime();
                    sLastVideoFrameAt = 0.0;
                    sVideoPlaybackPausedByUser = [VCamCopySetting(VCamVideoPausedKey) boolValue];
                    sVideoPausedForCameraIdle = NO;
                    if (!sEnabled || sVideoPlaybackPausedByUser) {
                        if (sVideoPlayer) {
                            AVPlayer *playerToPause = sVideoPlayer;
                            dispatch_async(sPlayerQueue, ^{
                                @autoreleasepool {
                                    [playerToPause pause];
                                }
                            });
                        }
                        if (sVideoPlaybackPausedByUser) {
                            VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                            if (requestedStream) VCamSetRuntimeStatus(@"streamState", @"paused-by-user");
                        }
                    } else {
                        AVPlayer *playerToStart = sVideoPlayer;
                        dispatch_async(sPlayerQueue, ^{
                            @autoreleasepool {
                                [playerToStart play];
                            }
                        });
                        VCamStartVideoFramePumpLocked();
                        if (requestedStream) {
                            VCamSetRuntimeStatus(@"mediaDetail", @"OBS/HLS 直播已连接，等待首个视频帧");
                        }
                    }
                    }
                    // The render thread rebuilds the prepared frame from this
                    // new source; the camera callback never renders it itself.
                    VCamBumpSourceGenerationLocked();
                }
            }

            if (staleLoad) {
                // A newer selection replaced this load while it was decoding.
                // Finish the abandoned player off the shared lock.
                dispatch_async(sPlayerQueue, ^{
                    @autoreleasepool {
                        [player pause];
                        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
                        if (endObserver) [center removeObserver:endObserver];
                        if (streamFailureObserver) [center removeObserver:streamFailureObserver];
                        if (streamStallObserver) [center removeObserver:streamStallObserver];
                    }
                });
            }
        }
    });
}

// Runs on the camera's real-time thread for every preview frame, so it does the
// absolute minimum: pick the newest finished frame for this buffer geometry and
// copy its planes into the buffer IOSurface. No Core Image, no allocation, no
// filesystem, no AVFoundation.
void drawReplacementOntoBuffer(CVPixelBufferRef targetBuffer) {
    drawReplacementOntoBufferWithContext(targetBuffer, nil, nil);
}

void drawReplacementOntoBufferWithContext(CVPixelBufferRef targetBuffer,
                                          NSString *nodeTag,
                                          NSString *clientAppID) {
    if (!targetBuffer) return;
    VCamEnsureState();

    size_t width = CVPixelBufferGetWidth(targetBuffer);
    size_t height = CVPixelBufferGetHeight(targetBuffer);
    OSType format = CVPixelBufferGetPixelFormatType(targetBuffer);
    if (width == 0 || height == 0 || format == 0) return;
    if (!VCamIsCopyablePixelFormat(format)) return;

    CVPixelBufferRef orphans[VCAM_MAX_GEOMETRIES * VCAM_SLOTS_PER_GEOMETRY] = {NULL};
    NSUInteger orphanCount = 0;
    CVPixelBufferRef sourceBuffer = NULL;
    NSInteger geometryIndex = -1;
    uint64_t geometryEpoch = 0;
    NSInteger blitSlot = -1;
    BOOL needPrepare = NO;

    @synchronized (sLock) {
        if (clientAppID.length > 0 && (!sCameraClientAppID || ![sCameraClientAppID isEqualToString:clientAppID])) {
            sCameraClientAppID = [clientAppID copy];
        }
        geometryIndex = VCamGeometryFindLocked(width, height, format);
        if (geometryIndex < 0) {
            geometryIndex = VCamGeometryRegisterLocked(width, height, format, nodeTag,
                                                       orphans, &orphanCount,
                                                       sizeof(orphans) / sizeof(orphans[0]));
        } else {
            VCamUpdateGeometryNodeTagLocked(&sGeometries[geometryIndex], nodeTag);
        }

        BOOL active = sEnabled && sCurrentMode != VCamModeNone;
        if (geometryIndex >= 0) {
            VCamGeometry *geometry = &sGeometries[geometryIndex];
            CFTimeInterval now = CACurrentMediaTime();
            geometry->lastSeenAt = now;
            geometryEpoch = geometry->epoch;
            if (geometry->slotCount == 0 && !geometry->preparing && geometry->nextPrepareAt <= now) {
                needPrepare = YES;
            }
            if (VCamGeometryNeedsRenderLocked(geometry)) VCamRequestPreparedRenderLocked();

            // Present the newest finished render while color changes render asynchronously.
            if (geometry->pendingSlot >= 0) {
                BOOL slotUsable = geometry->pendingSlot < (NSInteger)geometry->slotCount &&
                                  geometry->slots[geometry->pendingSlot].buffer;
                CFTimeInterval age = now - geometry->pendingSince;
                if (slotUsable && (geometry->publishedSlot < 0 || age >= VCAM_PUBLISH_DELAY)) {
                    geometry->publishedSlot = geometry->pendingSlot;
                    geometry->pendingSlot = -1;
                    geometry->pendingSince = 0.0;
                }
            }

            if (active && geometry->publishedSlot >= 0 &&
                geometry->publishedSlot < (NSInteger)geometry->slotCount &&
                geometry->slots[geometry->publishedSlot].buffer) {
                // Retain so the render thread can never recycle it mid-copy.
                sourceBuffer = (CVPixelBufferRef)CFRetain(geometry->slots[geometry->publishedSlot].buffer);
                blitSlot = geometry->publishedSlot;
                geometry->slots[blitSlot].blitCount++;
            } else if (active) {
                geometry->skippedFrames++;
            }
        }
    }

    for (NSUInteger index = 0; index < orphanCount; index++) {
        if (orphans[index]) CVPixelBufferRelease(orphans[index]);
    }

    if (needPrepare) {
        // IOSurface allocation must not run on the camera real-time thread.
        size_t prepareWidth = width;
        size_t prepareHeight = height;
        OSType prepareFormat = format;
        dispatch_async(sRenderQueue, ^{
            VCamPrepareGeometrySlots(prepareWidth, prepareHeight, prepareFormat);
            @synchronized (sLock) {
                if (sEnabled && sCurrentMode != VCamModeNone) VCamRequestPreparedRenderLocked();
            }
        });
    }

    if (!sourceBuffer) return;   // nothing finished for this geometry yet / refused

    CFTimeInterval startedAt = CACurrentMediaTime();
    NSString *failReason = nil;
    BOOL copied = VCamCopyPixelBuffer(sourceBuffer, targetBuffer, &failReason);
    CFTimeInterval costMs = (CACurrentMediaTime() - startedAt) * 1000.0;
    CFRelease(sourceBuffer);

    @synchronized (sLock) {
        if (geometryIndex >= 0) {
            VCamGeometry *geometry = &sGeometries[geometryIndex];
            if (geometry->active && geometry->epoch == geometryEpoch) {
                if (blitSlot >= 0 && blitSlot < (NSInteger)geometry->slotCount &&
                    geometry->slots[blitSlot].blitCount > 0) {
                    geometry->slots[blitSlot].blitCount--;
                }
                if (copied) geometry->replacedFrames++;
                else geometry->skippedFrames++;
            }
        }
        if (!copied) {
            sBlitFailures++;
            sLastBlitFailDetail = [NSString stringWithFormat:@"%@ · %@",
                                   VCamGeometryDescription(width, height, format),
                                   failReason ?: @"lock-failed"];
        }
        sLastBlitCostMs = costMs;
        sBlitCostAvgMs = (sBlitCostAvgMs <= 0.0001) ? costMs : (sBlitCostAvgMs * 0.85 + costMs * 0.15);
        if (costMs > sBlitCostPeakMs) sBlitCostPeakMs = costMs;

        if (copied && !sHasLoggedFirstRender) {
            sHasLoggedFirstRender = YES;
            VCamSetRuntimeStatus(@"replacementRendered", @YES);
            VCamSetRuntimeStatus(@"replacementRenderedAt", [NSDate date]);
            VCamSetRuntimeStatus(@"renderedFrameSize", [NSString stringWithFormat:@"%zux%zu", width, height]);
        }

        // Telemetry for the log screen: camera-thread copy cost versus
        // render-thread cost, plus how many buffer geometries the camera uses.
        CFTimeInterval now = CACurrentMediaTime();
        if (now - sLastTelemetryAt > 1.5) {
            CFTimeInterval dt = (sLastTelemetryAt > 0.0) ? (now - sLastTelemetryAt) : 0.0;
            sLastTelemetryAt = now;
            uint64_t replaced = 0;
            uint64_t skipped = 0;
            NSMutableArray<NSString *> *ringLines = [NSMutableArray array];
            NSUInteger ringNum = 0;
            for (NSUInteger index = 0; index < VCAM_MAX_GEOMETRIES; index++) {
                VCamGeometry *g = &sGeometries[index];
                replaced += g->replacedFrames;
                skipped += g->skippedFrames;
                if (g->active && (now - g->lastSeenAt) <= VCAM_GEOMETRY_IDLE_SECONDS) {
                    ringNum++;
                    NSString *desc = VCamGeometryDescription(g->width, g->height, g->format);
                    NSString *tag = (g->nodeTag[0] != '\0') ? [NSString stringWithUTF8String:g->nodeTag] : @"Node";
                    [ringLines addObject:[NSString stringWithFormat:@"环%lu %@ · %@ · %llu",
                                          (unsigned long)ringNum,
                                          desc,
                                          tag,
                                          (unsigned long long)g->replacedFrames]];
                }
            }
            if (dt > 0.2 && replaced >= sTelemetryPrevReplaced) {
                sSubmitFps = (double)(replaced - sTelemetryPrevReplaced) / dt;
            } else if (dt > 0.2) {
                sSubmitFps = 0.0;
            }
            sTelemetryPrevReplaced = replaced;
            double camIntervalMs = VCamCameraFrameInterval();
            double camFps = (camIntervalMs > 0.5) ? (1000.0 / camIntervalMs) : 0.0;

            VCamSetRuntimeStatus(@"renderCostMs", @(round(sLastRenderCostMs * 10.0) / 10.0));
            VCamSetRuntimeStatus(@"renderAvgMs", @(round(sRenderCostAvgMs * 10.0) / 10.0));
            VCamSetRuntimeStatus(@"renderPeakMs", @(round(sRenderCostPeakMs * 10.0) / 10.0));
            VCamSetRuntimeStatus(@"blitCostMs", @(round(sLastBlitCostMs * 10.0) / 10.0));
            VCamSetRuntimeStatus(@"blitAvgMs", @(round(sBlitCostAvgMs * 10.0) / 10.0));
            VCamSetRuntimeStatus(@"blitPeakMs", @(round(sBlitCostPeakMs * 10.0) / 10.0));
            VCamSetRuntimeStatus(@"cameraFps", @(round(camFps * 10.0) / 10.0));
            VCamSetRuntimeStatus(@"submitFps", @(round(sSubmitFps * 10.0) / 10.0));
            VCamSetRuntimeStatus(@"preparedFrames", @(replaced));
            VCamSetRuntimeStatus(@"skippedFrames", @(skipped));
            VCamSetRuntimeStatus(@"blitFailures", @(sBlitFailures));
            if (sLastBlitFailDetail.length) VCamSetRuntimeStatus(@"blitFailDetail", sLastBlitFailDetail);
            VCamSetRuntimeStatus(@"cameraGeometry", sCurrentGeometryDescription ?: @"unknown");
            VCamSetRuntimeStatus(@"geometryVariants", @(VCamActiveGeometryCountLocked()));
            VCamSetRuntimeStatus(@"geometryMax", @(VCAM_MAX_GEOMETRIES));
            VCamSetRuntimeStatus(@"geometryRings", [ringLines copy]);
            VCamSetRuntimeStatus(@"geometrySwitches", @(sGeometrySwitches));
            VCamSetRuntimeStatus(@"geometryRefused", @(sGeometryRefused));
            if (sLastRefusedGeometryDetail.length) VCamSetRuntimeStatus(@"refusedDetail", sLastRefusedGeometryDetail);
            if (sCameraClientAppID.length) VCamSetRuntimeStatus(@"clientAppID", sCameraClientAppID);
        }
    }
}

// ---------------------------------------------------------------------------
// Face light (0.1.75): the picker pill samples a screen color in SpringBoard;
// here we detect faces in the replacement content at ~10 Hz and the render
// thread composites a colored radial "screen light" over each tracked face.
//
// Detection never touches the camera real-time thread: it runs on
// sFaceScanQueue (utility QoS) against a downscaled copy of the latest
// published frame (or the selected photo). Between detections the smoothed
// boxes are extrapolated by their estimated velocity (capped at 0.2 s) and
// fade out shortly after a face leaves, so the light lingers briefly instead
// of popping.

static BOOL VCamFaceTracksActiveLocked(void) {
    CFTimeInterval now = CACurrentMediaTime();
    for (NSUInteger i = 0; i < VCAM_MAX_FACES; i++) {
        if (sFaceTracks[i].used &&
            (sCurrentMode == VCamModeImage || now - sFaceTracks[i].lastSeenAt <= VCAM_FACE_EXPIRE_AFTER)) {
            return YES;
        }
    }
    return NO;
}

static void VCamScanFaces(void) {
    @autoreleasepool {
        CFTimeInterval startedAt = CACurrentMediaTime();
        CGImageRef source = NULL;
        CGAffineTransform videoTransform = CGAffineTransformIdentity;
        uint64_t generation = 0;
        BOOL needFaceScan = NO;

        @synchronized (sLock) {
            BOOL wasLightActive = VCamFaceLightIsActiveLocked();
            CGFloat prevIntensity = sFaceLightIntensity;
            uint32_t prevColor = sFaceLightColorRGB;
            CGPoint prevPicker = sFaceLightPickerPoint;
            CGFloat prevExposure = sExposureEV;
            CGFloat prevBrightness = sBrightness;
            CGFloat prevContrast = sContrast;
            CGFloat prevSaturation = sSaturation;
            CGFloat prevWarmth = sWarmth;

            BOOL fastStateAvailable = VCamReadFastFaceLightState(NULL, NULL, NULL, NULL, NULL);
            if (fastStateAvailable) {
                VCamSyncFastFaceLightStateLocked();
            } else {
                id enabledValue = VCamCopySetting(VCamFaceLightEnabledKey);
                sFaceLightEnabled = [enabledValue respondsToSelector:@selector(boolValue)] ? [enabledValue boolValue] : NO;
                sFaceLightIntensity =
                    MAX(0.0, MIN(2.0, VCamNumber(VCamCopySetting(VCamFaceLightIntensityKey), sFaceLightIntensity)));
                id colorValue = VCamCopySetting(VCamFaceLightColorKey);
                if ([colorValue isKindOfClass:NSNumber.class]) {
                    sFaceLightColorRGB = (uint32_t)MAX(0, MIN(0xFFFFFF, [colorValue integerValue]));
                    sFaceLightHasColor = YES;
                }
                id pickerX = VCamCopySetting(VCamFaceLightPickerXKey);
                id pickerY = VCamCopySetting(VCamFaceLightPickerYKey);
                if ([pickerX respondsToSelector:@selector(doubleValue)] && [pickerY respondsToSelector:@selector(doubleValue)]) {
                    sFaceLightPickerPoint = CGPointMake([pickerX doubleValue], [pickerY doubleValue]);
                }
            }

            sExposureEV = MAX(-2.0, MIN(2.0, VCamNumber(VCamCopySetting(VCamExposureEVKey), sExposureEV)));
            sBrightness = MAX(-0.5, MIN(0.5, VCamNumber(VCamCopySetting(VCamBrightnessKey), sBrightness)));
            sContrast = MAX(0.5, MIN(2.0, VCamNumber(VCamCopySetting(VCamContrastKey), sContrast)));
            sSaturation = MAX(0.0, MIN(2.0, VCamNumber(VCamCopySetting(VCamSaturationKey), sSaturation)));
            sWarmth = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamWarmthKey), sWarmth)));

            BOOL lightActive = VCamFaceLightIsActiveLocked();
            BOOL settingsChanged = VCamFaceLightAppearanceChangedLocked(wasLightActive, prevIntensity, prevColor, prevPicker) ||
                                   (fabs(prevExposure - sExposureEV) > 0.005) ||
                                   (fabs(prevBrightness - sBrightness) > 0.005) ||
                                   (fabs(prevContrast - sContrast) > 0.005) ||
                                   (fabs(prevSaturation - sSaturation) > 0.005) ||
                                   (fabs(prevWarmth - sWarmth) > 0.005);
            if (wasLightActive && !lightActive) {
                VCamSetRuntimeStatus(@"faceLight", @NO);
            }

            generation = sMediaContentGeneration;
            CFTimeInterval now = CACurrentMediaTime();
            BOOL expiredTrack = NO;
            if (sCurrentMode != VCamModeImage) {
                for (NSUInteger i = 0; i < VCAM_MAX_FACES; i++) {
                    if (sFaceTracks[i].used && now - sFaceTracks[i].lastSeenAt > VCAM_FACE_EXPIRE_AFTER) {
                        sFaceTracks[i].used = NO;
                        expiredTrack = YES;
                    }
                }
            }

            if ((settingsChanged || (lightActive && expiredTrack)) && sEnabled && sCurrentMode != VCamModeNone) {
                VCamBumpSourceGenerationLocked();
            }

            if (sEnabled && sCurrentMode != VCamModeNone) {
                needFaceScan = VCamFaceLightIsActiveLocked() &&
                    (generation != sFaceScannedGeneration ||
                     (sCurrentMode != VCamModeImage && !VCamFaceTracksActiveLocked()));
                if (needFaceScan) {
                    if (sCurrentMode == VCamModeVideo) {
                        if (sCurrentVideoCGImage) {
                            source = CGImageRetain(sCurrentVideoCGImage);
                            videoTransform = sVideoPreferredTransform;
                        }
                    } else if (sCurrentMode == VCamModeImage) {
                        if (sReplacementImage.CGImage) source = CGImageRetain(sReplacementImage.CGImage);
                    }
                }
            }
        }

        if (!source || !needFaceScan) {
            if (source) CGImageRelease(source);
            return;
        }

        // Downscale to a compact working image for Vision (keeps the request
        // inside a ~2-4 ms budget even on A12-class hardware).
        CIImage *ciSource = [CIImage imageWithCGImage:source];
        CGImageRelease(source);
        if (!ciSource) return;
        if (!CGAffineTransformIsIdentity(videoTransform)) {
            ciSource = [ciSource imageByApplyingTransform:videoTransform];
        }
        CGRect srcExtent = ciSource.extent;
        if (CGRectIsEmpty(srcExtent) || CGRectIsInfinite(srcExtent) ||
            srcExtent.size.width < 64.0 || srcExtent.size.height < 64.0) {
            return;
        }
        ciSource = [ciSource imageByApplyingTransform:CGAffineTransformMakeTranslation(-srcExtent.origin.x,
                                                                                       -srcExtent.origin.y)];
        CGFloat srcW = srcExtent.size.width;
        CGFloat srcH = srcExtent.size.height;
        CGFloat workScale = MIN(1.0, VCAM_FACE_WORK_MAX_EDGE / MAX(srcW, srcH));
        if (workScale < 0.999) {
            ciSource = [ciSource imageByApplyingTransform:CGAffineTransformMakeScale(workScale, workScale)];
        }

        VNImageRequestHandler *handler =
            [[VNImageRequestHandler alloc] initWithCIImage:ciSource
                                               orientation:kCGImagePropertyOrientationUp
                                                   options:[NSDictionary dictionary]];
        // VNDetectFaceRectanglesRequest is the Vision 18 successor of
        // VNRecognizeFaceRequest (removed from the 18.x SDK) and exists back
        // to iOS 11, so one code path builds against both SDK generations.
        VNDetectFaceRectanglesRequest *request = [[VNDetectFaceRectanglesRequest alloc] init];
        NSError *error = nil;
        BOOL succeeded = [handler performRequests:@[request] error:&error];

        @synchronized (sLock) {
            if (!sEnabled || sCurrentMode == VCamModeNone || !VCamFaceLightIsActiveLocked()) return;
            CFTimeInterval now = CACurrentMediaTime();
            if (succeeded) {
                sFaceScannedGeneration = generation;
                NSArray<VNFaceObservation *> *observations = request.results;

                // Largest faces claim the track slots first, so a crowd never
                // pushes out the person in front of the camera. Descending by
                // box area; keep the comparison inside a plain block — a
                // multi-part NSNumber selector would not parse here.
                NSArray<VNFaceObservation *> *sorted = [observations sortedArrayUsingComparator:
                    ^NSComparisonResult(id a, id b) {
                        CGFloat areaA = CGRectGetWidth([a boundingBox]) * CGRectGetHeight([a boundingBox]);
                        CGFloat areaB = CGRectGetWidth([b boundingBox]) * CGRectGetHeight([b boundingBox]);
                        if (areaA > areaB) return NSOrderedAscending;
                        if (areaA < areaB) return NSOrderedDescending;
                        return NSOrderedSame;
                    }];
                BOOL updatedTracks = NO;
                BOOL claimed[VCAM_MAX_FACES] = {NO};
                for (VNFaceObservation *observation in sorted) {
                    CGRect box = observation.boundingBox;   // normalized, lower-left origin (+Y up)
                    CGFloat ocx = CGRectGetMidX(box);
                    CGFloat ocy = CGRectGetMidY(box);

                    VCamFaceTrack *match = NULL;
                    NSInteger matchIdx = -1;
                    CGFloat bestDist = INFINITY;
                    for (NSUInteger i = 0; i < VCAM_MAX_FACES; i++) {
                        if (!sFaceTracks[i].used || claimed[i]) continue;
                        CGFloat dx = ocx - sFaceTracks[i].cx;
                        CGFloat dy = ocy - sFaceTracks[i].cy;
                        CGFloat dist = sqrt(dx * dx + dy * dy);
                        if (dist < bestDist) {
                            bestDist = dist;
                            match = &sFaceTracks[i];
                            matchIdx = (NSInteger)i;
                        }
                    }
                    if (match && bestDist > 0.25) {
                        match = NULL;
                        matchIdx = -1;
                    }
                    if (!match) {
                        for (NSUInteger i = 0; i < VCAM_MAX_FACES; i++) {
                            if (!sFaceTracks[i].used && !claimed[i]) {
                                match = &sFaceTracks[i];
                                matchIdx = (NSInteger)i;
                                match->used = YES;
                                match->lastSeenAt = 0.0;
                                break;
                            }
                        }
                    }
                    if (!match || matchIdx < 0) break;   // all slots taken by larger faces
                    claimed[matchIdx] = YES;

                    CGFloat obsRoll = 0.0;
                    CGFloat obsYaw = 0.0;
                    CGFloat obsPitch = 0.0;
                    if ([observation respondsToSelector:@selector(roll)] && observation.roll) {
                        obsRoll = [observation.roll doubleValue];
                    }
                    if ([observation respondsToSelector:@selector(yaw)] && observation.yaw) {
                        obsYaw = [observation.yaw doubleValue];
                    }
                    if ([observation respondsToSelector:@selector(pitch)] && observation.pitch) {
                        obsPitch = [observation.pitch doubleValue];
                    }
                    obsRoll = isfinite(obsRoll) ? MAX(-M_PI, MIN(M_PI, obsRoll)) : 0.0;
                    obsYaw = isfinite(obsYaw) ? MAX(-1.1, MIN(1.1, obsYaw)) : 0.0;
                    obsPitch = isfinite(obsPitch) ? MAX(-0.8, MIN(0.8, obsPitch)) : 0.0;

                    if (match->lastSeenAt == 0.0) {
                        match->cx = ocx;
                        match->cy = ocy;
                        match->w = box.size.width;
                        match->h = box.size.height;
                        match->vx = 0;
                        match->vy = 0;
                        match->roll = obsRoll;
                        match->yaw = obsYaw;
                        match->pitch = obsPitch;
                    } else {
                        const CGFloat posAlpha = 0.55f;
                        const CGFloat sizeAlpha = 0.72f;
                        const CGFloat poseAlpha = 0.42f;
                        CGFloat newCx = match->cx + (ocx - match->cx) * posAlpha;
                        CGFloat newCy = match->cy + (ocy - match->cy) * posAlpha;
                        CFTimeInterval dt = now - match->lastSeenAt;
                        if (dt >= 0.02) {
                            match->vx = (newCx - match->cx) / dt;
                            match->vy = (newCy - match->cy) / dt;
                            if (fabs(match->vx) > 3.0) match->vx = (match->vx > 0.0) ? 3.0 : -3.0;
                            if (fabs(match->vy) > 3.0) match->vy = (match->vy > 0.0) ? 3.0 : -3.0;
                        }
                        match->cx = newCx;
                        match->cy = newCy;
                        match->w += (box.size.width - match->w) * sizeAlpha;
                        match->h += (box.size.height - match->h) * sizeAlpha;
                        CGFloat rollDiff = obsRoll - match->roll;
                        while (rollDiff > M_PI) rollDiff -= 2.0 * M_PI;
                        while (rollDiff < -M_PI) rollDiff += 2.0 * M_PI;
                        match->roll += rollDiff * poseAlpha;
                        match->yaw += (obsYaw - match->yaw) * poseAlpha;
                        match->pitch += (obsPitch - match->pitch) * poseAlpha;
                    }
                    match->lastSeenAt = now;
                    updatedTracks = YES;
                }

                if (updatedTracks && sEnabled && sCurrentMode != VCamModeNone) {
                    VCamBumpSourceGenerationLocked();
                }

                if (observations.count == 0) {
                    sFaceScanMisses++;
                } else {
                    sFaceScanMisses = 0;
                }
                if (sFaceScanError) {
                    sFaceScanError = nil;
                    VCamSetRuntimeStatus(@"faceScanError", nil);
                }
            } else {
                sFaceScanMisses++;
                sFaceScanError = error.localizedDescription ?: @"Vision 请求失败";
            }

            if (sFaceLightEnabled && now - sLastFaceTelemetryAt > 2.0) {
                sLastFaceTelemetryAt = now;
                NSUInteger activeFaces = 0;
                CGFloat primaryFacePct = 0.0;
                for (NSUInteger i = 0; i < VCAM_MAX_FACES; i++) {
                    if (sFaceTracks[i].used) {
                        activeFaces++;
                        CGFloat pct = MAX(sFaceTracks[i].w, sFaceTracks[i].h) * 100.0;
                        if (pct > primaryFacePct) primaryFacePct = pct;
                    }
                }
                VCamSetRuntimeStatus(@"faceLight", @YES);
                VCamSetRuntimeStatus(@"faceCount", @(activeFaces));
                VCamSetRuntimeStatus(@"faceSizePct", @((long)llround(primaryFacePct)));
                VCamSetRuntimeStatus(@"faceScanMs", @((long)llround(sLastFaceScanCostMs)));
                VCamSetRuntimeStatus(@"faceLightColor",
                                     [NSString stringWithFormat:@"#%06X", sFaceLightHasColor ? sFaceLightColorRGB : 0xFFFFFFu]);
                if (sFaceScanError.length) VCamSetRuntimeStatus(@"faceScanError", sFaceScanError);
            }
        }
        (void)generation;

        CFTimeInterval costMs = (CACurrentMediaTime() - startedAt) * 1000.0;
        if (sFaceLightEnabled) {
            @synchronized (sLock) {
                sLastFaceScanCostMs = costMs;
            }
        }
    }
}

static CIImage *VCamApplyColorEnhancementsToImage(CIImage *image, CGRect targetRect) {
    if (!image) return nil;
    CGFloat exposure = 0.0;
    CGFloat brightness = 0.0;
    CGFloat contrast = 1.0;
    CGFloat saturation = 1.0;
    CGFloat warmth = 0.0;
    @synchronized (sLock) {
        exposure = sExposureEV;
        brightness = sBrightness;
        contrast = sContrast;
        saturation = sSaturation;
        warmth = sWarmth;
    }

    CIImage *result = image;
    CGFloat totalExposure = MAX(-2.0, MIN(2.0, exposure));
    if (fabs(totalExposure) > 0.005) {
        CIFilter *expFilter = [CIFilter filterWithName:@"CIExposureAdjust"];
        if (expFilter) {
            [expFilter setValue:result forKey:kCIInputImageKey];
            [expFilter setValue:@(totalExposure) forKey:kCIInputEVKey];
            if (expFilter.outputImage) result = [expFilter.outputImage imageByCroppingToRect:targetRect];
        }
    }

    if (fabs(brightness) > 0.005 || fabs(contrast - 1.0) > 0.005 || fabs(saturation - 1.0) > 0.005) {
        CIFilter *colorFilter = [CIFilter filterWithName:@"CIColorControls"];
        if (colorFilter) {
            [colorFilter setValue:result forKey:kCIInputImageKey];
            [colorFilter setValue:@(brightness) forKey:kCIInputBrightnessKey];
            [colorFilter setValue:@(contrast) forKey:kCIInputContrastKey];
            [colorFilter setValue:@(saturation) forKey:kCIInputSaturationKey];
            if (colorFilter.outputImage) result = [colorFilter.outputImage imageByCroppingToRect:targetRect];
        }
    }

    CGFloat totalTempDelta = -warmth * 2200.0;
    if (fabs(totalTempDelta) > 15.0) {
        CIFilter *tempFilter = [CIFilter filterWithName:@"CITemperatureAndTint"];
        if (tempFilter) {
            CGFloat targetTemp = MAX(3200.0, MIN(9800.0, 6500.0 + totalTempDelta));
            [tempFilter setValue:result forKey:kCIInputImageKey];
            [tempFilter setValue:[CIVector vectorWithX:6500.0 Y:0.0] forKey:@"inputNeutral"];
            [tempFilter setValue:[CIVector vectorWithX:targetTemp Y:0.0] forKey:@"inputTargetNeutral"];
            if (tempFilter.outputImage) result = [tempFilter.outputImage imageByCroppingToRect:targetRect];
        }
    }
    return result;
}

// Physically-based screen-cast face light (0.1.81):
// Decouples 3D face geometry (oriented anatomical oval, head roll/yaw/pitch,
// nose-bridge relief, and image-derived micro-normals) from surface material
// reflectance (linear albedo-coupled diffuse, dark-feature protection for
// pupils/brows/hair, soft skin-chromaticity perimeter rejection, and pure
// screen-colored dielectric skin specular sheen with filmic highlight roll-off).
static CIKernel *VCamScreenFaceLightKernel(void) {
    static CIKernel *sKernel = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *source =
            @"kernel vec4 vcamScreenFaceLight(sampler src, vec4 faceGeom, vec4 facePose, vec4 lightDirAmp, vec4 lightColorLin, vec4 screenParams) {\n"
            @"    vec2 p = destCoord();\n"
            @"    vec4 baseSample = sample(src, samplerTransform(src, p));\n"
            @"    vec3 baseLin = max(baseSample.rgb, vec3(0.0));\n"
            @"    vec2 d = p - faceGeom.xy;\n"
            @"    vec2 local = vec2(d.x * facePose.x + d.y * facePose.y,\n"
            @"                     -d.x * facePose.y + d.y * facePose.x);\n"
            @"    vec2 uv = vec2(local.x / max(faceGeom.z, 1.0),\n"
            @"                   local.y / max(faceGeom.w, 1.0));\n"
            @"    // 0.1.110 user-tuned screen face-light mask (top=1.15, bot=1.10 -> elRy=1.125,\n"
            @"    // yOff=0.025, rx=0.90, feather=0.30, side=0.25, neck=0.50)\n"
            @"    float elRy = 1.125;\n"
            @"    float fy = (uv.y - 0.025) / elRy;\n"
            @"    float lowerTaper = smoothstep(0.0, 0.95, -fy);\n"
            @"    float upperTaper = smoothstep(0.0, 1.00,  fy);\n"
            @"    float rxW = max(0.20, 0.90 * (1.0 - 0.12 * lowerTaper - 0.10 * upperTaper));\n"
            @"    float fn = uv.x / rxW;\n"
            @"    float superD = pow(max(abs(fn), 0.0001), 2.05) + pow(max(abs(fy), 0.0001), 1.95);\n"
            @"    float neckX = uv.x / 0.46;\n"
            @"    float neckY = (uv.y + 1.02) / 0.46;\n"
            @"    float neckD2 = neckX * neckX + neckY * neckY;\n"
            @"    if (superD >= 1.08 && neckD2 >= 1.05) {\n"
            @"        return baseSample;\n"
            @"    }\n"
            @"    float rFace = pow(max(superD, 0.0001), 0.495);\n"
            @"    float sideSoft = 1.0 - 0.25 * smoothstep(0.25, 0.96, abs(fn));\n"
            @"    float faceEnvelope = (1.0 - smoothstep(0.30, 1.0, rFace)) * sideSoft;\n"
            @"    float neckEnv = (1.0 - smoothstep(0.15, 1.0, sqrt(max(neckD2, 0.0001))))\n"
            @"                  * smoothstep(0.36, 0.64, -uv.y) * 0.50;\n"
            @"    float totalEnvelope = max(faceEnvelope, neckEnv);\n"
            @"    if (totalEnvelope <= 0.001) {\n"
            @"        return baseSample;\n"
            @"    }\n"
            @"    vec2 nXY = vec2(clamp(fn, -1.0, 1.0), clamp(fy, -1.0, 1.0)) * 0.82;\n"
            @"    nXY.x += facePose.z * 0.32;\n"
            @"    nXY.y += facePose.w * 0.24;\n"
            @"    // 0.1.103 anatomical relief in Core Image +Y-up coordinates (aligned with eyeL/eyeR=+0.14, forehead=+0.18..+0.55)\n"
            @"    float noseBridge = exp(-((uv.x * uv.x) / 0.008 + ((uv.y - 0.08) * (uv.y - 0.08)) / 0.055));\n"
            @"    float noseTip = exp(-((uv.x * uv.x) / 0.012 + ((uv.y + 0.14) * (uv.y + 0.14)) / 0.018));\n"
            @"    float noseGeo = noseBridge * 0.55 + noseTip * 0.45;\n"
            @"    float eyeSock = -(exp(-(((uv.x + 0.22) * (uv.x + 0.22)) / 0.012 + ((uv.y - 0.16) * (uv.y - 0.16)) / 0.02))\n"
            @"                    + exp(-(((uv.x - 0.22) * (uv.x - 0.22)) / 0.012 + ((uv.y - 0.16) * (uv.y - 0.16)) / 0.02))) * 0.30;\n"
            @"    float brow = exp(-((uv.x * uv.x) / 0.04 + ((uv.y - 0.30) * (uv.y - 0.30)) / 0.012)) * 0.18;\n"
            @"    float cheek = (exp(-(((uv.x + 0.35) * (uv.x + 0.35)) / 0.02 + ((uv.y + 0.04) * (uv.y + 0.04)) / 0.04))\n"
            @"                 + exp(-(((uv.x - 0.35) * (uv.x - 0.35)) / 0.02 + ((uv.y + 0.04) * (uv.y + 0.04)) / 0.04))) * 0.14;\n"
            @"    float chin = exp(-((uv.x * uv.x) / 0.025 + ((uv.y + 0.48) * (uv.y + 0.48)) / 0.03)) * 0.22;\n"
            @"    float geoNX = uv.x * (noseGeo * 0.65 + cheek * 0.30 + brow * 0.25 + chin * 0.20);\n"
            @"    float geoNY = brow * 0.45 + eyeSock * 0.55 - noseTip * 0.45 - chin * 0.35 + cheek * 0.08;\n"
            @"    vec2 nFull = nXY + vec2(geoNX, geoNY);\n"
            @"    float nZ = sqrt(max(0.08, 1.0 - min(0.92, dot(nFull, nFull))));\n"
            @"    float stepPx = screenParams.x;\n"
            @"    vec3 cR = max(sample(src, samplerTransform(src, p + vec2(stepPx, 0.0))).rgb, vec3(0.0));\n"
            @"    vec3 cL = max(sample(src, samplerTransform(src, p - vec2(stepPx, 0.0))).rgb, vec3(0.0));\n"
            @"    vec3 cU = max(sample(src, samplerTransform(src, p + vec2(0.0, stepPx))).rgb, vec3(0.0));\n"
            @"    vec3 cD = max(sample(src, samplerTransform(src, p - vec2(0.0, stepPx))).rgb, vec3(0.0));\n"
            @"    vec3 lumaW = vec3(0.2126, 0.7152, 0.0722);\n"
            @"    float yR = sqrt(max(dot(cR, lumaW), 0.0));\n"
            @"    float yL = sqrt(max(dot(cL, lumaW), 0.0));\n"
            @"    float yU = sqrt(max(dot(cU, lumaW), 0.0));\n"
            @"    float yD = sqrt(max(dot(cD, lumaW), 0.0));\n"
            @"    vec2 gradImg = vec2(yL - yR, yD - yU);\n"
            @"    vec2 gradLocal = vec2(gradImg.x * facePose.x + gradImg.y * facePose.y,\n"
            @"                         -gradImg.x * facePose.y + gradImg.y * facePose.x);\n"
            @"    float gradLen = length(gradLocal);\n"
            @"    vec2 microN = (gradLen > 0.001) ? (gradLocal * (min(gradLen, 0.28) / gradLen)) : vec2(0.0);\n"
            @"    vec3 nLocal = normalize(vec3(nFull.x + microN.x * 1.0,\n"
            @"                                 nFull.y + microN.y * 1.0,\n"
            @"                                 nZ));\n"
            @"    vec3 lWorld = lightDirAmp.xyz;\n"
            @"    vec3 lLocal = normalize(vec3(lWorld.x * facePose.x + lWorld.y * facePose.y,\n"
            @"                                -lWorld.x * facePose.y + lWorld.y * facePose.x,\n"
            @"                                 lWorld.z));\n"
            @"    float nDotL = dot(nLocal, lLocal);\n"
            @"    float wrap = 0.58;\n"
            @"    float diffIrr = pow(max(clamp((nDotL + wrap) / (1.0 + wrap), 0.0, 1.0), 0.0001), 1.15);\n"
            @"    float sssWrap = clamp((nDotL + 0.75) / 1.75, 0.0, 1.0);\n"
            @"    float irradiance = mix(diffIrr, sssWrap, 0.22) * totalEnvelope;\n"
            @"    float yLin = max(dot(baseLin, lumaW), 0.0);\n"
            @"    vec3 srgbProxy = pow(max(baseLin, vec3(0.0001)), vec3(0.4545));\n"
            @"    float cb = -0.168736 * srgbProxy.r - 0.331264 * srgbProxy.g + 0.500000 * srgbProxy.b + 0.5;\n"
            @"    float cr =  0.500000 * srgbProxy.r - 0.418688 * srgbProxy.g - 0.081312 * srgbProxy.b + 0.5;\n"
            @"    float dCb = (cb - 0.415) / 0.135;\n"
            @"    float dCr = (cr - 0.585) / 0.145;\n"
            @"    float skinDist2 = dCb * dCb + dCr * dCr;\n"
            @"    float skinHueMask = exp(-0.55 * max(0.0, skinDist2 - 0.35));\n"
            @"    float darkProtect = smoothstep(0.012, 0.11, yLin);\n"
            @"    float coreBias = 1.0 - smoothstep(0.45, 0.95, rFace);\n"
            @"    float materialMask = mix(skinHueMask, max(skinHueMask, 0.72), coreBias) * (0.18 + 0.82 * darkProtect);\n"
            @"    float amp = lightDirAmp.w;\n"
            @"    vec3 lightCol = lightColorLin.rgb;\n"
            @"    float chroma = lightColorLin.w;\n"
            @"    // 0.1.113 6-color real-phone-screen calibration (White/Red/Cyan/Blue/Green/Yellow)\n"
            @"    float gAbs = max(lightCol.g - 0.5 * (lightCol.r + lightCol.b), 0.0);\n"
            @"    float rPen = max(lightCol.r - 0.5 * (lightCol.g + lightCol.b), 0.0);\n"
            @"    float bSurf = max(lightCol.b - 0.5 * (lightCol.r + lightCol.g), 0.0);\n"
            @"    irradiance *= clamp(1.0 + 0.06 * rPen + 0.08 * gAbs - 0.14 * bSurf, 0.70, 1.20);\n"
            @"    float litWeight = clamp(irradiance * materialMask * amp, 0.0, 1.20);\n"
            @"    float dom = clamp(litWeight * chroma * screenParams.w, 0.0, 0.45);\n"
            @"    vec3 chromaFilter = mix(vec3(1.0), mix(vec3(0.10), lightCol, 0.90), dom);\n"
            @"    vec3 ambientLit = baseLin * chromaFilter;\n"
            @"    vec3 diffuseAlbedo = mix(vec3(yLin), baseLin, 0.52);\n"
            @"    vec3 effectiveAlbedo = diffuseAlbedo + vec3(0.045) * darkProtect * (0.45 + 0.55 * skinHueMask);\n"
            @"    vec3 diffuseAdd = effectiveAlbedo * lightCol * (litWeight * 0.18);\n"
            @"    vec3 vLocal = vec3(0.0, 0.0, 1.0);\n"
            @"    vec3 hLocal = normalize(lLocal + vLocal);\n"
            @"    float nDotH = max(dot(nLocal, hLocal), 0.0);\n"
            @"    float nDotV = max(dot(nLocal, vLocal), 0.0);\n"
            @"    float fresnel = 0.03 + 0.97 * pow(max(1.0 - nDotV, 0.0001), 4.0);\n"
            @"    float broadSheen = pow(max(nDotH, 0.0001), 7.0) * 0.55;\n"
            @"    float tightSpec = pow(max(nDotH, 0.0001), 24.0) * 0.15;\n"
            @"    float eyeL = exp(-(((uv.x + 0.30) * (uv.x + 0.30)) / 0.032 + ((uv.y - 0.14) * (uv.y - 0.14)) / 0.022));\n"
            @"    float eyeR = exp(-(((uv.x - 0.30) * (uv.x - 0.30)) / 0.032 + ((uv.y - 0.14) * (uv.y - 0.14)) / 0.022));\n"
            @"    float eyeSuppress = 1.0 - 0.78 * clamp(eyeL + eyeR, 0.0, 1.0);\n"
            @"    float foreheadZone = smoothstep(0.18, 0.55, uv.y) * (1.0 - smoothstep(0.45, 0.85, abs(uv.x)));\n"
            @"    float tZoneBoost = 1.0 + 0.55 * noseGeo + 0.25 * foreheadZone;\n"
            @"    float specTerm = (broadSheen + tightSpec) * (0.65 + 1.8 * fresnel) * eyeSuppress * tZoneBoost * (1.0 + 0.7 * bSurf);\n"
            @"    vec3 specularAdd = lightCol * (specTerm * irradiance * materialMask * darkProtect * amp * screenParams.z);\n"
            @"    vec3 totalLin = ambientLit + diffuseAdd + specularAdd;\n"
            @"    vec3 excess = max(totalLin - vec3(0.78), vec3(0.0));\n"
            @"    vec3 compressed = min(totalLin, vec3(0.78)) + (excess / (vec3(1.0) + excess * 1.45)) * 0.28;\n"
            @"    vec3 finalLin = mix(baseLin, compressed, clamp(totalEnvelope * 1.35, 0.0, 1.0));\n"
            @"    return vec4(finalLin, baseSample.a);\n"
            @"}\n";
        sKernel = [CIKernel kernelWithString:source];
        if (!sKernel) {
            NSLog(@"[VCam] failed to compile vcamScreenFaceLight CIKernel; using CIFilter fallback");
        }
    });
    return sKernel;
}

// The picker pill (SpringBoard) reports where it sits on screen; the 3D light
// direction points from the face toward the screen position so diffuse shading
// and dielectric skin sheen follow where the user aims the picker.
struct VCamFaceLightSpot {
    CGPoint center;   // ring CI coordinates (+Y up), shifted slightly toward forehead
    CGFloat rx;       // horizontal semi-axis (face-local U)
    CGFloat ry;       // vertical semi-axis (face-local V)
    CGFloat eqDiameter;
    CGFloat totalRoll;
    CGFloat yaw;
    CGFloat pitch;
    CGFloat innerRadius;
    CGFloat outerRadius;
    CGFloat alpha;
};

static CIImage *VCamApplyFaceLightToImage(CIImage *image,
                                          CGRect targetRect,
                                          CGSize contentSize,
                                          CGFloat uniformScale,
                                          CGAffineTransform contentToRing) {
    struct VCamFaceLightSpot spots[VCAM_MAX_FACES];
    int spotCount = 0;
    uint32_t colorRGB = 0xFFFFFFu;
    CGFloat peak = 1.0;
    CGPoint picker = CGPointMake(0.5, 0.35);
    CGFloat contentRot = atan2(contentToRing.b, contentToRing.a);

    @synchronized (sLock) {
        if (!VCamFaceLightIsActiveLocked() || !sEnabled || sCurrentMode == VCamModeNone) return image;
        colorRGB = sFaceLightHasColor ? sFaceLightColorRGB : 0xFFFFFFu;
        peak = MIN(2.0, 1.0 * sFaceLightIntensity);
        picker = sFaceLightPickerPoint;
        BOOL isStaticImage = (sCurrentMode == VCamModeImage);
        CFTimeInterval now = CACurrentMediaTime();
        for (NSUInteger i = 0; i < VCAM_MAX_FACES; i++) {
            VCamFaceTrack *track = &sFaceTracks[i];
            if (!track->used) continue;
            CFTimeInterval age = now - track->lastSeenAt;
            if (!isStaticImage && (age < 0.0 || age > VCAM_FACE_EXPIRE_AFTER)) continue;
            CGFloat fade = (isStaticImage || age <= VCAM_FACE_HIT_TTL)
                ? 1.0
                : MAX(0.0, 1.0 - (age - VCAM_FACE_HIT_TTL) / (VCAM_FACE_EXPIRE_AFTER - VCAM_FACE_HIT_TTL));
            if (fade <= 0.01) continue;
            CGFloat glide = isStaticImage ? 0.0 : MIN(MAX(0.0, age), VCAM_FACE_EXTRAPOLATE_CAP);
            CGFloat ex = track->cx + track->vx * glide;
            CGFloat ey = track->cy + track->vy * glide;
            if (ex < 0.02 || ex > 0.98 || ey < 0.02 || ey > 0.98) continue;

            // Vision VNFaceObservation boundingBox uses lower-left origin (+Y up),
            // which matches Core Image's +Y up coordinate space directly.
            CGPoint contentPoint = CGPointMake(ex * contentSize.width,
                                               ey * contentSize.height);
            CGPoint ringCenter = CGPointApplyAffineTransform(contentPoint, contentToRing);
            // Measure actual transformed face size in ring buffer coordinates so
            // face light range strictly matches the detected face size.
            CGFloat faceW = track->w * contentSize.width * uniformScale;
            CGFloat faceH = track->h * contentSize.height * uniformScale;
            CGFloat eqDiameter = sqrt(MAX(1.0, faceW * faceH));
            CGFloat maxSpan = MAX(faceW, faceH);
            CGFloat totalRoll = contentRot + track->roll;
            // Vision's face box stops around the brow line; shift center +7% along
            // face +V so the anatomical oval covers chin, cheeks, and forehead.
            CGFloat foreheadShift = faceH * 0.07;
            ringCenter.x += -sin(totalRoll) * foreheadShift;
            ringCenter.y +=  cos(totalRoll) * foreheadShift;

            // +1/3 area over 0.1.77 => radius scales by sqrt(4/3) ≈ 1.1547.
            const CGFloat radiusScale = 1.1547005383792515;
            spots[spotCount].center = ringCenter;
            spots[spotCount].rx = MAX(14.0, faceW * 0.62 * radiusScale);
            spots[spotCount].ry = MAX(18.0, faceH * 0.74 * radiusScale);
            spots[spotCount].eqDiameter = eqDiameter;
            spots[spotCount].totalRoll = totalRoll;
            spots[spotCount].yaw = track->yaw;
            spots[spotCount].pitch = track->pitch;
            spots[spotCount].innerRadius = MAX(5.0, eqDiameter * 0.15 * radiusScale);
            spots[spotCount].outerRadius = MAX(16.0, (eqDiameter * 0.42 + maxSpan * 0.12) * radiusScale);
            spots[spotCount].alpha = peak * fade;
            spotCount++;
        }
    }
    if (spotCount == 0) return image;
    for (int i = 1; i < spotCount; i++) spots[i].alpha *= 0.6;

    CGFloat r = ((colorRGB >> 16) & 0xFF) / 255.0;
    CGFloat g = ((colorRGB >> 8) & 0xFF) / 255.0;
    CGFloat b = (colorRGB & 0xFF) / 255.0;
    CGFloat maxC = MAX(r, MAX(g, b));
    CGFloat minC = MIN(r, MIN(g, b));
    CGFloat chroma = (maxC > 1e-4) ? ((maxC - minC) / maxC) : 0.0;
    CGFloat normR = (maxC > 1e-4) ? (r / maxC) : 1.0;
    CGFloat normG = (maxC > 1e-4) ? (g / maxC) : 1.0;
    CGFloat normB = (maxC > 1e-4) ? (b / maxC) : 1.0;

    // Convert sampled sRGB screen color into Core Image linear working space
    // and perceptually balance screen energy across white, red, green, and blue.
    CGFloat linR = pow(MAX(0.0, r), 2.2);
    CGFloat linG = pow(MAX(0.0, g), 2.2);
    CGFloat linB = pow(MAX(0.0, b), 2.2);
    CGFloat maxLin = MAX(linR, MAX(linG, linB));
    CGFloat normLinR = (maxLin > 1e-5) ? (linR / maxLin) : 1.0;
    CGFloat normLinG = (maxLin > 1e-5) ? (linG / maxLin) : 1.0;
    CGFloat normLinB = (maxLin > 1e-5) ? (linB / maxLin) : 1.0;
    CGFloat lightLuma = 0.2126 * normLinR + 0.7152 * normLinG + 0.0722 * normLinB;
    CGFloat chromaGain = 0.08 + 0.92 * chroma;
    CGFloat lumaComp = MIN(1.12, 1.0 / pow(MAX(lightLuma, 0.14), 0.08));
    CGFloat energyFloor = 0.04;
    CGFloat energyScale = chromaGain * (1.0 + (lumaComp - 1.0) * chroma) * pow(MAX(maxC, energyFloor), 0.5);

    CIImage *result = image;
    CGFloat targetW = MAX(CGRectGetWidth(targetRect), 1.0);
    CGFloat targetH = MAX(CGRectGetHeight(targetRect), 1.0);
    CGPoint pickerPoint = CGPointMake(picker.x * targetW,
                                      targetH - picker.y * targetH);
    CIKernel *pbrKernel = VCamScreenFaceLightKernel();

    for (int i = 0; i < spotCount; i++) {
        struct VCamFaceLightSpot *spot = &spots[i];
        if (spot->alpha <= 0.004 || spot->outerRadius <= 2.0) continue;

        if (pbrKernel) {
            // Full-screen flash illuminates the face symmetrically from straight ahead,
            // angled slightly upward from screen center below the front camera (-0.14).
            CGFloat dirX = 0.0;
            CGFloat dirY = -0.14;
            CGFloat dirZ = 1.0;
            CGFloat dirLen = sqrt(dirX * dirX + dirY * dirY + dirZ * dirZ);
            dirX /= dirLen;
            dirY /= dirLen;
            dirZ /= dirLen;

            CGFloat gradStepPx = MAX(1.5, MIN(4.0, spot->eqDiameter * 0.012));
            CIVector *faceGeom = [CIVector vectorWithX:spot->center.x Y:spot->center.y Z:spot->rx W:spot->ry];
            CIVector *facePose = [CIVector vectorWithX:cos(spot->totalRoll)
                                                     Y:sin(spot->totalRoll)
                                                     Z:MAX(-0.75, MIN(0.75, sin(spot->yaw)))
                                                     W:MAX(-0.55, MIN(0.55, sin(spot->pitch)))];
            CIVector *lightDirAmp = [CIVector vectorWithX:dirX
                                                        Y:dirY
                                                        Z:dirZ
                                                        W:(spot->alpha * energyScale * 0.72)];
            CIVector *lightColorLin = [CIVector vectorWithX:normLinR Y:normLinG Z:normLinB W:chroma];
            CIVector *screenParams = [CIVector vectorWithX:gradStepPx Y:1.55 Z:0.04 W:0.95];

            CIImage *clampedInput = [result imageByClampingToExtent];
            CIImage *lit = [pbrKernel applyWithExtent:targetRect
                                          roiCallback:^CGRect(int index, CGRect destRect) {
                                              (void)index;
                                              return CGRectInset(destRect, -5.0, -5.0);
                                          }
                                            arguments:@[clampedInput, faceGeom, facePose, lightDirAmp, lightColorLin, screenParams]];
            if (lit) {
                result = [lit imageByCroppingToRect:targetRect];
                continue;
            }
        }

        // Graceful fallback: legacy 2-stage CIFilter wash if CIKernel is unavailable.
        (void)pickerPoint;
        CGPoint biased = spot->center;

        if (chroma > 0.05) {
            CGFloat castStrength = MIN(0.90, spot->alpha * 0.88 * chroma);
            CGFloat mulR = MAX(0.06, 1.0 - castStrength * (1.0 - normR));
            CGFloat mulG = MAX(0.06, 1.0 - castStrength * (1.0 - normG));
            CGFloat mulB = MAX(0.06, 1.0 - castStrength * (1.0 - normB));
            CIColor *castCore = [CIColor colorWithRed:mulR green:mulG blue:mulB alpha:1.0];
            CIColor *identityWhite = [CIColor colorWithRed:1.0 green:1.0 blue:1.0 alpha:1.0];

            CIFilter *castGrad = [CIFilter filterWithName:@"CIRadialGradient"];
            if (castGrad) {
                [castGrad setValue:[CIVector vectorWithX:biased.x Y:biased.y] forKey:kCIInputCenterKey];
                [castGrad setValue:@(spot->innerRadius * 0.85) forKey:@"inputRadius0"];
                [castGrad setValue:@(spot->outerRadius * 0.96) forKey:@"inputRadius1"];
                [castGrad setValue:castCore forKey:@"inputColor0"];
                [castGrad setValue:identityWhite forKey:@"inputColor1"];
                CIImage *castLayer = [castGrad.outputImage imageByCroppingToRect:targetRect];
                if (castLayer) {
                    CIFilter *mulFilter = [CIFilter filterWithName:@"CIMultiplyCompositing"];
                    if (mulFilter) {
                        [mulFilter setValue:castLayer forKey:kCIInputImageKey];
                        [mulFilter setValue:result forKey:kCIInputBackgroundImageKey];
                        if (mulFilter.outputImage) {
                            result = [mulFilter.outputImage imageByCroppingToRect:targetRect];
                        }
                    }
                }
            }
        }

        CGFloat whiteMix = 0.06 * (1.0 - chroma);
        CGFloat screenGain = MIN(1.0, spot->alpha * 0.95);
        CGFloat coreR = MIN(1.0, (r + (1.0 - r) * whiteMix) * screenGain);
        CGFloat coreG = MIN(1.0, (g + (1.0 - g) * whiteMix) * screenGain);
        CGFloat coreB = MIN(1.0, (b + (1.0 - b) * whiteMix) * screenGain);
        CIColor *coreColor = [CIColor colorWithRed:coreR green:coreG blue:coreB alpha:1.0];
        CIColor *zeroLight = [CIColor colorWithRed:0.0 green:0.0 blue:0.0 alpha:1.0];

        CIFilter *gradient = [CIFilter filterWithName:@"CIRadialGradient"];
        if (!gradient) continue;
        [gradient setValue:[CIVector vectorWithX:biased.x Y:biased.y] forKey:kCIInputCenterKey];
        [gradient setValue:@(spot->innerRadius) forKey:@"inputRadius0"];
        [gradient setValue:@(spot->outerRadius) forKey:@"inputRadius1"];
        [gradient setValue:coreColor forKey:@"inputColor0"];
        [gradient setValue:zeroLight forKey:@"inputColor1"];
        CIImage *layer = [gradient.outputImage imageByCroppingToRect:targetRect];
        if (!layer) continue;

        CIFilter *blend = [CIFilter filterWithName:@"CIScreenBlendMode"];
        if (!blend) continue;
        [blend setValue:layer forKey:kCIInputImageKey];
        [blend setValue:result forKey:kCIInputBackgroundImageKey];
        CIImage *blended = blend.outputImage;
        if (blended) result = [blended imageByCroppingToRect:targetRect];
    }
    return result;
}

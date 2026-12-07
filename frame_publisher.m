#import "frame_publisher.h"
#import "h264_tcp_decoder.h"
#import "vcam_shared.h"
#import "vcam_shm.h"
#import "webrtc_whep_decoder.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <limits.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

// SpringBoard decodes the imported clip or OBS/HLS URL and publishes JPEG
// frames. mediaserverd must not host AVAssetReader/AVPlayer for these paths.
//
// 0.1.56: phone froze on OBS while the same HLS URL played fine in a desktop
// browser. Two publishers bugs stacked:
// 1) hasNewPixelBufferForItemTime(itemTimeForHostTime) often stays false on
//    live HLS once clocks drift → zero new frames → "卡住不动".
// 2) 1920p q0.92 JPEG encode ran synchronously on the pull timer queue, so
//    the poller could not keep up and looked frozen.
// Pull the newest buffer via player.currentTime (with host-time fallback),
// encode on a separate drop-newest queue, and keep the player at the live edge.
// 0.1.59 pushed 1920/q0.95/60Hz. Users then reported "帧数好像很高、还是很卡":
// VT/HLS delivered many frames, but each publish still does CI→JPEG→disk→
// mediaserverd JPEG decode→full camera composite. Encode often >33ms, so
// drop-newest produced irregular display timing (high attempted fps, stuttery
// motion). 0.1.60: hard-pace publishes to ~30Hz, keep 1920 with faster JPEG,
// notify after the primary write, and log encode/drop stats.
// 0.1.73: 60Hz high-precision pull timer + true PTS pacing for local video so
// 60fps clips run at full 60fps and 30fps clips hold steady 30.0fps without drift.
static const CFTimeInterval VCamFrameInterval = 1.0 / 60.0;
// Allow up to ~65 fps over SHM so 60fps local clips and streams never hit
// artificial pacing drops from +-1ms timer jitter.
static const CFTimeInterval VCamPublishMinInterval = 1.0 / 65.0;
// First HLS buffer on LAN can take several seconds; 0.1.56 sought at 3s and
// tore down at 12s, which matched the user's 8x reconnect loop while the same
// URL played fine in a desktop browser.
static const CFTimeInterval VCamStreamStallSeconds = 25.0;
static const CFTimeInterval VCamStreamPlayNudgeSeconds = 2.0;
static const CFTimeInterval VCamStreamSeekNudgeSeconds = 5.0;
// Match camera buffer 2304x1728 (long edge 2304). Soft-pulse fix from 0.1.67
// (GPU flush + 40ms hold) stays in place — that was the real cure, not the
// temporary 1280/1920 caps.
static const CGFloat VCamPublishLongEdge = 2304.0;
static const CGFloat VCamPublishJPEGQuality = 0.88;

static NSObject *sLock = nil;
static dispatch_source_t sTimer = nil;
static dispatch_queue_t sQueue = nil;
static dispatch_queue_t sPublishQueue = nil;
static AVAssetReader *sReader = nil;
static AVAssetReaderTrackOutput *sOutput = nil;
static AVAsset *sAsset = nil;
static AVAssetTrack *sTrack = nil;
static NSString *sPath = nil;
static BOOL sLoading = NO;
static BOOL sReaderStalled = NO;
static CMSampleBufferRef sPendingLocalSample = NULL;
static BOOL sHasLocalVideoClock = NO;
static CFTimeInterval sLocalVideoWallStart = 0.0;
static CFTimeInterval sLocalVideoPTSStart = 0.0;
static CIContext *sContext = nil;
static uint32_t sSequence = 0;
static CGAffineTransform sTransform = {1, 0, 0, 1, 0, 0};
static CFTimeInterval sNextReloadAt = 0;
static NSUInteger sFailureCount = 0;
static CFTimeInterval sPullStartedAt = 0;
static NSString *sPublishedPaths = nil;
static CIImage *sPendingPublishImage = nil;
static CVPixelBufferRef sPendingPublishPixelBuffer = NULL;
static BOOL sPublishInFlight = NO;
static CFTimeInterval sLastPublishAcceptAt = 0;
static CFTimeInterval sStatWindowStartedAt = 0;
static NSUInteger sStatPublished = 0;
static NSUInteger sStatDropped = 0;
static CFTimeInterval sStatEncodeMsSum = 0;
static BOOL sStatUsedShm = NO;
static uint32_t sStatLastWidth = 0;
static uint32_t sStatLastHeight = 0;

// OBS / HLS path — AVPlayer lives only in SpringBoard.
static NSString *sStreamURL = nil;
static AVPlayer *sStreamPlayer = nil;
static AVPlayerItemVideoOutput *sStreamOutput = nil;
static id sStreamFailureObserver = nil;
static id sStreamStallObserver = nil;
static BOOL sStreamLoading = NO;
static CFTimeInterval sStreamStartedAt = 0;
static CFTimeInterval sLastStreamFrameAt = 0;
static CFTimeInterval sNextStreamReloadAt = 0;
static CFTimeInterval sLastStreamNudgeAt = 0;
static NSUInteger sStreamFailureCount = 0;
static CMTime sLastStreamDisplayTime = {0, 0, 0, 0};
static BOOL sHasStreamDisplayTime = NO;
static BOOL sLoggedStreamConnected = NO;

static NSString *VCamErrorText(NSString *prefix, NSError *error) {
    if (!error) return prefix;
    return [NSString stringWithFormat:@"%@：%@ %ld %@", prefix, error.domain, (long)error.code, error.localizedDescription ?: @""];
}

static void VCamRemoveObserver(__strong id *observer) {
    if (!observer || !*observer) return;
    [[NSNotificationCenter defaultCenter] removeObserver:*observer];
    *observer = nil;
}

static NSData *VCamEncodeJPEGData(CGImageRef image) {
    if (!image) return nil;
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,
                                                                         CFSTR("public.jpeg"),
                                                                         1,
                                                                         NULL);
    if (!destination) return nil;
    NSDictionary *properties = @{ (id)kCGImageDestinationLossyCompressionQuality: @(VCamPublishJPEGQuality) };
    CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
    BOOL wrote = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return wrote && data.length > 0 ? data : nil;
}

static NSString *VCamWriteJPEGDataToDirectory(NSData *jpeg, NSString *directory) {
    if (jpeg.length == 0 || directory.length == 0) return nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:@{ NSFilePosixPermissions: @0755 }
                                                    error:nil];
    chmod(directory.fileSystemRepresentation, 0755);
    NSString *finalPath = [directory stringByAppendingPathComponent:@"live-frame.jpg"];
    NSString *tempPath = [finalPath stringByAppendingString:@".tmp"];
    if (![jpeg writeToFile:tempPath atomically:NO]) return nil;
    chmod(tempPath.fileSystemRepresentation, 0644);
    if (rename(tempPath.fileSystemRepresentation, finalPath.fileSystemRepresentation) != 0) return nil;
    chmod(finalPath.fileSystemRepresentation, 0644);
    char resolved[PATH_MAX];
    if (realpath(finalPath.fileSystemRepresentation, resolved)) return [NSString stringWithUTF8String:resolved];
    return finalPath;
}

static void VCamNotePublishStats(CFTimeInterval encodeMs, BOOL dropped, BOOL usedShm, uint32_t w, uint32_t h) {
    CFTimeInterval now = CACurrentMediaTime();
    NSString *detail = nil;
    @synchronized (sLock) {
        if (sStatWindowStartedAt <= 0.0) sStatWindowStartedAt = now;
        if (dropped) {
            sStatDropped++;
        } else {
            sStatPublished++;
            sStatEncodeMsSum += encodeMs;
            sStatUsedShm = usedShm;
            if (w > 0 && h > 0) {
                sStatLastWidth = w;
                sStatLastHeight = h;
            }
        }
        if (now - sStatWindowStartedAt < 2.0) return;
        NSUInteger published = sStatPublished;
        NSUInteger droppedCount = sStatDropped;
        CFTimeInterval encodeSum = sStatEncodeMsSum;
        CFTimeInterval window = now - sStatWindowStartedAt;
        BOOL shmActive = sStatUsedShm;
        uint32_t lastW = sStatLastWidth;
        uint32_t lastH = sStatLastHeight;
        sStatWindowStartedAt = now;
        sStatPublished = 0;
        sStatDropped = 0;
        sStatEncodeMsSum = 0;
        if (published == 0 && droppedCount == 0) return;
        double fps = window > 0.0 ? (double)published / window : 0.0;
        double avgEncode = published > 0 ? encodeSum / (double)published : 0.0;
        if (shmActive) {
            detail = [NSString stringWithFormat:
                      @"发布统计：%.1f fps · 共享内存 %.1fms · 丢帧%lu · SHM %ux%u",
                      fps,
                      avgEncode,
                      (unsigned long)droppedCount,
                      lastW,
                      lastH];
        } else {
            detail = [NSString stringWithFormat:
                      @"发布统计：%.1f fps · JPEG %.0fms · 丢帧%lu · %ux%u/q%.2f",
                      fps,
                      avgEncode,
                      (unsigned long)droppedCount,
                      lastW,
                      lastH,
                      VCamPublishJPEGQuality];
        }
    }
    if (detail.length) VCamPublishDecoderDetail(detail);
}

static void VCamPublishFrameJPEG(CIImage *image, CFTimeInterval startedAt) {
    CGRect extent = image.extent;
    if (CGRectIsEmpty(extent) || CGRectIsInfinite(extent)) return;
    CGFloat longEdge = MAX(extent.size.width, extent.size.height);
    if (longEdge > VCamPublishLongEdge) {
        CGFloat scale = VCamPublishLongEdge / longEdge;
        image = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
        extent = image.extent;
    }
    size_t width = (size_t)llround(extent.size.width) & ~1u;
    size_t height = (size_t)llround(extent.size.height) & ~1u;
    if (width < 2 || height < 2) return;

    if (!sContext) sContext = [CIContext contextWithOptions:@{ kCIContextCacheIntermediates: @NO }];
    CGImageRef rendered = [sContext createCGImage:image fromRect:CGRectMake(0, 0, width, height)];
    if (!rendered) {
        VCamPublishDecoderDetail(@"无法导出视频帧");
        return;
    }

    // Fallback JPEG path when SHM is unavailable.
    NSData *jpeg = VCamEncodeJPEGData(rendered);
    CGImageRelease(rendered);
    if (jpeg.length == 0) {
        VCamPublishDecoderDetail(@"无法编码视频帧");
        return;
    }

    NSString *primary = VCamWriteJPEGDataToDirectory(jpeg, @"/var/mobile/Media/VCam");
    if (primary.length == 0) {
        primary = VCamWriteJPEGDataToDirectory(jpeg, @"/tmp/VCamMedia");
        if (primary.length == 0) {
            VCamPublishDecoderDetail(@"无法写入视频帧文件");
            return;
        }
    }

    NSMutableArray<NSString *> *written = [NSMutableArray arrayWithObject:primary];
    NSString *joined = primary;
    @synchronized (sLock) {
        if (![joined isEqualToString:sPublishedPaths]) {
            if (sPublishedPaths.length) {
                for (NSString *line in [sPublishedPaths componentsSeparatedByString:@"\n"]) {
                    if (line.length && ![line isEqualToString:primary]) {
                        [written addObject:line];
                    }
                }
            }
            joined = [written componentsJoinedByString:@"\n"];
            sPublishedPaths = joined;
            VCamSetSetting(@"FramePaths", joined);
        }
        sSequence++;
        if (sSequence == 0) sSequence = 1;
        VCamPublishVideoFrame(VCAM_FRAME_TRANSPORT_JPEG, (uint32_t)width, (uint32_t)height, sSequence);
        if (sSequence == 1) {
            NSUInteger longEdgeOut = MAX(width, height);
            NSString *detail = [NSString stringWithFormat:@"正在输出视频帧 %@（%lup · JPEG 回退 · q%.2f）",
                                primary,
                                (unsigned long)longEdgeOut,
                                VCamPublishJPEGQuality];
            VCamPublishDecoderDetail(detail);
        }
    }
    CFTimeInterval encodeMs = (CACurrentMediaTime() - startedAt) * 1000.0;
    VCamNotePublishStats(encodeMs, NO, NO, (uint32_t)width, (uint32_t)height);

    // Mirror off the publish critical path (and off the encode serial queue).
    NSData *jpegCopy = jpeg;
    NSString *primaryCopy = primary;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSString *fallback = VCamWriteJPEGDataToDirectory(jpegCopy, @"/tmp/VCamMedia");
            if (fallback.length == 0 || [fallback isEqualToString:primaryCopy]) return;
            @synchronized (sLock) {
                NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithObject:primaryCopy];
                [paths addObject:fallback];
                NSString *next = [paths componentsJoinedByString:@"\n"];
                if (![next isEqualToString:sPublishedPaths]) {
                    sPublishedPaths = next;
                    VCamSetSetting(@"FramePaths", next);
                }
            }
        }
    });
}

static void VCamPublishFrame(CIImage *image, CVPixelBufferRef pixelBuffer) {
    CFTimeInterval startedAt = CACurrentMediaTime();
    uint32_t nextSeq = 0;
    @synchronized (sLock) {
        sSequence++;
        if (sSequence == 0) sSequence = 1;
        nextSeq = sSequence;
    }

    uint32_t slotIndex = 0;
    uint32_t outW = 0;
    uint32_t outH = 0;
    NSString *shmPath = nil;
    BOOL shmOK = NO;

    // 1) Zero-CI fast path: direct 32BGRA CVPixelBuffer -> mmap SHM slot (~0.5-1.5ms).
    if (pixelBuffer) {
        size_t w = CVPixelBufferGetWidth(pixelBuffer);
        size_t h = CVPixelBufferGetHeight(pixelBuffer);
        if (MAX(w, h) <= (size_t)VCamPublishLongEdge) {
            shmOK = VCamShmPublishPixelBuffer(pixelBuffer, nextSeq, &slotIndex, &outW, &outH, &shmPath);
        }
    }

    // 2) CIImage -> mmap SHM BGRA8 direct render (~2-4ms, still zero JPEG).
    CIImage *fallbackImage = image;
    if (!shmOK) {
        if (!fallbackImage && pixelBuffer) {
            fallbackImage = [CIImage imageWithCVPixelBuffer:pixelBuffer];
            CGRect ext = fallbackImage.extent;
            if (!CGRectIsEmpty(ext) && !CGRectIsInfinite(ext)) {
                fallbackImage = [fallbackImage imageByApplyingTransform:CGAffineTransformMakeTranslation(-ext.origin.x, -ext.origin.y)];
            }
        }
        if (fallbackImage) {
            if (!sContext) sContext = [CIContext contextWithOptions:@{ kCIContextCacheIntermediates: @NO }];
            shmOK = VCamShmPublishCIImage(fallbackImage, sContext, VCamPublishLongEdge, nextSeq, &slotIndex, &outW, &outH, &shmPath);
        }
    }

    if (shmOK) {
        VCamPublishVideoFrame(VCAM_FRAME_TRANSPORT_SHM_BIT | slotIndex, outW, outH, nextSeq);
        if (nextSeq == 1) {
            VCamPublishDecoderDetail([NSString stringWithFormat:@"共享内存直传已就绪 %@（%ux%u · SHM 零 JPEG）",
                                      shmPath ?: @"live-frame.shm", outW, outH]);
        }
        CFTimeInterval costMs = (CACurrentMediaTime() - startedAt) * 1000.0;
        VCamNotePublishStats(costMs, NO, YES, outW, outH);
        return;
    }

    // 3) Legacy JPEG fallback if SHM cannot be mapped.
    if (fallbackImage) {
        VCamPublishFrameJPEG(fallbackImage, startedAt);
    }
}

static void VCamDrainPublishQueue(void);

static void VCamSchedulePublishDrainAfter(CFTimeInterval waitSeconds) {
    int64_t delayNs = (int64_t)(waitSeconds * (double)NSEC_PER_SEC);
    if (delayNs <= 0) {
        dispatch_async(sPublishQueue, ^{ VCamDrainPublishQueue(); });
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayNs), sPublishQueue, ^{
            VCamDrainPublishQueue();
        });
    }
}

// Non-blocking drain worker (no NSThread sleep on GCD pool threads).
static void VCamDrainPublishQueue(void) {
    while (YES) {
        CIImage *nextImage = nil;
        CVPixelBufferRef nextPB = NULL;
        CFTimeInterval waitSeconds = 0.0;
        @synchronized (sLock) {
            if (!sPendingPublishImage && !sPendingPublishPixelBuffer) {
                sPublishInFlight = NO;
                return;
            }
            CFTimeInterval now = CACurrentMediaTime();
            if (sLastPublishAcceptAt > 0.0 && (now - sLastPublishAcceptAt) < VCamPublishMinInterval) {
                waitSeconds = VCamPublishMinInterval - (now - sLastPublishAcceptAt);
            } else {
                nextImage = sPendingPublishImage;
                sPendingPublishImage = nil;
                nextPB = sPendingPublishPixelBuffer;
                sPendingPublishPixelBuffer = NULL;
                sLastPublishAcceptAt = now;
            }
        }
        if (waitSeconds > 0.0) {
            VCamSchedulePublishDrainAfter(waitSeconds);
            return;
        }
        @autoreleasepool {
            VCamPublishFrame(nextImage, nextPB);
        }
        if (nextPB) CVPixelBufferRelease(nextPB);
    }
}

static void VCamEnqueuePublish(CIImage *image) {
    if (!image) return;
    BOOL launch = NO;
    BOOL dropped = NO;
    @synchronized (sLock) {
        if (sPendingPublishImage || sPendingPublishPixelBuffer) dropped = YES;
        sPendingPublishImage = image;
        if (sPendingPublishPixelBuffer) {
            CVPixelBufferRelease(sPendingPublishPixelBuffer);
            sPendingPublishPixelBuffer = NULL;
        }
        if (!sPublishInFlight) {
            sPublishInFlight = YES;
            launch = YES;
        }
    }
    if (dropped) VCamNotePublishStats(0, YES, YES, 0, 0);
    if (launch) {
        dispatch_async(sPublishQueue, ^{ VCamDrainPublishQueue(); });
    }
}

static void VCamEnqueuePublishPixelBuffer(CVPixelBufferRef pixelBuffer) {
    if (!pixelBuffer) return;
    CFRetain(pixelBuffer);
    BOOL launch = NO;
    BOOL dropped = NO;
    @synchronized (sLock) {
        if (sPendingPublishImage || sPendingPublishPixelBuffer) dropped = YES;
        sPendingPublishImage = nil;
        if (sPendingPublishPixelBuffer) CVPixelBufferRelease(sPendingPublishPixelBuffer);
        sPendingPublishPixelBuffer = pixelBuffer;
        if (!sPublishInFlight) {
            sPublishInFlight = YES;
            launch = YES;
        }
    }
    if (dropped) VCamNotePublishStats(0, YES, YES, 0, 0);
    if (launch) {
        dispatch_async(sPublishQueue, ^{ VCamDrainPublishQueue(); });
    }
}

static void VCamTeardownReader(void) {
    if (sPendingLocalSample) {
        CFRelease(sPendingLocalSample);
        sPendingLocalSample = NULL;
    }
    sHasLocalVideoClock = NO;
    sLocalVideoWallStart = 0.0;
    sLocalVideoPTSStart = 0.0;
    if (sReader && sReader.status == AVAssetReaderStatusReading) [sReader cancelReading];
    sReader = nil;
    sOutput = nil;
    sReaderStalled = NO;
}

static void VCamTeardownLocalVideo(void) {
    VCamTeardownReader();
    sAsset = nil;
    sTrack = nil;
    sPath = nil;
    sLoading = NO;
    sPullStartedAt = 0;
    sTransform = CGAffineTransformIdentity;
}

static void VCamTeardownStream(void) {
    VCamWHEPStop();
    VCamH264TCPStop();
    VCamRemoveObserver(&sStreamFailureObserver);
    VCamRemoveObserver(&sStreamStallObserver);
    AVPlayer *player = sStreamPlayer;
    AVPlayerItemVideoOutput *output = sStreamOutput;
    sStreamPlayer = nil;
    sStreamOutput = nil;
    sStreamURL = nil;
    sStreamLoading = NO;
    sStreamStartedAt = 0;
    sLastStreamFrameAt = 0;
    sLastStreamNudgeAt = 0;
    sHasStreamDisplayTime = NO;
    sLastStreamDisplayTime = kCMTimeInvalid;
    sLoggedStreamConnected = NO;
    if (output) [output setDelegate:nil queue:NULL];
    if (player) {
        [player pause];
        [player replaceCurrentItemWithPlayerItem:nil];
    }
}

static void VCamTeardownAVPlayerOnly(void) {
    VCamRemoveObserver(&sStreamFailureObserver);
    VCamRemoveObserver(&sStreamStallObserver);
    AVPlayer *player = sStreamPlayer;
    AVPlayerItemVideoOutput *output = sStreamOutput;
    sStreamPlayer = nil;
    sStreamOutput = nil;
    if (output) [output setDelegate:nil queue:NULL];
    if (player) {
        [player pause];
        [player replaceCurrentItemWithPlayerItem:nil];
    }
}

static void VCamPullWHEPStream(NSString *urlString) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || !VCamWHEPURLIsWebRTC(url)) {
        VCamPublishDecoderDetail(@"WebRTC WHEP 地址无效：请用 whep://电脑IP:8889/vcam");
        return;
    }

    if (VCamH264TCPIsActive()) VCamH264TCPStop();
    if (sStreamPlayer || sStreamOutput) VCamTeardownAVPlayerOnly();

    if (![urlString isEqualToString:sStreamURL] || !VCamWHEPIsActive()) {
        sStreamURL = [urlString copy];
        sStreamStartedAt = CACurrentMediaTime();
        sLastStreamFrameAt = 0;
        sStreamFailureCount = 0;
        sLoggedStreamConnected = NO;
        VCamWHEPStart(url, ^(CVPixelBufferRef pixelBuffer) {
            VCamEnqueuePublishPixelBuffer(pixelBuffer);
            BOOL announce = NO;
            @synchronized (sLock) {
                sLastStreamFrameAt = CACurrentMediaTime();
                sStreamFailureCount = 0;
                if (!sLoggedStreamConnected) {
                    sLoggedStreamConnected = YES;
                    announce = YES;
                }
            }
            if (announce) VCamPublishDecoderDetail(@"WebRTC WHEP 已接入，SpringBoard 正在共享内存直传");
        });
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval reference = sLastStreamFrameAt > 0.0 ? sLastStreamFrameAt : sStreamStartedAt;
    if (reference > 0.0 && now - reference > VCamStreamStallSeconds) {
        sStreamFailureCount++;
        VCamPublishDecoderDetail(@"WebRTC WHEP 超过 25 秒无新帧，正在重连");
        VCamWHEPStop();
        sStreamURL = nil;
        sNextStreamReloadAt = now + MIN(10.0, 1.5 * (double)sStreamFailureCount);
    }
}

static void VCamPullRawH264Stream(NSString *urlString) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || !VCamH264URLIsRawStream(url)) {
        VCamPublishDecoderDetail(@"裸 H.264 地址无效：请用 h264://电脑IP:9000");
        return;
    }

    // Raw path must not share WebRTC or AVPlayer state.
    if (VCamWHEPIsActive()) VCamWHEPStop();
    if (sStreamPlayer || sStreamOutput) VCamTeardownAVPlayerOnly();

    if (![urlString isEqualToString:sStreamURL] || !VCamH264TCPIsActive()) {
        sStreamURL = [urlString copy];
        sStreamStartedAt = CACurrentMediaTime();
        sLastStreamFrameAt = 0;
        sStreamFailureCount = 0;
        sLoggedStreamConnected = NO;
        // Publish directly from the VT callback path into mmap SHM.
        VCamH264TCPStartPixelBuffer(url, ^(CVPixelBufferRef pixelBuffer) {
            VCamEnqueuePublishPixelBuffer(pixelBuffer);
            BOOL announce = NO;
            @synchronized (sLock) {
                sLastStreamFrameAt = CACurrentMediaTime();
                sStreamFailureCount = 0;
                if (!sLoggedStreamConnected) {
                    sLoggedStreamConnected = YES;
                    announce = YES;
                }
            }
            if (announce) VCamPublishDecoderDetail(@"裸 H.264 已接入，SpringBoard 正在共享内存直传");
        });
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval reference = sLastStreamFrameAt > 0.0 ? sLastStreamFrameAt : sStreamStartedAt;
    if (reference > 0.0 && now - reference > VCamStreamStallSeconds) {
        sStreamFailureCount++;
        VCamPublishDecoderDetail(@"裸 H.264 超过 25 秒无新帧，正在重连");
        VCamH264TCPStop();
        sStreamURL = nil;
        sNextStreamReloadAt = now + MIN(10.0, 1.5 * (double)sStreamFailureCount);
    }
}

static BOOL VCamStartReader(void) {
    VCamTeardownReader();
    if (!sAsset || !sTrack) return NO;

    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:sAsset error:&error];
    NSDictionary *settings = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) };
    AVAssetReaderTrackOutput *output = reader ? [[AVAssetReaderTrackOutput alloc] initWithTrack:sTrack outputSettings:settings] : nil;
    output.alwaysCopiesSampleData = NO;
    if (!reader || !output || ![reader canAddOutput:output]) {
        VCamPublishDecoderDetail(VCamErrorText(@"无法创建视频读取器", error));
        return NO;
    }
    [reader addOutput:output];
    if (![reader startReading]) {
        VCamPublishDecoderDetail(VCamErrorText(@"无法开始读取视频", reader.error));
        return NO;
    }
    sReader = reader;
    sOutput = output;
    VCamPublishDecoderDetail(@"SpringBoard 正在解码视频");
    return YES;
}

static void VCamScheduleReload(NSUInteger failureCount) {
    sNextReloadAt = CACurrentMediaTime() + MIN(3.0, 0.4 * (double)failureCount);
    sAsset = nil;
    sTrack = nil;
    sPath = nil;
}

static void VCamScheduleStreamReload(NSUInteger failureCount) {
    sNextStreamReloadAt = CACurrentMediaTime() + MIN(10.0, 1.5 * (double)failureCount);
}

static void VCamLoadPath(NSString *path) {
    VCamTeardownReader();
    sLoading = YES;
    sPath = [path copy];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    [asset loadTracksWithMediaType:AVMediaTypeVideo completionHandler:^(NSArray<AVAssetTrack *> *tracks, NSError *error) {
        dispatch_async(sQueue, ^{
            if (![path isEqualToString:sPath]) return;
            sLoading = NO;
            AVAssetTrack *track = tracks.firstObject;
            if (!track) {
                sFailureCount++;
                VCamPublishDecoderDetail(VCamErrorText(@"找不到视频轨道", error));
                VCamScheduleReload(sFailureCount);
                return;
            }
            sAsset = asset;
            sTrack = track;
            sTransform = track.preferredTransform;
            if (VCamStartReader()) {
                sFailureCount = 0;
            } else {
                sFailureCount++;
                VCamScheduleReload(sFailureCount);
            }
        });
    }];
}

static void VCamHandleStreamInterruption(AVPlayer *expectedPlayer, NSString *reason) {
    if (!expectedPlayer) return;
    dispatch_async(sQueue, ^{
        if (!expectedPlayer || sStreamPlayer != expectedPlayer) return;
        sStreamFailureCount++;
        VCamPublishDecoderDetail(reason ?: @"OBS 直播播放中断，正在重连");
        VCamTeardownStream();
        VCamScheduleStreamReload(sStreamFailureCount);
    });
}

static void VCamNudgeStreamPlayer(AVPlayer *player, AVPlayerItem *item, NSString *reason, BOOL allowSeek) {
    if (!player || !item) return;
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval minInterval = allowSeek ? VCamStreamSeekNudgeSeconds : VCamStreamPlayNudgeSeconds;
    if (sLastStreamNudgeAt > 0.0 && now - sLastStreamNudgeAt < minInterval) return;
    sLastStreamNudgeAt = now;
    if (reason.length) VCamPublishDecoderDetail(reason);
    [player play];
    // Never seek before the first decoded frame — that aborts the initial HLS
    // buffer and produces the "卡住 / 一直重连" loop. After we have been live,
    // seeking to the seekable end recovers a stalled playlist the way browsers do.
    if (!allowSeek) return;
    NSValue *last = item.seekableTimeRanges.lastObject;
    if (!last) return;
    CMTimeRange range = last.CMTimeRangeValue;
    if (CMTIMERANGE_IS_INVALID(range) || CMTIMERANGE_IS_EMPTY(range)) return;
    CMTime liveEdge = CMTimeRangeGetEnd(range);
    if (!CMTIME_IS_NUMERIC(liveEdge)) return;
    [player seekToTime:liveEdge
       toleranceBefore:kCMTimePositiveInfinity
        toleranceAfter:kCMTimeZero];
}

static BOOL VCamStartStreamPlayer(NSString *urlString) {
    VCamTeardownStream();
    NSURL *url = [NSURL URLWithString:urlString];
    NSString *scheme = url.scheme.lowercaseString;
    BOOL supported = [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"];
    if (!url || !supported || url.host.length == 0) {
        VCamPublishDecoderDetail(@"OBS 地址无效：仅支持 HTTP/HTTPS HLS");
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
    NSDictionary *assetOptions = @{
        AVURLAssetAllowsCellularAccessKey: @YES,
        AVURLAssetAllowsExpensiveNetworkAccessKey: @YES,
        AVURLAssetAllowsConstrainedNetworkAccessKey: @YES
    };
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:assetOptions];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    [item addOutput:videoOutput];
    // Give MediaMTX a moment to fill; seeking during this window breaks first frame.
    item.preferredForwardBufferDuration = 1.0;
    if (@available(iOS 15.0, *)) {
        item.preferredPeakBitRate = 0;
    }

    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    player.muted = YES;
    player.volume = 0.0;
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    player.automaticallyWaitsToMinimizeStalling = YES;

    // Prime the output so subsequent currentTime / host-time pulls see samples.
    [videoOutput requestNotificationOfMediaDataChangeWithAdvanceInterval:0.03];

    __weak AVPlayer *weakPlayer = player;
    sStreamFailureObserver =
        [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification
                                                          object:item
                                                           queue:nil
                                                      usingBlock:^(NSNotification *notification) {
        NSError *error = notification.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
        AVPlayer *strong = weakPlayer;
        if (!strong) return;
        VCamHandleStreamInterruption(strong, VCamErrorText(@"OBS 直播播放失败", error));
    }];
    sStreamStallObserver =
        [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemPlaybackStalledNotification
                                                          object:item
                                                           queue:nil
                                                      usingBlock:^(NSNotification *notification) {
        (void)notification;
        AVPlayer *strong = weakPlayer;
        if (!strong) return;
        dispatch_async(sQueue, ^{
            if (sStreamPlayer != strong) return;
            // play-only while stalled; seek only after we have already been live
            BOOL allowSeek = sLastStreamFrameAt > 0.0;
            VCamNudgeStreamPlayer(strong, strong.currentItem,
                                  allowSeek ? @"OBS 短暂缓冲，拉回直播边缘" : @"OBS 短暂缓冲，继续播放",
                                  allowSeek);
        });
    }];

    sStreamURL = [urlString copy];
    sStreamPlayer = player;
    sStreamOutput = videoOutput;
    sStreamStartedAt = CACurrentMediaTime();
    sLastStreamFrameAt = 0;
    sLastStreamNudgeAt = 0;
    sHasStreamDisplayTime = NO;
    sLastStreamDisplayTime = kCMTimeInvalid;
    sLoggedStreamConnected = NO;
    [player play];
    VCamPublishDecoderDetail(@"SpringBoard 正在连接 OBS/HLS（等待首帧）");
    return YES;
}

static void VCamPullLocalVideoFrame(NSString *path) {
    if (sLoading) return;
    if (![path isEqualToString:sPath] || (sAsset == nil && sTrack == nil)) {
        if (CACurrentMediaTime() < sNextReloadAt) return;
        VCamLoadPath(path);
        return;
    }
    if (!sOutput) {
        if (CACurrentMediaTime() < sNextReloadAt) return;
        if (!VCamStartReader()) {
            sFailureCount++;
            VCamScheduleReload(sFailureCount);
        }
        return;
    }
    if (sReader.status == AVAssetReaderStatusFailed) {
        NSString *detail = VCamErrorText(@"视频解码中断，正在重建", sReader.error);
        VCamPublishDecoderDetail(detail);
        VCamTeardownReader();
        sFailureCount++;
        VCamScheduleReload(sFailureCount);
        return;
    }
    if (sReader.status == AVAssetReaderStatusCompleted) {
        if (!VCamStartReader()) {
            sFailureCount++;
            VCamScheduleReload(sFailureCount);
        }
        return;
    }

    if (sPullStartedAt > 0.0 && CACurrentMediaTime() - sPullStartedAt > 1.5) {
        if (!sReaderStalled) {
            sReaderStalled = YES;
            VCamPublishDecoderDetail(@"解码阻塞，已停止本段视频");
            sFailureCount++;
            VCamScheduleReload(sFailureCount);
        }
        return;
    }

    AVAssetReaderTrackOutput *output = sOutput;
    CGAffineTransform transform = sTransform;
    CMSampleBufferRef sample = sPendingLocalSample;
    sPendingLocalSample = NULL;
    if (!sample) {
        sPullStartedAt = CACurrentMediaTime();
        sample = [output copyNextSampleBuffer];
        sPullStartedAt = 0.0;
    }
    if (!sample) return;

    // Pace local video playback by real sample PTS so 60fps clips run at full
    // 60fps and 30fps clips stay locked at exact 30.0fps without speeding up.
    CMTime ptsTime = CMSampleBufferGetPresentationTimeStamp(sample);
    if (CMTIME_IS_NUMERIC(ptsTime)) {
        CFTimeInterval pts = CMTimeGetSeconds(ptsTime);
        CFTimeInterval now = CACurrentMediaTime();
        if (!sHasLocalVideoClock) {
            sHasLocalVideoClock = YES;
            sLocalVideoWallStart = now;
            sLocalVideoPTSStart = pts;
        } else {
            CFTimeInterval targetWall = sLocalVideoWallStart + (pts - sLocalVideoPTSStart);
            if (targetWall - now > 0.004) {
                sPendingLocalSample = sample;
                return;
            }
            if (now - targetWall > 0.15) {
                sLocalVideoWallStart = now;
                sLocalVideoPTSStart = pts;
            }
        }
    }

    CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
    if (buffer) {
        if (CGAffineTransformIsIdentity(transform)) {
            // Zero-copy SHM direct path (skips CoreImage GPU round-trip: ~1ms vs ~5ms).
            VCamEnqueuePublishPixelBuffer(buffer);
        } else {
            CIImage *image = [CIImage imageWithCVPixelBuffer:buffer];
            image = [image imageByApplyingTransform:transform];
            CGRect extent = image.extent;
            if (!CGRectIsEmpty(extent) && !CGRectIsInfinite(extent)) {
                image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
                VCamEnqueuePublish(image);
            }
        }
    }
    CFRelease(sample);
}

static CVPixelBufferRef VCamCopyLatestStreamBuffer(AVPlayer *player,
                                                   AVPlayerItemVideoOutput *output,
                                                   CMTime *displayTimeOut) {
    if (displayTimeOut) *displayTimeOut = kCMTimeInvalid;
    if (!player || !output) return NULL;

    CMTime displayTime = kCMTimeInvalid;
    CMTime candidates[2];
    candidates[0] = player.currentTime;
    candidates[1] = [output itemTimeForHostTime:CACurrentMediaTime()];

    for (NSUInteger i = 0; i < 2; i++) {
        CMTime itemTime = candidates[i];
        if (!CMTIME_IS_VALID(itemTime) || !CMTIME_IS_NUMERIC(itemTime)) continue;
        // Prefer hasNew when it works; still try copy when it lies on live HLS.
        CVPixelBufferRef buffer = [output copyPixelBufferForItemTime:itemTime itemTimeForDisplay:&displayTime];
        if (buffer) {
            if (displayTimeOut) *displayTimeOut = displayTime;
            return buffer;
        }
    }
    return NULL;
}

static void VCamPullStreamFrame(NSString *urlString) {
    if (sStreamLoading) return;

    NSURL *probe = [NSURL URLWithString:urlString];
    if (VCamWHEPURLIsWebRTC(probe)) {
        if (CACurrentMediaTime() < sNextStreamReloadAt) return;
        VCamPullWHEPStream(urlString);
        return;
    }
    if (VCamH264URLIsRawStream(probe)) {
        if (CACurrentMediaTime() < sNextStreamReloadAt) return;
        VCamPullRawH264Stream(urlString);
        return;
    }

    // Switching away from WebRTC / raw H.264.
    if (VCamWHEPIsActive()) VCamWHEPStop();
    if (VCamH264TCPIsActive()) VCamH264TCPStop();

    if (![urlString isEqualToString:sStreamURL] || sStreamPlayer == nil || sStreamOutput == nil) {
        if (CACurrentMediaTime() < sNextStreamReloadAt) return;
        if (VCamStartStreamPlayer(urlString)) {
            sStreamFailureCount = 0;
            sNextStreamReloadAt = 0;
        } else {
            sStreamFailureCount++;
            VCamScheduleStreamReload(sStreamFailureCount);
        }
        return;
    }

    AVPlayer *player = sStreamPlayer;
    AVPlayerItemVideoOutput *output = sStreamOutput;
    AVPlayerItem *item = player.currentItem;
    if (player.status == AVPlayerStatusFailed || item.status == AVPlayerItemStatusFailed) {
        NSString *detail = item.error.localizedDescription ?: player.error.localizedDescription ?: @"OBS 播放器失败";
        sStreamFailureCount++;
        VCamPublishDecoderDetail(detail);
        VCamTeardownStream();
        VCamScheduleStreamReload(sStreamFailureCount);
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval reference = sLastStreamFrameAt > 0.0 ? sLastStreamFrameAt : sStreamStartedAt;
    if (reference > 0.0 && now - reference > VCamStreamStallSeconds) {
        sStreamFailureCount++;
        VCamPublishDecoderDetail(@"OBS 超过 25 秒无新帧，正在重连");
        VCamTeardownStream();
        VCamScheduleStreamReload(sStreamFailureCount);
        return;
    }

    // Still loading playlist / first segment: only play(), never seek.
    if (item.status != AVPlayerItemStatusReadyToPlay) {
        NSString *phase = (item.status == AVPlayerItemStatusUnknown) ? @"加载中" : @"未就绪";
        VCamPublishDecoderDetail([NSString stringWithFormat:@"OBS %@（%@）", phase, urlString]);
        [player play];
        return;
    }

    BOOL hadFrame = sLastStreamFrameAt > 0.0;
    BOOL starving = hadFrame
        ? (now - sLastStreamFrameAt > VCamStreamSeekNudgeSeconds)
        : (now - sStreamStartedAt > 8.0);
    if (starving || player.rate < 0.05f) {
        // Before the first frame: play-only. After live: allow live-edge seek.
        NSString *reason = nil;
        if (starving) {
            reason = hadFrame ? @"OBS 短暂无帧，拉回直播边缘" : @"OBS 仍无首帧，继续播放等待缓冲";
        }
        VCamNudgeStreamPlayer(player, item, reason, hadFrame && starving);
    }

    CMTime displayTime = kCMTimeInvalid;
    CVPixelBufferRef buffer = VCamCopyLatestStreamBuffer(player, output, &displayTime);
    if (!buffer) return;

    if (CMTIME_IS_NUMERIC(displayTime) && sHasStreamDisplayTime &&
        CMTIME_COMPARE_INLINE(displayTime, ==, sLastStreamDisplayTime)) {
        CVPixelBufferRelease(buffer);
        return;
    }
    if (CMTIME_IS_NUMERIC(displayTime)) {
        sLastStreamDisplayTime = displayTime;
        sHasStreamDisplayTime = YES;
    }

    CIImage *image = [CIImage imageWithCVPixelBuffer:buffer];
    CVPixelBufferRelease(buffer);
    CGRect extent = image.extent;
    if (CGRectIsEmpty(extent) || CGRectIsInfinite(extent)) return;
    image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
    VCamEnqueuePublish(image);
    sLastStreamFrameAt = CACurrentMediaTime();
    sStreamFailureCount = 0;
    if (!sLoggedStreamConnected) {
        sLoggedStreamConnected = YES;
        VCamPublishDecoderDetail(@"OBS/HLS 已接入，SpringBoard 正在输出帧");
    }
}

static void VCamPullFrame(void) {
    NSString *mediaType = VCamCopySetting(VCamMediaTypeKey);
    BOOL enabled = [VCamCopySetting(VCamEnabledKey) boolValue];
    BOOL paused = [VCamCopySetting(VCamVideoPausedKey) boolValue];
    if (!enabled || paused) {
        if (sStreamPlayer || VCamWHEPIsActive() || VCamH264TCPIsActive() || sStreamURL) VCamTeardownStream();
        if (!enabled && (sPath || sReader || sAsset)) VCamTeardownLocalVideo();
        return;
    }

    if ([mediaType isEqualToString:@"stream"]) {
        if (sPath || sReader || sAsset) VCamTeardownLocalVideo();
        NSString *urlString = VCamCopySetting(VCamStreamURLKey);
        if (urlString.length == 0) {
            if (sStreamPlayer || VCamWHEPIsActive() || VCamH264TCPIsActive() || sStreamURL) VCamTeardownStream();
            return;
        }
        VCamPullStreamFrame(urlString);
        return;
    }

    if (sStreamPlayer || VCamWHEPIsActive() || VCamH264TCPIsActive() || sStreamURL) VCamTeardownStream();

    NSString *path = VCamCopySetting(VCamMediaPathKey);
    if (![mediaType isEqualToString:@"video"] || path.length == 0) {
        if (sPath || sReader || sAsset) VCamTeardownLocalVideo();
        return;
    }
    VCamPullLocalVideoFrame(path);
}

void VCamStartFramePublisher(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            sLock = [[NSObject alloc] init];
            sQueue = dispatch_queue_create("com.tinysweet.vcam.frame-publisher", DISPATCH_QUEUE_SERIAL);
            dispatch_set_target_queue(sQueue, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
            sPublishQueue = dispatch_queue_create("com.tinysweet.vcam.frame-publish-encode", DISPATCH_QUEUE_SERIAL);
            dispatch_set_target_queue(sPublishQueue, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
            sTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sQueue);
            dispatch_source_set_timer(sTimer,
                                      dispatch_time(DISPATCH_TIME_NOW, 0),
                                      (uint64_t)(VCamFrameInterval * NSEC_PER_SEC),
                                      1 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(sTimer, ^{
                @autoreleasepool {
                    VCamPullFrame();
                }
            });
            dispatch_resume(sTimer);
        });
    });
}

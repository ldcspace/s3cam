//
//  S3RemoteVideo.m — mediaserverd 侧：把 MJPEG / JPEG 序列的帧画进采集 buffer
//
//  为什么是 MJPEG：
//  这台设备上视频解码没有可用路径 —— mediaserverd 里 AVAssetReader 一律 -11800，
//  SpringBoard 里跑同样的解码会进 Safe Mode。唯一稳定的是 ImageIO（照片路径）。
//  MJPEG 的每帧本身就是 JPEG，不需要解码器，正好落在 ImageIO 能力范围内。
//
//  优先级：
//    1. 外部 MJPEG 文件（/var/mobile/Media/ 或 /var/mobile/Media/VCam/ 下的 .avi/.mjpg）
//       —— 只要存在就**无条件接管**，不依赖 vcam 相册里选了什么。
//          因为相册里根本看不到用户用爱思助手拷进去的文件。
//    2. vcam 选中视频时的 JPEG 序列（/var/mobile/Media/VCamFrames 或内部 Caches）
//

#import "S3RemoteVideo.h"
#import "S3VideoIPC.h"
#import "S3MediaGate.h"
#import "S3MjpegReader.h"
#import "S3StreamReceiver.h"
#import "vcam_shared.h"
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <pthread.h>

#define S3_SEQ_FPS 30.0

static CIContext *sCtx = nil;
static CIContext *S3VideoContext(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sCtx = [CIContext contextWithOptions:@{
            kCIContextWorkingColorSpace: [NSNull null],
            kCIContextOutputColorSpace:  [NSNull null],
            kCIContextUseSoftwareRenderer: @NO
        }];
    });
    return sCtx;
}

static NSString *sMjpegPath = nil;
static BOOL      sMjpegScanned = NO;
static double    sT0 = 0;
static uint64_t  sApplied = 0;
static uint64_t  sBlitCopy = 0;
static uint64_t  sBlitGPU = 0;
static uint64_t  sBlitFail = 0;

static NSUInteger sSeqFrames = 0;
static NSString  *sSeqDir = nil;
static CFAbsoluteTime sLastSeqScan = 0;

#pragma mark - MJPEG 文件发现

static NSString *S3FindMjpegFile(void) {
    NSArray *dirs = @[
        @"/var/mobile/Media",
        @"/var/mobile/Media/VCam",
        @"/var/mobile/Library/Caches/com.lead.s3cam"
    ];
    NSArray *exts = @[ @"avi", @"mjpg", @"mjpeg" ];
    NSFileManager *fm = [NSFileManager defaultManager];

    for (NSString *dir in dirs) {
        NSArray *files = [fm contentsOfDirectoryAtPath:dir error:nil];
        // vcam.avi 优先，其次是任意匹配的文件
        for (NSString *f in files) {
            if ([f isEqualToString:@"vcam.avi"]) {
                return [dir stringByAppendingPathComponent:f];
            }
        }
        for (NSString *f in files) {
            if ([exts containsObject:f.pathExtension.lowercaseString]) {
                return [dir stringByAppendingPathComponent:f];
            }
        }
    }
    return nil;
}

#pragma mark - 状态

NSString *S3RemoteVideoStatus(void) {
    S3MjpegReader *mj = [S3MjpegReader shared];
    NSString *mode = mj.frameCount ? @"mjpeg" : (sSeqFrames ? @"sequence" : @"none");
    return [NSString stringWithFormat:@"mode=%@ frames=%lu%lu applied=%llu",
            mode,
            (unsigned long)mj.frameCount,
            (unsigned long)sSeqFrames,
            (unsigned long long)sApplied];
}

static NSUInteger S3CountSeqFrames(void) {
    sSeqDir = S3ActiveFrameDir();
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:sSeqDir error:nil];
    NSUInteger n = 0;
    for (NSString *f in files) if ([f hasSuffix:@".jpg"]) n++;
    return n;
}



/// 尺寸/格式完全一致时按平面直接拷 —— 不碰 GPU。
/// 采集回调里做 CoreImage 缩放会和相机抢 GPU，任务超时后 watchdog 介入，
/// 表现就是「画面卡一阵然后回到真实摄像头」。
static BOOL S3CopyPlanesIfCompatible(CVPixelBufferRef src, CVPixelBufferRef dst) {
    if (!src || !dst) return NO;
    if (CVPixelBufferGetPixelFormatType(src) != CVPixelBufferGetPixelFormatType(dst)) return NO;
    if (CVPixelBufferGetPlaneCount(src) < 2 || CVPixelBufferGetPlaneCount(dst) < 2) return NO;
    if (CVPixelBufferGetWidth(src)  != CVPixelBufferGetWidth(dst))  return NO;
    if (CVPixelBufferGetHeight(src) != CVPixelBufferGetHeight(dst)) return NO;

    if (CVPixelBufferIsPlanar(src) != CVPixelBufferIsPlanar(dst)) return NO;
    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        return NO;
    }

    for (int plane = 0; plane < 2; plane++) {
        uint8_t *sp = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, plane);
        uint8_t *dp = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, plane);
        size_t sh = CVPixelBufferGetHeightOfPlane(src, plane);
        size_t dh = CVPixelBufferGetHeightOfPlane(dst, plane);
        size_t sr = CVPixelBufferGetBytesPerRowOfPlane(src, plane);
        size_t dr = CVPixelBufferGetBytesPerRowOfPlane(dst, plane);
        if (!sp || !dp) continue;
        size_t n = MIN(sr, dr);
        // 按目标 plane 高度收口：只检查总高度不够，plane 高度可能更小，
        // 按源高度写就会越过目标 buffer 末尾 —— 在相机进程里是直接崩。
        size_t rows = MIN(sh, dh);
        for (size_t y = 0; y < rows; y++) {
            memcpy(dp + y * dr, sp + y * sr, n);
        }
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    return YES;
}

/// 把源 CVPixelBuffer 等比填充进目标采集 buffer。
/// 用同一条 CI 管线，输出格式跟随目标 buffer（通常是 420f）。
static BOOL S3BlitFrame(CVPixelBufferRef src, CVPixelBufferRef dst) {
    if (!src || !dst) return NO;
    size_t tw = CVPixelBufferGetWidth(dst);
    size_t th = CVPixelBufferGetHeight(dst);
    if (tw < 2 || th < 2) return NO;

    // 快路径：PC 端已经缩放到采集尺寸，直接按平面拷，零 GPU 开销
    if (S3CopyPlanesIfCompatible(src, dst)) {
        sBlitCopy++;
        return YES;
    }

    CIImage *img = [CIImage imageWithCVPixelBuffer:src];
    if (!img) return NO;
    CGSize sz = img.extent.size;
    if (sz.width < 1 || sz.height < 1) return NO;

    CGRect full = CGRectMake(0, 0, tw, th);
    CGFloat scale = MAX(tw / sz.width, th / sz.height);
    CGAffineTransform t = CGAffineTransformIdentity;
    t = CGAffineTransformTranslate(t, tw * 0.5, th * 0.5);
    t = CGAffineTransformScale(t, scale, scale);
    t = CGAffineTransformTranslate(t, -sz.width * 0.5, -sz.height * 0.5);
    img = [[img imageByApplyingTransform:t] imageByCroppingToRect:full];

    @try {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        [S3VideoContext() render:img toCVPixelBuffer:dst bounds:full colorSpace:cs];
        CGColorSpaceRelease(cs);
        sBlitGPU++;
        return YES;
    } @catch (NSException *e) {
        sBlitFail++;
        if (sBlitFail <= 5) NSLog(@"[S3Cam] blit threw: %@", e.reason);
        return NO;
    }
}


#pragma mark - 后台渲染（不让采集回调碰 GPU）

// 采集回调跑在相机的关键路径上。在这里做 CoreImage 缩放会和相机抢 GPU，
// 任务一慢就触发 camera watchdog，管线重置，注入画面从此回不来。
// 所以：CI 缩放在后台队列做，采集回调只做一次 memcpy。
static CVPixelBufferRef  sRenderTarget = NULL;   // 目标尺寸的成品帧
static pthread_mutex_t   sRenderLock = PTHREAD_MUTEX_INITIALIZER;
static size_t            sTargetW = 0, sTargetH = 0;
static dispatch_queue_t  sRenderQueue = NULL;
static BOOL              sRenderBusy = NO;
static void S3EnsureRenderQueue(void) { static dispatch_once_t o; dispatch_once(&o, ^{ sRenderQueue = dispatch_queue_create("com.lead.s3cam.render", DISPATCH_QUEUE_SERIAL); }); }
static CIContext        *sBgCtx = nil;

static CIContext *S3BgContext(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sBgCtx = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @NO
        }];
    });
    return sBgCtx;
}

static CVPixelBufferRef S3MakeTarget(size_t w, size_t h, OSType fmt) {
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferWidthKey:  @(w),
        (id)kCVPixelBufferHeightKey: @(h),
        (id)kCVPixelBufferPixelFormatTypeKey: @(fmt)
    };
    CVPixelBufferRef buf = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt,
                            (__bridge CFDictionaryRef)attrs, &buf) != kCVReturnSuccess) {
        return NULL;
    }
    return buf;
}

/// 后台把 src 等比填充渲染到目标尺寸。结果存进 sRenderTarget。
static void S3RenderInBackground(CVPixelBufferRef src) {
    if (!src) return;
    CVPixelBufferRef srcCopy = CVPixelBufferRetain(src);

    dispatch_async(sRenderQueue, ^{
        size_t w = 0, h = 0;
        pthread_mutex_lock(&sRenderLock);
        w = sTargetW; h = sTargetH;
        pthread_mutex_unlock(&sRenderLock);
        if (w < 2 || h < 2) { CVPixelBufferRelease(srcCopy); return; }

        OSType fmt = CVPixelBufferGetPixelFormatType(srcCopy);
        CVPixelBufferRef out = S3MakeTarget(w, h, fmt);
        if (!out) { CVPixelBufferRelease(srcCopy); return; }

        CIImage *img = [CIImage imageWithCVPixelBuffer:srcCopy];
        if (img) {
            CGRect full = CGRectMake(0, 0, w, h);
            CGSize sz = img.extent.size;
            if (sz.width > 0 && sz.height > 0) {
                CGFloat scale = MAX(w / sz.width, h / sz.height);
                CGAffineTransform t = CGAffineTransformIdentity;
                t = CGAffineTransformTranslate(t, w * 0.5, h * 0.5);
                t = CGAffineTransformScale(t, scale, scale);
                t = CGAffineTransformTranslate(t, -sz.width * 0.5, -sz.height * 0.5);
                img = [[img imageByApplyingTransform:t] imageByCroppingToRect:full];
                @try {
                    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                    [S3BgContext() render:img toCVPixelBuffer:out bounds:full colorSpace:cs];
                    CGColorSpaceRelease(cs);
                } @catch (NSException *e) {
                    pthread_mutex_lock(&sRenderLock);
                    sBlitFail++;
                    pthread_mutex_unlock(&sRenderLock);
                }
            }
        }

        pthread_mutex_lock(&sRenderLock);
        if (sRenderTarget) CVPixelBufferRelease(sRenderTarget);
        sRenderTarget = out;               // 转移所有权
        sBlitGPU++;
        sRenderBusy = NO;
        pthread_mutex_unlock(&sRenderLock);

        CVPixelBufferRelease(srcCopy);
    });
}

#pragma mark - 主入口

BOOL S3ApplyRemoteVideoIfNeeded(CVPixelBufferRef pb) {
    if (!pb) return NO;

    size_t tw = CVPixelBufferGetWidth(pb);
    size_t th = CVPixelBufferGetHeight(pb);
    if (tw < 2 || th < 2) return NO;

    S3MjpegReader *mj = [S3MjpegReader shared];

    // ── 0. TCP:5000 的 H.264 流：本地视频和 OBS 共用这条管子。
    //     解码走 VTDecompressionSession（进程内本地调用），不是 AVAssetReader。
    // 幂等：ctor 已经起过的话直接返回
    static BOOL sStreamStarted = NO;
    if (!sStreamStarted) {
        sStreamStarted = YES;
        S3EnsureRenderQueue();
        [[S3StreamReceiver shared] start];
    }

    // 监听状态必须无条件暴露，否则面板上只看到「未启用」，
    // 分不清是没监听、没连上、还是连上了没帧。
    static uint64_t sStreamGate = 0;
    if ((++sStreamGate % 60) == 1) {
        S3StreamReceiver *r0 = [S3StreamReceiver shared];
        VCamSetRuntimeStatus(@"remoteVideo",
            [NSString stringWithFormat:@"frames=%lu conns=%lu %@",
             (unsigned long)r0.frames, (unsigned long)r0.connections, r0.diagnostic]);
    }
    CVPixelBufferRef streamPB = [[S3StreamReceiver shared] copyLatestFrame];
    if (streamPB) {
        // 记下目标尺寸，后台渲染按这个规格出图
        pthread_mutex_lock(&sRenderLock);
        sTargetW = tw; sTargetH = th;
        BOOL compatible = (CVPixelBufferGetWidth(streamPB) == tw &&
                           CVPixelBufferGetHeight(streamPB) == th &&
                           CVPixelBufferGetPixelFormatType(streamPB) ==
                           CVPixelBufferGetPixelFormatType(pb));
        if (!compatible && !sRenderBusy) sRenderBusy = YES;
        pthread_mutex_unlock(&sRenderLock);

        if (compatible) {
            // PC 端已缩放到采集尺寸：CPU 直拷，零 GPU
            S3CopyPlanesIfCompatible(streamPB, pb);
            sBlitCopy++;
        } else {
            // 采集回调只做 memcpy，CI 缩放交给后台
            S3RenderInBackground(streamPB);
            pthread_mutex_lock(&sRenderLock);
            CVPixelBufferRef ready = sRenderTarget ? CVPixelBufferRetain(sRenderTarget) : NULL;
            pthread_mutex_unlock(&sRenderLock);
            if (ready) {
                S3CopyPlanesIfCompatible(ready, pb);
                CVPixelBufferRelease(ready);
            }
        }
        CVPixelBufferRelease(streamPB);
        sApplied++;
        if ((sApplied % 30) == 1) {
            VCamSetRuntimeStatus(@"renderStat",
                [NSString stringWithFormat:@"applied=%llu copy=%llu gpu=%llu bf=%llu",
                 (unsigned long long)sApplied, (unsigned long long)sBlitCopy,
                 (unsigned long long)sBlitGPU, (unsigned long long)sBlitFail]);
        }
        if ((sApplied % 90) == 1) {
            S3StreamReceiver *r = [S3StreamReceiver shared];
            VCamSetRuntimeStatus(@"remoteVideo",
                [NSString stringWithFormat:@"src=stream frames=%lu %@",
                 (unsigned long)r.frames, r.diagnostic]);
        }
        return YES;
    }

    // ── 1. MJPEG 文件：存在就接管，不看相册选了什么
    if (!sMjpegScanned) {
        sMjpegScanned = YES;
        NSString *found = S3FindMjpegFile();
        if (found) {
            if ([mj openPath:found]) {
                sMjpegPath = found;
                sT0 = 0;
                NSLog(@"[S3Cam] mjpeg source: %@ (%lu frames)", found, (unsigned long)mj.frameCount);
            }
        }
    }

    CGImageRef cg = NULL;
    NSString *source = nil;

    if (mj.frameCount > 0) {
        double now = CACurrentMediaTime();
        if (sT0 == 0) sT0 = now;
        NSUInteger idx = ((NSUInteger)((now - sT0) * S3_SEQ_FPS)) % mj.frameCount;
        cg = [mj copyImageAtIndex:idx];
        source = @"mjpeg";
    } else {
        // ── 2. 回落到 JPEG 序列（需要 vcam 选中视频）
        if (!S3MediaIsVideo()) {
            static uint64_t gate = 0;
            if ((++gate % 120) == 1) {
                VCamSetRuntimeStatus(@"remoteVideo",
                    [NSString stringWithFormat:@"%@ %@", S3MediaDiagnostic(), S3RemoteVideoStatus()]);
            }
            return NO;
        }
        if (sSeqFrames == 0) {
            CFAbsoluteTime nowAbs = CFAbsoluteTimeGetCurrent();
            if (nowAbs - sLastSeqScan > 1.0) {
                sLastSeqScan = nowAbs;
                sSeqFrames = S3CountSeqFrames();
                if (sSeqFrames) sT0 = CACurrentMediaTime();
            }
            if (sSeqFrames == 0) return NO;
        }
        double now = CACurrentMediaTime();
        if (sT0 == 0) sT0 = now;
        NSUInteger idx = ((NSUInteger)((now - sT0) * S3_SEQ_FPS)) % sSeqFrames;
        NSString *file = [sSeqDir stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"%05lu.jpg", (unsigned long)idx]];
        CGImageSourceRef src = CGImageSourceCreateWithURL(
            (__bridge CFURLRef)[NSURL fileURLWithPath:file], NULL);
        if (!src) { sSeqFrames = 0; return NO; }
        cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        CFRelease(src);
        source = @"sequence";
    }

    if (!cg) return NO;

    CIImage *img = [CIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    if (!img) return NO;

    // 等比填充
    CGRect full = CGRectMake(0, 0, tw, th);
    CGSize sz = img.extent.size;
    if (sz.width < 1 || sz.height < 1) return NO;
    CGFloat scale = MAX(tw / sz.width, th / sz.height);
    CGAffineTransform t = CGAffineTransformIdentity;
    t = CGAffineTransformTranslate(t, tw * 0.5, th * 0.5);
    t = CGAffineTransformScale(t, scale, scale);
    t = CGAffineTransformTranslate(t, -sz.width * 0.5, -sz.height * 0.5);
    img = [[img imageByApplyingTransform:t] imageByCroppingToRect:full];

    BOOL ok = NO;
    @try {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        [S3VideoContext() render:img toCVPixelBuffer:pb bounds:full colorSpace:cs];
        CGColorSpaceRelease(cs);
        ok = YES;
        sApplied++;
    } @catch (NSException *e) {
        NSLog(@"[S3Cam] remote video render threw: %@", e.reason);
    }

    if (ok && (sApplied % 90) == 1) {
        VCamSetRuntimeStatus(@"remoteVideo",
            [NSString stringWithFormat:@"src=%@ applied=%llu copy=%llu gpu=%llu bf=%llu %@", source,
             (unsigned long long)sApplied, (unsigned long long)sBlitCopy,
             (unsigned long long)sBlitGPU, (unsigned long long)sBlitFail,
             S3RemoteVideoStatus()]);
        NSLog(@"[S3Cam] remote video: %@ applied=%llu", source, (unsigned long long)sApplied);
    }
    return ok;
}

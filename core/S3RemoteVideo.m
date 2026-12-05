//
//  S3RemoteVideo.m — mediaserverd 侧：从 JPEG 序列取帧画进采集 buffer
//
//  不碰 VideoToolbox：这个进程里 AVAssetReader 一律 -11800，
//  但 ImageIO 是好的（照片路径一直正常）。所以序列在 SpringBoard 展开好，
//  这里只做「按时间取一张 JPEG → 渲染」。
//

#import "S3RemoteVideo.h"
#import "S3VideoFeed.h"
#import "S3VideoIPC.h"
#import "S3MediaGate.h"
#import "vcam_shared.h"
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach_time.h>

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

static NSUInteger sFrames = 0;
static double     sT0 = 0;
static uint64_t   sApplied = 0;
static CFAbsoluteTime sLastScan = 0;

/// 数一次序列有多少帧。素材没变时不需要反复读目录。
static NSString *sActiveDir = nil;

static NSUInteger S3CountFrames(void) {
    sActiveDir = S3ActiveFrameDir();
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:sActiveDir error:nil];
    NSUInteger n = 0;
    for (NSString *f in files) if ([f hasSuffix:@".jpg"]) n++;
    return n;
}

NSString *S3RemoteVideoStatus(void) {
    char note[128] = {0};
    uint32_t state = S3VideoShmDecoderState(note, sizeof(note));
    NSString *src = [sActiveDir isEqualToString:S3ExternalFrameDir] ? @"external" : @"internal";
    return [NSString stringWithFormat:@"seq=%lu src=%@ applied=%llu state=%u note=%s",
            (unsigned long)sFrames, src, (unsigned long long)sApplied, state, note];
}

BOOL S3ApplyRemoteVideoIfNeeded(CVPixelBufferRef pb) {
    if (!pb) return NO;

    BOOL isVideo = S3MediaIsVideo();

    // 判定依据 + 序列状态，一律在 return 之前暴露出来
    static uint64_t gate = 0;
    if ((++gate % 60) == 1) {
        VCamSetRuntimeStatus(@"remoteVideo",
            [NSString stringWithFormat:@"%@ %@", S3MediaDiagnostic(), S3RemoteVideoStatus()]);
    }
    if (!isVideo) return NO;

    // 序列还没准备好就等（首次展开要十几秒）
    if (sFrames == 0) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - sLastScan > 1.0) {
            sLastScan = now;
            sFrames = S3CountFrames();
            if (sFrames) sT0 = CACurrentMediaTime();
        }
        if (sFrames == 0) return NO;
    }

    double now = CACurrentMediaTime();
    if (sT0 == 0) sT0 = now;
    NSUInteger idx = ((NSUInteger)((now - sT0) * S3_SEQ_FPS)) % sFrames;

    NSFileManager *fm = [NSFileManager defaultManager];
    if (!sActiveDir) sActiveDir = S3ActiveFrameDir();
    NSString *file = [sActiveDir stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"%05lu.jpg", (unsigned long)idx]];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:file], NULL);
    if (!src) {
        sFrames = 0;                      // 文件被清了，下一帧重扫
        return NO;
    }
    CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!cg) { sFrames = 0; return NO; }

    size_t tw = CVPixelBufferGetWidth(pb);
    size_t th = CVPixelBufferGetHeight(pb);
    if (tw < 2 || th < 2) { CGImageRelease(cg); return NO; }

    CIImage *img = [CIImage imageWithCGImage:cg];
    CGImageRelease(cg);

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
            [NSString stringWithFormat:@"%@ %@", S3MediaDiagnostic(), S3RemoteVideoStatus()]);
        NSLog(@"[S3Cam] remote video: frame %lu/%lu applied=%llu",
              (unsigned long)idx, (unsigned long)sFrames, (unsigned long long)sApplied);
    }
    return ok;
}

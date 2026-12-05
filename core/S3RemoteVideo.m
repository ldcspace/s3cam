//
//  S3RemoteVideo.m
//

#import "S3RemoteVideo.h"
#import "S3VideoIPC.h"
#import "vcam_shared.h"
#import <CoreImage/CoreImage.h>
#import <mach/mach_time.h>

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

static uint8_t *sFrame = NULL;
static uint32_t sLastSeq = 0;
static BOOL sShmReady = NO;
static uint64_t sApplied = 0;
static NSString *sLastNote = nil;

NSString *S3RemoteVideoStatus(void) {
    char note[128] = {0};
    uint32_t state = S3VideoShmDecoderState(note, sizeof(note));
    return [NSString stringWithFormat:@"state=%u applied=%llu note=%s",
            state, (unsigned long long)sApplied, note];
}

BOOL S3ApplyRemoteVideoIfNeeded(CVPixelBufferRef pb) {
    if (!pb) return NO;

    // 只接管视频模式；照片走 vcam 自己的路径，别抢
    NSString *type = VCamCopySetting(VCamMediaTypeKey);
    if (![type isEqualToString:@"video"]) return NO;

    if (!sShmReady) {
        sShmReady = S3VideoShmOpenReader();
        if (!sShmReady) return NO;
        sFrame = calloc(1, S3_VIDEO_MAX_BYTES);
        if (!sFrame) { sShmReady = NO; return NO; }
    }

    uint32_t w = 0, h = 0, row = 0;
    uint64_t host = 0;
    if (!S3VideoShmCopyLatest(sFrame, S3_VIDEO_MAX_BYTES, &w, &h, &row, &host, &sLastSeq)) {
        static uint64_t missCount = 0;
        if ((++missCount % 60) == 1) {
            VCamSetRuntimeStatus(@"remoteVideo", S3RemoteVideoStatus());
        }
        return NO;
    }
    if (w == 0 || h == 0 || row < w * 4) return NO;

    size_t tw = CVPixelBufferGetWidth(pb);
    size_t th = CVPixelBufferGetHeight(pb);
    if (tw < 2 || th < 2) return NO;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    NSData *data = [NSData dataWithBytesNoCopy:sFrame length:(NSUInteger)row * h freeWhenDone:NO];
    CIImage *img = [CIImage imageWithBitmapData:data
                                    bytesPerRow:row
                                           size:CGSizeMake(w, h)
                                         format:kCIFormatBGRA8
                                     colorSpace:cs];
    if (!img) { CGColorSpaceRelease(cs); return NO; }

    // 等比填充到采集帧尺寸
    CGRect full = CGRectMake(0, 0, tw, th);
    CGSize src = CGSizeMake(w, h);
    CGFloat scale = MAX(tw / src.width, th / src.height);
    CGAffineTransform t = CGAffineTransformIdentity;
    t = CGAffineTransformTranslate(t, tw * 0.5, th * 0.5);
    t = CGAffineTransformScale(t, scale, scale);
    t = CGAffineTransformTranslate(t, -src.width * 0.5, -src.height * 0.5);
    img = [[img imageByApplyingTransform:t] imageByCroppingToRect:full];

    BOOL ok = NO;
    @try {
        [S3VideoContext() render:img toCVPixelBuffer:pb bounds:full colorSpace:cs];
        ok = YES;
        sApplied++;
    } @catch (NSException *e) {
        NSLog(@"[S3Cam] remote video render threw: %@", e.reason);
    }
    CGColorSpaceRelease(cs);

    // 每 30 帧把通道状态推到面板能看到的地方（runtime status 走 Darwin notify，
    // 写太勤会拖慢采集回调，30 帧一次够用）
    if (ok && (sApplied % 30) == 1) {
        VCamSetRuntimeStatus(@"remoteVideo", S3RemoteVideoStatus());
    }
    if (ok && ([VCamCopySetting(@"Verbose") boolValue] || NO) && (sApplied % 60) == 1) {
        NSLog(@"[S3Cam] remote video applied %llu frames (%ux%u)", (unsigned long long)sApplied, w, h);
    }
    return ok;
}

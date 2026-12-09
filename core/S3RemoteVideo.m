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
#import "S3Config.h"
#import "S3MjpegReader.h"
#import "S3StreamReceiver.h"
#import "S3Blit.h"
#import "image_utils.h"
#import "vcam_shared.h"
#import <CoreImage/CoreImage.h>
#import <Accelerate/Accelerate.h>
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
static uint64_t  sBlitSkip = 0;
static uint64_t  sBlitScale = 0;
static uint8_t  *sRotBuf = NULL;
static uint64_t  sFailWhy[8] = {0};   // 0非planar 1平面数 2尺寸 3锁源 4锁目标 5分配 6其他
static uint32_t  sFailSrcFmt = 0;     // 最近一次 planar 失败时的源格式
static uint32_t  sFailDstFmt = 0;     // 目标格式
static size_t    sFailSrcW = 0, sFailSrcH = 0, sFailDstW = 0, sFailDstH = 0;
static size_t    sRotCap = 0;
static double    sBlitMsSum = 0;      // 缩放累计耗时（毫秒）
static uint64_t  sBlitMsCount = 0;    // 缩放调用次数
static double    sBlitMsAvg = 0;      // 平均每次缩放耗时（毫秒）
static CFAbsoluteTime sLastStreamFrameAt = 0;   // 最近一次真正取到流帧的时刻
static size_t sLastSrcW = 0, sLastSrcH = 0;     // 最近一次缩放用的源尺寸
static int    sLastRot = 0;                      // 最近一次实际下发的旋转角
static size_t sStillW = 0, sStillH = 0;         // still 拍照目标尺寸

// 前置声明：S3ScalePlanes 在文件前半段，S3PadPlanes 定义在后半段。
static void S3PadPlanes(CVPixelBufferRef dst);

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

// 这里原本有一个同名静态函数 S3BlitFrame(src, dst)：用 CIContext 把源帧
// 等比填充进采集 buffer。它在 mediaserverd 里处理 420f 会直接把相机进程打死
// （视频缩放上实测三次），而且缩放路径已经被 core/S3Blit.m 取代，所以删掉。
// 名字也冲突：S3Blit.h 里导出的是三参版本，留着这个两参的会编译不过。





/// 交错 CbCr 平面的 90 度倍数旋转，手写。
/// vImage 没有 CbCr8 的旋转函数（只有 Planar8 / ARGB8888 / CbCr16F），
/// 而用 Planar8 转会把每对 Cb/Cr 拆成两半，颜色就散了。
/// 这里按 2 字节样本整体搬运，Cb 和 Cr 永远待在一起。
static void S3RotateCbCr(const vImage_Buffer *src, vImage_Buffer *dst, int quarterTurns) {
    if (!src || !dst || !src->data || !dst->data) return;
    size_t sw = src->width, sh = src->height;      // 以 CbCr 对为单位
    size_t dw = dst->width, dh = dst->height;
    const uint8_t *s8 = (const uint8_t *)src->data;
    uint8_t *d8 = (uint8_t *)dst->data;
    int q = ((quarterTurns % 4) + 4) % 4;

    for (size_t y = 0; y < dh; y++) {
        uint8_t *drow = d8 + y * dst->rowBytes;
        for (size_t x = 0; x < dw; x++) {
            size_t sx = 0, sy = 0;
            switch (q) {
                case 1: sx = y;             sy = sh - 1 - x; break;   // 90 CW
                case 2: sx = sw - 1 - x;    sy = sh - 1 - y; break;   // 180
                case 3: sx = sw - 1 - y;    sy = x;          break;   // 270
                default: sx = x;            sy = y;          break;
            }
            if (sx >= sw || sy >= sh) continue;
            const uint8_t *sp = s8 + sy * src->rowBytes + sx * 2;
            uint8_t *dp = drow + x * 2;
            dp[0] = sp[0];
            dp[1] = sp[1];
        }
    }
}

/// 最近邻缩放：不做插值，直接按比例取源像素。
/// vImageScale_Planar8 是高质量重采样，后摄 1440x1080 输出要几毫秒到十几毫秒，
/// 在 30fps 的采集回调里就是掉帧的来源。而下游是刷脸检测，
/// 它看的是颜色和整体亮度响应，不是纹理细节 —— 锯齿对它没有影响。
/// 同一个目标尺寸下，这条路径比 vImage 快三到五倍。
static void S3ScaleNearestPlane(const vImage_Buffer *src, vImage_Buffer *dst,
                                size_t cropX, size_t cropY, size_t cropW, size_t cropH) {
    if (!src || !dst || !src->data || !dst->data) return;
    if (dst->width < 1 || dst->height < 1 || src->width < 1 || src->height < 1) return;

    size_t dw = dst->width, dh = dst->height;
    if (cropW < 1 || cropH < 1) { cropX = 0; cropY = 0; cropW = src->width; cropH = src->height; }

    size_t *colMap = malloc(sizeof(size_t) * dw);
    if (!colMap) return;
    for (size_t x = 0; x < dw; x++) {
        size_t sx = cropX + (x * cropW) / dw;
        if (sx >= src->width) sx = src->width - 1;
        colMap[x] = sx;
    }

    const uint8_t *sbase = (const uint8_t *)src->data;
    uint8_t *dbase = (uint8_t *)dst->data;
    for (size_t y = 0; y < dh; y++) {
        size_t sy = cropY + (y * cropH) / dh;
        if (sy >= src->height) sy = src->height - 1;
        const uint8_t *srow = sbase + sy * src->rowBytes;
        uint8_t *drow = dbase + y * dst->rowBytes;
        for (size_t x = 0; x < dw; x++) {
            drow[x] = srow[colMap[x]];
        }
    }
    free(colMap);
}

/// 等比缩放 + 居中，纯 CPU（vImage），不碰 GPU。
/// 采集回调里绝不能用 CoreImage 处理 420f：那会把 mediaserverd 直接搞崩。
/// 目标尺寸是浮动的（预览 1334x750、全尺寸 1440x1080 都可能），
/// 所以不能指望 PC 端对上尺寸，这里必须能缩。
static BOOL S3ScalePlanes(CVPixelBufferRef src, CVPixelBufferRef dst, int rotationDeg) {
    if (!src || !dst) return NO;
    if (!CVPixelBufferIsPlanar(src) || !CVPixelBufferIsPlanar(dst)) {
        sFailWhy[0]++;
        // 记下失败时两边的真实格式。planar 失败意味着其中一个是打包格式，
        // 而打包格式不能按 Y/U/V 平面处理，得另走一条路。
        sFailSrcFmt = CVPixelBufferGetPixelFormatType(src);
        sFailDstFmt = CVPixelBufferGetPixelFormatType(dst);
        sFailSrcW = CVPixelBufferGetWidth(src);  sFailSrcH = CVPixelBufferGetHeight(src);
        sFailDstW = CVPixelBufferGetWidth(dst);  sFailDstH = CVPixelBufferGetHeight(dst);
        return NO;
    }
    if (CVPixelBufferGetPlaneCount(src) < 2 || CVPixelBufferGetPlaneCount(dst) < 2) { sFailWhy[1]++; return NO; }

    // vcam 菜单里的旋转设置一直没生效，就是因为这里从没读过它。
    // 竖屏素材塞进横屏采集画面时，不转就会是一块横向压缩的图。
    int rot = ((rotationDeg % 360) + 360) % 360;
    if (rot == 90 || rot == 270) {
        // 旋转后宽高互换
    } else if (rot != 180) {
        rot = 0;
    }

    size_t sw = CVPixelBufferGetWidth(src),  sh = CVPixelBufferGetHeight(src);
    size_t dw = CVPixelBufferGetWidth(dst),  dh = CVPixelBufferGetHeight(dst);
    if (sw < 2 || sh < 2 || dw < 2 || dh < 2) { sFailWhy[2]++; return NO; }

    // 先把目标刷成黑电平。我们的图像是居中的一块，四周如果不刷，
    // 留下的就是上一个画手（vcam）的像素 —— 三层叠加里那层残留。
    S3PadPlanes(dst);

    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) { sFailWhy[3]++; return NO; }
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        sFailWhy[4]++;
        return NO;
    }

    // 等比「裁切填满」，不做留黑边。
    // 留黑边时竖屏素材进横屏画面只占中间一条，其余全黑，
    // 观感就是「只有一小部分有颜色」。这里放大到铺满、超出裁掉。
    size_t ew = (rot == 90 || rot == 270) ? sh : sw;
    size_t eh = (rot == 90 || rot == 270) ? sw : sh;
    double sx = (double)dw / (double)ew;
    double sy = (double)dh / (double)eh;
    // 退回「等比装进画面」：不放大、不裁切，四周留边。
    // 之前改成铺满会把脸放大到失真，观感更差。
    double scale = (sx < sy) ? sx : sy;
    if (scale > 1.0) scale = 1.0;              // 小图不放大
    size_t outW = (size_t)(ew * scale);
    size_t outH = (size_t)(eh * scale);
    if (outW > dw) outW = dw;
    if (outH > dh) outH = dh;

    if (outW >= 2 && outH >= 2) {

    size_t offX = (dw - outW) / 2;
    size_t offY = (dh - outH) / 2;
    // 整幅源缩到 outW x outH，不做裁切
    size_t cropW = ew, cropH = eh, cropX = 0, cropY = 0;

    // 每个平面各缩一次。UV 平面的尺寸是 Y 的一半，比例照搬。
    for (int p = 0; p < 2; p++) {
        uint8_t *sp = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, p);
        uint8_t *dp = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, p);
        size_t sr = CVPixelBufferGetBytesPerRowOfPlane(src, p);
        size_t dr = CVPixelBufferGetBytesPerRowOfPlane(dst, p);
        size_t pw = CVPixelBufferGetWidthOfPlane(src, p);
        size_t ph = CVPixelBufferGetHeightOfPlane(src, p);
        if (!sp || !dp) continue;

        size_t tpw = (p == 0) ? outW : (outW / 2);
        size_t tph = (p == 0) ? outH : (outH / 2);
        if (tpw < 1 || tph < 1) continue;
        if (tpw > CVPixelBufferGetWidthOfPlane(dst, p)) tpw = CVPixelBufferGetWidthOfPlane(dst, p);
        if (tph > CVPixelBufferGetHeightOfPlane(dst, p)) tph = CVPixelBufferGetHeightOfPlane(dst, p);

        size_t ox = (p == 0) ? offX : (offX / 2);
        size_t oy = (p == 0) ? offY : (offY / 2);

        vImage_Buffer sb = { .data = sp, .height = ph, .width = pw, .rowBytes = sr };

        // 需要旋转时先转到一张复用的临时缓冲，再拿它去缩放
        vImage_Buffer rb;
        if (rot == 90 || rot == 270 || rot == 180) {
            size_t rw = (rot == 180) ? pw : ph;
            size_t rh = (rot == 180) ? ph : pw;
            // UV 平面每元素 2 字节，缓冲要留够
            size_t need = rw * rh * (p == 1 ? 2 : 1);
            if (need > sRotCap) {
                uint8_t *nb = realloc(sRotBuf, need);
                if (!nb) { sFailWhy[5]++; continue; }
                sRotBuf = nb;
                sRotCap = need;
            }
            if (!sRotBuf) continue;
            // 色度平面是交错 CbCr，每个样本 2 字节：宽度按对数算，行宽按字节算。
            // 用 Planar8 转它会把 Cb/Cr 拆成两条灰度序列，颜色就没了 ——
            // 上次「黑白」是缩放时犯的同一个错，旋转这边也不能重犯。
            if (p == 1) {
                rb = (vImage_Buffer){ .data = sRotBuf, .height = rh,
                                      .width = rw / 2, .rowBytes = rw };
            } else {
                rb = (vImage_Buffer){ .data = sRotBuf, .height = rh,
                                      .width = rw, .rowBytes = rw };
            }
            if (p == 1) {
                S3RotateCbCr(&sb, &rb, rot / 90);
            } else {
                vImageRotate90_Planar8(&sb, &rb, (uint8_t)(rot / 90), 0, kvImageNoFlags);
            }
            sb = rb;
        }

        vImage_Buffer db;
        db.height   = tph;
        db.width    = tpw;
        db.rowBytes = dr;

        if (p == 0) {
            // Y 平面：每样本 1 字节
            db.data = dp + oy * dr + ox;
            S3ScaleNearestPlane(&sb, &db,
                                (p == 0) ? cropX : cropX / 2,
                                (p == 0) ? cropY : cropY / 2,
                                (p == 0) ? cropW : cropW / 2,
                                (p == 0) ? cropH : cropH / 2);
        } else {
            // UV 平面是交错的 CbCr，每个样本 2 字节。
            // 用 Planar8 缩它等于把 Cb 和 Cr 当成两张独立灰度图分别缩，
            // 色彩信息被打散，画面就只剩亮度。
            //
            // 关键：UV 平面的高度只有 Y 的一半，所以行偏移必须用 oy/2。
            // 之前这里直接用了 oy（Y 的行号），色度被写到错位的行上，
            // 结果只有最上面一小条有颜色，其余全是灰度 —— 用户看到的正是这个。
            size_t uvOffY = oy / 2;
            size_t uvOffX = ox;                  // ox 已是 UV 样本单位
            db.data = dp + uvOffY * dr + uvOffX * 2;
            vImageScale_CbCr8(&sb, &db, NULL, kvImageNoFlags);
        }
    }
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    return YES;
}


#pragma mark - 渲染约束

// 采集回调跑在相机的关键路径上，这里只允许按平面 memcpy。
// 任何缩放（CoreImage 也好、别的也好）都不能出现在这条路径上：
// 在 mediaserverd 里用 CI 处理 420f 双平面，会把相机进程直接搞崩。
// 所以尺寸不符时不注入，只报出需要什么尺寸。

#pragma mark - 主入口

/// 流是否还在出新帧。Tweak.x 用它决定这一帧归谁画。
/// 判据是「最近 500ms 内取到过流帧」，而不是「这一帧画上没有」——
/// 后者会让缩放失败的那些帧退回 vcam，相邻帧交替，看起来就是叠加。
static BOOL sNextPaintIsStill = NO;

void S3NoteStillTarget(size_t width, size_t height) {
    sStillW = width;
    sStillH = height;
    sNextPaintIsStill = YES;
}

BOOL S3PumpStreamFrameToVCam(void) {
    static BOOL sStarted = NO;
    if (!sStarted) {
        sStarted = YES;
        [[S3StreamReceiver shared] start];
    }

    CVPixelBufferRef pb = [[S3StreamReceiver shared] copyLatestFrame];
    if (!pb) {
        static uint64_t sMiss = 0;
        if ((++sMiss % 120) == 1) {
            S3StreamReceiver *r = [S3StreamReceiver shared];
            VCamSetRuntimeStatus(@"renderStat",
                [NSString stringWithFormat:@"vcam-path no-frame polls=%llu conns=%lu decoded=%lu still=%zux%zu",
                 (unsigned long long)sMiss, (unsigned long)r.connections,
                 (unsigned long)r.frames, sStillW, sStillH]);
        }
        return NO;
    }

    size_t w = CVPixelBufferGetWidth(pb);
    size_t h = CVPixelBufferGetHeight(pb);
    sLastStreamFrameAt = CFAbsoluteTimeGetCurrent();
    VCamSubmitVideoFrame(pb);
    CVPixelBufferRelease(pb);

    static uint64_t sFed = 0;
    if ((++sFed % 30) == 1) {
        int rot = ((int)[S3Config shared].rotationDeg % 360 + 360) % 360;
        VCamSetRuntimeStatus(@"renderStat",
            [NSString stringWithFormat:@"vcam-path src=%zux%zu fed=%llu rot=%d still=%zux%zu",
             w, h, (unsigned long long)sFed, rot, sStillW, sStillH]);
    }
    return YES;
}

BOOL S3StreamHasFreshFrame(void) {
    if (sLastStreamFrameAt <= 0) return NO;
    return (CFAbsoluteTimeGetCurrent() - sLastStreamFrameAt) < 0.5;
}

/// 把目标整块刷成黑电平。必须在写图像之前做：
/// 我们的写入是居中一块，四周不刷就会留下上一个画手（vcam）的像素。
static void S3PadPlanes(CVPixelBufferRef dst) {
    if (!dst || !CVPixelBufferIsPlanar(dst)) return;
    OSType fmt = CVPixelBufferGetPixelFormatType(dst);
    uint8_t padY  = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) ? 16 : 0;
    uint8_t padUV = 128;
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) return;
    size_t planes = CVPixelBufferGetPlaneCount(dst);
    for (size_t p = 0; p < planes && p < 2; p++) {
        uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, p);
        size_t rows = CVPixelBufferGetHeightOfPlane(dst, p);
        size_t rb   = CVPixelBufferGetBytesPerRowOfPlane(dst, p);
        if (!base || rows == 0 || rb == 0) continue;
        memset(base, (p == 0) ? padY : padUV, rows * rb);
    }
    CVPixelBufferUnlockBaseAddress(dst, 0);
}

BOOL S3ApplyRemoteVideoIfNeeded(CVPixelBufferRef pb) {
    if (!pb) return NO;

    size_t tw = CVPixelBufferGetWidth(pb);
    size_t th = CVPixelBufferGetHeight(pb);
    if (tw < 2 || th < 2) return NO;

    // ── 0. TCP:5000 的 H.264 流：本地视频和 OBS 共用这条管子。
    //     解码走 VTDecompressionSession（进程内本地调用），不是 AVAssetReader。
    // 幂等：ctor 已经起过的话直接返回
    static BOOL sStreamStarted = NO;
    if (!sStreamStarted) {
        sStreamStarted = YES;
        [[S3StreamReceiver shared] start];
    }

    CVPixelBufferRef streamPB = [[S3StreamReceiver shared] copyLatestFrame];
    if (streamPB) {
        sLastStreamFrameAt = CFAbsoluteTimeGetCurrent();
        // 尺寸与像素格式都必须完全一致才允许直拷
        BOOL compatible = (CVPixelBufferGetWidth(streamPB) == tw &&
                           CVPixelBufferGetHeight(streamPB) == th &&
                           CVPixelBufferGetPixelFormatType(streamPB) ==
                           CVPixelBufferGetPixelFormatType(pb));

        // 返回值必须反映「这一帧到底画上去了没有」。
        // 之前只要拿到流帧就 return YES，于是 Tweak.x 那边会跳过 vcam 的替换 ——
        // 结果缩放失败时两边都没画，画面是原相机，而且没有任何提示。
        BOOL painted = NO;
        if (compatible) {
            // 尺寸和像素格式都一致，按平面直拷，零换算
            painted = S3CopyPlanesIfCompatible(streamPB, pb);
            if (painted) sBlitCopy++; else sBlitSkip++;
        } else if (CVPixelBufferIsPlanar(streamPB)) {
            // 尺寸不符、或目标是打包格式：交给 S3Blit 做「旋转 + 等比缩放 + 居中」。
            //
            // 它先把整块目标刷成黑电平再写图像，所以不会留下上一步画的像素；
            // 双平面 420f 和打包 yuvs 两种目标都覆盖 —— 后摄采集 buffer 就是
            // yuvs，之前 `CVPixelBufferIsPlanar(dst)` 为假导致整帧被跳过，
            // 那一段时间显示的一直是原画面。
            //
            // ── 旋转只认 StreamRotation，不再自动猜 ──
            // 自动按方向判的那一版把 90 变成了 180 —— 说明「源和目标方向不同」
            // 这个假设不成立：几个 buffer 的方向关系不是靠宽高能推出来的。
            // 现在把它变成一个可以拨的绝对角度：0 就是「和预览一致」，
            // 歪了就按菜单里的「旋转画面」+90 一下，面板上的 rot= 会跟着变。
            size_t sw = CVPixelBufferGetWidth(streamPB);
            size_t sh = CVPixelBufferGetHeight(streamPB);
            // 角度由「方向类」决定，不再用固定值。
            //
            // 两组实测：
            //   dst=2304x1296（横）+ rot=270 → 拍照/录像正确
            //   dst=750x1334（竖） + rot=270 → 左旋 90、被放大
            // 合起来就是：源和目标方向不同才需要转 270，同向就不转。
            // 这条规则同时管预览、拍照、录像，不再分两套值。
            BOOL srcPortrait = sh > sw;
            BOOL dstPortrait = th > tw;
            int rot = (srcPortrait == dstPortrait) ? 0 : 270;
            sNextPaintIsStill = NO;

            sLastSrcW = sw;
            sLastSrcH = sh;
            sLastRot = rot;

            OSType dstFmt = CVPixelBufferGetPixelFormatType(pb);
            uint8_t padY  = (dstFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) ? 16 : 0;
            uint8_t padUV = 128;

            // 目标很大（still 拍照缓冲 12MP 那种）就用铺满裁切：
            // 1080 宽的流「装进」12MP 只占一小块，四周全黑——用户看到的就是
            // 「拍照时缩小很多」。预览/录像的目标尺寸和流接近，装进去正好，
            // 所以那边仍然用 fit，不放大也不裁。
            BOOL bigDst = (tw * th) > (4u * 1024u * 1024u);
            CFAbsoluteTime blitStart = CFAbsoluteTimeGetCurrent();
            painted = (bigDst ? S3BlitFrameFill(streamPB, pb, rot, padY, padUV)
                              : S3BlitFrame(streamPB, pb, rot, padY, padUV)) ? YES : NO;
            sBlitMsSum += (CFAbsoluteTimeGetCurrent() - blitStart) * 1000.0;
            sBlitMsCount++;
            if (sBlitMsCount % 30 == 0) {
                sBlitMsAvg = sBlitMsSum / (double)sBlitMsCount;
            }
            if (painted) sBlitScale++; else sBlitSkip++;
        } else {
            sBlitSkip++;
        }
        CVPixelBufferRelease(streamPB);

        // 一次写全。
        // 之前这里写两次 renderStat：先写 in=/src=/rot=，紧接着被
        // applied=... 第二次覆盖 —— 面板上永远看不到实际角度和尺寸，
        // 调旋转等于瞎调。现在只写一次，几何和计数在同一行里。
        static NSUInteger sReportTick = 0;
        if ((++sReportTick % 30) == 1) {
            VCamSetRuntimeStatus(@"renderStat",
                [NSString stringWithFormat:
                 @"dst=%zux%zu src=%zux%zu rot=%d applied=%llu copy=%llu scale=%llu skip=%llu bf=%llu fail[planar=%llu planes=%llu size=%llu locksrc=%llu lockdst=%llu alloc=%llu] ms=%.1f",
                 tw, th, sLastSrcW, sLastSrcH, sLastRot,
                 (unsigned long long)sApplied, (unsigned long long)sBlitCopy,
                 (unsigned long long)sBlitScale, (unsigned long long)sBlitSkip,
                 (unsigned long long)sBlitFail,
                 (unsigned long long)sFailWhy[0], (unsigned long long)sFailWhy[1],
                 (unsigned long long)sFailWhy[2], (unsigned long long)sFailWhy[3],
                 (unsigned long long)sFailWhy[4], (unsigned long long)sFailWhy[5], sBlitMsAvg]);
        }

        if (!painted) return NO;      // 没画上就让调用方回退到 vcam 自己的替换
        sApplied++;
        if ((sApplied % 90) == 1 && sFailWhy[0] > 0) {
            VCamSetRuntimeStatus(@"renderFmt",
                [NSString stringWithFormat:@"src=%c%c%c%c %zux%zu  dst=%c%c%c%c %zux%zu",
                 (char)(sFailSrcFmt >> 24), (char)(sFailSrcFmt >> 16),
                 (char)(sFailSrcFmt >> 8), (char)sFailSrcFmt, sFailSrcW, sFailSrcH,
                 (char)(sFailDstFmt >> 24), (char)(sFailDstFmt >> 16),
                 (char)(sFailDstFmt >> 8), (char)sFailDstFmt, sFailDstW, sFailDstH]);
        }
        if ((sApplied % 90) == 1) {
            S3StreamReceiver *r = [S3StreamReceiver shared];
            VCamSetRuntimeStatus(@"remoteVideo",
                [NSString stringWithFormat:@"src=stream frames=%lu still=%zux%zu %@",
                 (unsigned long)r.frames, sStillW, sStillH, r.diagnostic]);
        }
        return YES;
    } else {
        // 没有流帧：清掉拍照标记，免得它留到下一帧预览上把角度带歪。
        sNextPaintIsStill = NO;
        // 没有流帧也要报数。否则面板上「注入计数：未调用」分不清是
        // 流没起来、还是这个函数根本没被调用 —— 上一轮就卡在这个歧义上：
        // 视频流已经 dec=953 err=0，注入计数却还是「未调用」。
        static uint64_t sNoFrame = 0;
        if ((++sNoFrame % 120) == 1) {
            S3StreamReceiver *r = [S3StreamReceiver shared];
            VCamSetRuntimeStatus(@"renderStat",
                [NSString stringWithFormat:@"no-frame polls=%llu conns=%lu decoded=%lu",
                 (unsigned long long)sNoFrame,
                 (unsigned long)r.connections, (unsigned long)r.frames]);
        }
    }

    // 没有流帧就什么都不画 —— 不再回落到 CoreImage。
    //
    // 下面那条 JPEG 序列 / MJPEG 的回落路径最后都走
    // `[CIContext render:toCVPixelBuffer:]`，而它在 mediaserverd 里处理 420f
    // 会直接把相机进程打死（视频缩放上实测过三次）。整条路径已经停用，
    // 保留代码只为记录，不参与编译。
    //
    // 现在的语义只有两种：流帧覆盖整块画面，或者这一帧原样不动。
    return NO;

#if 0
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
#endif
}

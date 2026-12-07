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




/// 最近邻缩放：不做插值，直接按比例取源像素。
/// vImageScale_Planar8 是高质量重采样，后摄 1440x1080 输出要几毫秒到十几毫秒，
/// 在 30fps 的采集回调里就是掉帧的来源。而下游是刷脸检测，
/// 它看的是颜色和整体亮度响应，不是纹理细节 —— 锯齿对它没有影响。
/// 同一个目标尺寸下，这条路径比 vImage 快三到五倍。
static void S3ScaleNearestPlane(const vImage_Buffer *src, vImage_Buffer *dst) {
    if (!src || !dst || !src->data || !dst->data) return;
    if (dst->width < 1 || dst->height < 1 || src->width < 1 || src->height < 1) return;

    size_t dw = dst->width, dh = dst->height;
    size_t *colMap = malloc(sizeof(size_t) * dw);
    if (!colMap) return;
    for (size_t x = 0; x < dw; x++) {
        colMap[x] = (x * src->width) / dw;
    }

    const uint8_t *sbase = (const uint8_t *)src->data;
    uint8_t *dbase = (uint8_t *)dst->data;
    for (size_t y = 0; y < dh; y++) {
        size_t sy = (y * src->height) / dh;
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

    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) { sFailWhy[3]++; return NO; }
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        sFailWhy[4]++;
        return NO;
    }

    uint8_t *dy0 = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 0);
    size_t dr0 = CVPixelBufferGetBytesPerRowOfPlane(dst, 0);

    // 先按目标把 Y 平面填黑，等比缩放只覆盖中间那块
    if (dy0) memset(dy0, 0, dr0 * dh);
    for (int p = 1; p < 2; p++) {
        uint8_t *dp = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, p);
        size_t dr = CVPixelBufferGetBytesPerRowOfPlane(dst, p);
        size_t dhh = CVPixelBufferGetHeightOfPlane(dst, p);
        if (dp) memset(dp, 128, dr * dhh);      // UV 平面中性值
    }

    // 等比：取较小的缩放比，保证整幅都在画面内
    size_t ew = (rot == 90 || rot == 270) ? sh : sw;
    size_t eh = (rot == 90 || rot == 270) ? sw : sh;
    double sx = (double)dw / (double)ew;
    double sy = (double)dh / (double)eh;
    double scale = (sx < sy) ? sx : sy;
    size_t outW = (size_t)(ew * scale);
    size_t outH = (size_t)(eh * scale);
    if (outW > dw) outW = dw;
    if (outH > dh) outH = dh;

    if (outW >= 2 && outH >= 2) {

    size_t offX = (dw - outW) / 2;
    size_t offY = (dh - outH) / 2;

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
                vImageRotate90_CbCr8(&sb, &rb, (uint8_t)(rot / 90), 0, kvImageNoFlags);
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
            S3ScaleNearestPlane(&sb, &db);
        } else {
            // UV 平面是交错的 CbCr，每个样本 2 字节。
            // 用 Planar8 缩它等于把 Cb 和 Cr 当成两张独立灰度图分别缩，
            // 色彩信息被打散，画面就只剩亮度 —— 这就是变黑白的原因。
            // CbCr8 按 2 字节样本处理，色度才不会丢。
            db.data = dp + oy * dr + ox * 2;
            vImageScale_CbCr8(&sb, &db, NULL, kvImageNoFlags);
        }
    }
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    return YES;
}


/// 目标 buffer 是打包格式（yuvs / 422 交错）时的通路。
/// 后摄采集就是这个格式，它不是双平面，不能按 Y/UV 平面处理。
/// 走一趟 RGB：420f → BGRA → 旋转 → 缩放 → yuvs。
/// 比平面路径贵，但总比整帧丢掉强（丢掉就是一帧真实画面混进来）。
static uint8_t *sPackedA = NULL;   static size_t sPackedACap = 0;
static uint8_t *sPackedB = NULL;   static size_t sPackedBCap = 0;

static BOOL S3BlitToPacked(CVPixelBufferRef src, CVPixelBufferRef dst, int rot) {
    if (!src || !dst) return NO;
    if (CVPixelBufferIsPlanar(dst)) return NO;
    if (!CVPixelBufferIsPlanar(src)) return NO;

    size_t sw = CVPixelBufferGetWidth(src),  sh = CVPixelBufferGetHeight(src);
    size_t dw = CVPixelBufferGetWidth(dst),  dh = CVPixelBufferGetHeight(dst);
    if (sw < 2 || sh < 2 || dw < 2 || dh < 2) return NO;

    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;

    size_t srcARGBBytes = sw * sh * 4;
    if (srcARGBBytes > sPackedACap) {
        uint8_t *nb = realloc(sPackedA, srcARGBBytes);
        if (!nb) { CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly); return NO; }
        sPackedA = nb; sPackedACap = srcARGBBytes;
    }
    size_t dstARGBBytes = dw * dh * 4;
    if (dstARGBBytes > sPackedBCap) {
        uint8_t *nb = realloc(sPackedB, dstARGBBytes);
        if (!nb) { CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly); return NO; }
        sPackedB = nb; sPackedBCap = dstARGBBytes;
    }

    const vImage_Buffer yb = {
        .data = CVPixelBufferGetBaseAddressOfPlane(src, 0),
        .height = sh, .width = sw,
        .rowBytes = CVPixelBufferGetBytesPerRowOfPlane(src, 0)
    };
    const vImage_Buffer cbcr = {
        .data = CVPixelBufferGetBaseAddressOfPlane(src, 1),
        .height = sh / 2, .width = sw / 2,
        .rowBytes = CVPixelBufferGetBytesPerRowOfPlane(src, 1)
    };

    vImage_Buffer a = { .data = sPackedA, .height = sh, .width = sw, .rowBytes = sw * 4 };
    vImage_Error e = vImageConvert_420YpCbCr8BiPlanarToARGB8888(
        &yb, &cbcr, &a, NULL, 0, kCVImageBufferYCbCrMatrix_ITU_R_601_4,
        kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVImageBufferTransferFunction_ITU_R_709_2, kvImageNoFlags);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    if (e != kvImageNoError) return NO;

    // 旋转（仍是 BGRA），旋转后宽高互换
    vImage_Buffer rotbuf = a;
    if (rot == 90 || rot == 270 || rot == 180) {
        size_t rw = (rot == 180) ? sw : sh;
        size_t rh = (rot == 180) ? sh : sw;
        size_t need = rw * rh * 4;
        if (need > sPackedBCap) {
            uint8_t *nb = realloc(sPackedB, need);
            if (!nb) return NO;
            sPackedB = nb; sPackedBCap = need;
        }
        vImage_Buffer r = { .data = sPackedB, .height = rh, .width = rw, .rowBytes = rw * 4 };
        vImageRotate90_ARGB8888(&a, &r, (uint8_t)(rot / 90), NULL, kvImageNoFlags);
        rotbuf = r;
    }

    // 等比缩放到目标尺寸，居中，四周留黑
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) return NO;

    uint8_t *d0 = (uint8_t *)CVPixelBufferGetBaseAddress(dst);
    size_t dr = CVPixelBufferGetBytesPerRow(dst);
    if (d0) memset(d0, 0x80, dr * dh);      // yuvs 全 0x80 是灰色

    double scx = (double)dw / (double)rotbuf.width;
    double scy = (double)dh / (double)rotbuf.height;
    double sc = (scx < scy) ? scx : scy;
    size_t ow = (size_t)(rotbuf.width * sc), oh = (size_t)(rotbuf.height * sc);
    if (ow > dw) ow = dw;
    if (oh > dh) oh = dh;

    if (ow >= 2 && oh >= 2) {
        size_t maxW = CVPixelBufferGetWidth(dst), maxH = CVPixelBufferGetHeight(dst);
        size_t ox = (maxW - ow) / 2, oy = (maxH - oh) / 2;
        if (ox + ow > maxW) ow = maxW - ox;
        if (oy + oh > maxH) oh = maxH - oy;
        if (ow > 1 && oh > 1 && (ow % 2) == 0) {
            vImage_Buffer ob = { .data = d0 + oy * dr + ox * 4, .height = oh, .width = ow, .rowBytes = dr };
            vImageConvert_ARGB8888To422YpCbCr8_yuvs(
                &rotbuf, &ob, kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                kCVImageBufferTransferFunction_ITU_R_709_2,
                kCVImageBufferColorPrimaries_ITU_R_709_2, kvImageNoFlags);
        }
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    return YES;
}

#pragma mark - 渲染约束

// 采集回调跑在相机的关键路径上，这里只允许按平面 memcpy。
// 任何缩放（CoreImage 也好、别的也好）都不能出现在这条路径上：
// 在 mediaserverd 里用 CI 处理 420f 双平面，会把相机进程直接搞崩。
// 所以尺寸不符时不注入，只报出需要什么尺寸。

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
        [[S3StreamReceiver shared] start];
    }

    CVPixelBufferRef streamPB = [[S3StreamReceiver shared] copyLatestFrame];
    if (streamPB) {
        // 尺寸与像素格式都必须完全一致才允许直拷
        BOOL compatible = (CVPixelBufferGetWidth(streamPB) == tw &&
                           CVPixelBufferGetHeight(streamPB) == th &&
                           CVPixelBufferGetPixelFormatType(streamPB) ==
                           CVPixelBufferGetPixelFormatType(pb));

        if (compatible) {
            // PC 端已缩放到采集尺寸：CPU 直拷，零 GPU，也不碰 CoreImage
            S3CopyPlanesIfCompatible(streamPB, pb);
            sBlitCopy++;
        } else if (!CVPixelBufferIsPlanar(pb)) {
            // 目标是打包格式（后摄的 yuvs），平面通路处理不了
            if (S3BlitToPacked(streamPB, pb, (int)[S3Config shared].rotationDeg)) {
                sBlitScale++;
            } else {
                sBlitSkip++;
            }
        } else {
            // 尺寸不符：用 vImage 在 CPU 上等比缩放，不碰 GPU。
            if (S3ScalePlanes(streamPB, pb, (int)[S3Config shared].rotationDeg)) {
                sBlitScale++;
            } else {
                sBlitSkip++;
            }
        }
        CVPixelBufferRelease(streamPB);
        sApplied++;
        if ((sApplied % 30) == 1) {
            VCamSetRuntimeStatus(@"renderStat",
                [NSString stringWithFormat:
                 @"applied=%llu copy=%llu scale=%llu skip=%llu bf=%llu fail[planar=%llu planes=%llu size=%llu locksrc=%llu lockdst=%llu alloc=%llu]",
                 (unsigned long long)sApplied, (unsigned long long)sBlitCopy,
                 (unsigned long long)sBlitScale, (unsigned long long)sBlitSkip,
                 (unsigned long long)sBlitFail,
                 (unsigned long long)sFailWhy[0], (unsigned long long)sFailWhy[1],
                 (unsigned long long)sFailWhy[2], (unsigned long long)sFailWhy[3],
                 (unsigned long long)sFailWhy[4], (unsigned long long)sFailWhy[5]]);
            if (sFailWhy[0] > 0) {
                VCamSetRuntimeStatus(@"renderFmt",
                    [NSString stringWithFormat:@"src=%c%c%c%c %zux%zu  dst=%c%c%c%c %zux%zu",
                     (char)(sFailSrcFmt >> 24), (char)(sFailSrcFmt >> 16),
                     (char)(sFailSrcFmt >> 8), (char)sFailSrcFmt, sFailSrcW, sFailSrcH,
                     (char)(sFailDstFmt >> 24), (char)(sFailDstFmt >> 16),
                     (char)(sFailDstFmt >> 8), (char)sFailDstFmt, sFailDstW, sFailDstH]);
            }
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

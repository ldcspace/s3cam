/*
 * 420f / 420v 的 Y 每像素 1 字节。每个 2×2 Y 块共享一对交错的 Cb、Cr，
 * 所以 UV 平面高度为 Y 的一半，每行是 W/2 个样本对、每对 2 字节；有效
 * 行宽约为 W 字节，和 Y 行相近。实际 stride 还可能含对齐字节。
 *
 * yuvs 是单平面 4:2:2，字节顺序为 Y0 U Y1 V。每点有自己的 Y，相邻的
 * 两个 Y 共享一对 U/V，因此一个宏像素用 4 字节表示两个亮度像素。
 *
 * 每次先填满目标的每一行（包括 stride 尾部），再覆写图像。否则居中边框、
 * 未覆盖的色度样本和对齐字节仍可能带有上一帧的值，造成残影。源、目标
 * 不得共享像素存储；填充会先清掉目标旧数据。搬运原始码值，不转换量程。
 *
 * 逐像素核对顺时针旋转：源图 4×2，首行为 [1,2,3,4]，次行为 [5,6,7,8]。
 * 各行按输出顺序列出；坐标为每个输出像素反查的源坐标（x,y）：
 *   0°: (0..3,0), (0..3,1)                       -> [1,2,3,4] [5,6,7,8]
 *  90°: (0,1)(0,0); (1,1)(1,0); (2,1)(2,0); (3,1)(3,0) -> [5,1] [6,2] [7,3] [8,4]
 * 180°: (3..0,1), (3..0,0)                       -> [8,7,6,5] [4,3,2,1]
 * 270°: (3,0)(3,1); (2,0)(2,1); (1,0)(1,1); (0,0)(0,1) -> [4,8] [3,7] [2,6] [1,5]
 */

#import "S3Blit.h"
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint8_t *data;
    size_t width, height, stride;   // width 为一行中可访问的完整样本数
} S3Plane;

typedef struct {
    S3Plane y, uv;
    size_t yStep, uvStep, cbByte, crByte, uvRowPeriod;
} S3Target;

typedef struct {
    size_t ew, eh, w, h;
    __int128 offX, offY;
    size_t left, top, right, bottom; // 裁剪后的目标绝对坐标（右、下边界不含）
    bool swap, flipU, flipV;
} S3Geometry;

static size_t S3Min(size_t a, size_t b) { return a < b ? a : b; }
static size_t S3CeilHalf(size_t x) { return x / 2 + x % 2; }

static bool S3Is420(OSType format) {
    return format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
           format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
}

static S3Plane S3GetPlane(CVPixelBufferRef pb, size_t plane, size_t sampleBytes) {
    uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pb, plane);
    size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane);
    size_t width = S3Min(CVPixelBufferGetWidthOfPlane(pb, plane), stride / sampleBytes);
    size_t height = base ? CVPixelBufferGetHeightOfPlane(pb, plane) : 0;
    return (S3Plane){base, width, height, stride};
}

static void S3PadPlane(S3Plane p, uint8_t value) {
    if (p.stride == 0) return;
    for (size_t j = 0; j < p.height; ++j) {
        memset(p.data + j * p.stride, value, p.stride);
    }
}

static void S3PadPacked(S3Plane p, uint8_t y, uint8_t uv) {
    if (p.height == 0 || p.stride == 0) return;
    size_t i = 0;
    for (; i < p.stride / 2; ++i) {
        p.data[2 * i] = y;
        p.data[2 * i + 1] = uv;
    }
    if (p.stride % 2) p.data[2 * i] = y;
    for (size_t j = 1; j < p.height; ++j) {
        memcpy(p.data + j * p.stride, p.data, p.stride);
    }
}

static bool S3GetGeometry(size_t sw, size_t sh, size_t dw, size_t dh,
                          int rotation, bool fill, S3Geometry *geometry) {
    S3Geometry f;
    f.swap = rotation == 90 || rotation == 270;
    f.flipU = rotation == 90 || rotation == 180;
    f.flipV = rotation == 180 || rotation == 270;
    f.ew = f.swap ? sh : sw;
    f.eh = f.swap ? sw : sh;

    // 用整数分数比较缩放比；fit 沿用向下取整，fill 四舍五入。
    __uint128_t w, h;
    if (!fill && f.ew <= dw && f.eh <= dh) {
        w = f.ew;
        h = f.eh;
    } else {
        __uint128_t byW = (__uint128_t)dw * f.eh;
        __uint128_t byH = (__uint128_t)dh * f.ew;
        if (fill ? byW >= byH : byW <= byH) {
            w = dw;
            h = (byW + (fill ? f.ew / 2 : 0)) / f.ew;
        } else {
            w = (byH + (fill ? f.eh / 2 : 0)) / f.eh;
            h = dh;
        }
    }
    if (w > SIZE_MAX || h > SIZE_MAX) return false;
    f.w = (size_t)w;
    f.h = (size_t)h;

    // 先用有符号坐标居中，再裁到目标内；奇数差按 C 整数除法向零取整。
    f.offX = ((__int128)dw - f.w) / 2;
    f.offY = ((__int128)dh - f.h) / 2;
    f.left = f.offX > 0 ? (size_t)f.offX : 0;
    f.top = f.offY > 0 ? (size_t)f.offY : 0;
    __int128 right = f.offX + f.w, bottom = f.offY + f.h;
    f.right = right < dw ? (size_t)right : dw;
    f.bottom = bottom < dh ? (size_t)bottom : dh;
    *geometry = f;
    return true;
}

static size_t S3Nearest(size_t i, size_t sourceLength, size_t destLength, bool flip) {
    // 按像素中心做最近邻；精确落在两个中心之间时，选旋转后下标较小的点。
    size_t n = sourceLength == destLength ? i :
        (size_t)(((__uint128_t)i * sourceLength + (sourceLength - 1) / 2) / destLength);
    return flip ? sourceLength - 1 - n : n;
}

static void S3WriteTile(S3Plane sy, S3Plane suv, S3Target d, S3Geometry f,
                        size_t begin, size_t end, const uint32_t *map,
                        const size_t *tile) {
    size_t yEnd = S3Min(f.bottom, d.y.height);
    size_t yXEnd = S3Min(end, d.y.width);
    if (begin < yXEnd) {
        for (size_t y = f.top; y < yEnd; ++y) {
            size_t v = S3Nearest((size_t)((__int128)y - f.offY), f.eh, f.h, f.flipV);
            uint8_t *row = d.y.data + y * d.y.stride;
            for (size_t x = begin; x < yXEnd; ++x) {
                size_t u = map ? map[x - begin] : tile[x - begin];
                size_t sx = f.swap ? v : u, ry = f.swap ? u : v;
                if (sx < sy.width && ry < sy.height) {
                    row[x * d.yStep] = sy.data[ry * sy.stride + sx];
                }
            }
        }
    }

    // 只按目标绝对坐标的偶数 x 锚点写完整 CbCr 对，不能以奇数居中偏移
    // 重置色度网格。420 还要求偶数 y。共享色度对以锚点判断是否被覆盖；
    // 同组中不在图像内的 Y 仍保持 padY。
    // yuvs 近似：旋转 90/270 后源 2×2 块可能不对齐，整个输出宏像素取
    // 其左侧 Y 的反向映射 (sx,ry)，共享 srcUV[ry/2][sx/2] 的 Cb 和 Cr。
    size_t cx0 = S3CeilHalf(begin), cx1 = S3Min(S3CeilHalf(end), d.uv.width);
    if (cx0 >= cx1) return;
    size_t period = d.uvRowPeriod;
    size_t cy0 = period == 2 ? S3CeilHalf(f.top) : f.top;
    size_t cy1 = S3Min(period == 2 ? S3CeilHalf(f.bottom) : f.bottom, d.uv.height);
    for (size_t cy = cy0; cy < cy1; ++cy) {
        size_t v = S3Nearest((size_t)((__int128)cy * period - f.offY), f.eh, f.h, f.flipV);
        uint8_t *row = d.uv.data + cy * d.uv.stride;
        for (size_t cx = cx0; cx < cx1; ++cx) {
            size_t i = 2 * cx - begin;
            size_t u = map ? map[i] : tile[i];
            size_t sx = (f.swap ? v : u) / 2, ry = (f.swap ? u : v) / 2;
            if (sx < suv.width && ry < suv.height) {
                const uint8_t *pair = suv.data + ry * suv.stride + 2 * sx;
                uint8_t cb = pair[0], cr = pair[1];
                size_t offset = cx * d.uvStep;
                row[offset + d.cbByte] = cb;
                row[offset + d.crByte] = cr;
            }
        }
    }
}

static bool S3BlitFrameImpl(CVPixelBufferRef src, CVPixelBufferRef dst,
                            int rotationDeg, uint8_t padY, uint8_t padUV, bool fill) {
    if (!src || !dst) return false;
    if (rotationDeg != 0 && rotationDeg != 90 && rotationDeg != 180 && rotationDeg != 270) {
        return false; // 调用方违反角度前置条件
    }
    OSType dstFormat = CVPixelBufferGetPixelFormatType(dst);
    bool dst420 = S3Is420(dstFormat);
    if (!S3Is420(CVPixelBufferGetPixelFormatType(src)) || CVPixelBufferGetPlaneCount(src) != 2 ||
        (dst420 ? CVPixelBufferGetPlaneCount(dst) != 2
                : (dstFormat != kCVPixelFormatType_422YpCbCr8_yuvs || CVPixelBufferIsPlanar(dst)))) {
        return false;
    }
    size_t sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src);
    size_t dw = CVPixelBufferGetWidth(dst), dh = CVPixelBufferGetHeight(dst);
    if (sw < 2 || sh < 2 || dw < 2 || dh < 2) return false;
    S3Geometry f;
    if (!S3GetGeometry(sw, sh, dw, dh, rotationDeg, fill, &f)) return false;

    CVPixelBufferLockFlags readOnly = kCVPixelBufferLock_ReadOnly;
    if (CVPixelBufferLockBaseAddress(src, readOnly) != kCVReturnSuccess) return false;
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(src, readOnly);
        return false;
    }

    S3Target d;
    if (dst420) {
        d = (S3Target){S3GetPlane(dst, 0, 1), S3GetPlane(dst, 1, 2), 1, 2, 0, 1, 2};
        S3PadPlane(d.y, padY);
        S3PadPlane(d.uv, padUV);
    } else {
        uint8_t *base = CVPixelBufferGetBaseAddress(dst);
        size_t stride = CVPixelBufferGetBytesPerRow(dst);
        size_t height = base ? dh : 0;
        size_t bytes = dw <= stride / 2 ? 2 * dw : stride; // min(2*dw, stride)，不溢出
        d = (S3Target){ {base, S3CeilHalf(bytes), height, stride},
                        {base, bytes / 4, height, stride}, 2, 4, 1, 3, 1 };
        S3PadPacked(d.y, padY, padUV);
    }

    // fit 的短边可能向下取整为 0；没有可采样像素时保留整块 pad。
    if (f.left < f.right && f.top < f.bottom) {
        S3Plane sy = S3GetPlane(src, 0, 1), suv = S3GetPlane(src, 1, 2);
        enum { tileWidth = 256 };
        size_t width = f.right - f.left; // 只映射可见列，不分配被裁掉的列
        uint32_t *columns = NULL;
        if (width > tileWidth && f.ew - 1 <= UINT32_MAX && width <= SIZE_MAX / sizeof(*columns)) {
            columns = malloc(width * sizeof(*columns));
        }
        // 分配失败时改用栈上的分块列映射，不增加 API 的失败条件。
        size_t tile[tileWidth];
        for (size_t begin = f.left; begin < f.right;) {
            size_t count = columns ? width : S3Min(f.right - begin, tileWidth);
            size_t x0 = (size_t)((__int128)begin - f.offX);
            for (size_t i = 0; i < count; ++i) {
                size_t u = S3Nearest(x0 + i, f.ew, f.w, f.flipU);
                if (columns) columns[i] = (uint32_t)u;
                else tile[i] = u;
            }
            size_t end = begin + count;
            S3WriteTile(sy, suv, d, f, begin, end, columns, tile);
            begin = end;
        }
        free(columns);
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, readOnly);
    return true;
}

bool S3BlitFrame(CVPixelBufferRef src, CVPixelBufferRef dst,
                 int rotationDeg, uint8_t padY, uint8_t padUV) {
    return S3BlitFrameImpl(src, dst, rotationDeg, padY, padUV, false);
}

bool S3BlitFrameFill(CVPixelBufferRef src, CVPixelBufferRef dst,
                     int rotationDeg, uint8_t padY, uint8_t padUV) {
    return S3BlitFrameImpl(src, dst, rotationDeg, padY, padUV, true);
}

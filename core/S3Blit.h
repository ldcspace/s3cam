#ifndef S3_BLIT_H
#define S3_BLIT_H

#import <CoreVideo/CoreVideo.h>
#import <stdbool.h>
#import <stdint.h>

/// 顺时针旋转 src，等比缩小或保持原尺寸，居中写入 dst。
/// 未覆盖的字节用 padY / padUV 填充；padUV 同时用于 Cb 和 Cr。
/// rotationDeg 必须是 0 / 90 / 180 / 270，且 src 和 dst 的像素存储不得重叠。
/// 满足上述前置条件时，仅在格式不支持、任一尺寸 < 2 或内存锁失败时返回 false。
bool S3BlitFrame(CVPixelBufferRef src, CVPixelBufferRef dst,
                 int rotationDeg, uint8_t padY, uint8_t padUV);

/// 等比缩放到铺满 dst：缩放比取 max(dstW/ew, dstH/eh)，允许放大。
/// 超出部分居中裁掉。仍然先整块填 pad 再写图像。
/// 角度与缓冲区前置条件同 S3BlitFrame；输出尺寸无法用 size_t 表示时返回 false。
bool S3BlitFrameFill(CVPixelBufferRef src, CVPixelBufferRef dst,
                     int rotationDeg, uint8_t padY, uint8_t padUV);

#endif

//
//  S3IPC.h — 跨进程共享内存（SpringBoard 帧缓冲采样 ⇄ App 内渲染器）
//
//  Darwin 通知太慢（几十毫秒抖动），NSUserDefaults 更慢。
//  三色样本要求 ≤5ms 的抖动，所以直接 mmap 一块 4KB 共享内存，写方单调递增 seq，
//  读方读前读后两次 seq 比对，避免读到撕裂数据。
//

#ifndef S3IPC_h
#define S3IPC_h

#import <Foundation/Foundation.h>
#include <stdint.h>

#define S3_SHM_NAME "/s3cam_light"
#define S3_SHM_MAGIC 0x53334341u   /* "S3CA" */

typedef struct {
    uint32_t magic;
    uint32_t seq;           /* 偶数=稳定，奇数=写入中 */
    uint64_t hostTime;      /* mach_absolute_time */
    float r, g, b;          /* 线性光 */
    float brightness;
    float confidence;
    uint32_t frames;        /* 采样器已跑的帧数，用于判活 */
    uint32_t pad;
} S3SharedLight;

/// 写端（SpringBoard）。返回 YES 表示就绪。
BOOL S3ShmOpenWriter(void);
void S3ShmPublish(S3SharedLight s);
void S3ShmCloseWriter(void);

/// 读端（App）。返回 YES 表示读到了一份有效样本。
BOOL S3ShmRead(S3SharedLight *out);

#endif /* S3IPC_h */

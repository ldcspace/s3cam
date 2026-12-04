//
//  S3IPC.h — 跨进程光信号（SpringBoard 采样 → mediaserverd 消费）
//
//  为什么是环形缓冲而不是单值：
//  相位对齐要在 [PTS-曝光, PTS] 这个窗口上做积分平均，需要 50~100ms 的历史。
//  单值通道只能给"最新一帧"，窗口积分就退化成取瞬时值，响应波形会失真。
//
//  mediaserverd 是守护进程，没有 CADisplayLink（那是 UI 的东西），
//  所以采样只能在 SpringBoard 做，消费端每帧 pump 一次把新增样本拉进本地环形缓冲。
//
//  无锁：单写单读，靠 writeCount 的原子推进；读端先用 count 定范围再回读条目，
//  最坏情况读到正在写的尾巴，用 magic/时间单调性过滤掉。
//

#ifndef S3IPC_h
#define S3IPC_h

#import <Foundation/Foundation.h>
#include <stdint.h>

#define S3_SHM_NAME "/s3cam_light"
#define S3_SHM_MAGIC 0x53334341u   /* "S3CA" */
#define S3_RING_CAP  64            /* 64 × 33ms ≈ 2.1s 历史，够任何相位窗口 */

// .xm 文件会被 Logos 当 C++ 编译，C 函数必须显式 extern "C"，
// 否则按 C++ 规则 mangling，链接阶段找不到 S3IPC.m 里的 C 符号。
#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint64_t hostTime;     /* mach_absolute_time */
    float r, g, b;         /* 线性光 */
    float brightness;
    float confidence;
    uint32_t pad0;
    uint32_t pad1;
} S3SharedEntry;

typedef struct {
    uint32_t magic;
    uint32_t capacity;
    uint64_t writeCount;                  /* 单调递增，读端据此判断新增 */
    S3SharedEntry entries[S3_RING_CAP];
} S3SharedRing;

/// 写端（SpringBoard）。返回 YES 表示就绪。
BOOL S3ShmOpenWriter(void);
/// 追加一条。写端只在主线程/CADisplayLink 回调里调，天然单写。
void S3ShmPublishEntry(S3SharedEntry e);
void S3ShmCloseWriter(void);

/// 读端（mediaserverd）。首次调用时 attach。
BOOL S3ShmOpenReader(void);
/// 把 writeCount 之后的新样本追加到 out，返回读取条数。
/// lastCount 是调用方的游标，函数会把它推进到当前 writeCount。
uint32_t S3ShmDrain(S3SharedEntry *out, uint32_t maxOut, uint64_t *lastCount);

#ifdef __cplusplus
}
#endif

#endif /* S3IPC_h */

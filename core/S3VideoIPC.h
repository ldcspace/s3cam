//
//  S3VideoIPC.h — 跨进程视频帧通道
//
//  为什么需要它：
//  VideoToolbox 的解码会话是通过 XPC 发给 mediaserverd 的，而我们的 tweak 就住
//  mediaserverd 里，AVAssetReader 等于把请求发给自身，init 直接返回
//  AVFoundationErrorDomain -11800。照片能通是因为它走 ImageIO，进程内软件解码。
//
//  所以视频必须在别的进程解码。SpringBoard 有完整 AVFoundation 权限，让它解，
//  再把帧投进一块共享内存，mediaserverd 侧只负责取最新一帧。
//
//  规格：640×480 上限、BGRA、单缓冲 + 版本号。640×480 BGRA 是 1.2MB，
//  拷贝一次约 0.3ms，比 720p 原帧的 3.6MB 省得多，而三色应答本身是慢变化。
//

#ifndef S3VideoIPC_h
#define S3VideoIPC_h

#import <Foundation/Foundation.h>
#include <stdint.h>

/// 内部展开目录：SpringBoard 解码后写这里，mediaserverd 读。
/// 放在 Caches 下而不是 /tmp —— /tmp 可能被系统清理，展开一次要十几秒。
FOUNDATION_EXPORT NSString *const S3FrameStoreDir;

/// 外部预置目录：PC 上用 ffmpeg 转好的序列直接放这里。
/// 设备解不了视频时靠这条路，完全不依赖设备解码能力。
FOUNDATION_EXPORT NSString *const S3ExternalFrameDir;

/// 实际生效的目录：外部有帧就优先用外部，否则用内部展开的。
FOUNDATION_EXPORT NSString *S3ActiveFrameDir(void);

#define S3_VIDEO_SHM_NAME  "/s3cam_video"
#define S3_VIDEO_SHM_MAGIC 0x53335644u          /* "S3VD" */
#define S3_VIDEO_MAX_W     640
#define S3_VIDEO_MAX_H     480
#define S3_VIDEO_MAX_BYTES (S3_VIDEO_MAX_W * S3_VIDEO_MAX_H * 4)

typedef struct {
    uint32_t magic;
    uint32_t width;
    uint32_t height;
    uint32_t bytesPerRow;
    uint32_t pixelFormat;      /* 'BGRA' */
    uint32_t writeSeq;         /* 单调递增，读端据此判断新帧 */
    uint64_t hostTime;
    uint32_t payloadSize;
    uint32_t decoderState;     /* 0=idle 1=reading 2=error */
    char     decoderNote[128]; /* 解码器状态/错误摘要，给面板显示 */
    uint8_t  pixels[S3_VIDEO_MAX_BYTES];
} S3VideoShm;

#ifdef __cplusplus
extern "C" {
#endif

/// 写端（SpringBoard）
BOOL S3VideoShmOpenWriter(void);
/// 发布一帧。像素必须是 BGRA、宽高不超过 S3_VIDEO_MAX_*。
void S3VideoShmPublishFrame(const void *bgra, uint32_t w, uint32_t h,
                            uint32_t bytesPerRow, uint64_t hostTime);
void S3VideoShmSetDecoderState(uint32_t state, NSString *note);
void S3VideoShmCloseWriter(void);

/// 读端（mediaserverd）
BOOL S3VideoShmOpenReader(void);
/// 有新帧时返回 YES，并把像素拷进 dst（容量 S3_VIDEO_MAX_BYTES）。
/// lastSeq 传入上次的 writeSeq，返回时推进到当前值。
BOOL S3VideoShmCopyLatest(void *dst, uint32_t dstCapacity,
                          uint32_t *w, uint32_t *h, uint32_t *bytesPerRow,
                          uint64_t *hostTime, uint32_t *lastSeq);
/// 读端拿解码器状态（判断对端是否在正常出帧）
uint32_t S3VideoShmDecoderState(char *noteOut, size_t noteCap);

#ifdef __cplusplus
}
#endif

#endif /* S3VideoIPC_h */

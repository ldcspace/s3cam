//
//  S3TriColor.h — 三色光照后处理（挂在 vcam 的换帧之后）
//
//  设计原则是零侵入：vcam 的 drawReplacementOntoBuffer() 已经把替换帧写进采集 buffer 了，
//  这里只在这个 buffer 上再叠一层"按屏幕光重新照亮"的后处理。
//
//  所以调用点就一行：
//
//      drawReplacementOntoBuffer(imageBuffer);          // vcam 原有
//      S3ApplyTriColorToBuffer(imageBuffer, sampleBuffer);  // 三色应答
//
//  三色关掉时整个函数立刻返回，vcam 的路径一点不受影响。
//

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

/// 对已写好替换帧的 pixel buffer 做三色光照后处理。
/// 内部处理：跨进程光信号 → 相位对齐 → ISP 联动 → 人脸 mask → 渲染回写。
void S3ApplyTriColorToBuffer(CVPixelBufferRef pb, CMSampleBufferRef sb);

/// 是否已经成功处理过至少一帧（供日志判断）
BOOL S3TriColorHasRendered(void);

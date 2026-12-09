//
//  S3RemoteVideo.h — mediaserverd 侧的远程视频帧消费端
//
//  vcam 自己的 AVAssetReader 在这个进程里 init 就返回 -11800（VideoToolbox 的解码
//  会话是 XPC 发给 mediaserverd 的，我们在它内部再申请，等于打回自己）。
//  所以视频帧改由 SpringBoard 解码，这里只负责把最新一帧画进采集 buffer。
//
//  只在 vcam 选中「视频」时接管；照片路径完全不受影响。
//

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

/// 如果当前选的是视频，用 SpringBoard 送来的帧覆盖 pb。返回 YES 表示写过。
BOOL S3ApplyRemoteVideoIfNeeded(CVPixelBufferRef pb);

/// 流是否还在出新帧（判据：最近 500ms 内取到过流帧）。
/// Tweak.x 用它决定这一帧归谁画 —— 必须和「这一帧画上没有」分开，
/// 否则缩放失败的那些帧会退回 vcam，造成相邻帧交替叠加。
BOOL S3StreamHasFreshFrame(void);

/// 记录 still 拍照目标缓冲的尺寸，供面板显示。
/// 拍照每次只来一帧，走不到「每 30 帧报一次」的通道，所以单独记。
void S3NoteStillTarget(size_t width, size_t height);

/// 取最新流帧并交给 vcam 自己的合成器（VCamSubmitVideoFrame）。
/// 有帧返回 YES。合成、旋转、缩放、偏移全部由 vcam 那一套完成，
/// 我们不再自己往采集 buffer 里画。
BOOL S3PumpStreamFrameToVCam(void);

/// 远程通道状态摘要，进日志用
NSString *S3RemoteVideoStatus(void);

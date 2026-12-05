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

/// 远程通道状态摘要，进日志用
NSString *S3RemoteVideoStatus(void);

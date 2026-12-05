//
//  S3MediaGate.h — 「当前选的是不是视频」的统一判定
//
//  踩过的坑：mediaserverd 里 VCamCopySetting(VCamMediaTypeKey) 不一定返回 "video"，
//  而 vcam 自己对这件事用的是双条件（image_utils.m:324）：
//      MediaType == "video"  或者  文件扩展名在视频集合里
//  只认 MediaType 会让整条远程通道在第一行就 return，表现为面板上
//  「远程视频通道：未启用」——连状态都没写进去。
//
//  所以这里把判定收拢成一个函数，两边（SpringBoard 解码端 / mediaserverd 消费端）
//  都调它，保证判定一致。
//

#import <Foundation/Foundation.h>

/// YES = 当前素材应走视频路径。内部同时看 MediaType 和扩展名。
BOOL S3MediaIsVideo(void);

/// 诊断用：把判定依据拼成一行，写进 runtime status 就能在面板上看到。
NSString *S3MediaDiagnostic(void);

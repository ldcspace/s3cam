//
//  S3Config.h — 运行时配置（prefs plist + Darwin 通知热重载）
//

#import <Foundation/Foundation.h>
#import "S3Types.h"
#import "S3Capability.h"

extern NSString *const S3ConfigChangedNotification;   // Darwin notification name

/// 配置路径不再是常量：roothide 下 /var/mobile/Library/Preferences 可能不可写，
/// 要退到 /var/tmp。用宏包一层，调用点写法不变。
FOUNDATION_EXPORT NSString *S3ConfigPathValue(void);
#define S3ConfigPath S3ConfigPathValue()

@interface S3Config : NSObject

@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, copy)   NSString *videoPath;
@property (nonatomic, copy)   NSString *streamURL;
@property (nonatomic, assign) BOOL loopVideo;
@property (nonatomic, assign) BOOL mirror;
@property (nonatomic, assign) CGFloat rotationDeg;       // 预览角度 0/90/180/270
@property (nonatomic, assign) CGFloat stillRotationDeg;  // 拍照角度 0/90/180/270（与预览相互独立）

@property (nonatomic, assign) BOOL triColor;         // 三色应答总开关
@property (nonatomic, assign) S3RenderParams params;

// 相位与延迟模型（毫秒）
// latencyMs     : 屏幕时钟与 PTS 时钟的系统性偏移校正量。默认 0，不要凭感觉加。
//                 PTS 已经标注了"这一帧内容对应的时刻"，相机链路自身的延迟在里面。
//                 只有实测发现整体滞后/超前固定量时才用它补。
// integrationMs : 积分窗。0 = 用 AVCaptureDevice.exposureDuration 实测值（推荐）。
@property (nonatomic, assign) double latencyMs;
@property (nonatomic, assign) double integrationMs;
@property (nonatomic, assign) double jitterPx;       // 微抖动幅度，避免“绝对静止”被运动分析抓

// 调试
@property (nonatomic, assign) BOOL verboseLog;

// 人脸检测用的图像方向（CGImagePropertyOrientation）。
// mediaserverd 里拿到的是传感器原始方向，前置竖屏通常是 6 (Right)。
// 检测不到人脸时先把这里 0~7 挨个试。
@property (nonatomic, assign) NSInteger faceOrientation;

// 加载后自动弹一次面板。默认开，方便确认菜单侧是否活着；确认后关掉即可。
@property (nonatomic, assign) BOOL autoShowMenu;

// 性能档位：-1 = 自适应（默认），0 = Lite，1 = Balanced，2 = Full
@property (nonatomic, assign) NSInteger pinnedTier;

+ (instancetype)shared;
- (void)reload;
@end

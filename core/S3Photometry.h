//
//  S3Photometry.h — 相位 / 延迟 / ISP 联动模型（三色应答的第二环）
//
//  这一环是绝大多数注入工具漏掉、而高端检测器专抓的地方。
//  真实链路是：
//
//     屏幕切色 ──0ms──▶ 人脸上出现该颜色 ──▶ 传感器积分(曝光时长) ──▶ ISP(2~3 帧)
//                                                                    │
//                                                          App 收到这一帧 PTS=T
//
//  也就是说，App 在 PTS=T 这一帧里看到的，是 T - (曝光/2 + ISP延迟) 时刻的屏幕状态。
//  如果注入帧零延迟地跟随屏幕（PTS=T 就立刻用 T 时刻的颜色），互相关峰会前移 1~3 帧，
//  检测器只要算一下相位就能判假；更别说纯静态视频根本不响应。
//
//  所以我们必须：
//    1) 按 PTS 回推，在 [T-latency-integration, T-latency] 区间上做加权平均（模拟积分）；
//    2) 把 ISP 的 AWB 漂移与曝光变化叠加进去。
//
//  第三个必须模拟的量：曝光联动。屏幕突然打红光，真实相机会自动降曝光，
//  结果是“整体变暗、但相对增益变红”。只加红不减曝光，响应幅度会明显偏大。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import "S3Types.h"

@interface S3Photometry : NSObject

+ (instancetype)shared;

/// 屏幕切换 -> 出帧 的总延迟（毫秒）。默认 45。
@property (nonatomic, assign) double latencyMs;

/// 单帧曝光积分窗口（毫秒）。默认 20。
@property (nonatomic, assign) double integrationMs;

/// 拿到某一帧应当呈现的屏幕光（已按延迟与积分窗口对齐）
- (S3LightSample)lightForPresentationTime:(CMTime)pts;

#pragma mark - ISP 状态采集

/// 由 hook / 每帧轮询喂入
- (void)noteWhiteBalanceGains:(AVCaptureWhiteBalanceGains)g;
- (void)noteExposureDuration:(CMTime)duration ISO:(float)iso;
- (void)noteExposureTargetBias:(float)bias;

/// 把某个 AVCaptureDevice 的当前 ISP 状态拉一次（App 侧用，每帧调用成本很低）
- (void)sampleDeviceState:(AVCaptureDevice *)device;

/// mediaserverd 侧用：从 CMSampleBuffer 的 attachments 提取到的 ISP 值喂进来
- (void)noteMetadataISO:(float)iso
               duration:(float)durationMs
                   awbR:(float)awbR
                   awbB:(float)awbB
                 didHit:(BOOL)didHit;

/// 重新标定基准（切换镜头 / 重新开流时调）
- (void)resetBaseline;

/// AWB 相对基准的漂移比，钳在 [0.6, 1.7]
- (void)awbShiftR:(float *)r g:(float *)g b:(float *)b;

/// 曝光相对基准的比值 = (ISO/ISOref) × (dur/durref)，钳在 [0.2, 5.0]
- (float)exposureRatio;

/// 以 EV 表示
- (float)exposureEV;

/// 完整快照，便于日志
- (S3ISPState)ispState;

@end

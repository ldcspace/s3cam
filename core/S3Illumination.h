//
//  S3Illumination.h — 光照应答合成器（按性能档位装配）
//

#import <Foundation/Foundation.h>
#import <CoreImage/CoreImage.h>
#import "S3Types.h"
#import "S3Capability.h"

@interface S3Illumination : NSObject

+ (instancetype)shared;

/// 共享 CIContext（关闭色彩管理，保证数值可控）
- (CIContext *)context;

/// 合成一帧
/// @param src      源帧（BGRA / sRGB 编码值，已做过几何变换）
/// @param light    该帧应对应的屏幕光（已做过相位对齐）
/// @param faceBox  归一化人脸框（Vision 坐标，原点左下）；CGRectNull 表示无脸
/// @param params   渲染参数（保留用户覆盖值）
/// @param profile  档位行为矩阵（决定哪些 pass 真的跑）
/// @param maskID   外部递增序号；不变则复用上次的 mask（人脸 mask 变化远慢于光色）
- (CIImage *)render:(CIImage *)src
              light:(S3LightSample)light
            faceBox:(CGRect)faceBox
             params:(S3RenderParams)params
            profile:(S3TierProfile)profile
                awbR:(float)awbR awbG:(float)awbG awbB:(float)awbB
           exposure:(float)exposure
             maskID:(NSUInteger)maskID
             jitter:(CGPoint)jitter;

/// 丢弃 mask 缓存（切换镜头、重新开流时调）
- (void)invalidateCaches;

@end

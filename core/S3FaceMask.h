//
//  S3FaceMask.h — 人脸框追踪（每 N 帧检测一次 + EMA 平滑）
//

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/CGImageProperties.h>

@interface S3FaceMask : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) BOOL enabled;

/// 归一化人脸框（Vision 坐标系：原点左下，0..1）。无脸时返回 CGRectNull。
@property (nonatomic, assign, readonly) CGRect faceBox;
@property (nonatomic, assign, readonly) BOOL hasFace;

/// 每次需要人脸位置时调用；内部按 _stride 控制检测频率
- (CGRect)updateWithPixelBuffer:(CVPixelBufferRef)pb
                    orientation:(CGImagePropertyOrientation)orientation;

/// 重置（切换镜头/开始新会话）
- (void)reset;

@end

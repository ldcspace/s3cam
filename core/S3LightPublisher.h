//
//  S3LightPublisher.h — SpringBoard 侧：把采样结果写进共享内存
//
//  采样（S3ScreenProbe）和发布分开，是因为 vcam 的菜单已经有自己的 CADisplayLink
//  节奏，多一条发布链接在上面最省事，也不会和它的动画打架。
//

#import <Foundation/Foundation.h>

@interface S3LightPublisher : NSObject
+ (instancetype)shared;
- (void)start;
- (void)stop;
@property (nonatomic, readonly) uint64_t publishedCount;
@end

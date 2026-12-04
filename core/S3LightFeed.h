//
//  S3LightFeed.h — mediaserverd 侧的光信号消费者
//
//  这里的角色跟 S3ScreenProbe 正好互补：
//    S3ScreenProbe  跑在 SpringBoard，负责采样，写共享内存
//    S3LightFeed    跑在 mediaserverd，读共享内存，维护本地历史，供相位对齐
//
//  mediaserverd 是守护进程，没有 CADisplayLink，也没有 UIWindow 树可遍历，
//  所以它自己不采样，只是每帧 pump 一次把 SpringBoard 的新样本拉进来。
//

#import <Foundation/Foundation.h>
#import "S3Types.h"

typedef NS_ENUM(NSInteger, S3FeedStatus) {
    S3FeedStatusNoShm   = 0,   // 共享内存打不开（沙盒/权限）
    S3FeedStatusWaiting = 1,   // 打开了但一条数据都没有（SpringBoard 侧没跑）
    S3FeedStatusLive    = 2,   // 正常
    S3FeedStatusStale   = 3,   // 曾经有，超过 600ms 没更新
};

@interface S3LightFeed : NSObject

+ (instancetype)shared;

/// 每帧调用。把共享内存里的新样本追加进本地环形缓冲。
- (void)pump;

- (S3LightSample)current;

/// 时间窗加权平均（曝光积分）。t0/t1 为 host clock。
- (S3LightSample)averageFrom:(uint64_t)t0 to:(uint64_t)t1;

@property (nonatomic, readonly) S3FeedStatus status;
@property (nonatomic, readonly) uint64_t sampleCount;
@property (nonatomic, readonly) uint64_t lastSampleTime;

@end

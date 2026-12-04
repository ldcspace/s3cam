//
//  S3MenuTweak.xm — SpringBoard 侧
//
//  这个进程干三件事：
//    1) 采样屏幕光（S3ScreenProbe：图层树按面积×alpha 积分）
//    2) 把样本写进共享内存环形缓冲，供 mediaserverd 的采集侧消费
//    3) 提供三指双击面板
//
//  为什么采样必须在 SpringBoard：
//  mediaserverd 是无 UI 守护进程，没有 UIWindow 树可以遍历，也没有 CADisplayLink。
//  屏幕这块"面光源"此刻打什么颜色，只有 UI 进程知道。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

#import "core/S3Config.h"
#import "core/S3Capability.h"
#import "core/S3ScreenProbe.h"
#import "core/S3IPC.h"
#import "core/S3Illumination.h"
#import "core/S3Menu.h"

static volatile BOOL gS3Verbose = NO;
BOOL s3_log_enabled(void) { return gS3Verbose; }

#pragma mark - 采样发布

static CADisplayLink *gPublishLink = nil;
static uint64_t gLastPublishedHost = 0;
static uint64_t gPublishedCount = 0;

@interface S3ScreenPublisher : NSObject
- (void)start;
- (void)stop;
@end

@implementation S3ScreenPublisher

- (void)start {
    if (gPublishLink) return;
    if (!S3ShmOpenWriter()) {
        NSLog(@"[S3Cam] publisher: shm open failed, capture side will not see any light");
        return;
    }
    gPublishLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(_tick:)];
    gPublishLink.preferredFrameRateRange = CAFrameRateRangeMake(24.0f, 30.0f, 30.0f);
    [gPublishLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    NSLog(@"[S3Cam] publisher started");
}

- (void)stop {
    [gPublishLink invalidate];
    gPublishLink = nil;
}

- (void)_tick:(CADisplayLink *)link {
    S3LightSample s = [[S3ScreenProbe shared] currentSample];
    if (s.hostTime == 0 || s.hostTime == gLastPublishedHost) return;
    gLastPublishedHost = s.hostTime;

    S3SharedEntry e;
    memset(&e, 0, sizeof(e));
    e.hostTime   = s.hostTime;
    e.r          = s.r;
    e.g          = s.g;
    e.b          = s.b;
    e.brightness = s.brightness;
    e.confidence = s.confidence;

    S3ShmPublishEntry(e);
    gPublishedCount++;

    if (gS3Verbose && (gPublishedCount % 60) == 0) {
        NSLog(@"[S3Cam] published %llu samples, latest %.2f/%.2f/%.2f conf %.2f",
              (unsigned long long)gPublishedCount, s.r, s.g, s.b, s.confidence);
    }
}

@end

static S3ScreenPublisher *gPublisher = nil;

#pragma mark - 三指双击呼出面板

%group S3MenuHooks

%hook UIApplication
- (void)sendEvent:(UIEvent *)event {
    if (event.type == UIEventTypeTouches) {
        NSSet *touches = [event allTouches];
        if (touches.count >= 3) {
            for (UITouch *t in touches) {
                if (t.phase == UITouchPhaseEnded && t.tapCount == 2) {
                    [[S3Menu shared] toggle];
                    break;
                }
            }
        }
    }
    %orig;
}
%end

%end

#pragma mark - ctor

%ctor {
    @autoreleasepool {
        S3Config *cfg = [S3Config shared];
        [cfg reload];
        gS3Verbose = cfg.verboseLog;

        NSLog(@"[S3Cam] menu side loaded in %@", NSProcessInfo.processInfo.processName);
        NSLog(@"[S3Cam] env:\n%@", [[S3Capability shared] environmentReport]);

        [[S3ScreenProbe shared] setEnabled:YES];
        [[S3ScreenProbe shared] start];
        [[S3Illumination shared] invalidateCaches];

        gPublisher = [S3ScreenPublisher new];
        [gPublisher start];

        %init(S3MenuHooks);
    }
}

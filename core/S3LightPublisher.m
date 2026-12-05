//
//  S3LightPublisher.m
//

#import "S3LightPublisher.h"
#import "S3ScreenProbe.h"
#import "S3IPC.h"
#import "S3Config.h"
#import "S3Menu.h"
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

static CADisplayLink *sLink = nil;
static uint64_t sLastHost = 0;
static uint64_t sCount = 0;

@implementation S3LightPublisher

+ (instancetype)shared {
    static S3LightPublisher *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3LightPublisher new]; });
    return s;
}

- (uint64_t)publishedCount { return sCount; }

- (void)start {
    if (sLink) return;
    if (!S3ShmOpenWriter()) {
        NSLog(@"[S3Cam] publisher: shm open failed, capture side will see no light");
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        sLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(_tick:)];
        sLink.preferredFrameRateRange = CAFrameRateRangeMake(24.0f, 30.0f, 30.0f);
        [sLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        NSLog(@"[S3Cam] publisher started");
    });
}

- (void)stop {
    dispatch_async(dispatch_get_main_queue(), ^{
        [sLink invalidate];
        sLink = nil;
    });
}

- (void)_tick:(CADisplayLink *)link {
    // 三色总开关关掉时不用发
    if (![S3Config shared].triColor) return;
    // 面板挡着屏幕时采到的是面板自己，停发，免得污染采集侧的环形缓冲
    if ([[S3Menu shared] isPresented]) return;

    S3LightSample s = [[S3ScreenProbe shared] currentSample];
    if (s.hostTime == 0 || s.hostTime == sLastHost) return;
    sLastHost = s.hostTime;

    S3SharedEntry e;
    memset(&e, 0, sizeof(e));
    e.hostTime   = s.hostTime;
    e.r          = s.r;
    e.g          = s.g;
    e.b          = s.b;
    e.brightness = s.brightness;
    e.confidence = s.confidence;

    S3ShmPublishEntry(e);
    sCount++;

    if ([S3Config shared].verboseLog && (sCount % 60) == 0) {
        NSLog(@"[S3Cam] published %llu samples, latest %.2f/%.2f/%.2f conf %.2f",
              (unsigned long long)sCount, s.r, s.g, s.b, s.confidence);
    }
}

@end

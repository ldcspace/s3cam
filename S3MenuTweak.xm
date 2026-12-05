//
//  S3MenuTweak.xm — SpringBoard 侧
//
//  这个进程干三件事：
//    1) 采样屏幕光（S3ScreenProbe：图层树按面积×alpha 积分）
//    2) 把样本写进共享内存环形缓冲，供 mediaserverd 的采集侧消费
//    3) 提供面板
//
//  为什么采样必须在 SpringBoard：
//  mediaserverd 是无 UI 守护进程，没有 UIWindow 树可以遍历，也没有 CADisplayLink。
//  屏幕这块"面光源"此刻打什么颜色，只有 UI 进程知道。
//
//  面板的四条入口（因为 UI 手势在 SpringBoard 里不一定抢得到事件）：
//    · AutoShowMenu=1 时加载 3 秒后自动弹一次（默认开，用来确认它活着）
//    · 三指/四指双击
//    · Darwin 通知 com.lead.s3cam.menu（notifyutil -p 或 activator 都能发）
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <notify.h>

#import "core/S3Config.h"
#import "core/S3Capability.h"
#import "core/S3ScreenProbe.h"
#import "core/S3IPC.h"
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
    // 面板挡着屏幕时，采到的是面板本身而不是 App 的打光，直接停发。
    if ([[S3Menu shared] isPresented]) return;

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

#pragma mark - 面板入口

#define S3_MENU_NOTIFY "com.lead.s3cam.menu"

static void S3RegisterMenuNotification(void) {
    static int token = 0;
    notify_register_dispatch(S3_MENU_NOTIFY, &token, dispatch_get_main_queue(), ^(int t) {
        NSLog(@"[S3Cam] menu toggle via darwin notify");
        [[S3Menu shared] toggle];
    });
    NSLog(@"[S3Cam] menu notify registered: %s", S3_MENU_NOTIFY);
}

%group S3MenuHooks

%hook UIApplication
- (void)sendEvent:(UIEvent *)event {
    if (event.type == UIEventTypeTouches) {
        NSSet *touches = [event allTouches];
        // 三指或四指双击都收。系统会吃掉部分三指手势，四指一般能过。
        if (touches.count >= 3) {
            for (UITouch *t in touches) {
                if (t.phase == UITouchPhaseEnded && t.tapCount >= 2) {
                    NSLog(@"[S3Cam] menu toggle via gesture (%lu fingers)",
                          (unsigned long)touches.count);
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

        gPublisher = [S3ScreenPublisher new];
        [gPublisher start];

        %init(S3MenuHooks);
        S3RegisterMenuNotification();

        // 默认自动弹一次：装完看不到菜单时，这一下能区分"tweak 没注入"和"手势抢不到"。
        if (cfg.autoShowMenu) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                NSLog(@"[S3Cam] auto-showing menu (AutoShowMenu=1)");
                [[S3Menu shared] present];
            });
        }
    }
}

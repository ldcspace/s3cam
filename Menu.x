#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import "vcam_shared.h"
#import "vcam_menu.h"
#import "core/S3ScreenProbe.h"
#import "frame_publisher.h"

%ctor {
    @autoreleasepool {
        NSLog(@"[VCam] SpringBoard menu tweak loaded (by Ljx, floating launcher mode)");
        // 屏幕取色靠图层树采样，必须在 UI 起来之前就启动，否则接口会一直返回空。
        [[S3ScreenProbe shared] setEnabled:YES];
        [[S3ScreenProbe shared] start];

        VCamStartFramePublisher();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC / 2)),
                       dispatch_get_main_queue(), ^{
            [VCamMenuPresenter installOverlay];
        });
    }
}

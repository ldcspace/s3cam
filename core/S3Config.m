//
//  S3Config.m
//

#import "S3Config.h"
#import "vcam_shared.h"
#import "S3Capability.h"
#import <notify.h>

NSString *const S3ConfigChangedNotification = @"com.lead.s3cam.changed";

NSString *S3ConfigPathValue(void) {
    static NSString *p = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        p = [S3SharedWritableDir() stringByAppendingPathComponent:@"com.lead.s3cam.plist"];
    });
    return p;
}

@implementation S3Config

+ (instancetype)shared {
    static S3Config *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [S3Config new];
        [s reload];
        int token = 0;
        notify_register_dispatch(S3ConfigChangedNotification.UTF8String, &token,
                                 dispatch_get_main_queue(), ^(int t) {
            [s reload];
        });
    });
    return s;
}

- (void)reload {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:S3ConfigPath] ?: @{};

    self.enabled    = d[@"Enabled"]   ? [d[@"Enabled"] boolValue]   : YES;
    self.videoPath  = d[@"VideoPath"] ?: @"/var/mobile/Media/s3src.mp4";
    self.streamURL  = d[@"StreamURL"] ?: @"";
    self.loopVideo  = d[@"Loop"]      ? [d[@"Loop"] boolValue]      : YES;
    self.mirror     = d[@"Mirror"]    ? [d[@"Mirror"] boolValue]    : NO;
    // 注入侧的旋转只认我们自己的键。
    //
    // 之前这里优先读 vcam 的 VCamRotationKey —— 那个键是 vcam 合成照片/录像用的，
    // 和我们的缩放器不是同一套坐标系；读它等于把别人的角度套到我们的 buffer 上，
    // 结果就是「菜单调了，预览对了，拍照录像又歪了」。
    // 现在彻底分开：StreamRotation 只影响我们注入的那一层。
    self.rotationDeg = d[@"StreamRotation"] ? [d[@"StreamRotation"] doubleValue] : 270.0;
    // 拍照和预览是两条独立的 buffer，实测同一个角度在两条路上差 90~180，
    // 所以各存一个值。没设过时先跟随预览，之后由菜单里的两个箭头单独调。
    self.stillRotationDeg = d[@"StillRotation"] ? [d[@"StillRotation"] doubleValue] : self.rotationDeg;
    // 第一次读到时把默认值钉进文件。
    // 否则「拍照角度」永远跟着「预览角度」走 —— 一按预览按钮，拍照也跟着跑，
    // 就又回到「调好一个坏另一个」的老循环。
    if (!d[@"StillRotation"]) {
        static BOOL sPinned = NO;
        if (!sPinned) {
            sPinned = YES;
            NSMutableDictionary *w = [d mutableCopy] ?: [NSMutableDictionary dictionary];
            w[@"StillRotation"] = @(self.stillRotationDeg);
            [w writeToFile:S3ConfigPath atomically:YES];
        }
    }

    self.triColor   = d[@"TriColor"]  ? [d[@"TriColor"] boolValue]  : YES;

    S3RenderParams p = S3RenderParamsDefault();
    if (d[@"Gain"])           p.gain           = [d[@"Gain"] floatValue];
    if (d[@"Falloff"])        p.falloff        = [d[@"Falloff"] floatValue];
    if (d[@"Specular"])       p.specular       = [d[@"Specular"] floatValue];
    if (d[@"SkinBias"])       p.skinBias       = [d[@"SkinBias"] floatValue];
    if (d[@"Noise"])          p.noise          = [d[@"Noise"] floatValue];
    if (d[@"AWBFollow"])      p.awbFollow      = [d[@"AWBFollow"] floatValue];
    if (d[@"ExposureFollow"]) p.exposureFollow = [d[@"ExposureFollow"] floatValue];
    self.params = p;

    self.latencyMs     = d[@"LatencyMs"]     ? [d[@"LatencyMs"] doubleValue]     : 0.0;
    self.integrationMs = d[@"IntegrationMs"] ? [d[@"IntegrationMs"] doubleValue] : 0.0;
    self.jitterPx      = d[@"JitterPx"]      ? [d[@"JitterPx"] doubleValue]      : 1.0;
    self.verboseLog    = d[@"Verbose"]       ? [d[@"Verbose"] boolValue]         : NO;

    // CGImagePropertyOrientation：1=Up 3=Down 6=Right 8=Left，前置竖屏常用 6
    self.faceOrientation = d[@"FaceOrientation"] ? [d[@"FaceOrientation"] integerValue] : 6;

    self.autoShowMenu = d[@"AutoShowMenu"] ? [d[@"AutoShowMenu"] boolValue] : YES;

    // -1 = 自适应；0/1/2 = 钉死档位
    self.pinnedTier    = d[@"PinnedTier"]    ? [d[@"PinnedTier"] integerValue]   : -1;
}

- (NSString *)description {
    return [NSString stringWithFormat:
            @"<S3Config en=%d path=%@ stream=%@ tri=%d gain=%.2f lat=%.0fms int=%.0fms>",
            self.enabled, self.videoPath.lastPathComponent, self.streamURL,
            self.triColor, self.params.gain, self.latencyMs, self.integrationMs];
}
@end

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
    self.rotationDeg = d[@"Rotation"] ? [d[@"Rotation"] doubleValue] : 0.0;

    // 菜单里的旋转/镜像写的是 vcam 的 prefs，不是这个配置文件。
    // 之前只读自己的文件，所以菜单怎么调都读不到，旋转永远按 0 处理。
    id vcamRot = VCamCopySetting(VCamRotationKey);
    if (vcamRot) self.rotationDeg = [vcamRot doubleValue];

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

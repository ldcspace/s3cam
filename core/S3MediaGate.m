//
//  S3MediaGate.m
//

#import "S3MediaGate.h"
#import "vcam_shared.h"

static NSArray<NSString *> *S3VideoExtensions(void) {
    static NSArray *exts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = @[ @"mp4", @"mov", @"m4v", @"avi", @"mkv", @"3gp", @"ts", @"webm" ];
    });
    return exts;
}

NSString *S3MediaDiagnostic(void) {
    NSString *type = VCamCopySetting(VCamMediaTypeKey);
    NSString *path = VCamCopySetting(VCamMediaPathKey);
    return [NSString stringWithFormat:@"type=%@ ext=%@",
            type.length ? type : @"(nil)",
            path.pathExtension.length ? path.pathExtension.lowercaseString : @"(nil)"];
}

BOOL S3MediaIsVideo(void) {
    // 条件一：MediaType
    id rawType = VCamCopySetting(VCamMediaTypeKey);
    if ([rawType isKindOfClass:[NSString class]] &&
        [(NSString *)rawType caseInsensitiveCompare:@"video"] == NSOrderedSame) {
        return YES;
    }

    // 条件二：扩展名兜底。mediaserverd 里读不到 MediaType 时靠这个。
    id rawPath = VCamCopySetting(VCamMediaPathKey);
    if ([rawPath isKindOfClass:[NSString class]] && [(NSString *)rawPath length]) {
        NSString *ext = [(NSString *)rawPath pathExtension].lowercaseString;
        if (ext.length && [S3VideoExtensions() containsObject:ext]) return YES;
    }
    return NO;
}

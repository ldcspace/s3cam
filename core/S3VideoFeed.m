//
//  S3VideoFeed.m
//

#import "S3VideoFeed.h"
#import "S3VideoIPC.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>

NSString *const S3FrameStoreDir = @"/tmp/VCamFrames";

#define S3_FEED_MAX_W   720
#define S3_FEED_MAX_FPS 30.0
#define S3_FEED_QUALITY 0.62

@interface S3VideoFeed () {
    dispatch_queue_t _queue;
    CIContext *_ctx;
    NSString *_path;
    NSString *_diagnostic;
    NSUInteger _frameCount;
    BOOL _ready;
    BOOL _working;
}
@end

@implementation S3VideoFeed

+ (instancetype)shared {
    static S3VideoFeed *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3VideoFeed new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.lead.s3cam.framefeed", DISPATCH_QUEUE_SERIAL);
        _ctx = [CIContext contextWithOptions:@{
            kCIContextWorkingColorSpace: [NSNull null],
            kCIContextOutputColorSpace:  [NSNull null],
            kCIContextUseSoftwareRenderer: @NO
        }];
        _diagnostic = @"idle";
    }
    return self;
}

- (BOOL)ready { return _ready; }
- (NSUInteger)frameCount { return _frameCount; }
- (NSString *)diagnostic { return _diagnostic ?: @"idle"; }

- (NSString *)_markerPath { return [S3FrameStoreDir stringByAppendingPathComponent:@".source"]; }

- (NSUInteger)_existingFrames {
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:S3FrameStoreDir error:nil];
    NSUInteger n = 0;
    for (NSString *f in files) if ([f hasSuffix:@".jpg"]) n++;
    return n;
}

- (void)prepareWithPath:(NSString *)path {
    dispatch_async(_queue, ^{
        if (path.length == 0) {
            [[NSFileManager defaultManager] removeItemAtPath:S3FrameStoreDir error:nil];
            self->_ready = NO; self->_frameCount = 0; self->_path = nil;
            self->_diagnostic = @"cleared";
            S3VideoShmSetDecoderState(0, @"cleared");
            return;
        }
        if ([path isEqualToString:self->_path] && self->_ready) {
            return;                                  // 同一素材，已展开
        }
        if (self->_working) return;
        self->_working = YES;
        self->_path = [path copy];
        [self _expandLocked:path];
        self->_working = NO;
    });
}

- (void)stop {
    dispatch_async(_queue, ^{
        self->_working = NO;
    });
}

#pragma mark - 展开

- (void)_expandLocked:(NSString *)path {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 素材变了就清掉旧序列
    NSString *marker = [NSString stringWithContentsOfFile:[self _markerPath]
                                                 encoding:NSUTF8StringEncoding error:nil];
    if (![marker isEqualToString:path]) {
        [fm removeItemAtPath:S3FrameStoreDir error:nil];
    }
    [fm createDirectoryAtPath:S3FrameStoreDir withIntermediateDirectories:YES attributes:nil error:nil];
    [path writeToFile:[self _markerPath] atomically:YES encoding:NSUTF8StringEncoding error:nil];

    self->_diagnostic = @"opening asset";
    S3VideoShmSetDecoderState(1, @"opening asset");

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!track) {
        self->_diagnostic = @"no video track";
        S3VideoShmSetDecoderState(2, self->_diagnostic);
        NSLog(@"[S3Cam] feed: %@", self->_diagnostic);
        return;
    }

    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
    if (!reader) {
        // 这个分支如果命中，说明连 SpringBoard 都解不了 —— 那是文件/编解码问题
        self->_diagnostic = [NSString stringWithFormat:@"reader %@/%ld",
                             err.domain ?: @"?", (long)err.code];
        S3VideoShmSetDecoderState(2, self->_diagnostic);
        NSLog(@"[S3Cam] feed: %@", self->_diagnostic);
        return;
    }

    AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:@{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)
    }];
    out.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:out] || ![reader startReading]) {
        self->_diagnostic = [NSString stringWithFormat:@"start %@/%ld",
                             reader.error.domain ?: @"?", (long)reader.error.code];
        S3VideoShmSetDecoderState(2, self->_diagnostic);
        NSLog(@"[S3Cam] feed: %@", self->_diagnostic);
        return;
    }

    CGFloat srcW = track.naturalSize.width, srcH = track.naturalSize.height;
    CGFloat fps = track.nominalFrameRate > 0 ? track.nominalFrameRate : 30.0;
    // 降帧：相机 30fps 时序列 15fps 就够，省一半磁盘和解码
    NSUInteger step = MAX(1, (NSUInteger)llround(fps / S3_FEED_MAX_FPS));
    CGFloat scale = MIN(1.0, S3_FEED_MAX_W / MAX(srcW, 1));

    NSUInteger idx = 0, seen = 0;
    while (YES) {
        @autoreleasepool {
            CMSampleBufferRef sb = [out copyNextSampleBuffer];
            if (!sb) break;
            CVPixelBufferRef px = CMSampleBufferGetImageBuffer(sb);
            if (!px) { CFRelease(sb); continue; }

            if (seen % step == 0) {
                CIImage *img = [CIImage imageWithCVPixelBuffer:px];
                if (scale < 1.0) {
                    img = [img imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
                }
                CGSize sz = img.extent.size;
                CGRect rect = CGRectMake(0, 0, floor(sz.width), floor(sz.height));
                CGImageRef cg = [_ctx createCGImage:img fromRect:rect];
                if (cg) {
                    NSString *file = [S3FrameStoreDir stringByAppendingPathComponent:
                                      [NSString stringWithFormat:@"%05lu.jpg", (unsigned long)idx]];
                    CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:file];
                    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(
                        url, (__bridge CFStringRef)@"public.jpeg", 1, NULL);
                    if (dst) {
                        CGImageDestinationAddImage(dst, cg, (__bridge CFDictionaryRef)@{
                            (id)kCGImageDestinationLossyCompressionQuality: @(S3_FEED_QUALITY)
                        });
                        if (CGImageDestinationFinalize(dst)) idx++;
                        CFRelease(dst);
                    }
                    CGImageRelease(cg);
                }
            }
            seen++;
            CFRelease(sb);
        }
    }
    [reader cancelReading];

    self->_frameCount = idx;
    self->_ready = (idx > 0);
    self->_diagnostic = [NSString stringWithFormat:@"%lu frames %zux%.0f@%.0ffps",
                         (unsigned long)idx, (size_t)(srcW * scale), srcH * scale, fps / step];
    S3VideoShmSetDecoderState(self->_ready ? 3 : 2, self->_diagnostic);
    NSLog(@"[S3Cam] feed: expanded %@ → %@", path.lastPathComponent, self->_diagnostic);
}

@end

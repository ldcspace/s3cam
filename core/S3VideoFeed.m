//
//  S3VideoFeed.m
//

#import "S3VideoFeed.h"
#import "S3VideoIPC.h"
#import "S3Capability.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <mach/mach_time.h>

#define S3_FEED_FPS 15.0
#define S3_FEED_MAX_W 640
#define S3_FEED_MAX_H 480

@interface S3VideoFeed () {
    AVURLAsset *_asset;
    AVAssetTrack *_track;
    AVAssetReader *_reader;
    AVAssetReaderTrackOutput *_output;

    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    CIContext *_ctx;

    NSString *_path;
    BOOL _running;
    NSString *_diagnostic;
    uint64_t _delivered;

    uint8_t *_scratch;      // BGRA 输出缓冲
    size_t _scratchCap;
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
        _queue = dispatch_queue_create("com.lead.s3cam.videofeed", DISPATCH_QUEUE_SERIAL);
        _ctx = [CIContext contextWithOptions:@{
            kCIContextWorkingColorSpace: [NSNull null],
            kCIContextOutputColorSpace:  [NSNull null],
            kCIContextUseSoftwareRenderer: @NO
        }];
        _scratchCap = S3_VIDEO_MAX_BYTES;
        _scratch = calloc(1, _scratchCap);
        _diagnostic = @"idle";
    }
    return self;
}

- (BOOL)running { return _running; }
- (NSString *)diagnostic { return _diagnostic ?: @"idle"; }
- (uint64_t)framesDelivered { return _delivered; }

#pragma mark - 控制

- (void)startWithPath:(NSString *)path {
    dispatch_async(_queue, ^{
        [self _stopLocked];
        _path = [path copy];
        if (path.length == 0) {
            _diagnostic = @"no path";
            S3VideoShmSetDecoderState(0, @"no path");
            return;
        }
        if (!S3VideoShmOpenWriter()) {
            _diagnostic = @"video shm open failed";
            NSLog(@"[S3Cam] video feed: %@", _diagnostic);
            return;
        }
        if (![self _openReaderLocked]) return;
        [self _startTimerLocked];
    });
}

- (void)stop {
    dispatch_async(_queue, ^{ [self _stopLocked]; });
}

- (void)_stopLocked {
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
    if (_reader) { [_reader cancelReading]; _reader = nil; }
    _output = nil;
    _running = NO;
}

#pragma mark - 解码

- (BOOL)_openReaderLocked {
    NSURL *url = [NSURL fileURLWithPath:_path];
    if (![[NSFileManager defaultManager] isReadableFileAtPath:_path]) {
        _diagnostic = [NSString stringWithFormat:@"unreadable: %@", _path.lastPathComponent];
        S3VideoShmSetDecoderState(2, _diagnostic);
        NSLog(@"[S3Cam] video feed: %@", _diagnostic);
        return NO;
    }

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!track) {
        _diagnostic = @"no video track";
        S3VideoShmSetDecoderState(2, _diagnostic);
        NSLog(@"[S3Cam] video feed: %@", _diagnostic);
        return NO;
    }

    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
    if (!reader) {
        _diagnostic = [NSString stringWithFormat:@"reader %@/%ld",
                       err.domain ?: @"?", (long)err.code];
        S3VideoShmSetDecoderState(2, _diagnostic);
        NSLog(@"[S3Cam] video feed: %@", _diagnostic);
        return NO;
    }

    AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:@{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)
    }];
    out.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:out]) {
        _diagnostic = @"unsupported output";
        S3VideoShmSetDecoderState(2, _diagnostic);
        return NO;
    }
    [reader addOutput:out];
    if (![reader startReading]) {
        _diagnostic = [NSString stringWithFormat:@"start %@/%ld",
                       reader.error.domain ?: @"?", (long)reader.error.code];
        S3VideoShmSetDecoderState(2, _diagnostic);
        NSLog(@"[S3Cam] video feed: %@", _diagnostic);
        return NO;
    }

    _asset = asset;
    _track = track;
    _reader = reader;
    _output = out;
    _running = YES;
    _diagnostic = [NSString stringWithFormat:@"reading %.0fx%.0f",
                   track.naturalSize.width, track.naturalSize.height];
    S3VideoShmSetDecoderState(1, _diagnostic);
    NSLog(@"[S3Cam] video feed: %@ (%@)", _diagnostic, _path.lastPathComponent);
    return YES;
}

- (void)_startTimerLocked {
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    uint64_t interval = (uint64_t)(NSEC_PER_SEC / S3_FEED_FPS);
    dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, interval), interval, interval / 4);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{ [weakSelf _decodeOneFrameLocked]; });
    dispatch_resume(_timer);
}

- (void)_decodeOneFrameLocked {
    if (!_reader || !_output) return;

    CMSampleBufferRef sb = [_output copyNextSampleBuffer];
    if (!sb) {
        // 到头，或者失败了：重开一次
        if (_reader.status == AVAssetReaderStatusCompleted) {
            [_reader cancelReading];
            _reader = nil; _output = nil;
            if ([self _openReaderLocked]) return;
        } else {
            _diagnostic = [NSString stringWithFormat:@"stop status=%ld", (long)_reader.status];
            S3VideoShmSetDecoderState(2, _diagnostic);
        }
        return;
    }

    CVPixelBufferRef src = CMSampleBufferGetImageBuffer(sb);
    if (!src) { CFRelease(sb); return; }

    CIImage *img = [CIImage imageWithCVPixelBuffer:src];
    CGSize sz = img.extent.size;
    if (sz.width < 1 || sz.height < 1) { CFRelease(sb); return; }

    // 等比缩到上限内
    CGFloat scale = MIN(1.0, MIN(S3_FEED_MAX_W / sz.width, S3_FEED_MAX_H / sz.height));
    CGFloat w = floor(sz.width * scale);
    CGFloat h = floor(sz.height * scale);
    if (scale < 1.0) {
        img = [img imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    }

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGRect rect = CGRectMake(0, 0, w, h);
    size_t row = (size_t)w * 4;
    if (row * (size_t)h <= _scratchCap) {
        [_ctx render:img toBitmap:_scratch rowBytes:row bounds:rect
            format:kCIFormatBGRA8 colorSpace:cs];
        S3VideoShmPublishFrame(_scratch, (uint32_t)w, (uint32_t)h,
                               (uint32_t)row, mach_absolute_time());
        _delivered++;
        if ((_delivered % 60) == 1) {
            NSLog(@"[S3Cam] video feed: published %llu frames (%zux%zu)",
                  (unsigned long long)_delivered, (size_t)w, (size_t)h);
        }
    }
    CGColorSpaceRelease(cs);
    CFRelease(sb);
}

@end

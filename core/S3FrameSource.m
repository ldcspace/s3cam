//
//  S3FrameSource.m
//

#import "S3FrameSource.h"
#import <os/lock.h>

@interface S3FrameSource () {
    os_unfair_lock _lock;
    AVAssetReader *_reader;
    AVAssetReaderTrackOutput *_track;
    AVPlayerItemVideoOutput *_itemOut;
    AVPlayer *_player;
    CGSize _sourceSize;

    CVPixelBufferPoolRef _pool;
    size_t _poolW;
    size_t _poolH;
    OSType _poolFmt;
}
@end

@implementation S3FrameSource

+ (instancetype)shared {
    static S3FrameSource *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3FrameSource new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _loop = YES;
        _sourceSize = CGSizeZero;
    }
    return self;
}

- (BOOL)hasSource {
    os_unfair_lock_lock(&_lock);
    BOOL ok = (_track != nil) || (_itemOut != nil);
    os_unfair_lock_unlock(&_lock);
    return ok;
}

- (CGSize)sourceSize {
    os_unfair_lock_lock(&_lock);
    CGSize s = _sourceSize;
    os_unfair_lock_unlock(&_lock);
    return s;
}

#pragma mark - 媒体管理

- (void)reload {
    os_unfair_lock_lock(&_lock);

    if (_reader) { [_reader cancelReading]; _reader = nil; }
    _track = nil;
    if (_player) { [_player pause]; _player = nil; _itemOut = nil; }
    _sourceSize = CGSizeZero;

    if (self.streamURL.length > 4) {
        NSURL *u = [NSURL URLWithString:self.streamURL];
        if (u) {
            AVPlayerItem *item = [AVPlayerItem playerItemWithURL:u];
            _itemOut = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:@{
                (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
            }];
            [item addOutput:_itemOut];
            _player = [AVPlayer playerWithPlayerItem:item];
            _player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
            [_player play];
            NSLog(@"[S3Cam] stream: %@", u.absoluteString);
        }
    } else if (self.videoPath.length > 1) {
        [self _openReader];
    }

    os_unfair_lock_unlock(&_lock);
}

- (void)_openReader {
    NSURL *u = [NSURL fileURLWithPath:self.videoPath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:self.videoPath]) {
        NSLog(@"[S3Cam] no video at %@", self.videoPath);
        return;
    }
    AVAsset *asset = [AVAsset assetWithURL:u];
    NSError *err = nil;
    _reader = [AVAssetReader assetReaderWithAsset:asset error:&err];
    if (!_reader) { NSLog(@"[S3Cam] reader: %@", err); return; }

    AVAssetTrack *tr = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!tr) { NSLog(@"[S3Cam] no video track"); return; }

    _track = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:tr
                                                       outputSettings:@{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)
    }];
    _track.alwaysCopiesSampleData = NO;
    if ([_reader canAddOutput:_track]) {
        [_reader addOutput:_track];
        [_reader startReading];
    }

    CGSize sz = tr.naturalSize;
    if (sz.width > 0 && sz.height > 0) {
        // 视频轨道的 naturalSize 可能带旋转，按 preferredTransform 纠正
        CGAffineTransform t = tr.preferredTransform;
        CGSize disp = CGSizeApplyAffineTransform(sz, t);
        _sourceSize = CGSizeMake(fabs(disp.width), fabs(disp.height));
    }
    NSLog(@"[S3Cam] local video: %@ %.1fs %.0fx%.0f",
          self.videoPath.lastPathComponent,
          CMTimeGetSeconds(asset.duration),
          _sourceSize.width, _sourceSize.height);
}

#pragma mark - 取帧

- (CVPixelBufferRef)copyNextPixelBuffer {
    os_unfair_lock_lock(&_lock);
    CVPixelBufferRef pb = NULL;

    if (_itemOut && _player) {
        CMTime t = [_itemOut itemTimeForHostTime:CACurrentMediaTime()];
        if ([_itemOut hasNewPixelBufferForItemTime:t]) {
            pb = [_itemOut copyPixelBufferForItemTime:t itemTimeForDisplay:NULL];
        }
        if (!pb && _player.rate == 0.0f &&
            _player.currentItem.status == AVPlayerItemStatusReadyToPlay) {
            [_player play];
        }
    }

    if (!pb && _track) {
        CMSampleBufferRef sb = [_track copyNextSampleBuffer];
        if (!sb && self.loop) {
            [_reader cancelReading];
            _reader = nil; _track = nil;
            [self _openReader];
            sb = [_track copyNextSampleBuffer];
        }
        if (sb) {
            CVImageBufferRef img = CMSampleBufferGetImageBuffer(sb);
            if (img) pb = CVPixelBufferRetain(img);
            CFRelease(sb);
        }
    }

    os_unfair_lock_unlock(&_lock);
    return pb;
}

#pragma mark - 缓冲池

- (CVPixelBufferRef)dequeueBufferWidth:(size_t)w height:(size_t)h format:(OSType)fmt {
    if (w < 16 || h < 16) return NULL;

    os_unfair_lock_lock(&_lock);
    if (!_pool || _poolW != w || _poolH != h || _poolFmt != fmt) {
        if (_pool) { CVPixelBufferPoolRelease(_pool); _pool = NULL; }

        NSDictionary *attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
            (id)kCVPixelBufferWidthKey:  @(w),
            (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES
        };
        NSDictionary *poolAttrs = @{
            (id)kCVPixelBufferPoolMinimumBufferCountKey: @(4)
        };
        CVReturn r = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                            (__bridge CFDictionaryRef)poolAttrs,
                                            (__bridge CFDictionaryRef)attrs,
                                            &_pool);
        if (r != kCVReturnSuccess) {
            NSLog(@"[S3Cam] pool create failed %d", r);
            _pool = NULL;
            os_unfair_lock_unlock(&_lock);
            return NULL;
        }
        _poolW = w; _poolH = h; _poolFmt = fmt;
    }

    CVPixelBufferRef pb = NULL;
    CVReturn r = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &pb);
    os_unfair_lock_unlock(&_lock);

    if (r != kCVReturnSuccess || !pb) {
        NSLog(@"[S3Cam] dequeue failed %d", r);
        return NULL;
    }
    return pb;
}

@end

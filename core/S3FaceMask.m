//
//  S3FaceMask.m
//

#import "S3FaceMask.h"
#import <Vision/Vision.h>

@implementation S3FaceMask {
    VNDetectFaceRectanglesRequest *_req;
    NSUInteger _frame;
    NSUInteger _stride;      // 每几帧检测一次
    CGRect     _smoothed;
    NSUInteger _missCount;
}

+ (instancetype)shared {
    static S3FaceMask *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3FaceMask new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _req = [VNDetectFaceRectanglesRequest new];
        // 不钉 revision：iOS 15 上默认就是当时的最新版，钉死反而会在
        // 老系统上找不到对应实现。精度不够再手动降。
        _stride = 4;
        _smoothed = CGRectNull;
        _enabled = YES;
    }
    return self;
}

- (void)reset {
    _smoothed = CGRectNull;
    _missCount = 0;
    _frame = 0;
}

- (CGRect)faceBox {
    return _smoothed;
}

- (BOOL)hasFace {
    return !CGRectIsNull(_smoothed) && _missCount < 6;
}

- (CGRect)updateWithPixelBuffer:(CVPixelBufferRef)pb
                    orientation:(CGImagePropertyOrientation)orientation {
    if (!self.enabled || !pb) return _smoothed;
    _frame++;
    if (_frame % _stride != 0) return _smoothed;

    @autoreleasepool {
        VNImageRequestHandler *h =
            [[VNImageRequestHandler alloc] initWithCVPixelBuffer:pb
                                                    orientation:orientation
                                                        options:@{}];
        NSError *err = nil;
        if (![h performRequests:@[_req] error:&err] || err) {
            _missCount++;
            return _smoothed;
        }

        VNFaceObservation *best = nil;
        float bestScore = 0;
        for (VNFaceObservation *o in _req.results) {
            float score = (float)(o.boundingBox.size.width * o.boundingBox.size.height);
            if (score > bestScore) { bestScore = score; best = o; }
        }

        if (!best) {
            _missCount++;
            if (_missCount > 8 && !CGRectIsNull(_smoothed)) {
                _smoothed = CGRectNull;
            }
            return _smoothed;
        }

        _missCount = 0;
        CGRect box = best.boundingBox;

        if (CGRectIsNull(_smoothed)) {
            _smoothed = box;
        } else {
            // EMA：快速跟手但不抖
            const CGFloat k = 0.45;
            _smoothed = CGRectMake(
                _smoothed.origin.x + (box.origin.x - _smoothed.origin.x) * k,
                _smoothed.origin.y + (box.origin.y - _smoothed.origin.y) * k,
                _smoothed.size.width  + (box.size.width  - _smoothed.size.width)  * k,
                _smoothed.size.height + (box.size.height - _smoothed.size.height) * k);
        }
    }
    return _smoothed;
}

@end

//
//  S3LightFeed.m
//

#import "S3LightFeed.h"
#import "S3IPC.h"
#import <os/lock.h>
#import <mach/mach_time.h>

#define S3_LOCAL_CAP 2048u

@interface S3LightFeed () {
    os_unfair_lock _lock;
    S3LightSample  _ring[S3_LOCAL_CAP];
    uint32_t       _head;
    uint32_t       _count;

    uint64_t       _shmCursor;      // 已消费到共享内存的哪个 writeCount
    uint64_t       _lastHost;
    uint64_t       _total;
    BOOL           _shmOpened;
    BOOL           _shmFailed;
}
@end

@implementation S3LightFeed

+ (instancetype)shared {
    static S3LightFeed *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3LightFeed new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}

- (uint64_t)sampleCount { return _total; }
- (uint64_t)lastSampleTime { return _lastHost; }

- (void)pump {
    if (_shmFailed) return;
    if (!_shmOpened) {
        _shmOpened = S3ShmOpenReader();
        if (!_shmOpened) {
            _shmFailed = YES;
            NSLog(@"[S3Cam] light feed: shm open failed, tri-color disabled");
            return;
        }
    }

    S3SharedEntry batch[S3_RING_CAP];
    uint32_t n = S3ShmDrain(batch, S3_RING_CAP, &_shmCursor);
    if (n == 0) return;

    os_unfair_lock_lock(&_lock);
    for (uint32_t i = 0; i < n; i++) {
        S3SharedEntry e = batch[i];
        if (e.hostTime == 0) continue;

        S3LightSample s;
        s.r = e.r;
        s.g = e.g;
        s.b = e.b;
        s.brightness = e.brightness;
        s.confidence = e.confidence;
        s.hostTime = e.hostTime;

        _ring[_head] = s;
        _head = (_head + 1) % S3_LOCAL_CAP;
        if (_count < S3_LOCAL_CAP) _count++;
        _total++;
        if (e.hostTime > _lastHost) _lastHost = e.hostTime;
    }
    os_unfair_lock_unlock(&_lock);
}

- (S3LightSample)current {
    os_unfair_lock_lock(&_lock);
    S3LightSample s = _count ? _ring[(_head + S3_LOCAL_CAP - 1) % S3_LOCAL_CAP]
                             : S3LightSampleZero();
    os_unfair_lock_unlock(&_lock);
    return s;
}

- (S3LightSample)averageFrom:(uint64_t)t0 to:(uint64_t)t1 {
    if (t1 <= t0) return [self current];

    S3LightSample acc = S3LightSampleZero();
    double wsum = 0.0, brSum = 0.0, confSum = 0.0;

    os_unfair_lock_lock(&_lock);
    uint32_t n = _count;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t idx = (_head + S3_LOCAL_CAP - 1 - i) % S3_LOCAL_CAP;
        S3LightSample s = _ring[idx];
        if (s.hostTime > t1) continue;

        uint64_t end = s.hostTime;
        uint64_t begin = (i + 1 < n)
            ? _ring[(_head + S3_LOCAL_CAP - 2 - i) % S3_LOCAL_CAP].hostTime
            : end;
        if (end < t0) break;

        uint64_t lo = begin > t0 ? begin : t0;
        uint64_t hi = end < t1 ? end : t1;
        if (hi <= lo) continue;

        double w = (double)(hi - lo);
        acc.r += s.r * (float)w;
        acc.g += s.g * (float)w;
        acc.b += s.b * (float)w;
        brSum += s.brightness * w;
        confSum += s.confidence * w;
        wsum += w;
    }
    os_unfair_lock_unlock(&_lock);

    if (wsum < 1.0) return [self current];
    double inv = 1.0 / wsum;
    acc.r = (float)(acc.r * inv);
    acc.g = (float)(acc.g * inv);
    acc.b = (float)(acc.b * inv);
    acc.brightness = (float)(brSum * inv);
    acc.confidence = (float)(confSum * inv);
    acc.hostTime = t1;
    return acc;
}

- (S3FeedStatus)status {
    if (_shmFailed) return S3FeedStatusNoShm;
    if (_total == 0) return S3FeedStatusWaiting;
    uint64_t now = mach_absolute_time();
    if (_lastHost == 0 || now < _lastHost) return S3FeedStatusWaiting;
    double ms = (double)(now - _lastHost) / 1e6;
    if (ms > 600.0) return S3FeedStatusStale;
    return S3FeedStatusLive;
}

@end

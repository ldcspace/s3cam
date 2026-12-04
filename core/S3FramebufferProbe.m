//
//  S3FramebufferProbe.m
//

#import "S3FramebufferProbe.h"
#import "S3IPC.h"
#import "S3Types.h"
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <mach/mach_time.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>

// IOSurface 在 iOS SDK 里没有公开头文件（只有 tbd），
// 越狱 tweak 的标准做法是自己声明用到的那几个符号。
typedef struct __IOSurface *S3IOSurfaceRef;

extern int      IOSurfaceLock(S3IOSurfaceRef buffer, uint32_t options, uint32_t *seed);
extern int      IOSurfaceUnlock(S3IOSurfaceRef buffer, uint32_t options, uint32_t *seed);
extern size_t   IOSurfaceGetWidth(S3IOSurfaceRef buffer);
extern size_t   IOSurfaceGetHeight(S3IOSurfaceRef buffer);
extern uint32_t IOSurfaceGetPixelFormat(S3IOSurfaceRef buffer);
extern void    *IOSurfaceGetBaseAddress(S3IOSurfaceRef buffer);
extern size_t   IOSurfaceGetBytesPerRow(S3IOSurfaceRef buffer);

#define S3_IOSURFACE_LOCK_READONLY 0x00000001u

#pragma mark - 私有符号

typedef void *S3Conn;

typedef kern_return_t (*S3OpenFn)(uint32_t service, mach_port_t task, uint32_t type, S3Conn *conn);
typedef kern_return_t (*S3GetSurfaceFn)(S3Conn conn, int layer_id, S3IOSurfaceRef *surf);
typedef kern_return_t (*S3SwapBeginFn)(S3Conn conn, uint32_t *token);
typedef kern_return_t (*S3SwapEndFn)(S3Conn conn);

static S3Conn            gConn = NULL;
static S3GetSurfaceFn    gGetSurface = NULL;
static S3SwapBeginFn     gSwapBegin = NULL;
static S3SwapEndFn       gSwapEnd = NULL;

static const char *kCandidates[] = {
    "/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer",
    "/System/Library/Frameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer",
    "/usr/lib/libIOMobileFramebuffer.dylib",
    NULL
};

static BOOL S3OpenFramebuffer(void) {
    if (gConn) return YES;

    void *h = NULL;
    for (int i = 0; kCandidates[i]; i++) {
        h = dlopen(kCandidates[i], RTLD_NOW);
        if (h) break;
    }
    if (!h) {
        NSLog(@"[S3Cam] IOMobileFramebuffer not found");
        return NO;
    }

    S3OpenFn openFn = (S3OpenFn)dlsym(h, "IOMobileFramebufferOpen");
    gGetSurface = (S3GetSurfaceFn)dlsym(h, "IOMobileFramebufferGetLayerDefaultSurface");
    gSwapBegin  = (S3SwapBeginFn)dlsym(h, "IOMobileFramebufferSwapBegin");
    gSwapEnd    = (S3SwapEndFn)dlsym(h, "IOMobileFramebufferSwapEnd");

    if (!openFn || !gGetSurface) {
        NSLog(@"[S3Cam] IOMFB symbols missing");
        return NO;
    }

    kern_return_t kr = openFn(0, mach_task_self(), 0, &gConn);
    if (kr != KERN_SUCCESS || !gConn) {
        NSLog(@"[S3Cam] IOMFB open failed 0x%x", kr);
        return NO;
    }
    NSLog(@"[S3Cam] IOMFB opened");
    return YES;
}

#pragma mark - 主色直方图

#define S3_HIST_BITS 5
#define S3_HIST_SIZE (1 << (3 * S3_HIST_BITS))     // 32768
#define S3_STEP 8                                  // 每 8 像素取一个点

typedef struct {
    uint32_t count[S3_HIST_SIZE];
    uint32_t sumR[S3_HIST_SIZE];
    uint32_t sumG[S3_HIST_SIZE];
    uint32_t sumB[S3_HIST_SIZE];
    uint32_t total;
} S3Histogram;

static void S3HistClear(S3Histogram *h) {
    memset(h->count, 0, sizeof(h->count));
    memset(h->sumR, 0, sizeof(h->sumR));
    memset(h->sumG, 0, sizeof(h->sumG));
    memset(h->sumB, 0, sizeof(h->sumB));
    h->total = 0;
}

static inline uint32_t S3Bin(uint8_t r, uint8_t g, uint8_t b) {
    const uint32_t sh = 8 - S3_HIST_BITS;
    return ((uint32_t)(r >> sh) << (2 * S3_HIST_BITS)) |
           ((uint32_t)(g >> sh) << S3_HIST_BITS) |
            (uint32_t)(b >> sh);
}

static void S3HistAdd(S3Histogram *h, uint8_t r, uint8_t g, uint8_t b) {
    uint32_t i = S3Bin(r, g, b);
    h->count[i]++;
    h->sumR[i] += r;
    h->sumG[i] += g;
    h->sumB[i] += b;
    h->total++;
}

/// 返回占比最高的 bin 的平均色（0..1，sRGB 编码值）与占比
static BOOL S3HistDominant(S3Histogram *h, float *r, float *g, float *b, float *ratio) {
    if (h->total == 0) return NO;
    uint32_t best = 0, bestCount = 0;
    for (uint32_t i = 0; i < S3_HIST_SIZE; i++) {
        if (h->count[i] > bestCount) { bestCount = h->count[i]; best = i; }
    }
    if (bestCount == 0) return NO;
    uint32_t c = h->count[best];
    *r = (float)h->sumR[best] / (float)c / 255.0f;
    *g = (float)h->sumG[best] / (float)c / 255.0f;
    *b = (float)h->sumB[best] / (float)c / 255.0f;
    *ratio = (float)bestCount / (float)h->total;
    return YES;
}

#pragma mark -

@interface S3FramebufferProbe () {
    CADisplayLink *_link;
    S3Histogram   _hist;
    uint32_t      _frames;
    BOOL          _started;
    uint64_t      _lastPublish;
    S3SharedLight _prev;
    int           _missStreak;
}
@end

@implementation S3FramebufferProbe

+ (instancetype)shared {
    static S3FramebufferProbe *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3FramebufferProbe new]; });
    return s;
}

- (BOOL)available { return _started; }
- (uint32_t)frames { return _frames; }

- (BOOL)start {
    if (_started) return YES;
    if (!S3OpenFramebuffer()) return NO;
    if (!S3ShmOpenWriter()) {
        NSLog(@"[S3Cam] shm open failed");
        return NO;
    }
    _started = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_link = [CADisplayLink displayLinkWithTarget:self selector:@selector(_tick:)];
        self->_link.preferredFrameRateRange = CAFrameRateRangeMake(24.0f, 30.0f, 30.0f);
        [self->_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        NSLog(@"[S3Cam] framebuffer probe started");
    });
    return YES;
}

- (void)stop {
    [_link invalidate];
    _link = nil;
    _started = NO;
}

- (void)_tick:(CADisplayLink *)link {
    S3IOSurfaceRef surf = NULL;
    uint32_t token = 0;
    BOOL swapped = NO;

    if (gSwapBegin && gSwapEnd) {
        if (gSwapBegin(gConn, &token) != KERN_SUCCESS) { gSwapBegin = NULL; }
        else swapped = YES;
    }

    kern_return_t kr = gGetSurface(gConn, 0, &surf);
    if (swapped && gSwapEnd) gSwapEnd(gConn);

    if (kr != KERN_SUCCESS || !surf) {
        if (++_missStreak > 30) _link.paused = YES;   // 拿不到就休眠，别烧 CPU
        return;
    }
    _missStreak = 0;

    uint32_t pf = IOSurfaceGetPixelFormat(surf);
    size_t w = IOSurfaceGetWidth(surf);
    size_t h = IOSurfaceGetHeight(surf);
    if (w < 16 || h < 16) { CFRelease((CFTypeRef)surf); return; }

    if (IOSurfaceLock(surf, S3_IOSURFACE_LOCK_READONLY, NULL) != 0) {
        CFRelease((CFTypeRef)surf);
        return;
    }

    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
    size_t bpr = IOSurfaceGetBytesPerRow(surf);

    // 只认 BGRA / RGBA 8bit。10bit HDR 缓冲（R10k / x444）暂不解析，直接降置信度。
    BOOL bgra = (pf == 'BGRA');
    BOOL rgba = (pf == 'RGBA');
    if (base && (bgra || rgba)) {
        S3HistClear(&_hist);
        uint8_t *px = (uint8_t *)base;

        for (size_t y = 0; y < h; y += S3_STEP) {
            const uint8_t *row = px + y * bpr;
            for (size_t x = 0; x < w; x += S3_STEP) {
                const uint8_t *p = row + x * 4;
                uint8_t r = bgra ? p[2] : p[0];
                uint8_t g = p[1];
                uint8_t b = bgra ? p[0] : p[2];
                S3HistAdd(&_hist, r, g, b);
            }
        }
    }
    IOSurfaceUnlock(surf, S3_IOSURFACE_LOCK_READONLY, NULL);
    CFRelease((CFTypeRef)surf);

    float r = 0, g = 0, b = 0, ratio = 0;
    if (!S3HistDominant(&_hist, &r, &g, &b, &ratio)) return;

    // 主色占比太低 = 屏幕上是复杂画面（普通取景），不是全屏纯色打光
    float conf = 0.0f;
    if (ratio > 0.10f) conf = S3Clampf((ratio - 0.10f) / 0.55f, 0.0f, 1.0f);

    S3SharedLight s;
    memset(&s, 0, sizeof(s));
    s.magic      = S3_SHM_MAGIC;
    s.hostTime   = mach_absolute_time();
    s.r          = S3SRGBToLinear(S3Clampf(r, 0, 1));
    s.g          = S3SRGBToLinear(S3Clampf(g, 0, 1));
    s.b          = S3SRGBToLinear(S3Clampf(b, 0, 1));
    s.brightness = 1.0f;
    s.confidence = conf;
    s.frames     = ++_frames;

    S3ShmPublish(s);
    _prev = s;
    _lastPublish = s.hostTime;
}

@end

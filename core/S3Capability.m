//
//  S3Capability.m
//

#import "S3Capability.h"
#import "S3Types.h"
#include <sys/sysctl.h>
#include <sys/utsname.h>
#include <unistd.h>
#include <dlfcn.h>

#pragma mark - 越狱形态与路径

typedef const char *(*S3JbrootFn)(const char *);

/// roothide 的 jbroot() 是弱取：同一份二进制在 rootless / rootful 下也能跑。
static S3JbrootFn S3JbrootSymbol(void) {
    static S3JbrootFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 已链到 libroothide 时全局符号表里就有
        fn = (S3JbrootFn)dlsym(RTLD_DEFAULT, "jbroot");
        if (!fn) {
            // 没链上就显式找一遍。roothide 的 libroot 会把这两个路径
            // 重定向到真正的 .jbroot-xxx，所以在设备上是能打开的。
            const char *cands[] = {
                "/usr/lib/libroothide.dylib",
                "@loader_path/.jbroot/usr/lib/libroothide.dylib",
                NULL
            };
            for (int i = 0; cands[i] && !fn; i++) {
                void *h = dlopen(cands[i], RTLD_LAZY);
                if (h) fn = (S3JbrootFn)dlsym(h, "jbroot");
            }
        }
    });
    return fn;
}

S3JBType S3DetectJBType(void) {
    static S3JBType t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (S3JbrootSymbol() != NULL) { t = S3JBTypeRootHide; return; }
        if (access("/var/jb", F_OK) == 0) { t = S3JBTypeRootless; return; }
        if (access("/Library/MobileSubstrate/DynamicLibraries", F_OK) == 0) {
            t = S3JBTypeRootful;
            return;
        }
        t = S3JBTypeTrollStore;
    });
    return t;
}

NSString *S3JBPath(NSString *path) {
    if (!path) return nil;
    switch (S3DetectJBType()) {
        case S3JBTypeRootHide: {
            S3JbrootFn fn = S3JbrootSymbol();
            if (fn) {
                const char *r = fn(path.UTF8String);
                if (r) return [NSString stringWithUTF8String:r];
            }
            return path;
        }
        case S3JBTypeRootless: {
            if ([path hasPrefix:@"/var/jb"]) return path;
            return [@"/var/jb" stringByAppendingString:path];
        }
        default:
            return path;
    }
}

NSString *S3SharedWritableDir(void) {
    static NSString *dir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *cands = @[
            @"/var/mobile/Library/Preferences",
            @"/var/tmp",
            @"/tmp"
        ];
        for (NSString *d in cands) {
            if (access(d.fileSystemRepresentation, W_OK) == 0) { dir = d; break; }
        }
        if (!dir) dir = NSTemporaryDirectory() ?: @"/tmp";
        NSLog(@"[S3Cam] shared dir → %@", dir);
    });
    return dir;
}

static NSString *S3JBTypeName(S3JBType t) {
    switch (t) {
        case S3JBTypeRootful:    return @"rootful";
        case S3JBTypeRootless:   return @"rootless(/var/jb)";
        case S3JBTypeRootHide:   return @"roothide(jbroot)";
        case S3JBTypeTrollStore: return @"trollstore";
    }
    return @"?";
}

#pragma mark - 档位矩阵

S3TierProfile S3TierProfileFor(S3PerfTier tier) {
    S3TierProfile p;
    memset(&p, 0, sizeof(p));
    switch (tier) {
        case S3PerfTierLite:
            // 不碰光照，只做帧替换。任何情况下都能跑。
            p.illumination = NO;  p.skinMask = NO; p.specular = NO;  p.noise = NO;
            p.awbDrift = NO;      p.exposureFollow = NO; p.jitter = NO;
            p.maskDownscale = 4;  p.maskRefreshEvery = 8;
            break;

        case S3PerfTierBalanced:
            // iPhone 7 默认：光照全开，但 mask 降 4 倍、每 2 帧刷一次、不出高光和噪声。
            p.illumination = YES; p.skinMask = YES; p.specular = NO; p.noise = NO;
            p.awbDrift = YES;     p.exposureFollow = YES; p.jitter = YES;
            p.maskDownscale = 4;  p.maskRefreshEvery = 2;
            break;

        case S3PerfTierFull:
        default:
            p.illumination = YES; p.skinMask = YES; p.specular = YES; p.noise = YES;
            p.awbDrift = YES;     p.exposureFollow = YES; p.jitter = YES;
            p.maskDownscale = 2;  p.maskRefreshEvery = 1;
            break;
    }
    return p;
}

@implementation S3Capability

+ (instancetype)shared {
    static S3Capability *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3Capability new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _systemVersion = [[UIDevice currentDevice] systemVersion] ?: @"0";
        _majorVersion = (NSInteger)[_systemVersion componentsSeparatedByString:@"."].firstObject.integerValue;

        struct utsname u;
        if (uname(&u) == 0 && u.machine[0] != '\0') {
            _machine = [NSString stringWithUTF8String:u.machine];
        } else {
            _machine = @"unknown";
        }
        if (!_machine) _machine = @"unknown";

        // iPhone9,x = iPhone 7 / 7 Plus（A10）。iPhone10,x = 8/X（A11），但 X 才有 TrueDepth。
        _isA10OrOlder = [self _machineIsAtMost:@"iPhone9"];

        // TrueDepth 从 iPhone X（iPhone10,3 / 10,6）开始
        _hasTrueDepth = [self _machineAtLeast:@"iPhone10,3"];

        _jbType = S3DetectJBType();
        _rootless = (_jbType != S3JBTypeRootful);
        // TrollStore 单 App 注入拿不到 SpringBoard，帧缓冲通道直接关掉
        _canInjectSpringBoard = (_jbType != S3JBTypeTrollStore);

        // A10 上 UIKit 打光占绝大多数，帧缓冲通道收益低、白耗电；
        // A12+ 上高端 SDK 用 Metal 刷屏的比例高，默认开。
        _recommendCustomFramebuffer = _canInjectSpringBoard && !_isA10OrOlder;

        if (_isA10OrOlder)      _recommendedTier = S3PerfTierBalanced;
        else if (_hasTrueDepth) _recommendedTier = S3PerfTierFull;
        else                    _recommendedTier = S3PerfTierBalanced;

        // 60Hz 屏留 1/3 给我们的余量：33.3 × 0.33 ≈ 11ms
        _frameBudgetMs = (_recommendedTier == S3PerfTierFull) ? 8.0 : 11.0;
    }
    return self;
}

#pragma mark - 机型比较

/// 把 "iPhone9,1" 拆成 (9, 1) 做比较
static BOOL S3ParseMachine(NSString *m, NSInteger *major, NSInteger *minor) {
    if (![m hasPrefix:@"iPhone"]) return NO;
    NSString *rest = [m substringFromIndex:6];
    NSArray *parts = [rest componentsSeparatedByString:@","];
    if (parts.count != 2) return NO;
    *major = [parts[0] integerValue];
    *minor = [parts[1] integerValue];
    return YES;
}

/// 是否 <= iPhone{maxMajor}
- (BOOL)_machineIsAtMost:(NSString *)threshold {
    NSInteger thMajor = 0, thMinor = 0;
    S3ParseMachine(threshold, &thMajor, &thMinor);
    NSInteger major = 0, minor = 0;
    if (!S3ParseMachine(_machine, &major, &minor)) return YES;  // 解析不了就保守按低端算
    if (major != thMajor) return major < thMajor;
    return minor <= thMinor;
}

- (BOOL)_machineAtLeast:(NSString *)threshold {
    NSInteger thMajor = 0, thMinor = 0;
    S3ParseMachine(threshold, &thMajor, &thMinor);
    NSInteger major = 0, minor = 0;
    if (!S3ParseMachine(_machine, &major, &minor)) return NO;
    if (major != thMajor) return major > thMajor;
    return minor >= thMinor;
}

- (NSString *)summary {
    return [NSString stringWithFormat:
            @"%@ / iOS %@ / %@ / %@ / tier=%ld budget=%.1fms / truedepth=%d sb=%d",
            _machine, _systemVersion,
            _isA10OrOlder ? @"A10-or-older" : (_hasTrueDepth ? @"A12+" : @"A11"),
            S3JBTypeName(_jbType),
            (long)_recommendedTier, _frameBudgetMs,
            _hasTrueDepth, _canInjectSpringBoard];
}

- (NSString *)jbrootPath {
    if (_jbType != S3JBTypeRootHide) return nil;
    S3JbrootFn fn = S3JbrootSymbol();
    if (!fn) return nil;
    const char *r = fn("/");
    return r ? [NSString stringWithUTF8String:r] : nil;
}

- (NSString *)environmentReport {
    NSMutableString *m = [NSMutableString string];
    [m appendFormat:@"machine      %@ (iOS %@)\n", _machine, _systemVersion];
    [m appendFormat:@"cpu          %@\n",
        _isA10OrOlder ? @"A10 or older (arm64, no PAC)"
                      : (_hasTrueDepth ? @"A12+ (arm64e, PAC)" : @"A11 (arm64)")];
    [m appendFormat:@"jb type      %@\n", S3JBTypeName(_jbType)];
    if (_jbType == S3JBTypeRootHide) {
        [m appendFormat:@"jbroot       %@\n", [self jbrootPath] ?: @"<unresolved>"];
        [m appendFormat:@"jbroot sym   %@\n", S3JbrootSymbol() ? @"dlsym ok" : @"missing"];
    }
    [m appendFormat:@"springboard  %@\n", _canInjectSpringBoard ? @"injectable" : @"no (trollstore only)"];
    [m appendFormat:@"config dir   %@\n", S3SharedWritableDir()];
    [m appendFormat:@"tier         %ld  (budget %.1fms)\n", (long)_recommendedTier, _frameBudgetMs];

    if (_isA10OrOlder && _jbType == S3JBTypeRootHide) {
        [m appendString:
            @"\nnote: A10 上跑不出 Dopamine。这台设备的 roothide 布局只可能来自\n"
            @"      roothide Bootstrap（TrollStore 半越狱）。若 SpringBoard 注入失败，\n"
            @"      请到 Bootstrap App 里确认 tweak 注入已启用，再 respring。"];
    }
    return m;
}

@end

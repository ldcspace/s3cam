//
//  S3Capability.h — 平台能力探测与性能档位
//
//  目标机型锁死 iPhone 7 (iPhone9,1 / 9,3) + iOS 15.x，但代码不能写死：
//  iPhone 7 是 A10 Fusion（PowerVR GT7600 Plus），纯 arm64（arm64e 从 A12 起），
//  前置 FaceTime HD 无 TrueDepth、AVCaptureSession 常用 1280×720@30 与 1920×1080@30 两档。
//
//  这直接决定三件事：
//    1) 不能出 arm64e slice —— 出了也没人用，白白翻倍包体
//    2) 没有深度数据 —— 光照合成只能用 2D 面光源模型，别想要法线图
//    3) GPU 预算紧 —— 1280×720 全帧跑两个 CIKernel 大约 8~14ms，
//       加上 App 自己的取景渲染就在 33ms 边缘，必须能自动降档
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "S3Types.h"

typedef NS_ENUM(NSInteger, S3PerfTier) {
    S3PerfTierLite     = 0,   // 只换帧，不做光照应答（最稳，任何机型）
    S3PerfTierBalanced = 1,   // 光照应答 + mask 降采样 + 隔帧缓存（A10/A11 默认）
    S3PerfTierFull     = 2,   // 全分辨率 mask + 高光 + 噪声（A12+）
};

/// 越狱形态。用户态路径布局有四种，代码要能一次编、到处跑。
typedef NS_ENUM(NSInteger, S3JBType) {
    S3JBTypeRootful    = 0,   // 老式，/Library/MobileSubstrate
    S3JBTypeRootless   = 1,   // /var/jb（Dopamine 3.x、palera1n rootless）
    S3JBTypeRootHide   = 2,   // jbroot 随机化（Dopamine-roothide、roothide Bootstrap）
    S3JBTypeTrollStore = 3,   // 无越狱，仅 TrollStore 注入单 App
};

// .xm 会按 C++ 编译，这些 C 函数必须 extern "C"，否则链接时找不到。
#ifdef __cplusplus
extern "C" {
#endif

FOUNDATION_EXPORT S3JBType S3DetectJBType(void);

/// 解析越狱路径。rootful 原样返回；rootless 加 /var/jb 前缀；
/// roothide 走 jbroot()（弱链接，没链到 libroothide 时退回原样）。
FOUNDATION_EXPORT NSString *S3JBPath(NSString *path);

/// 跨进程可写目录：/var/mobile/Library/Preferences → /var/tmp → 本进程 tmp
FOUNDATION_EXPORT NSString *S3SharedWritableDir(void);

#ifdef __cplusplus
}
#endif

/// 档位对应的行为矩阵，集中在这里，别散落到各个模块里
typedef struct {
    BOOL illumination;     // 是否做光照应答
    BOOL skinMask;         // 是否叠肤色约束
    BOOL specular;         // 是否做中心高光
    BOOL noise;            // 是否叠光子噪声
    BOOL awbDrift;         // 是否模拟 AWB 漂移
    BOOL exposureFollow;   // 是否模拟曝光联动
    BOOL jitter;           // 是否亚像素抖动
    int  maskDownscale;    // mask 计算降采样倍数（1 = 不降）
    int  maskRefreshEvery; // mask 每几帧重算一次
} S3TierProfile;

#ifdef __cplusplus
extern "C" {
#endif

FOUNDATION_EXPORT S3TierProfile S3TierProfileFor(S3PerfTier tier);

#ifdef __cplusplus
}
#endif



@interface S3Capability : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) NSString *machine;        // 例如 iPhone9,1
@property (nonatomic, readonly) NSString *systemVersion;  // 例如 15.7.1
@property (nonatomic, readonly) NSInteger majorVersion;

@property (nonatomic, readonly) BOOL isA10OrOlder;        // iPhone9,x 及更早
@property (nonatomic, readonly) BOOL hasTrueDepth;        // iPhone X 及后续
@property (nonatomic, readonly) S3JBType jbType;          // 越狱形态
@property (nonatomic, readonly) BOOL rootless;            // 兼容旧字段：jbType != rootful
@property (nonatomic, readonly) BOOL canInjectSpringBoard; // 帧缓冲采样通道是否可能可用
@property (nonatomic, readonly) BOOL recommendCustomFramebuffer; // 帧缓冲采样是否值得开

/// roothide 下 jbroot 的真实绝对路径（形如 /var/containers/Bundle/Application/.jbroot-XXXX）；
/// 其他形态返回 nil。重装越狱后这个值会变，写死路径的东西都会挂。
@property (nonatomic, readonly) NSString *jbrootPath;

/// 一行摘要，进日志用
- (NSString *)summary;

/// 多行环境报告，启动时打一次 + 面板可查
- (NSString *)environmentReport;

@property (nonatomic, readonly) S3PerfTier recommendedTier;

/// 建议的每帧渲染预算（毫秒）。由屏幕刷新率与档位共同决定。
@property (nonatomic, readonly) double frameBudgetMs;

/// 一行摘要，进日志用
- (NSString *)summary;

@end

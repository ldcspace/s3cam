#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const VCamPreferenceDomain;
FOUNDATION_EXPORT NSString * const VCamMediaPathKey;
FOUNDATION_EXPORT NSString * const VCamMediaTypeKey;
FOUNDATION_EXPORT NSString * const VCamEnabledKey;
FOUNDATION_EXPORT NSString * const VCamOffsetXKey;
FOUNDATION_EXPORT NSString * const VCamOffsetYKey;
FOUNDATION_EXPORT NSString * const VCamRotationKey;
FOUNDATION_EXPORT NSString * const VCamZoomKey;
FOUNDATION_EXPORT NSString * const VCamVideoPausedKey;
FOUNDATION_EXPORT NSString * const VCamRuntimeVersion;
/// 覆盖面板显示的运行时版本。ctor 用构建宏写入，避免版本号又变成写死的常量。
FOUNDATION_EXPORT void VCamSetRuntimeVersionOverride(NSString *version);

FOUNDATION_EXPORT id _Nullable VCamCopySetting(NSString *key);
FOUNDATION_EXPORT void VCamSetSetting(NSString *key, id _Nullable value);
FOUNDATION_EXPORT NSString *VCamMediaDirectory(void);
FOUNDATION_EXPORT void VCamObserveMediaSettings(dispatch_queue_t queue, dispatch_block_t changed);

// Runtime status is published by mediaserverd through Darwin notify (cross-sandbox), with a plist as supplemental detail.
FOUNDATION_EXPORT NSDictionary *VCamCopyRuntimeStatus(void);
FOUNDATION_EXPORT void VCamSetRuntimeStatus(NSString *key, id _Nullable value);
FOUNDATION_EXPORT void VCamResetRuntimeStatus(void);

NS_ASSUME_NONNULL_END

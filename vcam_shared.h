#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const VCamPreferenceDomain;
FOUNDATION_EXPORT NSString * const VCamMediaPathKey;
FOUNDATION_EXPORT NSString * const VCamMediaTypeKey;
FOUNDATION_EXPORT NSString * const VCamStreamURLKey;
FOUNDATION_EXPORT NSString * const VCamEnabledKey;
FOUNDATION_EXPORT NSString * const VCamOffsetXKey;
FOUNDATION_EXPORT NSString * const VCamOffsetYKey;
FOUNDATION_EXPORT NSString * const VCamRotationKey;
FOUNDATION_EXPORT NSString * const VCamZoomKey;
FOUNDATION_EXPORT NSString * const VCamVideoPausedKey;
// Face light (0.1.75): the picker pill samples a color from the live screen;
// the camera daemon tints detected faces as if lit by that screen.
FOUNDATION_EXPORT NSString * const VCamFaceLightEnabledKey;
FOUNDATION_EXPORT NSString * const VCamFaceLightIntensityKey;
// Packed 0xRRGGBB as a number, written ~20 Hz by the color picker.
FOUNDATION_EXPORT NSString * const VCamFaceLightColorKey;
// Picker pill position in normalized screen coordinates (0..1, +Y down),
// so the light source direction can follow where the user aims the picker.
FOUNDATION_EXPORT NSString * const VCamFaceLightPickerXKey;
FOUNDATION_EXPORT NSString * const VCamFaceLightPickerYKey;
// Image enhancement / color grading controls inside the Light panel:
FOUNDATION_EXPORT NSString * const VCamExposureEVKey;      // -2.0 .. +2.0 (default 0.0)
FOUNDATION_EXPORT NSString * const VCamBrightnessKey;      // -0.5 .. +0.5 (default 0.0)
FOUNDATION_EXPORT NSString * const VCamContrastKey;        //  0.5 ..  2.0 (default 1.0)
FOUNDATION_EXPORT NSString * const VCamSaturationKey;      //  0.0 ..  2.0 (default 1.0)
FOUNDATION_EXPORT NSString * const VCamWarmthKey;          // -1.0 .. +1.0 (default 0.0)
FOUNDATION_EXPORT NSString * const VCamFlashReleaseEnabledKey; // BOOL (default YES, 101 flash fade/neutral release)
FOUNDATION_EXPORT NSString * const VCamRuntimeVersion;

FOUNDATION_EXPORT id _Nullable VCamCopySetting(NSString *key);
FOUNDATION_EXPORT void VCamSetSetting(NSString *key, id _Nullable value);
FOUNDATION_EXPORT NSString *VCamMediaDirectory(void);

// Runtime status is published by mediaserverd through Darwin notify (cross-sandbox), with a plist as supplemental detail.
FOUNDATION_EXPORT NSDictionary *VCamCopyRuntimeStatus(void);
FOUNDATION_EXPORT void VCamSetRuntimeStatus(NSString *key, id _Nullable value);
FOUNDATION_EXPORT void VCamResetRuntimeStatus(void);

// SpringBoard decodes local video and OBS/HLS streams and publishes the latest
// frame. The camera daemon cannot host AVAssetReader/AVPlayer for these paths,
// so it only consumes this shared surface.
FOUNDATION_EXPORT void VCamPublishVideoFrame(uint32_t surfaceID, uint32_t width, uint32_t height, uint32_t sequence);
FOUNDATION_EXPORT BOOL VCamCopyVideoFrame(uint32_t *surfaceID, uint32_t *width, uint32_t *height, uint32_t *sequence);
FOUNDATION_EXPORT int VCamRegisterFrameSequenceHandler(dispatch_queue_t queue, dispatch_block_t handler);
FOUNDATION_EXPORT void VCamCancelNotifyToken(int token);
FOUNDATION_EXPORT void VCamPublishDecoderDetail(NSString * _Nullable detail);
FOUNDATION_EXPORT NSString * _Nullable VCamCopyDecoderDetail(void);

// High-frequency single-register Darwin notify fast channel for Face Light
// (com.tinysweet.vcamios.facelight.faststate) so live screen color sampling in
// SpringBoard reaches mediaserverd/cameracaptured without plist/multi-chunk overhead.
FOUNDATION_EXPORT void VCamPublishFastFaceLightState(BOOL enabled, uint32_t colorRGB, CGFloat intensity, CGFloat pickerX, CGFloat pickerY);
FOUNDATION_EXPORT BOOL VCamReadFastFaceLightState(BOOL * _Nullable enabledOut, uint32_t * _Nullable colorRGBOut, CGFloat * _Nullable intensityOut, CGFloat * _Nullable pickerXOut, CGFloat * _Nullable pickerYOut);
FOUNDATION_EXPORT int VCamRegisterFastFaceLightHandler(dispatch_queue_t queue, dispatch_block_t handler);

// Cross-process full telemetry & error reset requested from the floating log overlay
// so switching to a new app starts with clean counters and zero stale alerts.
FOUNDATION_EXPORT void VCamRequestTelemetryReset(void);
FOUNDATION_EXPORT int VCamRegisterTelemetryResetHandler(dispatch_queue_t queue, dispatch_block_t handler);

NS_ASSUME_NONNULL_END

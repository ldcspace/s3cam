#import "image_utils.h"
#import "vcam_shared.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

// Replacing live camera frames with video/OBS content makes continuous AF hunt
// forever (contrast keeps changing). While VCam replacement is on, pin focus
// (mode + lens position) and ignore app requests to re-enable AF.
//
// Symptom this targets: preview oscillating blur↔sharp like AF hunting. That
// happens when Continuous AF still runs on the physical lens, and is most
// visible when a few camera frames skip replacement and leak the live buffer.
static BOOL VCamReplacementActive(void) {
    return [VCamCopySetting(VCamEnabledKey) boolValue];
}

static float sPinnedLensPosition = NAN;
static BOOL sHasPinnedLens = NO;

static void VCamResetPinnedLens(void) {
    sPinnedLensPosition = NAN;
    sHasPinnedLens = NO;
}

static void VCamLockFocusOnDevice(AVCaptureDevice *device) {
    if (!device) return;
    if (![device isFocusModeSupported:AVCaptureFocusModeLocked]) return;

    BOOL needsLock = device.focusMode != AVCaptureFocusModeLocked ||
                     device.isAdjustingFocus ||
                     (device.isSmoothAutoFocusSupported && device.smoothAutoFocusEnabled) ||
                     device.isSubjectAreaChangeMonitoringEnabled;
    if (!needsLock && sHasPinnedLens &&
        [device isLockingFocusWithCustomLensPositionSupported] &&
        fabsf(device.lensPosition - sPinnedLensPosition) > 0.002f) {
        needsLock = YES;
    }
    if (!needsLock) return;

    NSError *error = nil;
    if (![device lockForConfiguration:&error]) {
        VCamSetRuntimeStatus(@"focusLockError", error.localizedDescription ?: @"lockForConfiguration failed");
        return;
    }

    if (device.isSmoothAutoFocusSupported) device.smoothAutoFocusEnabled = NO;
    device.subjectAreaChangeMonitoringEnabled = NO;

    if ([device isLockingFocusWithCustomLensPositionSupported]) {
        if (!sHasPinnedLens || isnan(sPinnedLensPosition)) {
            sPinnedLensPosition = device.lensPosition;
            sHasPinnedLens = YES;
        }
        [device setFocusModeLockedWithLensPosition:sPinnedLensPosition completionHandler:nil];
    } else {
        device.focusMode = AVCaptureFocusModeLocked;
    }

    [device unlockForConfiguration];
    VCamSetRuntimeStatus(@"focusLock", @"locked");
    VCamSetRuntimeStatus(@"focusLens", @(sHasPinnedLens ? sPinnedLensPosition : device.lensPosition));
}

static void VCamLockCameraFocusIfNeeded(void) {
    static dispatch_queue_t sFocusLockQueue = nil;
    static dispatch_once_t sFocusQueueOnce;
    static CFTimeInterval sLastFocusLockDispatchAt = 0.0;
    dispatch_once(&sFocusQueueOnce, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        sFocusLockQueue = dispatch_queue_create("com.tinysweet.vcam.focus-lock", attr);
    });

    CFTimeInterval now = CACurrentMediaTime();
    if (sLastFocusLockDispatchAt > 0.0 && now - sLastFocusLockDispatchAt < 0.75) {
        return;
    }
    sLastFocusLockDispatchAt = now;

    dispatch_async(sFocusLockQueue, ^{
        @autoreleasepool {
            @try {
                if (!VCamReplacementActive()) {
                    VCamResetPinnedLens();
                    return;
                }

                NSMutableArray *types = [NSMutableArray arrayWithObjects:
                    AVCaptureDeviceTypeBuiltInWideAngleCamera,
                    AVCaptureDeviceTypeBuiltInUltraWideCamera,
                    AVCaptureDeviceTypeBuiltInTelephotoCamera,
                    nil];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wpartial-availability"
                if (@available(iOS 13.0, *)) {
                    [types addObject:AVCaptureDeviceTypeBuiltInDualWideCamera];
                    [types addObject:AVCaptureDeviceTypeBuiltInTripleCamera];
                }
                if (@available(iOS 10.2, *)) {
                    [types addObject:AVCaptureDeviceTypeBuiltInDualCamera];
                }
#pragma clang diagnostic pop

                NSArray<AVCaptureDevice *> *devices =
                    [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types
                                                                          mediaType:AVMediaTypeVideo
                                                                           position:AVCaptureDevicePositionUnspecified].devices;
                for (AVCaptureDevice *device in devices) {
                    VCamLockFocusOnDevice(device);
                }
            } @catch (NSException *exception) {
                VCamSetRuntimeStatus(@"focusLockError", exception.reason ?: @"focus lock exception");
            }
        }
    });
}

%group VCamFocusHooks
%hook AVCaptureDevice

- (void)setFocusMode:(AVCaptureFocusMode)mode {
    if (VCamReplacementActive() &&
        (mode == AVCaptureFocusModeContinuousAutoFocus || mode == AVCaptureFocusModeAutoFocus) &&
        [self isFocusModeSupported:AVCaptureFocusModeLocked]) {
        mode = AVCaptureFocusModeLocked;
    }
    %orig(mode);
}

- (void)setFocusModeLockedWithLensPosition:(float)lensPosition completionHandler:(void (^)(CMTime))handler {
    if (VCamReplacementActive()) {
        if ((!sHasPinnedLens || !isfinite(sPinnedLensPosition)) &&
            isfinite(lensPosition) && lensPosition >= 0.0f && lensPosition <= 1.0f) {
            sPinnedLensPosition = lensPosition;
            sHasPinnedLens = YES;
        }
        if (sHasPinnedLens && isfinite(sPinnedLensPosition)) {
            lensPosition = sPinnedLensPosition;
        }
    }
    %orig(lensPosition, handler);
}

- (void)setFocusPointOfInterest:(CGPoint)point {
    if (VCamReplacementActive()) return;
    %orig(point);
}

- (void)setSmoothAutoFocusEnabled:(BOOL)enabled {
    if (VCamReplacementActive()) enabled = NO;
    %orig(enabled);
}

- (void)setSubjectAreaChangeMonitoringEnabled:(BOOL)enabled {
    if (VCamReplacementActive()) enabled = NO;
    %orig(enabled);
}

- (void)setAutoFocusRangeRestriction:(AVCaptureAutoFocusRangeRestriction)restriction {
    if (VCamReplacementActive()) {
        %orig(AVCaptureAutoFocusRangeRestrictionNone);
        return;
    }
    %orig(restriction);
}

%end
%end

static const void *kVCamOutputTagKey = &kVCamOutputTagKey;
static const void *kVCamOutputClientKey = &kVCamOutputClientKey;

static NSString *VCamShortNodeLabelForClassName(NSString *clsName) {
    if (clsName.length == 0) return @"Node";
    if ([clsName containsString:@"RemoteQueue"]) return @"RemoteQ";
    if ([clsName containsString:@"PixelTransfer"]) return @"PixelXfer";
    if ([clsName containsString:@"StillImage"]) return @"Still";
    if ([clsName containsString:@"Preview"]) return @"Preview";
    if ([clsName containsString:@"FanOut"]) return @"FanOut";
    if ([clsName containsString:@"VIS"]) return @"VIS";
    if ([clsName containsString:@"Capture"]) return @"Capture";
    NSString *s = clsName;
    if ([s hasPrefix:@"BW"]) s = [s substringFromIndex:2];
    if ([s hasSuffix:@"Node"] && s.length > 4) s = [s substringToIndex:s.length - 4];
    if (s.length > 14) s = [s substringToIndex:14];
    return s.length ? s : @"Node";
}

static NSString *VCamTryReadBundleIDFromObject(id obj) {
    if (!obj) return nil;
    SEL sels[3] = {
        sel_registerName("clientApplicationID"),
        sel_registerName("applicationID"),
        sel_registerName("clientID"),
    };
    for (int i = 0; i < 3; i++) {
        if ([obj respondsToSelector:sels[i]]) {
            id val = ((id (*)(id, SEL))objc_msgSend)(obj, sels[i]);
            if ([val isKindOfClass:NSString.class]) {
                NSString *str = (NSString *)val;
                if (str.length >= 3 && [str containsString:@"."]) return str;
            }
        }
    }
    return nil;
}

static void VCamResolveOutputContext(id output, NSString **nodeTagOut, NSString **clientAppIDOut) {
    NSString *cachedTag = objc_getAssociatedObject(output, kVCamOutputTagKey);
    NSString *cachedClient = objc_getAssociatedObject(output, kVCamOutputClientKey);
    if (!cachedTag) {
        NSString *tag = @"Node";
        NSString *client = @"";
        @try {
            SEL nodeSel = sel_registerName("node");
            id node = [output respondsToSelector:nodeSel]
                ? ((id (*)(id, SEL))objc_msgSend)(output, nodeSel)
                : nil;
            if (node) {
                tag = VCamShortNodeLabelForClassName(NSStringFromClass([node class]));
                NSString *found = VCamTryReadBundleIDFromObject(node);
                if (!found) {
                    SEL graphSel = sel_registerName("graph");
                    id graph = [node respondsToSelector:graphSel]
                        ? ((id (*)(id, SEL))objc_msgSend)(node, graphSel)
                        : nil;
                    found = VCamTryReadBundleIDFromObject(graph);
                }
                if (found.length > 0) client = found;
            }
        } @catch (NSException *exception) {
            (void)exception;
        }
        cachedTag = tag;
        cachedClient = client;
        objc_setAssociatedObject(output, kVCamOutputTagKey, cachedTag, OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(output, kVCamOutputClientKey, cachedClient, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    if (nodeTagOut) *nodeTagOut = cachedTag;
    if (clientAppIDOut) *clientAppIDOut = (cachedClient.length > 0) ? cachedClient : nil;
}

// BWNodeOutput is declared by Apple's private CMCapture framework. On some
// iOS builds it is not registered when a camera daemon first loads third-party
// tweaks. Load CMCapture explicitly, then install the Logos group only after
// the class and selector are confirmed to exist.
%group VCamCaptureHooks

%hook BWNodeOutput

- (void)emitSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    unsigned int mediaType = ((unsigned int (*)(id, SEL))objc_msgSend)(self, sel_registerName("mediaType"));
    if (mediaType != 'vide') {
        %orig(sampleBuffer);
        return;
    }

    static dispatch_once_t sFirstVideoBuffer;
    dispatch_once(&sFirstVideoBuffer, ^{
        CVPixelBufferRef firstBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
        NSString *dimensions = firstBuffer
            ? [NSString stringWithFormat:@"%zux%zu", CVPixelBufferGetWidth(firstBuffer), CVPixelBufferGetHeight(firstBuffer)]
            : @"unavailable";
        VCamSetRuntimeStatus(@"cameraFramesSeen", @YES);
        VCamSetRuntimeStatus(@"firstCameraFrameAt", [NSDate date]);
        VCamSetRuntimeStatus(@"cameraFrameSize", dimensions);
        NSLog(@"[VCam] first video frame reached BWNodeOutput (%@)", dimensions);
    });

    CVPixelBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!imageBuffer) {
        %orig(sampleBuffer);
        return;
    }

    @autoreleasepool {
        static CFTimeInterval sLastFrameAt = 0.0;
        CFTimeInterval now = CACurrentMediaTime();
        if (sLastFrameAt > 0.0) VCamReportCameraFrameInterval((now - sLastFrameAt) * 1000.0);
        sLastFrameAt = now;
        loadReplacementMedia();
        VCamLockCameraFocusIfNeeded();
        // CIContext renders directly to CVPixelBuffer. Locking the base address
        // is only needed for CPU byte access and can force costly synchronization
        // on GPU-backed camera buffers, causing preview stutter.
        @try {
            NSString *nodeTag = nil;
            NSString *clientAppID = nil;
            VCamResolveOutputContext(self, &nodeTag, &clientAppID);
            drawReplacementOntoBufferWithContext(imageBuffer, nodeTag, clientAppID);
        } @catch (NSException *exception) {
            VCamSetRuntimeStatus(@"renderError", exception.reason ?: @"Unknown render exception");
            NSLog(@"[VCam] Failed to render replacement media: %@", exception);
        }
    }

    %orig(sampleBuffer);
}

%end
%end

static void *sCMCaptureHandle = NULL;
static BOOL sVCamHookInstalled = NO;
static NSUInteger sVCamHookAttempts = 0;

static void VCamTryInstallCaptureHook(void) {
    if (sVCamHookInstalled) return;
    sVCamHookAttempts++;

    if (!sCMCaptureHandle) {
        sCMCaptureHandle = dlopen("/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture", RTLD_NOW | RTLD_GLOBAL);
        if (!sCMCaptureHandle) {
            // Keep the fallback for OS builds exposing the framework through a different dyld path.
            sCMCaptureHandle = dlopen("/System/Library/PrivateFrameworks/CMCapture.framework", RTLD_NOW | RTLD_GLOBAL);
        }
    }

    Class outputClass = objc_getClass("BWNodeOutput");
    SEL outputSelector = sel_registerName("emitSampleBuffer:");
    Method outputMethod = outputClass ? class_getInstanceMethod(outputClass, outputSelector) : NULL;

    if (outputClass && outputMethod) {
        %init(VCamCaptureHooks);
        static dispatch_once_t onceFocusHooks;
        dispatch_once(&onceFocusHooks, ^{
            %init(VCamFocusHooks);
            NSLog(@"[VCam] installed AVCaptureDevice focus-lock hooks");
        });
        sVCamHookInstalled = YES;
        VCamSetRuntimeStatus(@"hookState", @"installed");
        VCamSetRuntimeStatus(@"hookInstalledAt", [NSDate date]);
        VCamSetRuntimeStatus(@"hookAttempts", @(sVCamHookAttempts));
        NSLog(@"[VCam] installed BWNodeOutput emitSampleBuffer: hook from CMCapture");
        return;
    }

    NSString *state = outputClass ? @"selector-not-found" : @"class-not-found";
    VCamSetRuntimeStatus(@"hookState", state);
    VCamSetRuntimeStatus(@"hookAttempts", @(sVCamHookAttempts));
    if (!outputClass) {
        const char *error = dlerror();
        VCamSetRuntimeStatus(@"hookDetail", error ? [NSString stringWithUTF8String:error] : @"BWNodeOutput is not registered yet");
    } else {
        VCamSetRuntimeStatus(@"hookDetail", @"BWNodeOutput exists but emitSampleBuffer: is missing");
    }

    // Retry while the camera daemon is still bringing up its capture framework stack.
    if (sVCamHookAttempts < 30) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            VCamTryInstallCaptureHook();
        });
    } else {
        VCamSetRuntimeStatus(@"hookState", @"failed");
    }
}

%ctor {
    @autoreleasepool {
        VCamResetRuntimeStatus();
        NSString *processName = NSProcessInfo.processInfo.processName;
        NSLog(@"[VCam] camera daemon tweak loaded in %@; CMCapture hook installation starting", processName);
        VCamTryInstallCaptureHook();
    }
}

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import "vcam_menu.h"
#ifndef S3_TRICOLOR_OFF
#import "core/S3ScreenProbe.h"
#import "core/S3LightPublisher.h"
#import "core/S3Config.h"
#endif

@interface SBVolumeHardwareButtonActions : NSObject
- (void)volumeIncreasePressDownWithModifiers:(long long)modifiers;
- (void)volumeDecreasePressDownWithModifiers:(long long)modifiers;
- (void)volumeIncreasePressUp;
- (void)volumeDecreasePressUp;
- (void)cancelVolumePress;
@end

typedef NS_ENUM(NSUInteger, VCamVolumeKey) {
    VCamVolumeKeyIncrease = 0,
    VCamVolumeKeyDecrease
};

static const int64_t VCamVolumeHoldDelay = 3 * NSEC_PER_SEC;
static BOOL sVolumeKeyDown[2];
static NSUInteger sVolumePressGeneration[2];
static BOOL sVolumeHoldTriggered = NO;
static NSUInteger sVolumeHookAttempts = 0;
static BOOL sVolumeHooksInstalled = NO;

static void VCamBeginVolumePress(VCamVolumeKey key) {
    NSUInteger generation;
    @synchronized ([VCamMenuPresenter class]) {
        // Ignore hardware repeats while the same key is still held.
        if (sVolumeKeyDown[key]) return;
        sVolumeKeyDown[key] = YES;
        generation = ++sVolumePressGeneration[key];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, VCamVolumeHoldDelay), dispatch_get_main_queue(), ^{
        @synchronized ([VCamMenuPresenter class]) {
            if (!sVolumeKeyDown[key] || sVolumePressGeneration[key] != generation || sVolumeHoldTriggered) return;
            // Two overlapping holds should toggle the menu only once.
            sVolumeHoldTriggered = YES;
        }
        [VCamMenuPresenter toggleMenu];
    });
}

static void VCamEndVolumePress(VCamVolumeKey key) {
    @synchronized ([VCamMenuPresenter class]) {
        sVolumeKeyDown[key] = NO;
        if (!sVolumeKeyDown[VCamVolumeKeyIncrease] && !sVolumeKeyDown[VCamVolumeKeyDecrease]) {
            sVolumeHoldTriggered = NO;
        }
    }
}

static void VCamCancelVolumePresses(void) {
    @synchronized ([VCamMenuPresenter class]) {
        sVolumeKeyDown[VCamVolumeKeyIncrease] = NO;
        sVolumeKeyDown[VCamVolumeKeyDecrease] = NO;
        sVolumeHoldTriggered = NO;
    }
}

%group VCamVolumeHoldHooks
%hook SBVolumeHardwareButtonActions

- (void)volumeIncreasePressDownWithModifiers:(long long)modifiers {
    VCamBeginVolumePress(VCamVolumeKeyIncrease);
    %orig(modifiers);
}

- (void)volumeDecreasePressDownWithModifiers:(long long)modifiers {
    VCamBeginVolumePress(VCamVolumeKeyDecrease);
    %orig(modifiers);
}

- (void)volumeIncreasePressUp {
    VCamEndVolumePress(VCamVolumeKeyIncrease);
    %orig;
}

- (void)volumeDecreasePressUp {
    VCamEndVolumePress(VCamVolumeKeyDecrease);
    %orig;
}

%end
%end

%group VCamVolumeCancelHook
%hook SBVolumeHardwareButtonActions

- (void)cancelVolumePress {
    VCamCancelVolumePresses();
    %orig;
}

%end
%end

static void VCamTryInstallVolumeHoldHooks(void) {
    if (sVolumeHooksInstalled) return;
    sVolumeHookAttempts++;

    Class actionsClass = objc_getClass("SBVolumeHardwareButtonActions");
    if (actionsClass &&
        class_getInstanceMethod(actionsClass, @selector(volumeIncreasePressDownWithModifiers:)) &&
        class_getInstanceMethod(actionsClass, @selector(volumeDecreasePressDownWithModifiers:)) &&
        class_getInstanceMethod(actionsClass, @selector(volumeIncreasePressUp)) &&
        class_getInstanceMethod(actionsClass, @selector(volumeDecreasePressUp))) {
        %init(VCamVolumeHoldHooks);
        if (class_getInstanceMethod(actionsClass, @selector(cancelVolumePress))) {
            %init(VCamVolumeCancelHook);
        }
        sVolumeHooksInstalled = YES;
        NSLog(@"[VCam] Installed three-second volume hold hooks");
        return;
    }

    if (sVolumeHookAttempts < 120) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
            VCamTryInstallVolumeHoldHooks();
        });
    } else {
        NSLog(@"[VCam] Could not install volume hold hooks: press or release methods unavailable");
    }
}

%ctor {
    @autoreleasepool {
        NSLog(@"[VCam] SpringBoard menu tweak loaded");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
            [VCamMenuPresenter installOverlay];
            VCamTryInstallVolumeHoldHooks();
        });
    }
}

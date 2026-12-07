#import "vcam_menu.h"
#import "core/S3ScreenProbe.h"
#import "vcam_shared.h"
#import "vcam_shm.h"
#import <PhotosUI/PhotosUI.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>
#import <math.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <sys/stat.h>
#import <objc/message.h>
#import <objc/runtime.h>

typedef NS_ENUM(NSInteger, VCamSubmenuMode) {
    VCamSubmenuModeMain = 0,
    VCamSubmenuModeAdjust,
    VCamSubmenuModeLight,
    VCamSubmenuModePhotoSlots,
    VCamSubmenuModeVideoSlots
};

@interface VCamMenuViewController : UIViewController <PHPickerViewControllerDelegate, UIGestureRecognizerDelegate>
- (void)setMenuVisible:(BOOL)visible;
@end

@interface VCamPassThroughView : UIView
@property (nonatomic, weak) UIView *floatingControl;
@property (nonatomic, weak) UIView *activePanel;
@property (nonatomic, weak) UIView *colorPicker;
@property (nonatomic, weak) UIView *logOverlay;
@property (nonatomic) BOOL menuVisible;
- (UIView *)interactiveSubviewAtPoint:(CGPoint)point withEvent:(UIEvent *)event;
@end

@implementation VCamPassThroughView
- (UIView *)interactiveSubviewAtPoint:(CGPoint)point withEvent:(UIEvent *)event {
    // Respect actual front-to-back Z-order so whichever overlay element was
    // brought to front wins overlapping hits, and expand touch slop around the
    // compact floating pill & color picker so edge taps/drags never miss.
    for (UIView *subview in [self.subviews reverseObjectEnumerator]) {
        if (subview.hidden || !subview.userInteractionEnabled || subview.alpha < 0.01) continue;
        if (subview == self.floatingControl || subview == self.colorPicker) {
            CGPoint localPoint = [subview convertPoint:point fromView:self];
            if (CGRectContainsPoint(CGRectInset(subview.bounds, -12.0, -12.0), localPoint)) {
                return subview;
            }
        } else if (subview == self.activePanel || subview == self.logOverlay) {
            CGPoint localPoint = [subview convertPoint:point fromView:self];
            if (CGRectContainsPoint(subview.bounds, localPoint)) {
                UIView *candidate = [subview hitTest:localPoint withEvent:event];
                return candidate ?: subview;
            }
        }
    }
    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.menuVisible) return YES;
    return [self interactiveSubviewAtPoint:point withEvent:event] != nil;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.menuVisible) return [super hitTest:point withEvent:event];
    return [self interactiveSubviewAtPoint:point withEvent:event];
}
@end

@interface VCamOverlayWindow : UIWindow
@property (nonatomic) BOOL allowsKeyWindow;
@end

@implementation VCamOverlayWindow
- (BOOL)canBecomeKeyWindow { return self.allowsKeyWindow; }

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    VCamPassThroughView *rootView = (VCamPassThroughView *)self.rootViewController.view;
    if (rootView && !rootView.menuVisible) {
        CGPoint rootPoint = [rootView convertPoint:point fromView:self];
        return [rootView pointInside:rootPoint withEvent:event];
    }
    return [super pointInside:point withEvent:event];
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    VCamPassThroughView *rootView = (VCamPassThroughView *)self.rootViewController.view;
    if (rootView && !rootView.menuVisible) {
        CGPoint rootPoint = [rootView convertPoint:point fromView:self];
        return [rootView hitTest:rootPoint withEvent:event];
    }
    return [super hitTest:point withEvent:event];
}
@end

static VCamOverlayWindow *sOverlayWindow = nil;
// Keep a weak reference to the SpringBoard window that was active before VCam
// temporarily presents its menu. The always-on pass-through overlay must not
// become the key window, otherwise its full-screen controller can participate
// in SpringBoard orientation decisions.
static __weak UIWindow *sPreviousKeyWindow = nil;
static BOOL sMenuVisible = NO;
static BOOL sPendingMenuPresentation = NO;
static NSUInteger sOverlayInstallAttempts = 0;
// Fixed default fine-tuning steps (by Ljx): move 2%, zoom 0.02x.
static const CGFloat VCamDefaultMoveStep = 0.02;
static const CGFloat VCamDefaultZoomStep = 0.02;
static NSString * const VCamMovieTypeIdentifier = @"public.movie";
static NSString * const VCamImageTypeIdentifier = @"public.image";
static NSString * const VCamOffsetCoordinateVersionKey = @"OffsetCoordinateVersion";
#define VCAM_MEDIA_SLOT_COUNT 6

static BOOL VCamIsPlaybackMediaType(NSString *mediaType) {
    return [mediaType isKindOfClass:[NSString class]] &&
        ([mediaType isEqualToString:@"video"] || [mediaType isEqualToString:@"stream"]);
}

// Current face light intensity (0.0..2.0), clamped; 1.0 when unset.
// A stored 0.0 is a valid "off" state and must not be promoted back to 1.0.
static CGFloat VCamFaceLightIntensityValue(void) {
    id value = VCamCopySetting(VCamFaceLightIntensityKey);
    CGFloat intensity = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 1.0;
    return MAX(0.0, MIN(2.0, intensity));
}

static CGFloat VCamSettingDouble(NSString *key, CGFloat fallback, CGFloat minVal, CGFloat maxVal) {
    id value = VCamCopySetting(key);
    CGFloat num = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : fallback;
    return MAX(minVal, MIN(maxVal, num));
}

static NSString *VCamPhotoSlotKey(NSInteger index) {
    return [NSString stringWithFormat:@"PhotoSlot_%ld", (long)index];
}

static NSString *VCamVideoSlotKey(NSInteger index) {
    return [NSString stringWithFormat:@"VideoSlot_%ld", (long)index];
}

static NSString *VCamVideoSlotTransformKey(NSInteger index) {
    return [NSString stringWithFormat:@"VideoSlotTransform_%ld", (long)index];
}

typedef struct {
    CGFloat offsetX;
    CGFloat offsetY;
    CGFloat zoom;
    NSInteger rotation;
} VCamVideoTransform;

static VCamVideoTransform VCamDefaultVideoTransform(void) {
    VCamVideoTransform t = { 0.0, 0.0, 1.0, 0 };
    return t;
}

static VCamVideoTransform VCamClampVideoTransform(VCamVideoTransform t) {
    if (!isfinite(t.offsetX)) t.offsetX = 0.0;
    if (!isfinite(t.offsetY)) t.offsetY = 0.0;
    if (!isfinite(t.zoom)) t.zoom = 1.0;
    t.offsetX = MAX(-1.0, MIN(1.0, t.offsetX));
    t.offsetY = MAX(-1.0, MIN(1.0, t.offsetY));
    t.zoom = MAX(0.1, MIN(10.0, t.zoom));
    t.rotation = ((t.rotation % 360) + 360) % 360;
    return t;
}

static VCamVideoTransform VCamCurrentVideoTransform(void) {
    VCamVideoTransform t = VCamDefaultVideoTransform();
    id xVal = VCamCopySetting(VCamOffsetXKey);
    id yVal = VCamCopySetting(VCamOffsetYKey);
    id zVal = VCamCopySetting(VCamZoomKey);
    id rVal = VCamCopySetting(VCamRotationKey);
    if ([xVal respondsToSelector:@selector(doubleValue)]) t.offsetX = [xVal doubleValue];
    if ([yVal respondsToSelector:@selector(doubleValue)]) t.offsetY = [yVal doubleValue];
    if ([zVal respondsToSelector:@selector(doubleValue)]) t.zoom = [zVal doubleValue];
    if ([rVal respondsToSelector:@selector(integerValue)]) t.rotation = [rVal integerValue];
    return VCamClampVideoTransform(t);
}

static void VCamApplyVideoTransform(VCamVideoTransform transform) {
    VCamVideoTransform clamped = VCamClampVideoTransform(transform);
    VCamSetSetting(VCamOffsetXKey, @(clamped.offsetX));
    VCamSetSetting(VCamOffsetYKey, @(clamped.offsetY));
    VCamSetSetting(VCamZoomKey, @(clamped.zoom));
    VCamSetSetting(VCamRotationKey, @(clamped.rotation));
}

static void VCamSaveTransformForVideoSlot(NSInteger slotIndex, VCamVideoTransform transform) {
    if (slotIndex < 0 || slotIndex >= VCAM_MEDIA_SLOT_COUNT) return;
    VCamVideoTransform clamped = VCamClampVideoTransform(transform);
    NSString *encoded = [NSString stringWithFormat:@"%.6f,%.6f,%.6f,%ld",
                         (double)clamped.offsetX,
                         (double)clamped.offsetY,
                         (double)clamped.zoom,
                         (long)clamped.rotation];
    VCamSetSetting(VCamVideoSlotTransformKey(slotIndex), encoded);
}

static BOOL VCamLoadTransformForVideoSlot(NSInteger slotIndex, VCamVideoTransform *outTransform) {
    if (slotIndex < 0 || slotIndex >= VCAM_MEDIA_SLOT_COUNT) return NO;
    id raw = VCamCopySetting(VCamVideoSlotTransformKey(slotIndex));
    if (![raw isKindOfClass:NSString.class]) return NO;
    NSArray<NSString *> *parts = [(NSString *)raw componentsSeparatedByString:@","];
    if (parts.count < 3) return NO;

    double x = 0.0, y = 0.0, z = 1.0;
    NSScanner *sx = [NSScanner scannerWithString:parts[0]];
    NSScanner *sy = [NSScanner scannerWithString:parts[1]];
    NSScanner *sz = [NSScanner scannerWithString:parts[2]];
    if (![sx scanDouble:&x] || ![sy scanDouble:&y] || ![sz scanDouble:&z]) return NO;
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return NO;

    NSInteger rot = 0;
    if (parts.count >= 4) {
        NSInteger parsedRot = 0;
        NSScanner *sr = [NSScanner scannerWithString:parts[3]];
        if ([sr scanInteger:&parsedRot]) rot = parsedRot;
    }

    VCamVideoTransform t = { (CGFloat)x, (CGFloat)y, (CGFloat)z, rot };
    if (outTransform) *outTransform = VCamClampVideoTransform(t);
    return YES;
}

static NSInteger VCamActiveVideoSlotIndex(void) {
    id typeVal = VCamCopySetting(VCamMediaTypeKey);
    if (![typeVal isKindOfClass:NSString.class] || ![(NSString *)typeVal isEqualToString:@"video"]) {
        return -1;
    }
    id pathVal = VCamCopySetting(VCamMediaPathKey);
    if (![pathVal isKindOfClass:NSString.class]) return -1;
    NSString *activePath = (NSString *)pathVal;
    if (activePath.length == 0) return -1;
    for (NSInteger i = 0; i < VCAM_MEDIA_SLOT_COUNT; i++) {
        id vSlot = VCamCopySetting(VCamVideoSlotKey(i));
        if ([vSlot isKindOfClass:NSString.class] && [(NSString *)vSlot isEqualToString:activePath]) {
            return i;
        }
    }
    return -1;
}

static void VCamSaveCurrentTransformForActiveVideoSlot(void) {
    NSInteger activeSlot = VCamActiveVideoSlotIndex();
    if (activeSlot < 0 || activeSlot >= VCAM_MEDIA_SLOT_COUNT) return;
    VCamSaveTransformForVideoSlot(activeSlot, VCamCurrentVideoTransform());
}

// Short, friendly display name so long UUID filenames never clutter the main menu.
static NSString *VCamShortDisplayNameForPath(NSString *path, NSString *mediaType) {
    if (path.length == 0) return @"未选择";
    for (NSInteger i = 0; i < VCAM_MEDIA_SLOT_COUNT; i++) {
        id pSlot = VCamCopySetting(VCamPhotoSlotKey(i));
        if ([pSlot isKindOfClass:NSString.class] && [(NSString *)pSlot isEqualToString:path]) {
            return [NSString stringWithFormat:@"照片 %ld", (long)(i + 1)];
        }
        id vSlot = VCamCopySetting(VCamVideoSlotKey(i));
        if ([vSlot isKindOfClass:NSString.class] && [(NSString *)vSlot isEqualToString:path]) {
            return [NSString stringWithFormat:@"视频 %ld", (long)(i + 1)];
        }
    }
    NSString *name = path.lastPathComponent ?: @"素材";
    if ([name hasPrefix:@"media-"] && name.length > 18) {
        BOOL isVid = [mediaType isEqualToString:@"video"] ||
                     [name.pathExtension.lowercaseString isEqualToString:@"mp4"] ||
                     [name.pathExtension.lowercaseString isEqualToString:@"mov"];
        return isVid ? @"本地视频" : @"本地照片";
    }
    if (name.length > 14) {
        NSString *ext = name.pathExtension;
        NSString *stem = [name stringByDeletingPathExtension];
        if (stem.length > 9) {
            return ext.length ? [NSString stringWithFormat:@"%@….%@", [stem substringToIndex:8], ext]
                              : [NSString stringWithFormat:@"%@…", [stem substringToIndex:10]];
        }
    }
    return name;
}

// Older builds stored Y in Core Image's Y-up coordinate space. New builds
// store both offsets in screen coordinates (UIKit's Y-down space), so migrate
// the old Y value once to preserve the current on-screen position.
static void VCamMigrateOffsetCoordinatesIfNeeded(void) {
    NSInteger version = [VCamCopySetting(VCamOffsetCoordinateVersionKey) integerValue];
    if (version >= 1) return;

    id oldYValue = VCamCopySetting(VCamOffsetYKey);
    if ([oldYValue respondsToSelector:@selector(doubleValue)]) {
        VCamSetSetting(VCamOffsetYKey, @(-[oldYValue doubleValue]));
    }
    VCamSetSetting(VCamOffsetCoordinateVersionKey, @1);
}

static UIButton *VCamMakeButton(NSString *title, UIColor *background, id target, SEL action) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.backgroundColor = background;
    button.layer.cornerRadius = 11.0;
    button.layer.masksToBounds = YES;
    button.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    button.contentEdgeInsets = UIEdgeInsetsMake(9, 10, 9, 10);
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:40].active = YES;
    return button;
}

static UIButton *VCamMakeCompactButton(NSString *title, UIColor *background, id target, SEL action) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.backgroundColor = background ?: [UIColor colorWithWhite:1 alpha:0.12];
    button.layer.cornerRadius = 8.0;
    button.layer.masksToBounds = YES;
    button.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    button.contentEdgeInsets = UIEdgeInsetsMake(4, 6, 4, 6);
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintEqualToConstant:30.0].active = YES;
    return button;
}

static UIButton *VCamMakeStepSmallButton(NSString *title, id target, SEL action) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.backgroundColor = [UIColor colorWithWhite:1 alpha:0.15];
    button.layer.cornerRadius = 6.0;
    button.layer.masksToBounds = YES;
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.widthAnchor constraintEqualToConstant:25.0].active = YES;
    [button.heightAnchor constraintEqualToConstant:25.0].active = YES;
    return button;
}

static UILabel *VCamMakeLabel(NSString *text, UIFont *font, UIColor *color) {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = font;
    label.textColor = color;
    label.numberOfLines = 0;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

@implementation VCamMenuViewController {
    UILabel *_statusLabel;
    UILabel *_lightIntensityValLabel;
    UILabel *_exposureValLabel;
    UILabel *_brightnessValLabel;
    UILabel *_contrastValLabel;
    UILabel *_saturationValLabel;
    UILabel *_warmthValLabel;
    UIView *_mainStatusDot;
    UIView *_pillStatusDot;
    UIButton *_toggleButton;
    UIButton *_obsButton;
    UIButton *_videoButton;
    UIButton *_logsButton;
    UIButton *_mainLightEntryButton;
    UIButton *_backdrop;
    UIView *_panel;
    UIScrollView *_mainScrollView;
    UIView *_adjustView;
    UIButton *_adjustQuickPhotoTab;
    UIButton *_adjustQuickVideoTab;
    UIStackView *_adjustQuickSlotsRow;
    UIButton *_adjustQuickSlotButtons[VCAM_MEDIA_SLOT_COUNT];
    UIButton *_adjustQuickAddButton;
    BOOL _adjustQuickIsVideo;
    UIView *_lightView;
    UIView *_slotsView;
    UILabel *_slotsTitleLabel;
    UIButton *_slotButtons[VCAM_MEDIA_SLOT_COUNT];
    UIImageView *_slotImageViews[VCAM_MEDIA_SLOT_COUNT];
    UILabel *_slotLabels[VCAM_MEDIA_SLOT_COUNT];
    UIButton *_slotEditButtons[VCAM_MEDIA_SLOT_COUNT];
    BOOL _slotsMenuIsVideo;
    NSInteger _pendingImportSlotIndex;
    BOOL _pendingImportIsVideo;
    NSLayoutConstraint *_panelWidthConstraint;
    NSLayoutConstraint *_panelHeightConstraint;
    NSLayoutConstraint *_panelLeadingConstraint;
    NSLayoutConstraint *_panelTopConstraint;
    BOOL _mainPanelUserPlaced;
    BOOL _compactPanelUserPlaced;
    VCamSubmenuMode _submenuMode;
    CGPoint _mainPanelSavedOrigin;
    CGPoint _compactPanelSavedOrigin;
    CGFloat _mainPanelDragLead;
    CGFloat _mainPanelDragTop;
    VCamPassThroughView *_passThroughView;
    // Standalone transparent frosted-glass floating log overlay (0.1.109 / 0.1.110)
    UIView *_logOverlayView;
    UIView *_logStatusDot;
    UIScrollView *_logScrollView;
    UIStackView *_logBodyStack;
    NSLayoutConstraint *_logScrollHeightConstraint;
    UILabel *_logMainLabel;
    UIView *_logAlertBox;
    UILabel *_logAlertLabel;
    UIButton *_logFullToggleButton;
    UIButton *_logResetButton;
    UIButton *_logCopyButton;
    BOOL _logFullMode;
    NSLayoutConstraint *_logLeadingConstraint;
    NSLayoutConstraint *_logTopConstraint;
    UIPanGestureRecognizer *_logOverlayPan;
    CGFloat _logDragLead;
    CGFloat _logDragTop;
    BOOL _isDraggingLogOverlay;
    UIButton *_floatingControl;
    CGPoint _floatingStartCenter;
    BOOL _isDraggingPill;
    NSTimer *_pillDimTimer;
    NSTimer *_diagnosticTimer;
    // Face light (0.1.75): 42x42 double-black-ring hollow color picker + light panel controls.
    UIView *_colorPickerView;
    CAShapeLayer *_colorRingLayer;
    UIButton *_faceLightButton;
    UIButton *_flashReleaseButton;
    UIButton *_pickerButton;
    CADisplayLink *_colorSampleDisplayLink;
    UIPanGestureRecognizer *_mainPanelPan;
    BOOL _panelIsLandscape;
    CGPoint _colorPickerStartCenter;
    float _smoothedRGBA[4];
    uint32_t _lastPublishedPickerColor;
    uint32_t _lastFastPickerColor;
    BOOL _hasFastPickerColor;
    CFTimeInterval _lastPlistColorWriteAt;
    BOOL _cachedFaceLightEnabled;
    BOOL _cachedFlashReleaseEnabled;
    CGFloat _cachedFaceLightIntensity;
    BOOL _isDraggingPicker;
}

- (BOOL)shouldAutorotate {
    return NO;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskPortrait;
}

- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    return UIInterfaceOrientationPortrait;
}

- (void)loadView {
    _passThroughView = [[VCamPassThroughView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    _passThroughView.backgroundColor = UIColor.clearColor;
    self.view = _passThroughView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    VCamMigrateOffsetCoordinatesIfNeeded();

    _backdrop = [UIButton buttonWithType:UIButtonTypeCustom];
    _backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    _backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.46];
    [_backdrop addTarget:self action:@selector(closeMenu) forControlEvents:UIControlEventTouchUpInside];
    _backdrop.hidden = YES;
    [self.view addSubview:_backdrop];
    [NSLayoutConstraint activateConstraints:@[
        [_backdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_backdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_backdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_backdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];

    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    blur.translatesAutoresizingMaskIntoConstraints = NO;
    blur.layer.cornerRadius = 22;
    blur.layer.masksToBounds = YES;
    blur.layer.borderWidth = 1;
    blur.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.15].CGColor;
    _panel = blur;
    _panel.hidden = YES;
    _mainPanelUserPlaced = NO;
    _compactPanelUserPlaced = NO;
    _submenuMode = VCamSubmenuModeMain;
    [self.view addSubview:blur];

    CGFloat panelWidth = MIN(UIScreen.mainScreen.bounds.size.width - 36.0, 326.0);
    CGFloat panelHeight = MIN(UIScreen.mainScreen.bounds.size.height - 96.0, 372.0);
    CGFloat lead = MAX(16.0, (UIScreen.mainScreen.bounds.size.width - panelWidth) * 0.5);
    CGFloat top = MAX(48.0, (UIScreen.mainScreen.bounds.size.height - panelHeight) * 0.5);
    _panelWidthConstraint = [blur.widthAnchor constraintEqualToConstant:panelWidth];
    _panelHeightConstraint = [blur.heightAnchor constraintEqualToConstant:panelHeight];
    _panelLeadingConstraint = [blur.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:lead];
    _panelTopConstraint = [blur.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:top];
    [NSLayoutConstraint activateConstraints:@[
        _panelLeadingConstraint,
        _panelTopConstraint,
        _panelWidthConstraint,
        _panelHeightConstraint
    ]];

    UIPanGestureRecognizer *mainPanelPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragMainPanel:)];
    mainPanelPan.cancelsTouchesInView = NO;
    mainPanelPan.delegate = (id<UIGestureRecognizerDelegate>)self;
    _mainPanelPan = mainPanelPan;
    [blur addGestureRecognizer:mainPanelPan];

    [self buildMainMenuInContainer:blur.contentView];
    [self buildAdjustMenuInContainer:blur.contentView];
    [self buildLightMenuInContainer:blur.contentView];
    [self buildSlotsMenuInContainer:blur.contentView];
    [self setupFloatingControl];
    [self setupLogOverlay];
    [self setupColorPicker];

    _passThroughView.floatingControl = _floatingControl;
    _passThroughView.activePanel = _panel;
    _passThroughView.colorPicker = _colorPickerView;
    _passThroughView.logOverlay = _logOverlayView;
    [self restoreColorPickerPosition];
    [self updateFaceLightButtons];
    [self refreshStatus];
    [self refreshLightReadout];

    [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(deviceOrientationDidChange:)
                                                 name:UIDeviceOrientationDidChangeNotification
                                               object:nil];
    [self updatePanelForDeviceOrientation:UIDevice.currentDevice.orientation];
    [self setMenuVisible:NO];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat viewW = CGRectGetWidth(self.view.bounds);
    CGFloat viewH = CGRectGetHeight(self.view.bounds);
    if (viewW < 2.0 || viewH < 2.0) return;

    if (_floatingControl && !_isDraggingPill) {
        CGFloat halfW = CGRectGetWidth(_floatingControl.bounds) * 0.5;
        CGFloat halfH = CGRectGetHeight(_floatingControl.bounds) * 0.5;
        CGFloat minX = halfW + 10.0;
        CGFloat maxX = MAX(minX, viewW - halfW - 10.0);
        CGFloat minY = halfH + 52.0;
        CGFloat maxY = MAX(minY, viewH - halfH - 34.0);
        CGPoint c = _floatingControl.center;
        CGPoint clamped = CGPointMake(MAX(minX, MIN(maxX, c.x)), MAX(minY, MIN(maxY, c.y)));
        if (fabs(clamped.x - c.x) > 0.5 || fabs(clamped.y - c.y) > 0.5) {
            _floatingControl.center = clamped;
        }
    }
    if (_colorPickerView && !_isDraggingPicker) {
        CGFloat half = CGRectGetWidth(_colorPickerView.bounds) * 0.5;
        CGFloat minX = half + 4.0;
        CGFloat maxX = MAX(minX, viewW - half - 4.0);
        CGFloat minY = half + 24.0;
        CGFloat maxY = MAX(minY, viewH - half - 20.0);
        CGPoint c = _colorPickerView.center;
        CGPoint clamped = CGPointMake(MAX(minX, MIN(maxX, c.x)), MAX(minY, MIN(maxY, c.y)));
        if (fabs(clamped.x - c.x) > 0.5 || fabs(clamped.y - c.y) > 0.5) {
            _colorPickerView.center = clamped;
        }
    }
    if (_logOverlayView && !_isDraggingLogOverlay && _logLeadingConstraint && _logTopConstraint) {
        CGFloat logW = MAX(CGRectGetWidth(_logOverlayView.bounds), 254.0);
        CGFloat logH = MAX(CGRectGetHeight(_logOverlayView.bounds), 110.0);
        CGFloat maxL = MAX(8.0, viewW - logW - 8.0);
        CGFloat maxT = MAX(32.0, viewH - logH - 20.0);
        CGFloat clL = MAX(8.0, MIN(maxL, _logLeadingConstraint.constant));
        CGFloat clT = MAX(32.0, MIN(maxT, _logTopConstraint.constant));
        if (fabs(clL - _logLeadingConstraint.constant) > 0.5) _logLeadingConstraint.constant = clL;
        if (fabs(clT - _logTopConstraint.constant) > 0.5) _logTopConstraint.constant = clT;
    }
}

- (UIView *)makeDragHandle {
    UIView *container = [[UIView alloc] init];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    [container.heightAnchor constraintEqualToConstant:8.0].active = YES;
    UIView *bar = [[UIView alloc] init];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.backgroundColor = [UIColor colorWithWhite:1 alpha:0.26];
    bar.layer.cornerRadius = 2.0;
    [container addSubview:bar];
    [NSLayoutConstraint activateConstraints:@[
        [bar.centerXAnchor constraintEqualToAnchor:container.centerXAnchor],
        [bar.centerYAnchor constraintEqualToAnchor:container.centerYAnchor],
        [bar.widthAnchor constraintEqualToConstant:36.0],
        [bar.heightAnchor constraintEqualToConstant:4.0]
    ]];
    return container;
}

- (void)buildMainMenuInContainer:(UIView *)container {
    UIScrollView *scrollView = [[UIScrollView alloc] init];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    // Requirement 1: Lock vertical scrolling when logs are closed; only allow
    // vertical scrolling when the logs section is open.
    scrollView.scrollEnabled = NO;
    scrollView.alwaysBounceVertical = NO;
    scrollView.showsVerticalScrollIndicator = NO;
    _mainScrollView = scrollView;
    [container addSubview:scrollView];
    [NSLayoutConstraint activateConstraints:@[
        [scrollView.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [scrollView.topAnchor constraintEqualToAnchor:container.topAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:container.bottomAnchor]
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 9;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scrollView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.leadingAnchor constant:14],
        [stack.trailingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.trailingAnchor constant:-14],
        [stack.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor constant:10],
        [stack.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor constant:-14],
        [stack.widthAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.widthAnchor constant:-28]
    ]];

    [stack addArrangedSubview:[self makeDragHandle]];

    // Header: VCam + by Ljx + status dot + close button
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 8;

    UIStackView *titleGroup = [[UIStackView alloc] init];
    titleGroup.axis = UILayoutConstraintAxisHorizontal;
    titleGroup.alignment = UIStackViewAlignmentLastBaseline;
    titleGroup.spacing = 6;
    UILabel *title = VCamMakeLabel(@"VCam", [UIFont systemFontOfSize:21 weight:UIFontWeightBold], UIColor.whiteColor);
    UILabel *byline = VCamMakeLabel(@"by Ljx", [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.55]);
    [titleGroup addArrangedSubview:title];
    [titleGroup addArrangedSubview:byline];
    [header addArrangedSubview:titleGroup];
    [header addArrangedSubview:[self spacer]];

    _mainStatusDot = [[UIView alloc] init];
    _mainStatusDot.translatesAutoresizingMaskIntoConstraints = NO;
    _mainStatusDot.layer.cornerRadius = 4.5;
    _mainStatusDot.backgroundColor = [UIColor colorWithWhite:0.55 alpha:1];
    [_mainStatusDot.widthAnchor constraintEqualToConstant:9.0].active = YES;
    [_mainStatusDot.heightAnchor constraintEqualToConstant:9.0].active = YES;
    [header addArrangedSubview:_mainStatusDot];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    close.backgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
    close.layer.cornerRadius = 15.0;
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close.widthAnchor constraintEqualToConstant:30.0].active = YES;
    [close.heightAnchor constraintEqualToConstant:30.0].active = YES;
    [close addTarget:self action:@selector(closeMenu) forControlEvents:UIControlEventTouchUpInside];
    [header addArrangedSubview:close];
    [stack addArrangedSubview:header];

    // Status pill box (single-line truncated so long names never overflow)
    UIView *statusBox = [[UIView alloc] init];
    statusBox.translatesAutoresizingMaskIntoConstraints = NO;
    statusBox.backgroundColor = [UIColor colorWithWhite:0 alpha:0.28];
    statusBox.layer.cornerRadius = 10.0;
    _statusLabel = VCamMakeLabel(@"尚未选择替换素材", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.86]);
    _statusLabel.textAlignment = NSTextAlignmentCenter;
    _statusLabel.numberOfLines = 1;
    _statusLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [statusBox addSubview:_statusLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_statusLabel.leadingAnchor constraintEqualToAnchor:statusBox.leadingAnchor constant:10],
        [_statusLabel.trailingAnchor constraintEqualToAnchor:statusBox.trailingAnchor constant:-10],
        [_statusLabel.topAnchor constraintEqualToAnchor:statusBox.topAnchor constant:7],
        [_statusLabel.bottomAnchor constraintEqualToAnchor:statusBox.bottomAnchor constant:-7]
    ]];
    [stack addArrangedSubview:statusBox];

    // Primary replacement toggle button
    _toggleButton = VCamMakeButton(@"启用画面替换", [UIColor colorWithRed:0.10 green:0.65 blue:0.42 alpha:1], self, @selector(toggleReplacement));
    [stack addArrangedSubview:_toggleButton];

    // Separate Photo & Video buttons -> each opens its 6-slot Level-2 storage menu
    UIStackView *mediaRow = [self horizontalRow];
    mediaRow.spacing = 8;
    UIButton *photoBtn = VCamMakeButton(@"选择照片", [UIColor colorWithRed:0.18 green:0.46 blue:0.88 alpha:1], self, @selector(openPhotoSlotsMenu));
    photoBtn.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    UIButton *videoBtn = VCamMakeButton(@"选择视频", [UIColor colorWithRed:0.18 green:0.54 blue:0.78 alpha:1], self, @selector(openVideoSlotsMenu));
    videoBtn.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    [mediaRow addArrangedSubview:photoBtn];
    [mediaRow addArrangedSubview:videoBtn];
    [stack addArrangedSubview:mediaRow];

    // Live stream button (supported protocols: WHEP / H.264 / HLS)
    _obsButton = VCamMakeButton(@"WHEP / H.264 / HLS 推流", [UIColor colorWithRed:0.38 green:0.27 blue:0.78 alpha:1], self, @selector(configureOBSStream));
    _obsButton.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    [stack addArrangedSubview:_obsButton];

    // Side-by-side Level-2 function entries: 补光参数 | 画面调整
    UIStackView *panelRow = [self horizontalRow];
    panelRow.spacing = 8;
    _mainLightEntryButton = VCamMakeButton(@"补光参数", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(openLightMenu));
    _mainLightEntryButton.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    UIButton *adjustEntry = VCamMakeButton(@"画面调整", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(openAdjustMenu));
    adjustEntry.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    [panelRow addArrangedSubview:_mainLightEntryButton];
    [panelRow addArrangedSubview:adjustEntry];
    [stack addArrangedSubview:panelRow];

    // Standalone floating log window toggle (no inline logs inside main menu)
    _logsButton = VCamMakeButton(@"日志浮窗：已关", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(toggleLogs));
    [stack addArrangedSubview:_logsButton];
}

#pragma mark - Level-2: 画面调整 (Adjust Menu - No Text Descriptions)

- (void)buildAdjustMenuInContainer:(UIView *)container {
    UIView *adjust = [[UIView alloc] init];
    adjust.translatesAutoresizingMaskIntoConstraints = NO;
    adjust.hidden = YES;
    _adjustView = adjust;
    [container addSubview:adjust];
    [NSLayoutConstraint activateConstraints:@[
        [adjust.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [adjust.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [adjust.topAnchor constraintEqualToAnchor:container.topAnchor],
        [adjust.bottomAnchor constraintEqualToAnchor:container.bottomAnchor]
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [adjust addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:adjust.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:adjust.trailingAnchor constant:-12],
        [stack.topAnchor constraintEqualToAnchor:adjust.topAnchor constant:8],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:adjust.bottomAnchor constant:-8]
    ]];

    [stack addArrangedSubview:[self makeDragHandle]];

    // Compact header: ‹ 返回 | 画面调整 | ✕
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 6;

    UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
    [back setTitle:@"‹ 返回" forState:UIControlStateNormal];
    [back setTitleColor:[UIColor colorWithRed:0.38 green:0.68 blue:1.0 alpha:1] forState:UIControlStateNormal];
    back.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [back addTarget:self action:@selector(backToMainMenu) forControlEvents:UIControlEventTouchUpInside];
    back.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *title = VCamMakeLabel(@"画面调整", [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold], UIColor.whiteColor);
    title.textAlignment = NSTextAlignmentCenter;

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    close.backgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
    close.layer.cornerRadius = 13.0;
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close.widthAnchor constraintEqualToConstant:26.0].active = YES;
    [close.heightAnchor constraintEqualToConstant:26.0].active = YES;
    [close addTarget:self action:@selector(closeMenu) forControlEvents:UIControlEventTouchUpInside];

    [header addArrangedSubview:back];
    [header addArrangedSubview:[self spacer]];
    [header addArrangedSubview:title];
    [header addArrangedSubview:[self spacer]];
    [header addArrangedSubview:close];
    [stack addArrangedSubview:header];

    // Pure symmetrical 2-column x 3-row layout (all text descriptions removed)
    UIStackView *controlsRow = [[UIStackView alloc] init];
    controlsRow.axis = UILayoutConstraintAxisHorizontal;
    controlsRow.spacing = 8;
    controlsRow.alignment = UIStackViewAlignmentFill;
    controlsRow.distribution = UIStackViewDistributionFillEqually;

    // Left: 3x3 D-Pad (3 rows, all ↑ ↓ ← → 归位 cells strictly equal width & height)
    UIStackView *dpad = [[UIStackView alloc] init];
    dpad.axis = UILayoutConstraintAxisVertical;
    dpad.spacing = 5;
    dpad.distribution = UIStackViewDistributionFillEqually;

    UIStackView *dRow1 = [self horizontalRow];
    dRow1.spacing = 5;
    dRow1.alignment = UIStackViewAlignmentFill;
    [dRow1 addArrangedSubview:[self spacer]];
    [dRow1 addArrangedSubview:VCamMakeCompactButton(@"↑", nil, self, @selector(moveUp))];
    [dRow1 addArrangedSubview:[self spacer]];

    UIStackView *dRow2 = [self horizontalRow];
    dRow2.spacing = 5;
    dRow2.alignment = UIStackViewAlignmentFill;
    [dRow2 addArrangedSubview:VCamMakeCompactButton(@"←", nil, self, @selector(moveLeft))];
    UIButton *resetBtn = VCamMakeCompactButton(@"归位", [UIColor colorWithWhite:1 alpha:0.18], self, @selector(resetPosition));
    resetBtn.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    [dRow2 addArrangedSubview:resetBtn];
    [dRow2 addArrangedSubview:VCamMakeCompactButton(@"→", nil, self, @selector(moveRight))];

    UIStackView *dRow3 = [self horizontalRow];
    dRow3.spacing = 5;
    dRow3.alignment = UIStackViewAlignmentFill;
    [dRow3 addArrangedSubview:[self spacer]];
    [dRow3 addArrangedSubview:VCamMakeCompactButton(@"↓", nil, self, @selector(moveDown))];
    [dRow3 addArrangedSubview:[self spacer]];

    [dpad addArrangedSubview:dRow1];
    [dpad addArrangedSubview:dRow2];
    [dpad addArrangedSubview:dRow3];

    // Right: Zoom / Rotate / Pause (3 rows, matching height with D-Pad)
    UIStackView *rightCol = [[UIStackView alloc] init];
    rightCol.axis = UILayoutConstraintAxisVertical;
    rightCol.spacing = 5;
    rightCol.distribution = UIStackViewDistributionFillEqually;

    UIStackView *zoomRow = [self horizontalRow];
    zoomRow.spacing = 5;
    zoomRow.alignment = UIStackViewAlignmentFill;
    [zoomRow addArrangedSubview:VCamMakeCompactButton(@"放大 +", nil, self, @selector(zoomIn))];
    [zoomRow addArrangedSubview:VCamMakeCompactButton(@"缩小 −", nil, self, @selector(zoomOut))];

    UIStackView *rotRow = [self horizontalRow];
    rotRow.spacing = 5;
    rotRow.alignment = UIStackViewAlignmentFill;
    [rotRow addArrangedSubview:VCamMakeCompactButton(@"左旋", nil, self, @selector(rotateLeft))];
    [rotRow addArrangedSubview:VCamMakeCompactButton(@"右旋", nil, self, @selector(rotateRight))];

    _videoButton = VCamMakeCompactButton(@"暂停视频", [UIColor colorWithWhite:1 alpha:0.14], self, @selector(toggleVideoPlayback));

    [rightCol addArrangedSubview:zoomRow];
    [rightCol addArrangedSubview:rotRow];
    [rightCol addArrangedSubview:_videoButton];

    [controlsRow addArrangedSubview:dpad];
    [controlsRow addArrangedSubview:rightCol];
    [stack addArrangedSubview:controlsRow];

    // Scheme A (0.1.80): Compact single-row quick selector for stored photos/videos
    UIView *quickDivider = [[UIView alloc] init];
    quickDivider.translatesAutoresizingMaskIntoConstraints = NO;
    quickDivider.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    [quickDivider.heightAnchor constraintEqualToConstant:1.0].active = YES;
    [stack addArrangedSubview:quickDivider];

    UIStackView *quickBar = [[UIStackView alloc] init];
    quickBar.axis = UILayoutConstraintAxisHorizontal;
    quickBar.alignment = UIStackViewAlignmentCenter;
    quickBar.spacing = 7.0;
    quickBar.translatesAutoresizingMaskIntoConstraints = NO;
    [quickBar.heightAnchor constraintEqualToConstant:28.0].active = YES;

    UIView *segWrap = [[UIView alloc] init];
    segWrap.translatesAutoresizingMaskIntoConstraints = NO;
    segWrap.backgroundColor = [UIColor colorWithWhite:0 alpha:0.32];
    segWrap.layer.cornerRadius = 8.0;
    segWrap.layer.borderWidth = 1.0;
    segWrap.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.10].CGColor;
    [segWrap.widthAnchor constraintEqualToConstant:78.0].active = YES;
    [segWrap.heightAnchor constraintEqualToConstant:28.0].active = YES;

    UIStackView *segStack = [[UIStackView alloc] init];
    segStack.axis = UILayoutConstraintAxisHorizontal;
    segStack.spacing = 2.0;
    segStack.distribution = UIStackViewDistributionFillEqually;
    segStack.translatesAutoresizingMaskIntoConstraints = NO;
    [segWrap addSubview:segStack];
    [NSLayoutConstraint activateConstraints:@[
        [segStack.leadingAnchor constraintEqualToAnchor:segWrap.leadingAnchor constant:2.0],
        [segStack.trailingAnchor constraintEqualToAnchor:segWrap.trailingAnchor constant:-2.0],
        [segStack.topAnchor constraintEqualToAnchor:segWrap.topAnchor constant:2.0],
        [segStack.bottomAnchor constraintEqualToAnchor:segWrap.bottomAnchor constant:-2.0]
    ]];

    _adjustQuickPhotoTab = [UIButton buttonWithType:UIButtonTypeCustom];
    [_adjustQuickPhotoTab setTitle:@"照片" forState:UIControlStateNormal];
    _adjustQuickPhotoTab.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    _adjustQuickPhotoTab.layer.cornerRadius = 6.0;
    _adjustQuickPhotoTab.layer.masksToBounds = YES;
    _adjustQuickPhotoTab.translatesAutoresizingMaskIntoConstraints = NO;
    [_adjustQuickPhotoTab addTarget:self action:@selector(selectAdjustQuickPhotoTab) forControlEvents:UIControlEventTouchUpInside];

    _adjustQuickVideoTab = [UIButton buttonWithType:UIButtonTypeCustom];
    [_adjustQuickVideoTab setTitle:@"视频" forState:UIControlStateNormal];
    _adjustQuickVideoTab.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    _adjustQuickVideoTab.layer.cornerRadius = 6.0;
    _adjustQuickVideoTab.layer.masksToBounds = YES;
    _adjustQuickVideoTab.translatesAutoresizingMaskIntoConstraints = NO;
    [_adjustQuickVideoTab addTarget:self action:@selector(selectAdjustQuickVideoTab) forControlEvents:UIControlEventTouchUpInside];

    [segStack addArrangedSubview:_adjustQuickPhotoTab];
    [segStack addArrangedSubview:_adjustQuickVideoTab];
    [quickBar addArrangedSubview:segWrap];

    _adjustQuickSlotsRow = [[UIStackView alloc] init];
    _adjustQuickSlotsRow.axis = UILayoutConstraintAxisHorizontal;
    _adjustQuickSlotsRow.spacing = 5.0;
    _adjustQuickSlotsRow.alignment = UIStackViewAlignmentFill;
    _adjustQuickSlotsRow.distribution = UIStackViewDistributionFillEqually;
    _adjustQuickSlotsRow.translatesAutoresizingMaskIntoConstraints = NO;
    [_adjustQuickSlotsRow.heightAnchor constraintEqualToConstant:28.0].active = YES;

    for (NSInteger i = 0; i < VCAM_MEDIA_SLOT_COUNT; i++) {
        UIButton *slotBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        [slotBtn setTitle:[NSString stringWithFormat:@"%ld", (long)(i + 1)] forState:UIControlStateNormal];
        slotBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        slotBtn.layer.cornerRadius = 7.0;
        slotBtn.layer.masksToBounds = YES;
        slotBtn.tag = i;
        slotBtn.hidden = YES;
        slotBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [slotBtn addTarget:self action:@selector(handleAdjustQuickSlotTap:) forControlEvents:UIControlEventTouchUpInside];
        _adjustQuickSlotButtons[i] = slotBtn;
        [_adjustQuickSlotsRow addArrangedSubview:slotBtn];
    }

    _adjustQuickAddButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_adjustQuickAddButton setTitle:@"去添加 ›" forState:UIControlStateNormal];
    [_adjustQuickAddButton setTitleColor:[UIColor colorWithRed:0.38 green:0.68 blue:1.0 alpha:1.0] forState:UIControlStateNormal];
    _adjustQuickAddButton.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    _adjustQuickAddButton.backgroundColor = [UIColor colorWithRed:0.20 green:0.48 blue:0.88 alpha:0.18];
    _adjustQuickAddButton.layer.cornerRadius = 7.0;
    _adjustQuickAddButton.layer.borderWidth = 1.0;
    _adjustQuickAddButton.layer.borderColor = [UIColor colorWithRed:0.38 green:0.68 blue:1.0 alpha:0.38].CGColor;
    _adjustQuickAddButton.layer.masksToBounds = YES;
    _adjustQuickAddButton.hidden = YES;
    _adjustQuickAddButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_adjustQuickAddButton addTarget:self action:@selector(openQuickCategorySlotsMenu) forControlEvents:UIControlEventTouchUpInside];
    [_adjustQuickSlotsRow addArrangedSubview:_adjustQuickAddButton];

    [quickBar addArrangedSubview:_adjustQuickSlotsRow];
    [stack addArrangedSubview:quickBar];
    _adjustQuickIsVideo = YES;
}

#pragma mark - Level-2: 补光参数 (Light Parameters & Color Enhancement Card Grid)

- (UIView *)makeParamCellWithTitle:(NSString *)titleText
                        valueLabel:(UILabel * __strong *)outValueLabel
                         valueColor:(UIColor *)valueColor
                        minusAction:(SEL)minusAction
                         plusAction:(SEL)plusAction {
    UIView *cell = [[UIView alloc] init];
    cell.translatesAutoresizingMaskIntoConstraints = NO;
    cell.backgroundColor = [UIColor colorWithWhite:0 alpha:0.30];
    cell.layer.cornerRadius = 9.0;
    [cell.heightAnchor constraintEqualToConstant:38.0].active = YES;

    UIStackView *textStack = [[UIStackView alloc] init];
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.spacing = 1.0;
    textStack.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *nameLabel = VCamMakeLabel(titleText, [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.65]);
    nameLabel.numberOfLines = 1;
    UILabel *valLabel = VCamMakeLabel(@"--", [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold], valueColor ?: UIColor.whiteColor);
    valLabel.numberOfLines = 1;
    if (outValueLabel) *outValueLabel = valLabel;

    [textStack addArrangedSubview:nameLabel];
    [textStack addArrangedSubview:valLabel];

    UIStackView *btnStack = [[UIStackView alloc] init];
    btnStack.axis = UILayoutConstraintAxisHorizontal;
    btnStack.spacing = 4.0;
    btnStack.translatesAutoresizingMaskIntoConstraints = NO;
    [btnStack addArrangedSubview:VCamMakeStepSmallButton(@"−", self, minusAction)];
    [btnStack addArrangedSubview:VCamMakeStepSmallButton(@"+", self, plusAction)];

    [cell addSubview:textStack];
    [cell addSubview:btnStack];
    [NSLayoutConstraint activateConstraints:@[
        [textStack.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:8.0],
        [textStack.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        [btnStack.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-6.0],
        [btnStack.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        [textStack.trailingAnchor constraintLessThanOrEqualToAnchor:btnStack.leadingAnchor constant:-4.0]
    ]];
    return cell;
}

- (void)buildLightMenuInContainer:(UIView *)container {
    UIView *light = [[UIView alloc] init];
    light.translatesAutoresizingMaskIntoConstraints = NO;
    light.hidden = YES;
    _lightView = light;
    [container addSubview:light];
    [NSLayoutConstraint activateConstraints:@[
        [light.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [light.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [light.topAnchor constraintEqualToAnchor:container.topAnchor],
        [light.bottomAnchor constraintEqualToAnchor:container.bottomAnchor]
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [light addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:light.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:light.trailingAnchor constant:-12],
        [stack.topAnchor constraintEqualToAnchor:light.topAnchor constant:8],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:light.bottomAnchor constant:-8]
    ]];

    [stack addArrangedSubview:[self makeDragHandle]];

    // Header: ‹ 返回 | 补光参数 | 重置 | ✕
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 6;

    UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
    [back setTitle:@"‹ 返回" forState:UIControlStateNormal];
    [back setTitleColor:[UIColor colorWithRed:0.38 green:0.68 blue:1.0 alpha:1] forState:UIControlStateNormal];
    back.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [back addTarget:self action:@selector(backToMainMenu) forControlEvents:UIControlEventTouchUpInside];

    UILabel *title = VCamMakeLabel(@"补光参数", [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold], UIColor.whiteColor);
    title.textAlignment = NSTextAlignmentCenter;

    UIButton *resetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [resetBtn setTitle:@"重置" forState:UIControlStateNormal];
    [resetBtn setTitleColor:[UIColor colorWithWhite:1 alpha:0.75] forState:UIControlStateNormal];
    resetBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    [resetBtn addTarget:self action:@selector(resetLightAndEnhancements) forControlEvents:UIControlEventTouchUpInside];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    close.backgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
    close.layer.cornerRadius = 13.0;
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close.widthAnchor constraintEqualToConstant:26.0].active = YES;
    [close.heightAnchor constraintEqualToConstant:26.0].active = YES;
    [close addTarget:self action:@selector(closeMenu) forControlEvents:UIControlEventTouchUpInside];

    [header addArrangedSubview:back];
    [header addArrangedSubview:[self spacer]];
    [header addArrangedSubview:title];
    [header addArrangedSubview:[self spacer]];
    [header addArrangedSubview:resetBtn];
    [header addArrangedSubview:close];
    [stack addArrangedSubview:header];

    // Side-by-side compact toggles (30pt height): color indicates state (glass = OFF, light green = ON)
    UIStackView *switchRow = [self horizontalRow];
    switchRow.spacing = 6;
    UIColor *glassOffColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    _faceLightButton = VCamMakeCompactButton(@"人脸补光", glassOffColor, self, @selector(toggleFaceLight));
    _flashReleaseButton = VCamMakeCompactButton(@"闪光退色", glassOffColor, self, @selector(toggleFlashRelease));
    _pickerButton = nil;
    [switchRow addArrangedSubview:_faceLightButton];
    [switchRow addArrangedSubview:_flashReleaseButton];
    [stack addArrangedSubview:switchRow];

    // 2x3 Paired Card Grid: each card shows [Label + Live Value] on left and [-][+] on right
    UIColor *amberColor = [UIColor colorWithRed:1.0 green:0.82 blue:0.42 alpha:1.0];

    UIStackView *gridRow1 = [self horizontalRow];
    gridRow1.spacing = 6;
    [gridRow1 addArrangedSubview:[self makeParamCellWithTitle:@"补光强度"
                                                   valueLabel:&_lightIntensityValLabel
                                                   valueColor:amberColor
                                                  minusAction:@selector(faceLightDown)
                                                   plusAction:@selector(faceLightUp)]];
    [gridRow1 addArrangedSubview:[self makeParamCellWithTitle:@"曝光增强"
                                                   valueLabel:&_exposureValLabel
                                                   valueColor:UIColor.whiteColor
                                                  minusAction:@selector(exposureDown)
                                                   plusAction:@selector(exposureUp)]];
    [stack addArrangedSubview:gridRow1];

    UIStackView *gridRow2 = [self horizontalRow];
    gridRow2.spacing = 6;
    [gridRow2 addArrangedSubview:[self makeParamCellWithTitle:@"画面亮度"
                                                   valueLabel:&_brightnessValLabel
                                                   valueColor:UIColor.whiteColor
                                                  minusAction:@selector(brightnessDown)
                                                   plusAction:@selector(brightnessUp)]];
    [gridRow2 addArrangedSubview:[self makeParamCellWithTitle:@"画面对比"
                                                   valueLabel:&_contrastValLabel
                                                   valueColor:UIColor.whiteColor
                                                  minusAction:@selector(contrastDown)
                                                   plusAction:@selector(contrastUp)]];
    [stack addArrangedSubview:gridRow2];

    UIStackView *gridRow3 = [self horizontalRow];
    gridRow3.spacing = 6;
    [gridRow3 addArrangedSubview:[self makeParamCellWithTitle:@"色彩饱和"
                                                   valueLabel:&_saturationValLabel
                                                   valueColor:UIColor.whiteColor
                                                  minusAction:@selector(saturationDown)
                                                   plusAction:@selector(saturationUp)]];
    [gridRow3 addArrangedSubview:[self makeParamCellWithTitle:@"冷暖色温"
                                                   valueLabel:&_warmthValLabel
                                                   valueColor:UIColor.whiteColor
                                                  minusAction:@selector(warmthDown)
                                                   plusAction:@selector(warmthUp)]];
    [stack addArrangedSubview:gridRow3];
}

#pragma mark - Level-2: 6-Slot Photo / Video Storage Submenu (Pass-through enabled)

- (void)buildSlotsMenuInContainer:(UIView *)container {
    UIView *slots = [[UIView alloc] init];
    slots.translatesAutoresizingMaskIntoConstraints = NO;
    slots.hidden = YES;
    _slotsView = slots;
    [container addSubview:slots];
    [NSLayoutConstraint activateConstraints:@[
        [slots.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [slots.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [slots.topAnchor constraintEqualToAnchor:container.topAnchor],
        [slots.bottomAnchor constraintEqualToAnchor:container.bottomAnchor]
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 7;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [slots addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:slots.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:slots.trailingAnchor constant:-12],
        [stack.topAnchor constraintEqualToAnchor:slots.topAnchor constant:8],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:slots.bottomAnchor constant:-10]
    ]];

    [stack addArrangedSubview:[self makeDragHandle]];

    // Header: ‹ 返回 | 照片库 / 视频库 | ✕
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 6;

    UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
    [back setTitle:@"‹ 返回" forState:UIControlStateNormal];
    [back setTitleColor:[UIColor colorWithRed:0.38 green:0.68 blue:1.0 alpha:1] forState:UIControlStateNormal];
    back.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [back addTarget:self action:@selector(backToMainMenu) forControlEvents:UIControlEventTouchUpInside];

    _slotsTitleLabel = VCamMakeLabel(@"照片储存（最多 6 个）", [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold], UIColor.whiteColor);
    _slotsTitleLabel.textAlignment = NSTextAlignmentCenter;

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    close.backgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
    close.layer.cornerRadius = 13.0;
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close.widthAnchor constraintEqualToConstant:26.0].active = YES;
    [close.heightAnchor constraintEqualToConstant:26.0].active = YES;
    [close addTarget:self action:@selector(closeMenu) forControlEvents:UIControlEventTouchUpInside];

    [header addArrangedSubview:back];
    [header addArrangedSubview:[self spacer]];
    [header addArrangedSubview:_slotsTitleLabel];
    [header addArrangedSubview:[self spacer]];
    [header addArrangedSubview:close];
    [stack addArrangedSubview:header];

    // 2 rows x 3 columns = 6 storage boxes
    for (NSInteger rowIdx = 0; rowIdx < 2; rowIdx++) {
        UIStackView *row = [self horizontalRow];
        row.spacing = 8;
        for (NSInteger colIdx = 0; colIdx < 3; colIdx++) {
            NSInteger slotIdx = rowIdx * 3 + colIdx;
            UIButton *card = [UIButton buttonWithType:UIButtonTypeCustom];
            card.translatesAutoresizingMaskIntoConstraints = NO;
            card.backgroundColor = [UIColor colorWithWhite:1 alpha:0.09];
            card.layer.cornerRadius = 12.0;
            card.layer.masksToBounds = YES;
            card.layer.borderWidth = 1.2;
            card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
            card.tag = slotIdx;
            [card.heightAnchor constraintEqualToConstant:76.0].active = YES;
            [card addTarget:self action:@selector(handleSlotTap:) forControlEvents:UIControlEventTouchUpInside];

            UIImageView *thumb = [[UIImageView alloc] init];
            thumb.translatesAutoresizingMaskIntoConstraints = NO;
            thumb.contentMode = UIViewContentModeScaleAspectFill;
            thumb.clipsToBounds = YES;
            thumb.userInteractionEnabled = NO;
            [card addSubview:thumb];
            [NSLayoutConstraint activateConstraints:@[
                [thumb.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
                [thumb.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
                [thumb.topAnchor constraintEqualToAnchor:card.topAnchor],
                [thumb.bottomAnchor constraintEqualToAnchor:card.bottomAnchor]
            ]];

            UIView *scrim = [[UIView alloc] init];
            scrim.translatesAutoresizingMaskIntoConstraints = NO;
            scrim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
            scrim.userInteractionEnabled = NO;
            [card addSubview:scrim];
            [NSLayoutConstraint activateConstraints:@[
                [scrim.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
                [scrim.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
                [scrim.topAnchor constraintEqualToAnchor:card.topAnchor],
                [scrim.bottomAnchor constraintEqualToAnchor:card.bottomAnchor]
            ]];

            UILabel *label = VCamMakeLabel(@"+ 添加", [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold], UIColor.whiteColor);
            label.textAlignment = NSTextAlignmentCenter;
            label.numberOfLines = 2;
            label.userInteractionEnabled = NO;
            [card addSubview:label];
            [NSLayoutConstraint activateConstraints:@[
                [label.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:4],
                [label.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-4],
                [label.centerYAnchor constraintEqualToAnchor:card.centerYAnchor]
            ]];

            UIButton *editBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            [editBtn setTitle:@"更换" forState:UIControlStateNormal];
            [editBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
            editBtn.titleLabel.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightSemibold];
            editBtn.backgroundColor = [UIColor colorWithWhite:0 alpha:0.62];
            editBtn.layer.cornerRadius = 7.0;
            editBtn.translatesAutoresizingMaskIntoConstraints = NO;
            editBtn.tag = slotIdx;
            editBtn.hidden = YES;
            [editBtn.widthAnchor constraintEqualToConstant:30.0].active = YES;
            [editBtn.heightAnchor constraintEqualToConstant:16.0].active = YES;
            [editBtn addTarget:self action:@selector(handleSlotReplaceTap:) forControlEvents:UIControlEventTouchUpInside];
            [card addSubview:editBtn];
            [NSLayoutConstraint activateConstraints:@[
                [editBtn.topAnchor constraintEqualToAnchor:card.topAnchor constant:4],
                [editBtn.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-4]
            ]];

            _slotButtons[slotIdx] = card;
            _slotImageViews[slotIdx] = thumb;
            _slotLabels[slotIdx] = label;
            _slotEditButtons[slotIdx] = editBtn;
            [row addArrangedSubview:card];
        }
        [stack addArrangedSubview:row];
    }
}

- (UIImage *)thumbnailForMediaAtPath:(NSString *)path isVideo:(BOOL)isVideo {
    if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;
    if (!isVideo) {
        NSURL *url = [NSURL fileURLWithPath:path];
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (!src) return nil;
        NSDictionary *opts = @{
            (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @240,
            (id)kCGImageSourceShouldCacheImmediately: @YES
        };
        CGImageRef cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
        CFRelease(src);
        if (!cgImg) return nil;
        UIImage *img = [UIImage imageWithCGImage:cgImg];
        CGImageRelease(cgImg);
        return img;
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:asset];
    generator.appliesPreferredTrackTransform = YES;
    generator.maximumSize = CGSizeMake(240, 240);
    CGImageRef cgImg = [generator copyCGImageAtTime:CMTimeMakeWithSeconds(0.1, 600) actualTime:NULL error:NULL];
    if (!cgImg) cgImg = [generator copyCGImageAtTime:kCMTimeZero actualTime:NULL error:NULL];
    if (!cgImg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cgImg];
    CGImageRelease(cgImg);
    return img;
}

- (void)refreshSlotsGrid {
    _slotsTitleLabel.text = _slotsMenuIsVideo ? @"视频储存（点击直接切换）" : @"照片储存（点击直接切换）";
    NSString *activePath = [VCamCopySetting(VCamMediaPathKey) isKindOfClass:NSString.class] ? VCamCopySetting(VCamMediaPathKey) : @"";
    NSString *activeType = [VCamCopySetting(VCamMediaTypeKey) isKindOfClass:NSString.class] ? VCamCopySetting(VCamMediaTypeKey) : @"";
    BOOL activeTypeMatches = _slotsMenuIsVideo ? [activeType isEqualToString:@"video"] : [activeType isEqualToString:@"image"];

    for (NSInteger i = 0; i < VCAM_MEDIA_SLOT_COUNT; i++) {
        NSString *key = _slotsMenuIsVideo ? VCamVideoSlotKey(i) : VCamPhotoSlotKey(i);
        id val = VCamCopySetting(key);
        NSString *slotPath = [val isKindOfClass:NSString.class] ? (NSString *)val : @"";
        BOOL exists = slotPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:slotPath];
        UIButton *card = _slotButtons[i];
        UIImageView *thumb = _slotImageViews[i];
        UILabel *label = _slotLabels[i];
        UIButton *editBtn = _slotEditButtons[i];

        if (exists) {
            thumb.image = [self thumbnailForMediaAtPath:slotPath isVideo:_slotsMenuIsVideo];
            BOOL isCurrent = activeTypeMatches && [slotPath isEqualToString:activePath];
            label.text = [NSString stringWithFormat:@"%@ %ld%@",
                          _slotsMenuIsVideo ? @"视频" : @"照片",
                          (long)(i + 1),
                          isCurrent ? @"\n✓ 使用中" : @""];
            card.layer.borderWidth = isCurrent ? 2.2 : 1.2;
            card.layer.borderColor = isCurrent
                ? [UIColor colorWithRed:0.20 green:0.85 blue:0.55 alpha:1].CGColor
                : [UIColor colorWithWhite:1 alpha:0.22].CGColor;
            editBtn.hidden = NO;
        } else {
            thumb.image = nil;
            label.text = [NSString stringWithFormat:@"＋ 储存框 %ld\n点击添加",
                          (long)(i + 1)];
            card.layer.borderWidth = 1.0;
            card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.15].CGColor;
            editBtn.hidden = YES;
        }
    }
}

- (void)openPhotoSlotsMenu {
    _slotsMenuIsVideo = NO;
    [self showSubmenu:VCamSubmenuModePhotoSlots];
    [self refreshSlotsGrid];
}

- (void)openVideoSlotsMenu {
    _slotsMenuIsVideo = YES;
    [self showSubmenu:VCamSubmenuModeVideoSlots];
    [self refreshSlotsGrid];
}

- (BOOL)hasStoredMediaForVideo:(BOOL)isVideo {
    for (NSInteger i = 0; i < VCAM_MEDIA_SLOT_COUNT; i++) {
        NSString *key = isVideo ? VCamVideoSlotKey(i) : VCamPhotoSlotKey(i);
        id val = VCamCopySetting(key);
        NSString *slotPath = [val isKindOfClass:NSString.class] ? (NSString *)val : @"";
        if (slotPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:slotPath]) {
            return YES;
        }
    }
    return NO;
}

- (void)syncAdjustQuickTabToActiveMedia {
    id typeVal = VCamCopySetting(VCamMediaTypeKey);
    NSString *activeType = [typeVal isKindOfClass:NSString.class] ? (NSString *)typeVal : @"";
    if ([activeType isEqualToString:@"image"]) {
        _adjustQuickIsVideo = NO;
    } else if ([activeType isEqualToString:@"video"]) {
        _adjustQuickIsVideo = YES;
    } else if ([self hasStoredMediaForVideo:YES]) {
        _adjustQuickIsVideo = YES;
    } else if ([self hasStoredMediaForVideo:NO]) {
        _adjustQuickIsVideo = NO;
    } else {
        _adjustQuickIsVideo = YES;
    }
}

- (void)refreshAdjustQuickBar {
    if (!_adjustQuickPhotoTab || !_adjustQuickVideoTab) return;

    UIColor *photoActiveBg = [UIColor colorWithRed:0.18 green:0.46 blue:0.88 alpha:1.0];
    UIColor *videoActiveBg = [UIColor colorWithRed:0.18 green:0.54 blue:0.78 alpha:1.0];
    UIColor *inactiveText = [UIColor colorWithWhite:1 alpha:0.62];

    _adjustQuickPhotoTab.backgroundColor = _adjustQuickIsVideo ? UIColor.clearColor : photoActiveBg;
    [_adjustQuickPhotoTab setTitleColor:(_adjustQuickIsVideo ? inactiveText : UIColor.whiteColor) forState:UIControlStateNormal];
    _adjustQuickVideoTab.backgroundColor = _adjustQuickIsVideo ? videoActiveBg : UIColor.clearColor;
    [_adjustQuickVideoTab setTitleColor:(_adjustQuickIsVideo ? UIColor.whiteColor : inactiveText) forState:UIControlStateNormal];

    id pathVal = VCamCopySetting(VCamMediaPathKey);
    id typeVal = VCamCopySetting(VCamMediaTypeKey);
    NSString *activePath = [pathVal isKindOfClass:NSString.class] ? (NSString *)pathVal : @"";
    NSString *activeType = [typeVal isKindOfClass:NSString.class] ? (NSString *)typeVal : @"";
    BOOL activeTypeMatches = _adjustQuickIsVideo ? [activeType isEqualToString:@"video"] : [activeType isEqualToString:@"image"];

    NSInteger visibleCount = 0;
    for (NSInteger i = 0; i < VCAM_MEDIA_SLOT_COUNT; i++) {
        UIButton *btn = _adjustQuickSlotButtons[i];
        if (!btn) continue;
        NSString *key = _adjustQuickIsVideo ? VCamVideoSlotKey(i) : VCamPhotoSlotKey(i);
        id val = VCamCopySetting(key);
        NSString *slotPath = [val isKindOfClass:NSString.class] ? (NSString *)val : @"";
        BOOL exists = slotPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:slotPath];
        btn.hidden = !exists;
        if (exists) {
            visibleCount++;
            BOOL isCurrent = activeTypeMatches && [slotPath isEqualToString:activePath];
            btn.backgroundColor = isCurrent
                ? [UIColor colorWithRed:0.13 green:0.73 blue:0.46 alpha:0.32]
                : [UIColor colorWithWhite:1 alpha:0.10];
            btn.layer.borderWidth = isCurrent ? 1.4 : 1.0;
            btn.layer.borderColor = isCurrent
                ? [UIColor colorWithRed:0.20 green:0.85 blue:0.55 alpha:1.0].CGColor
                : [UIColor colorWithWhite:1 alpha:0.16].CGColor;
            [btn setTitleColor:(isCurrent ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.88])
                      forState:UIControlStateNormal];
        }
    }

    if (_adjustQuickAddButton) {
        _adjustQuickAddButton.hidden = (visibleCount > 0);
    }
}

- (void)selectAdjustQuickPhotoTab {
    _adjustQuickIsVideo = NO;
    [self refreshAdjustQuickBar];
}

- (void)selectAdjustQuickVideoTab {
    _adjustQuickIsVideo = YES;
    [self refreshAdjustQuickBar];
}

- (void)openQuickCategorySlotsMenu {
    if (_adjustQuickIsVideo) [self openVideoSlotsMenu];
    else [self openPhotoSlotsMenu];
}

- (BOOL)activateMediaSlotAtIndex:(NSInteger)idx isVideo:(BOOL)isVideo {
    if (idx < 0 || idx >= VCAM_MEDIA_SLOT_COUNT) return NO;
    NSString *key = isVideo ? VCamVideoSlotKey(idx) : VCamPhotoSlotKey(idx);
    id val = VCamCopySetting(key);
    NSString *slotPath = [val isKindOfClass:NSString.class] ? (NSString *)val : @"";
    BOOL exists = slotPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:slotPath];
    if (!exists) return NO;

    NSInteger previousVideoSlot = VCamActiveVideoSlotIndex();
    if (isVideo) {
        if (previousVideoSlot >= 0 && previousVideoSlot != idx) {
            VCamSaveTransformForVideoSlot(previousVideoSlot, VCamCurrentVideoTransform());
        } else if (previousVideoSlot == idx && !VCamLoadTransformForVideoSlot(idx, NULL)) {
            VCamSaveTransformForVideoSlot(idx, VCamCurrentVideoTransform());
        }

        VCamVideoTransform slotTransform = VCamDefaultVideoTransform();
        if (!VCamLoadTransformForVideoSlot(idx, &slotTransform)) {
            slotTransform = VCamDefaultVideoTransform();
            VCamSaveTransformForVideoSlot(idx, slotTransform);
        }
        VCamApplyVideoTransform(slotTransform);
    } else if (previousVideoSlot >= 0) {
        VCamSaveTransformForVideoSlot(previousVideoSlot, VCamCurrentVideoTransform());
    }

    NSString *mediaType = isVideo ? @"video" : @"image";
    VCamSetSetting(VCamMediaTypeKey, mediaType);
    VCamSetSetting(VCamVideoPausedKey, @NO);
    VCamSetSetting(VCamMediaPathKey, slotPath);
    VCamSetSetting(VCamEnabledKey, @YES);
    if (_slotsView && !_slotsView.hidden) {
        [self refreshSlotsGrid];
    }
    [self refreshAdjustQuickBar];
    [self refreshStatus];
    [self updateVideoButton];
    return YES;
}

- (void)handleAdjustQuickSlotTap:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= VCAM_MEDIA_SLOT_COUNT) return;
    if (![self activateMediaSlotAtIndex:idx isVideo:_adjustQuickIsVideo]) {
        [self refreshAdjustQuickBar];
    }
}

- (void)handleSlotTap:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= VCAM_MEDIA_SLOT_COUNT) return;
    if (![self activateMediaSlotAtIndex:idx isVideo:_slotsMenuIsVideo]) {
        [self presentPickerForSlot:idx isVideo:_slotsMenuIsVideo];
    }
}

- (void)handleSlotReplaceTap:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= VCAM_MEDIA_SLOT_COUNT) return;
    [self presentPickerForSlot:idx isVideo:_slotsMenuIsVideo];
}

- (void)presentPickerForSlot:(NSInteger)slotIndex isVideo:(BOOL)isVideo {
    if (self.presentedViewController) return;
    _pendingImportSlotIndex = slotIndex;
    _pendingImportIsVideo = isVideo;
    PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
    configuration.filter = isVideo ? [PHPickerFilter videosFilter] : [PHPickerFilter imagesFilter];
    configuration.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
    picker.delegate = self;
    picker.modalInPresentation = YES;
    // The picker lives outside the pass-through root view, so temporarily
    // accept all touches while it is on screen; restored after dismissal.
    _passThroughView.menuVisible = YES;
    [self acquireKeyWindowForModal];
    [self presentViewController:picker animated:YES completion:nil];
}

- (UIStackView *)horizontalRow {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 7;
    row.distribution = UIStackViewDistributionFillEqually;
    return row;
}

- (UIView *)spacer {
    UIView *view = [[UIView alloc] init];
    view.translatesAutoresizingMaskIntoConstraints = NO;
    return view;
}

- (void)setupFloatingControl {
    CGSize screen = UIScreen.mainScreen.bounds.size;
    CGFloat pillW = 54.0;
    CGFloat pillH = 34.0;
    _floatingControl = [UIButton buttonWithType:UIButtonTypeCustom];
    _floatingControl.frame = CGRectMake(screen.width - pillW - 10.0, screen.height * 0.54, pillW, pillH);
    _floatingControl.accessibilityLabel = @"打开 VCam 功能面板";
    _floatingControl.backgroundColor = [UIColor colorWithRed:0.11 green:0.11 blue:0.12 alpha:0.90];
    _floatingControl.layer.cornerRadius = pillH * 0.5;
    _floatingControl.layer.borderWidth = 1.0;
    _floatingControl.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.22].CGColor;
    _floatingControl.layer.shadowColor = UIColor.blackColor.CGColor;
    _floatingControl.layer.shadowOpacity = 0.35;
    _floatingControl.layer.shadowRadius = 8.0;
    _floatingControl.layer.shadowOffset = CGSizeMake(0, 3);
    _floatingControl.hidden = NO;

    UIStackView *pillContent = [[UIStackView alloc] init];
    pillContent.axis = UILayoutConstraintAxisHorizontal;
    pillContent.alignment = UIStackViewAlignmentCenter;
    pillContent.spacing = 5.0;
    pillContent.userInteractionEnabled = NO;
    pillContent.translatesAutoresizingMaskIntoConstraints = NO;

    _pillStatusDot = [[UIView alloc] init];
    _pillStatusDot.translatesAutoresizingMaskIntoConstraints = NO;
    _pillStatusDot.layer.cornerRadius = 4.0;
    _pillStatusDot.backgroundColor = [UIColor colorWithWhite:0.55 alpha:1];
    [_pillStatusDot.widthAnchor constraintEqualToConstant:8.0].active = YES;
    [_pillStatusDot.heightAnchor constraintEqualToConstant:8.0].active = YES;

    UIImageView *camIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"camera.fill"]];
    camIcon.tintColor = UIColor.whiteColor;
    camIcon.contentMode = UIViewContentModeScaleAspectFit;
    camIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [camIcon.widthAnchor constraintEqualToConstant:15.0].active = YES;
    [camIcon.heightAnchor constraintEqualToConstant:15.0].active = YES;

    [pillContent addArrangedSubview:_pillStatusDot];
    [pillContent addArrangedSubview:camIcon];

    [_floatingControl addSubview:pillContent];
    [NSLayoutConstraint activateConstraints:@[
        [pillContent.centerXAnchor constraintEqualToAnchor:_floatingControl.centerXAnchor],
        [pillContent.centerYAnchor constraintEqualToAnchor:_floatingControl.centerYAnchor]
    ]];

    // Use mutually-exclusive Tap + Pan gestures instead of UIControl TouchUpInside
    // so slight finger jitter never drops taps or stalls drags.
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragFloatingControl:)];
    pan.cancelsTouchesInView = YES;
    pan.delaysTouchesBegan = NO;
    [_floatingControl addGestureRecognizer:pan];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openMainMenuFromPill)];
    [tap requireGestureRecognizerToFail:pan];
    [_floatingControl addGestureRecognizer:tap];
    [self.view addSubview:_floatingControl];

    [self updateVideoButton];
    [self.view bringSubviewToFront:_floatingControl];
    [self schedulePillAutoDim];
}

- (void)schedulePillAutoDim {
    [_pillDimTimer invalidate];
    _pillDimTimer = nil;
    if (!_floatingControl || _floatingControl.hidden) return;
    _floatingControl.alpha = 1.0;
    _pillDimTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                     target:self
                                                   selector:@selector(dimFloatingPill)
                                                   userInfo:nil
                                                    repeats:NO];
}

- (void)dimFloatingPill {
    _pillDimTimer = nil;
    if (!_floatingControl || _floatingControl.hidden) return;
    [UIView animateWithDuration:0.25 animations:^{
        self->_floatingControl.alpha = 0.55;
    }];
}

- (void)openMainMenuFromPill {
    [_pillDimTimer invalidate];
    _pillDimTimer = nil;
    _floatingControl.alpha = 1.0;
    [VCamMenuPresenter showMenu];
}

- (void)acquireKeyWindowForModal {
    if (!sOverlayWindow) return;
    if (!sOverlayWindow.isKeyWindow) {
        UIWindowScene *scene = sOverlayWindow.windowScene;
        for (UIWindow *candidate in scene.windows) {
            if (candidate != sOverlayWindow && candidate.isKeyWindow) {
                sPreviousKeyWindow = candidate;
                break;
            }
        }
    }
    sOverlayWindow.allowsKeyWindow = YES;
    [sOverlayWindow makeKeyAndVisible];
}

- (void)releaseKeyWindowForPassThroughIfNeeded {
    if (!sOverlayWindow) return;
    sOverlayWindow.allowsKeyWindow = NO;
    if (sOverlayWindow.isKeyWindow) {
        [sOverlayWindow resignKeyWindow];
        UIWindow *previousWindow = sPreviousKeyWindow;
        if (previousWindow && !previousWindow.hidden && previousWindow.windowScene == sOverlayWindow.windowScene) {
            [previousWindow makeKeyWindow];
        }
    }
    sPreviousKeyWindow = nil;
}

- (void)showSubmenu:(VCamSubmenuMode)mode {
    _submenuMode = mode;
    _mainScrollView.hidden = (mode != VCamSubmenuModeMain);
    _adjustView.hidden = (mode != VCamSubmenuModeAdjust);
    _lightView.hidden = (mode != VCamSubmenuModeLight);
    _slotsView.hidden = (mode != VCamSubmenuModePhotoSlots && mode != VCamSubmenuModeVideoSlots);

    // Always hide the full-screen dark backdrop and pass touches outside the
    // panel straight to underlying apps (even when the Main Menu is open).
    _backdrop.hidden = YES;
    _passThroughView.menuVisible = NO;

    [self refreshLightReadout];
    [self updateVideoButton];
    [self updateFaceLightButtons];
    [self updatePanelForDeviceOrientation:UIDevice.currentDevice.orientation];
    [self releaseKeyWindowForPassThroughIfNeeded];
}

- (void)openAdjustMenu {
    [self syncAdjustQuickTabToActiveMedia];
    [self refreshAdjustQuickBar];
    [self showSubmenu:VCamSubmenuModeAdjust];
}

- (void)openLightMenu {
    [self showSubmenu:VCamSubmenuModeLight];
}

- (void)backToMainMenu {
    [self showSubmenu:VCamSubmenuModeMain];
    [self refreshStatus];
}

- (void)refreshLightReadout {
    int lightPct = (int)llround(VCamFaceLightIntensityValue() * 100.0);
    CGFloat ev = VCamSettingDouble(VCamExposureEVKey, 0.0, -2.0, 2.0);
    int briPct = (int)llround(VCamSettingDouble(VCamBrightnessKey, 0.0, -0.5, 0.5) * 100.0);
    int conPct = (int)llround(VCamSettingDouble(VCamContrastKey, 1.0, 0.5, 2.0) * 100.0);
    int satPct = (int)llround(VCamSettingDouble(VCamSaturationKey, 1.0, 0.0, 2.0) * 100.0);
    int warmPct = (int)llround(VCamSettingDouble(VCamWarmthKey, 0.0, -1.0, 1.0) * 100.0);

    if (_lightIntensityValLabel) _lightIntensityValLabel.text = [NSString stringWithFormat:@"%d%%", lightPct];
    if (_exposureValLabel) _exposureValLabel.text = [NSString stringWithFormat:@"%+.1f EV", ev];
    if (_brightnessValLabel) _brightnessValLabel.text = [NSString stringWithFormat:@"%+d%%", briPct];
    if (_contrastValLabel) _contrastValLabel.text = [NSString stringWithFormat:@"%d%%", conPct];
    if (_saturationValLabel) _saturationValLabel.text = [NSString stringWithFormat:@"%d%%", satPct];
    if (_warmthValLabel) {
        if (warmPct == 0) _warmthValLabel.text = @"标准 0";
        else if (warmPct > 0) _warmthValLabel.text = [NSString stringWithFormat:@"暖 +%d", warmPct];
        else _warmthValLabel.text = [NSString stringWithFormat:@"冷 %d", warmPct];
    }
}

- (void)updateVideoButton {
    if (!_videoButton) return;
    NSString *mediaType = VCamCopySetting(VCamMediaTypeKey);
    BOOL isVideo = VCamIsPlaybackMediaType(mediaType);
    BOOL isStream = [mediaType isKindOfClass:NSString.class] && [mediaType isEqualToString:@"stream"];
    BOOL paused = [VCamCopySetting(VCamVideoPausedKey) boolValue];
    NSString *title = isStream
        ? (paused ? @"恢复直播" : @"暂停直播")
        : (paused ? @"恢复视频" : @"暂停视频");
    [_videoButton setTitle:title forState:UIControlStateNormal];
    _videoButton.enabled = isVideo;
    _videoButton.alpha = isVideo ? 1.0 : 0.38;
}

- (void)toggleVideoPlayback {
    NSString *mediaType = VCamCopySetting(VCamMediaTypeKey);
    if (!VCamIsPlaybackMediaType(mediaType)) return;
    BOOL paused = [VCamCopySetting(VCamVideoPausedKey) boolValue];
    VCamSetSetting(VCamVideoPausedKey, @(!paused));
    [self updateVideoButton];
}

- (void)dragFloatingControl:(UIPanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _isDraggingPill = YES;
        [_pillDimTimer invalidate];
        _pillDimTimer = nil;
        _floatingControl.alpha = 1.0;
        _floatingStartCenter = _floatingControl.center;
        [self.view bringSubviewToFront:_floatingControl];
        return;
    }
    CGFloat viewW = CGRectGetWidth(self.view.bounds);
    CGFloat viewH = CGRectGetHeight(self.view.bounds);
    CGFloat halfW = CGRectGetWidth(_floatingControl.bounds) * 0.5;
    CGFloat halfH = CGRectGetHeight(_floatingControl.bounds) * 0.5;
    CGFloat minY = halfH + 52.0;
    CGFloat maxY = MAX(minY, viewH - halfH - 34.0);

    if (gesture.state == UIGestureRecognizerStateChanged) {
        CGPoint translation = [gesture translationInView:self.view];
        CGPoint center = CGPointMake(_floatingStartCenter.x + translation.x, _floatingStartCenter.y + translation.y);
        center.x = MAX(halfW + 10.0, MIN(viewW - halfW - 10.0, center.x));
        center.y = MAX(minY, MIN(maxY, center.y));
        _floatingControl.center = center;
        return;
    }
    if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        _isDraggingPill = NO;
        CGFloat snapX = (_floatingControl.center.x < viewW * 0.5) ? (halfW + 10.0) : (viewW - halfW - 10.0);
        CGFloat snapY = MAX(minY, MIN(maxY, _floatingControl.center.y));
        [UIView animateWithDuration:0.22
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self->_floatingControl.center = CGPointMake(snapX, snapY);
        } completion:^(BOOL finished) {
            (void)finished;
            [self schedulePillAutoDim];
        }];
    }
}

#pragma mark - 1.5x Double-Black-Ring Hollow Color Picker & Light Controls (0.1.76)

// Requirement 3: 1.5x enlarged (28pt -> 42pt) hollow color picker:
// Transparent center, wrapped by TWO black rings with a gap between them,
// where the gap displays the live sampled color. Never snaps to screen edges.
- (void)setupColorPicker {
    CGSize screen = UIScreen.mainScreen.bounds.size;
    CGFloat size = 42.0;
    _colorPickerView = [[UIView alloc] initWithFrame:CGRectMake(screen.width * 0.5 - size * 0.5,
                                                                screen.height * 0.35 - size * 0.5,
                                                                size,
                                                                size)];
    _colorPickerView.backgroundColor = UIColor.clearColor;
    _colorPickerView.opaque = NO;
    _colorPickerView.hidden = YES;

    CGPoint center = CGPointMake(size * 0.5, size * 0.5);

    // 1) Outer black ring (radius 18.2, lineWidth 3.0 -> spans r=16.7..19.7)
    CAShapeLayer *outerBlackRing = [CAShapeLayer layer];
    outerBlackRing.path = [UIBezierPath bezierPathWithArcCenter:center
                                                         radius:18.2
                                                     startAngle:0
                                                       endAngle:(CGFloat)(M_PI * 2.0)
                                                      clockwise:YES].CGPath;
    outerBlackRing.fillColor = UIColor.clearColor.CGColor;
    outerBlackRing.strokeColor = [UIColor colorWithWhite:0.0 alpha:0.92].CGColor;
    outerBlackRing.lineWidth = 3.0;
    [_colorPickerView.layer addSublayer:outerBlackRing];

    // 2) Middle gap ring filled with the sampled color (radius 14.6, lineWidth 4.2 -> spans r=12.5..16.7)
    _colorRingLayer = [CAShapeLayer layer];
    _colorRingLayer.path = [UIBezierPath bezierPathWithArcCenter:center
                                                          radius:14.6
                                                      startAngle:0
                                                        endAngle:(CGFloat)(M_PI * 2.0)
                                                       clockwise:YES].CGPath;
    _colorRingLayer.fillColor = UIColor.clearColor.CGColor;
    _colorRingLayer.strokeColor = [UIColor colorWithRed:1.0 green:1.0 blue:1.0 alpha:1.0].CGColor;
    _colorRingLayer.lineWidth = 4.2;
    [_colorPickerView.layer addSublayer:_colorRingLayer];

    // 3) Inner black ring around the transparent center hole (radius 11.0, lineWidth 3.0 -> spans r=9.5..12.5)
    CAShapeLayer *innerBlackRing = [CAShapeLayer layer];
    innerBlackRing.path = [UIBezierPath bezierPathWithArcCenter:center
                                                         radius:11.0
                                                     startAngle:0
                                                       endAngle:(CGFloat)(M_PI * 2.0)
                                                      clockwise:YES].CGPath;
    innerBlackRing.fillColor = UIColor.clearColor.CGColor;
    innerBlackRing.strokeColor = [UIColor colorWithWhite:0.0 alpha:0.92].CGColor;
    innerBlackRing.lineWidth = 3.0;
    [_colorPickerView.layer addSublayer:innerBlackRing];

    // 4) Gap-centered aiming crosshair inside the transparent hole: 4 arms from
    // r=3.2..7.8 pt leave the central 6x6 px sampling patch completely clear
    // (0 pixel contamination) while pinpointing the exact sampled center.
    UIBezierPath *crossPath = [UIBezierPath bezierPath];
    [crossPath moveToPoint:CGPointMake(center.x, center.y - 7.8)];
    [crossPath addLineToPoint:CGPointMake(center.x, center.y - 3.2)];
    [crossPath moveToPoint:CGPointMake(center.x, center.y + 3.2)];
    [crossPath addLineToPoint:CGPointMake(center.x, center.y + 7.8)];
    [crossPath moveToPoint:CGPointMake(center.x - 7.8, center.y)];
    [crossPath addLineToPoint:CGPointMake(center.x - 3.2, center.y)];
    [crossPath moveToPoint:CGPointMake(center.x + 3.2, center.y)];
    [crossPath addLineToPoint:CGPointMake(center.x + 7.8, center.y)];

    CAShapeLayer *crossHalo = [CAShapeLayer layer];
    crossHalo.path = crossPath.CGPath;
    crossHalo.fillColor = UIColor.clearColor.CGColor;
    crossHalo.strokeColor = [UIColor colorWithWhite:0.0 alpha:0.85].CGColor;
    crossHalo.lineWidth = 1.6;
    crossHalo.lineCap = kCALineCapRound;
    [_colorPickerView.layer addSublayer:crossHalo];

    CAShapeLayer *crossCore = [CAShapeLayer layer];
    crossCore.path = crossPath.CGPath;
    crossCore.fillColor = UIColor.clearColor.CGColor;
    crossCore.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.95].CGColor;
    crossCore.lineWidth = 0.7;
    crossCore.lineCap = kCALineCapRound;
    [_colorPickerView.layer addSublayer:crossCore];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragColorPicker:)];
    pan.cancelsTouchesInView = YES;
    pan.delaysTouchesBegan = NO;
    [_colorPickerView addGestureRecognizer:pan];
    [self.view addSubview:_colorPickerView];
    [self.view bringSubviewToFront:_colorPickerView];

    _smoothedRGBA[0] = 1.0f;
    _smoothedRGBA[1] = 1.0f;
    _smoothedRGBA[2] = 1.0f;
    _smoothedRGBA[3] = 1.0f;
    _lastPublishedPickerColor = 0;
    _lastPlistColorWriteAt = 0.0;
    _isDraggingPicker = NO;
}

// 0.1.77 respring fix — live screen sampling state (main thread only).
//
// Root causes of the "开启补光取色 + 打开相机 → 注销重启" SpringBoard crash:
//  1. _UICreateScreenUIImage() follows the Create rule and returns a +1
//     (NS_RETURNS_RETAINED) UIImage. It was declared as a plain `UIImage *`
//     return, so ARC never released it: every capture leaked a full-screen
//     IOSurface-backed image (~10-15 MB) at 15-28 Hz. Launching Camera adds
//     large camera/IOSurface allocations on top, SpringBoard crosses its
//     jetsam limit and gets killed (= respring).
//  2. 0.1.76 called the UIKit-private capture on a background GCD queue.
//     UIKit/CoreAnimation snapshot APIs are main-thread only; racing them with
//     SpringBoard's app-launch transaction can crash SpringBoard.
// Capture on the main thread, back off when capture gets expensive, and
// reuse the last live color during frontmost-app transitions.
static const CFTimeInterval VCamMinScreenCaptureInterval = 1.0 / 30.0;
static float sCachedLiveScreenRGBA[4] = {1.0f, 1.0f, 1.0f, 1.0f};
static BOOL sHasCachedLiveScreenRGBA = NO;
static CFTimeInterval sLastLiveScreenCaptureAt = 0.0;
static CFTimeInterval sLiveScreenCaptureInterval;
static CFTimeInterval sLiveScreenPausedUntil = 0.0;
static NSUInteger sLiveScreenCaptureFailures = 0;
static NSString *sLastFrontmostBundleID = nil;
static float sLastRawRGB[3] = {0.0f, 0.0f, 0.0f};
static CFTimeInterval sLastScreenChangeAt = 0.0;
static float sFlashReleaseGain = 1.0f;
static BOOL sFlashNeutralReleased = NO;
static float sFlashDesat = 0.0f;
static BOOL sFlashEarlyRelease = NO;
static CFTimeInterval sLastFlashTickAt = 0.0;

static void VCamResetFaceLightSampleState(void) {
    CFTimeInterval now = CACurrentMediaTime();
    sLastScreenChangeAt = now;
    sLastFlashTickAt = now;
    memset(sLastRawRGB, 0, sizeof(sLastRawRGB));
    sLiveScreenCaptureInterval = VCamMinScreenCaptureInterval;
    sFlashReleaseGain = 1.0f;
    sFlashNeutralReleased = NO;
    sFlashDesat = 0.0f;
    sFlashEarlyRelease = NO;
}

static NSString *VCamCurrentFrontmostBundleID(void) {
    UIApplication *app = UIApplication.sharedApplication;
    SEL sel = NSSelectorFromString(@"_accessibilityFrontMostApplication");
    if (!app || ![app respondsToSelector:sel]) return nil;
    id (*msg)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id frontApp = msg(app, sel);
    if (!frontApp) return @"com.apple.springboard";
    SEL bidSel = NSSelectorFromString(@"bundleIdentifier");
    if (![frontApp respondsToSelector:bidSel]) return nil;
    id bid = msg(frontApp, bidSel);
    return [bid isKindOfClass:[NSString class]] ? bid : nil;
}
// ── 屏幕取色：改为图层树采样，不再截屏 ──────────────────────────────────
// 原实现每帧在主线程同步截一次整屏（_UICreateScreenUIImage / UIGetScreenImage），
// 再从截图里裁 6x6 取平均值，并且按截屏耗时自适应降频
// （sLiveScreenCaptureInterval = MAX(min, cost * 3)）。
// 截屏一慢，取色就跟不上三色挑战的节奏 —— 这就是「三色一开就变卡」的来源。
//
// 现在直接读屏幕的图层树：遍历可见窗口/子层，按 面积 × alpha 加权平均，
// 物理上等于「这块面光源对人脸的积分照度」。不渲染、不读回像素、没有 IOSurface
// 分配，开销是微秒级，可以稳定跟着采集帧率跑。
//
// 签名保持不变，调用方（VCamSampleLiveScreenColor）无需改动。
static BOOL VCamCaptureScreenPatchSynchronously(CGFloat nx, CGFloat ny, float *rgbaOut) {
    if (!rgbaOut) return NO;
    (void)nx; (void)ny;          // 面光源是整屏积分，不再按取色点采样

    S3LightSample s = [[S3ScreenProbe shared] currentSample];
    rgbaOut[0] = s.r;
    rgbaOut[1] = s.g;
    rgbaOut[2] = s.b;
    rgbaOut[3] = 1.0f;

    // 置信度过低说明连图层树都没读到（比如被远程视图盖住），
    // 让上层沿用上一次有效值，而不是把 0 当真值用。
    return s.confidence > 0.02f;
}

static BOOL VCamSampleLiveScreenColor(CGFloat nx, CGFloat ny, float *rgbaOut) {
    if (!rgbaOut) return NO;
    if (![NSThread isMainThread]) {
        if (sHasCachedLiveScreenRGBA) {
            memcpy(rgbaOut, sCachedLiveScreenRGBA, sizeof(float) * 4);
            return YES;
        }
        return NO;
    }

    CFTimeInterval now = CACurrentMediaTime();

    // Briefly pause live capture while SpringBoard commits an app launch.
    NSString *front = VCamCurrentFrontmostBundleID();
    if (front && (!sLastFrontmostBundleID || ![front isEqualToString:sLastFrontmostBundleID])) {
        if (sLastFrontmostBundleID) sLiveScreenPausedUntil = now + 0.25;
        sLastFrontmostBundleID = [front copy];
    }

    // Allow a sub-millisecond margin so normal display jitter does not
    // postpone a 30 Hz screenshot by another 60 Hz display tick.
    BOOL due = (now >= sLiveScreenPausedUntil) &&
               (now - sLastLiveScreenCaptureAt + 0.0005 >= sLiveScreenCaptureInterval);
    if (due) {
        float captured[4] = {1.0f, 1.0f, 1.0f, 1.0f};
        BOOL ok = NO;
        @autoreleasepool {
            ok = VCamCaptureScreenPatchSynchronously(nx, ny, captured);
        }
        CFTimeInterval end = CACurrentMediaTime();
        // Measure from capture start and leave main-thread time for UI
        // and video when the snapshot itself becomes expensive.
        sLastLiveScreenCaptureAt = now;
        CFTimeInterval cost = end - now;
        if (ok) {
            memcpy(sCachedLiveScreenRGBA, captured, sizeof(float) * 4);
            sHasCachedLiveScreenRGBA = YES;
            sLiveScreenCaptureFailures = 0;
            sLiveScreenCaptureInterval = MIN(0.150, MAX(VCamMinScreenCaptureInterval, cost * 3.0));
        } else {
            sLiveScreenCaptureFailures++;
            sLiveScreenCaptureInterval = MIN(1.0, 0.10 * (CFTimeInterval)(1 + MIN(sLiveScreenCaptureFailures, 9u)));
        }
    }

    if (sHasCachedLiveScreenRGBA) {
        memcpy(rgbaOut, sCachedLiveScreenRGBA, sizeof(float) * 4);
        return YES;
    }

    // Fallback: lock-free SHM probe when live screen capture hasn't produced a sample yet.
    uint32_t frameWidth = 0, frameHeight = 0, frameSequence = 0;
    return VCamShmSampleLatestColor(nx, ny, 6.0f, rgbaOut, &frameWidth, &frameHeight, &frameSequence);
}

- (void)restoreColorPickerPosition {
    id savedX = VCamCopySetting(VCamFaceLightPickerXKey);
    id savedY = VCamCopySetting(VCamFaceLightPickerYKey);
    if (![savedX respondsToSelector:@selector(doubleValue)] || ![savedY respondsToSelector:@selector(doubleValue)]) {
        return;
    }
    CGSize screen = UIScreen.mainScreen.bounds.size;
    CGFloat half = CGRectGetWidth(_colorPickerView.bounds) * 0.5;
    CGFloat x = MAX(half + 4.0, MIN(screen.width - half - 4.0, [savedX doubleValue] * screen.width));
    CGFloat y = MAX(half + 24.0, MIN(screen.height - half - 20.0, [savedY doubleValue] * screen.height));
    _colorPickerView.center = CGPointMake(x, y);
}

- (BOOL)shouldSampleFaceLightColor {
    return _colorPickerView && !_colorPickerView.hidden &&
           _cachedFaceLightEnabled && _cachedFaceLightIntensity > 0.001;
}

- (void)updateColorSampling {
    if (![self shouldSampleFaceLightColor]) {
        [_colorSampleDisplayLink invalidate];
        _colorSampleDisplayLink = nil;
        return;
    }
    if (_colorSampleDisplayLink) return;

    VCamResetFaceLightSampleState();
    _colorSampleDisplayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(samplePickerColor)];
    if (@available(iOS 15.0, *)) {
        _colorSampleDisplayLink.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
    } else {
        _colorSampleDisplayLink.preferredFramesPerSecond = 60;
    }
    [_colorSampleDisplayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    [self samplePickerColor];
}

- (void)samplePickerColor {
    if (![self shouldSampleFaceLightColor]) return;

    CGFloat W = UIScreen.mainScreen.bounds.size.width;
    CGFloat H = UIScreen.mainScreen.bounds.size.height;
    if (W < 2.0 || H < 2.0) return;
    CGFloat nx = _colorPickerView.center.x / W;
    CGFloat ny = _colorPickerView.center.y / H;

    float rgba[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    BOOL sampled = VCamSampleLiveScreenColor(nx, ny, rgba);
    if (!sampled) return;

    float maxDiff = fmaxf(fabsf(rgba[0] - _smoothedRGBA[0]),
                          fmaxf(fabsf(rgba[1] - _smoothedRGBA[1]),
                                fabsf(rgba[2] - _smoothedRGBA[2])));
    float dPrev = fmaxf(fabsf(rgba[0] - sLastRawRGB[0]),
                        fmaxf(fabsf(rgba[1] - sLastRawRGB[1]),
                              fabsf(rgba[2] - sLastRawRGB[2])));
    CFTimeInterval nowT = CACurrentMediaTime();
    float dt = (sLastFlashTickAt > 0.0) ? (float)fmax(0.004, fmin(0.05, nowT - sLastFlashTickAt)) : 0.016f;
    sLastFlashTickAt = nowT;
    if (dPrev > 0.02f) sLastScreenChangeAt = nowT;
    memcpy(sLastRawRGB, rgba, sizeof(sLastRawRGB));

    float alpha = 1.0f;
    if (_cachedFlashReleaseEnabled) {
        float hiC = fmaxf(rgba[0], fmaxf(rgba[1], rgba[2]));
        float loC = fminf(rgba[0], fminf(rgba[1], rgba[2]));
        float chm = (hiC > 0.01f) ? (hiC - loC) / hiC : 0.0f;
        if (chm < 0.40f) {
            // Neutral/white screen: snap off any residual color tint and converge gain to 0.20.
            if (!sFlashNeutralReleased) {
                sFlashNeutralReleased = YES;
                sFlashEarlyRelease = NO;
                sFlashDesat = 1.0f;
                _smoothedRGBA[0] = rgba[0];
                _smoothedRGBA[1] = rgba[1];
                _smoothedRGBA[2] = rgba[2];
                sFlashReleaseGain = 1.0f;
            } else {
                sFlashEarlyRelease = NO;
                sFlashDesat = 1.0f;
            }
            if (sFlashReleaseGain > 0.20f) {
                sFlashReleaseGain = fmaxf(0.20f, sFlashReleaseGain - 8.0f * dt);
            } else {
                sFlashReleaseGain = fminf(0.20f, sFlashReleaseGain + 4.0f * dt);
            }
        } else {
            if (sFlashNeutralReleased) {
                if (sFlashEarlyRelease) {
                    if (dPrev > 0.04f) {
                        // New saturated flash color arrived during early release -> re-arm immediately.
                        sFlashNeutralReleased = NO;
                        sFlashEarlyRelease = NO;
                        sFlashDesat = 0.0f;
                        sFlashReleaseGain = 1.0f;
                    } else {
                        // Ramp hue to neutral over ~100 ms and reduce gain toward 0.50.
                        sFlashDesat = fminf(1.0f, sFlashDesat + 10.0f * dt);
                        sFlashReleaseGain = fmaxf(0.50f, sFlashReleaseGain - 5.0f * dt);
                    }
                } else {
                    sFlashNeutralReleased = NO;
                    sFlashDesat = 0.0f;
                    sFlashReleaseGain = 1.0f;
                }
            } else if ((nowT - sLastScreenChangeAt) * 1000.0 >= 300.0) {
                // Single saturated color held >= 300 ms -> start smooth early release.
                sFlashNeutralReleased = YES;
                sFlashEarlyRelease = YES;
                sFlashDesat = 0.0f;
                sFlashReleaseGain = 1.0f;
            } else {
                sFlashReleaseGain = 1.0f;
            }
        }
        alpha = ((nowT - sLastScreenChangeAt) * 1000.0 >= 80.0 || chm < 0.40f)
            ? 0.55f
            : ((maxDiff > 0.04f) ? 1.0f : 0.94f);
    } else {
        sFlashNeutralReleased = NO;
        sFlashEarlyRelease = NO;
        sFlashDesat = 0.0f;
        sFlashReleaseGain = 1.0f;
        alpha = ((nowT - sLastScreenChangeAt) * 1000.0 >= 80.0 && maxDiff <= 0.03f)
            ? 0.55f
            : ((maxDiff > 0.03f) ? 1.0f : 0.95f);
    }
    for (int i = 0; i < 4; i++) {
        _smoothedRGBA[i] += (rgba[i] - _smoothedRGBA[i]) * alpha;
    }

    float pubR = fminf(1.0f, fmaxf(0.0f, _smoothedRGBA[0]));
    float pubG = fminf(1.0f, fmaxf(0.0f, _smoothedRGBA[1]));
    float pubB = fminf(1.0f, fmaxf(0.0f, _smoothedRGBA[2]));
    if (_cachedFlashReleaseEnabled && sFlashNeutralReleased) {
        float m = fmaxf(pubR, fmaxf(pubG, pubB));
        pubR += (m - pubR) * sFlashDesat;
        pubG += (m - pubG) * sFlashDesat;
        pubB += (m - pubB) * sFlashDesat;
        pubR = fminf(1.0f, fmaxf(0.0f, pubR * sFlashReleaseGain));
        pubG = fminf(1.0f, fmaxf(0.0f, pubG * sFlashReleaseGain));
        pubB = fminf(1.0f, fmaxf(0.0f, pubB * sFlashReleaseGain));
    }

    uint32_t packed = ((uint32_t)llround(pubR * 255.0f) << 16) |
                      ((uint32_t)llround(pubG * 255.0f) << 8) |
                      (uint32_t)llround(pubB * 255.0f);
    if (!_hasFastPickerColor || packed != _lastFastPickerColor) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _colorRingLayer.strokeColor =
            [UIColor colorWithRed:pubR green:pubG blue:pubB alpha:1.0].CGColor;
        [CATransaction commit];
        _lastFastPickerColor = packed;
        _hasFastPickerColor = YES;
    }
    VCamPublishFastFaceLightState(_cachedFaceLightEnabled, packed, _cachedFaceLightIntensity, nx, ny);

    CFTimeInterval now = CACurrentMediaTime();
    if (!_isDraggingPicker && packed != _lastPublishedPickerColor && (now - _lastPlistColorWriteAt) >= 0.35) {
        _lastPublishedPickerColor = packed;
        _lastPlistColorWriteAt = now;
        uint32_t colorToPersist = packed;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            VCamSetSetting(VCamFaceLightColorKey, @(colorToPersist));
        });
    }
}

- (void)dragColorPicker:(UIPanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _isDraggingPicker = YES;
        _colorPickerStartCenter = _colorPickerView.center;
        [self.view bringSubviewToFront:_colorPickerView];
        return;
    }
    CGFloat viewW = CGRectGetWidth(self.view.bounds);
    CGFloat viewH = CGRectGetHeight(self.view.bounds);
    CGFloat half = CGRectGetWidth(_colorPickerView.bounds) * 0.5;
    CGFloat minY = half + 24.0;
    CGFloat maxY = MAX(minY, viewH - half - 20.0);

    if (gesture.state == UIGestureRecognizerStateChanged ||
        gesture.state == UIGestureRecognizerStateEnded ||
        gesture.state == UIGestureRecognizerStateCancelled) {
        CGPoint translation = [gesture translationInView:self.view];
        CGPoint center = CGPointMake(_colorPickerStartCenter.x + translation.x,
                                     _colorPickerStartCenter.y + translation.y);
        center.x = MAX(half + 4.0, MIN(viewW - half - 4.0, center.x));
        center.y = MAX(minY, MIN(maxY, center.y));
        _colorPickerView.center = center;
        CGSize screen = UIScreen.mainScreen.bounds.size;
        CGFloat nx = (screen.width > 1.0) ? (center.x / screen.width) : 0.5;
        CGFloat ny = (screen.height > 1.0) ? (center.y / screen.height) : 0.35;
        if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
            _isDraggingPicker = NO;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                VCamSetSetting(VCamFaceLightPickerXKey, @(nx));
                VCamSetSetting(VCamFaceLightPickerYKey, @(ny));
            });
            [self samplePickerColor];
        } else {
            [self samplePickerColor];
        }
    }
}

- (void)publishFaceLightState {
    CGSize screen = UIScreen.mainScreen.bounds.size;
    CGFloat nx = (screen.width > 1.0) ? (_colorPickerView.center.x / screen.width) : 0.5;
    CGFloat ny = (screen.height > 1.0) ? (_colorPickerView.center.y / screen.height) : 0.35;
    uint32_t packed = _hasFastPickerColor ? _lastFastPickerColor : 0xFFFFFFu;
    VCamPublishFastFaceLightState(_cachedFaceLightEnabled, packed, _cachedFaceLightIntensity, nx, ny);
}

- (void)toggleFaceLight {
    BOOL enabled = ![VCamCopySetting(VCamFaceLightEnabledKey) boolValue];
    VCamSetSetting(VCamFaceLightEnabledKey, @(enabled));
    [self updateFaceLightButtons];
}

- (void)toggleFlashRelease {
    id val = VCamCopySetting(VCamFlashReleaseEnabledKey);
    BOOL current = [val respondsToSelector:@selector(boolValue)] ? [val boolValue] : YES;
    BOOL next = !current;
    _cachedFlashReleaseEnabled = next;
    VCamSetSetting(VCamFlashReleaseEnabledKey, @(next));
    VCamResetFaceLightSampleState();
    [self updateFaceLightButtons];
}

- (void)updateFaceLightButtons {
    BOOL enabled = [VCamCopySetting(VCamFaceLightEnabledKey) boolValue];
    id flashVal = VCamCopySetting(VCamFlashReleaseEnabledKey);
    BOOL flashReleaseEnabled = [flashVal respondsToSelector:@selector(boolValue)] ? [flashVal boolValue] : YES;
    CGFloat intensity = VCamFaceLightIntensityValue();
    BOOL lightStateChanged = _cachedFaceLightEnabled != enabled || _cachedFaceLightIntensity != intensity;
    _cachedFaceLightEnabled = enabled;
    _cachedFlashReleaseEnabled = flashReleaseEnabled;
    _cachedFaceLightIntensity = intensity;
    if (_colorPickerView) {
        _colorPickerView.hidden = !enabled;
        if (enabled) [self.view bringSubviewToFront:_colorPickerView];
        // Send the new switch and strength even when sampling is stopped.
        if (lightStateChanged) [self publishFaceLightState];
        [self updateColorSampling];
    }
    UIColor *offGlass = [UIColor colorWithWhite:1.0 alpha:0.12];
    UIColor *onLightGreen = [UIColor colorWithRed:0.26 green:0.78 blue:0.48 alpha:0.88];
    if (_faceLightButton) {
        [_faceLightButton setTitle:@"人脸补光" forState:UIControlStateNormal];
        _faceLightButton.backgroundColor = enabled ? onLightGreen : offGlass;
    }
    if (_flashReleaseButton) {
        [_flashReleaseButton setTitle:@"闪光退色" forState:UIControlStateNormal];
        _flashReleaseButton.backgroundColor = flashReleaseEnabled ? onLightGreen : offGlass;
    }
    if (_mainLightEntryButton) {
        [_mainLightEntryButton setTitle:(enabled ? @"补光参数 ✓" : @"补光参数") forState:UIControlStateNormal];
        _mainLightEntryButton.backgroundColor = enabled
            ? [UIColor colorWithRed:0.85 green:0.55 blue:0.20 alpha:0.85]
            : offGlass;
    }
}

- (void)toggleColorPicker {
    [self toggleFaceLight];
}

- (void)faceLightUp {
    [self nudgeFaceLight:0.01];
}
- (void)faceLightDown {
    [self nudgeFaceLight:-0.01];
}
- (void)nudgeFaceLight:(CGFloat)delta {
    CGFloat value = MAX(0.0, MIN(2.0, VCamFaceLightIntensityValue() + delta));
    VCamSetSetting(VCamFaceLightIntensityKey, @(value));
    // Auto-disable when reaching zero. Pressing "+" enables the light again.
    if (value <= 0.0 && _cachedFaceLightEnabled) {
        VCamSetSetting(VCamFaceLightEnabledKey, @NO);
    } else if (delta > 0.0 && value > 0.0 && !_cachedFaceLightEnabled) {
        VCamSetSetting(VCamFaceLightEnabledKey, @YES);
    }
    [self updateFaceLightButtons];
    [self refreshLightReadout];
}

- (void)exposureUp { [self nudgeSetting:VCamExposureEVKey fallback:0.0 delta:0.10 min:-2.0 max:2.0]; }
- (void)exposureDown { [self nudgeSetting:VCamExposureEVKey fallback:0.0 delta:-0.10 min:-2.0 max:2.0]; }
- (void)brightnessUp { [self nudgeSetting:VCamBrightnessKey fallback:0.0 delta:0.01 min:-0.5 max:0.5]; }
- (void)brightnessDown { [self nudgeSetting:VCamBrightnessKey fallback:0.0 delta:-0.01 min:-0.5 max:0.5]; }
- (void)contrastUp { [self nudgeSetting:VCamContrastKey fallback:1.0 delta:0.01 min:0.5 max:2.0]; }
- (void)contrastDown { [self nudgeSetting:VCamContrastKey fallback:1.0 delta:-0.01 min:0.5 max:2.0]; }
- (void)saturationUp { [self nudgeSetting:VCamSaturationKey fallback:1.0 delta:0.01 min:0.0 max:2.0]; }
- (void)saturationDown { [self nudgeSetting:VCamSaturationKey fallback:1.0 delta:-0.01 min:0.0 max:2.0]; }
- (void)warmthUp { [self nudgeSetting:VCamWarmthKey fallback:0.0 delta:0.01 min:-1.0 max:1.0]; }
- (void)warmthDown { [self nudgeSetting:VCamWarmthKey fallback:0.0 delta:-0.01 min:-1.0 max:1.0]; }

- (void)nudgeSetting:(NSString *)key fallback:(CGFloat)fallback delta:(CGFloat)delta min:(CGFloat)minVal max:(CGFloat)maxVal {
    CGFloat cur = VCamSettingDouble(key, fallback, minVal, maxVal);
    CGFloat next = MAX(minVal, MIN(maxVal, cur + delta));
    VCamSetSetting(key, @(next));
    [self refreshLightReadout];
}

- (void)resetLightAndEnhancements {
    VCamSetSetting(VCamFaceLightIntensityKey, @0.0);
    VCamSetSetting(VCamExposureEVKey, @0.0);
    VCamSetSetting(VCamBrightnessKey, @0.0);
    VCamSetSetting(VCamContrastKey, @1.0);
    VCamSetSetting(VCamSaturationKey, @1.0);
    VCamSetSetting(VCamWarmthKey, @0.0);
    [self updateFaceLightButtons];
    [self refreshLightReadout];
}

- (void)deviceOrientationDidChange:(NSNotification *)notification {
    (void)notification;
    UIDeviceOrientation orientation = UIDevice.currentDevice.orientation;
    if (orientation != UIDeviceOrientationPortrait &&
        orientation != UIDeviceOrientationLandscapeLeft &&
        orientation != UIDeviceOrientationLandscapeRight) {
        return;
    }

    if ([NSThread isMainThread]) {
        [self updatePanelForDeviceOrientation:orientation];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updatePanelForDeviceOrientation:orientation];
        });
    }
}

- (CGPoint)clampedPanelOriginForTarget:(CGPoint)target topMargin:(CGFloat)topMargin bottomMargin:(CGFloat)bottomMargin {
    CGFloat width = CGRectGetWidth(self.view.bounds);
    CGFloat height = CGRectGetHeight(self.view.bounds);
    CGFloat panelW = _panelWidthConstraint.constant;
    CGFloat panelH = _panelHeightConstraint.constant;
    // Rotation rotates around the panel center, so clamp the center against the
    // post-rotation effective visual footprint (effW x effH) instead of raw panelW.
    CGFloat effW = _panelIsLandscape ? panelH : panelW;
    CGFloat effH = _panelIsLandscape ? panelW : panelH;
    CGFloat minCx = effW * 0.5 + 8.0;
    CGFloat maxCx = MAX(minCx, width - effW * 0.5 - 8.0);
    CGFloat minCy = effH * 0.5 + topMargin;
    CGFloat maxCy = MAX(minCy, height - effH * 0.5 - bottomMargin);
    CGFloat cx = MAX(minCx, MIN(maxCx, target.x + panelW * 0.5));
    CGFloat cy = MAX(minCy, MIN(maxCy, target.y + panelH * 0.5));
    return CGPointMake(cx - panelW * 0.5, cy - panelH * 0.5);
}

- (void)positionPanelForCurrentMode {
    if (!_panelLeadingConstraint || !_panelTopConstraint || !_panelWidthConstraint || !_panelHeightConstraint) return;
    CGFloat width = CGRectGetWidth(self.view.bounds);
    CGFloat height = CGRectGetHeight(self.view.bounds);
    CGFloat panelW = _panelWidthConstraint.constant;
    CGFloat panelH = _panelHeightConstraint.constant;
    CGFloat effH = _panelIsLandscape ? panelW : panelH;

    CGFloat targetX = 0;
    CGFloat targetY = 0;
    BOOL isCompact = (_submenuMode != VCamSubmenuModeMain);
    if (isCompact) {
        if (_compactPanelUserPlaced) {
            targetX = _compactPanelSavedOrigin.x;
            targetY = _compactPanelSavedOrigin.y;
        } else {
            targetX = (width - panelW) * 0.5;
            targetY = (height - effH * 0.5 - 50.0) - panelH * 0.5;
        }
    } else {
        if (_mainPanelUserPlaced) {
            targetX = _mainPanelSavedOrigin.x;
            targetY = _mainPanelSavedOrigin.y;
        } else {
            targetX = (width - panelW) * 0.5;
            targetY = (height - panelH) * 0.5;
        }
    }
    CGPoint clamped = [self clampedPanelOriginForTarget:CGPointMake(targetX, targetY)
                                              topMargin:36.0
                                           bottomMargin:20.0];
    _panelLeadingConstraint.constant = clamped.x;
    _panelTopConstraint.constant = clamped.y;
}

- (void)dragMainPanel:(UIPanGestureRecognizer *)gesture {
    if (!_panel || _panel.hidden || !_panelLeadingConstraint || !_panelTopConstraint) return;
    BOOL isCompact = (_submenuMode != VCamSubmenuModeMain);
    if (gesture.state == UIGestureRecognizerStateBegan) {
        if (isCompact) _compactPanelUserPlaced = YES;
        else _mainPanelUserPlaced = YES;
        _mainPanelDragLead = _panelLeadingConstraint.constant;
        _mainPanelDragTop = _panelTopConstraint.constant;
        [self.view bringSubviewToFront:_panel];
        return;
    }
    if (gesture.state == UIGestureRecognizerStateChanged || gesture.state == UIGestureRecognizerStateEnded) {
        CGPoint translation = [gesture translationInView:self.view];
        CGPoint clamped = [self clampedPanelOriginForTarget:CGPointMake(_mainPanelDragLead + translation.x,
                                                                        _mainPanelDragTop + translation.y)
                                                  topMargin:24.0
                                               bottomMargin:16.0];
        _panelLeadingConstraint.constant = clamped.x;
        _panelTopConstraint.constant = clamped.y;
        if (isCompact) _compactPanelSavedOrigin = clamped;
        else _mainPanelSavedOrigin = clamped;
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer != _mainPanelPan && gestureRecognizer != _logOverlayPan) return YES;
    UIView *container = (gestureRecognizer == _logOverlayPan) ? _logOverlayView : _panel;
    UIView *view = touch.view;
    while (view && view != container) {
        if ([view isKindOfClass:UIControl.class] || [view isKindOfClass:UISlider.class] ||
            [view isKindOfClass:UITextField.class]) {
            return NO;
        }
        if (gestureRecognizer == _logOverlayPan && view == _logScrollView && _logScrollView.scrollEnabled) {
            return NO;
        }
        view = view.superview;
    }
    return YES;
}

- (void)updatePanelForDeviceOrientation:(UIDeviceOrientation)orientation {
    if (!_panel || !_panelWidthConstraint || !_panelHeightConstraint) return;

    BOOL landscape = (orientation == UIDeviceOrientationLandscapeLeft ||
                      orientation == UIDeviceOrientationLandscapeRight);
    _panelIsLandscape = landscape;
    CGSize bounds = self.view.bounds.size;
    CGFloat shortEdge = MIN(bounds.width, bounds.height);
    CGFloat longEdge = MAX(bounds.width, bounds.height);
    // In UIKit's Y-down coordinate system, LandscapeLeft (device rotated CCW,
    // home indicator on right) requires +M_PI_2 to keep panel upright.
    CGFloat landscapeAngle = (orientation == UIDeviceOrientationLandscapeLeft) ? (CGFloat)M_PI_2 : (CGFloat)-M_PI_2;

    if (_submenuMode == VCamSubmenuModeAdjust) {
        _panelWidthConstraint.constant = MIN(shortEdge - 24.0, 288.0);
        _panelHeightConstraint.constant = 206.0;
        _panel.transform = landscape ? CGAffineTransformMakeRotation(landscapeAngle) : CGAffineTransformIdentity;
    } else if (_submenuMode == VCamSubmenuModeLight) {
        _panelWidthConstraint.constant = MIN(shortEdge - 24.0, 304.0);
        _panelHeightConstraint.constant = 216.0;
        _panel.transform = landscape ? CGAffineTransformMakeRotation(landscapeAngle) : CGAffineTransformIdentity;
    } else if (_submenuMode == VCamSubmenuModePhotoSlots || _submenuMode == VCamSubmenuModeVideoSlots) {
        _panelWidthConstraint.constant = MIN(shortEdge - 24.0, 312.0);
        _panelHeightConstraint.constant = 218.0;
        _panel.transform = landscape ? CGAffineTransformMakeRotation(landscapeAngle) : CGAffineTransformIdentity;
    } else if (landscape) {
        _panelWidthConstraint.constant = MIN(longEdge - 72.0, 440.0);
        _panelHeightConstraint.constant = MIN(shortEdge - 32.0, 336.0);
        _panel.transform = CGAffineTransformMakeRotation(landscapeAngle);
    } else {
        _panelWidthConstraint.constant = MIN(shortEdge - 32.0, 326.0);
        _panelHeightConstraint.constant = MIN(longEdge - 96.0, 352.0);
        _panel.transform = CGAffineTransformIdentity;
    }
    [self positionPanelForCurrentMode];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIDeviceOrientationDidChangeNotification object:nil];
    [[UIDevice currentDevice] endGeneratingDeviceOrientationNotifications];
    [_pillDimTimer invalidate];
    [_diagnosticTimer invalidate];
    [_colorSampleDisplayLink invalidate];
}

#pragma mark - Standalone Transparent Frosted-Glass Floating Log Overlay (0.1.109 / 0.1.110)

- (void)setupLogOverlay {
    UIView *container = [[UIView alloc] init];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    container.backgroundColor = UIColor.clearColor;
    container.layer.shadowColor = UIColor.blackColor.CGColor;
    container.layer.shadowOpacity = 0.34;
    container.layer.shadowRadius = 12.0;
    container.layer.shadowOffset = CGSizeMake(0, 6);
    container.hidden = YES;
    _logOverlayView = container;
    _logFullMode = NO;

    UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    glass.translatesAutoresizingMaskIntoConstraints = NO;
    glass.layer.cornerRadius = 16.0;
    glass.layer.masksToBounds = YES;
    glass.layer.borderWidth = 1.0;
    glass.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.26].CGColor;
    glass.contentView.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.11 alpha:0.32];
    [container addSubview:glass];
    [NSLayoutConstraint activateConstraints:@[
        [glass.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [glass.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [glass.topAnchor constraintEqualToAnchor:container.topAnchor],
        [glass.bottomAnchor constraintEqualToAnchor:container.bottomAnchor]
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [glass.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:glass.contentView.leadingAnchor constant:10.0],
        [stack.trailingAnchor constraintEqualToAnchor:glass.contentView.trailingAnchor constant:-10.0],
        [stack.topAnchor constraintEqualToAnchor:glass.contentView.topAnchor constant:8.0],
        [stack.bottomAnchor constraintEqualToAnchor:glass.contentView.bottomAnchor constant:-9.0]
    ]];

    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 4.0;

    _logStatusDot = [[UIView alloc] init];
    _logStatusDot.translatesAutoresizingMaskIntoConstraints = NO;
    _logStatusDot.layer.cornerRadius = 3.5;
    _logStatusDot.backgroundColor = [UIColor colorWithRed:0.20 green:0.83 blue:0.60 alpha:1.0];
    [_logStatusDot.widthAnchor constraintEqualToConstant:7.0].active = YES;
    [_logStatusDot.heightAnchor constraintEqualToConstant:7.0].active = YES;

    UILabel *titleLbl = VCamMakeLabel(@"实时日志", [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold], UIColor.whiteColor);
    titleLbl.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.65];
    titleLbl.shadowOffset = CGSizeMake(0, 0.8);
    [titleLbl setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *verLbl = VCamMakeLabel([NSString stringWithFormat:@"v%@", VCamRuntimeVersion],
                                    [UIFont monospacedSystemFontOfSize:8.5 weight:UIFontWeightRegular],
                                    [UIColor colorWithWhite:1.0 alpha:0.68]);
    verLbl.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.65];
    verLbl.shadowOffset = CGSizeMake(0, 0.8);
    [verLbl setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    _logFullToggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_logFullToggleButton setTitle:@"完整" forState:UIControlStateNormal];
    [_logFullToggleButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _logFullToggleButton.titleLabel.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightMedium];
    _logFullToggleButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    _logFullToggleButton.layer.cornerRadius = 6.0;
    _logFullToggleButton.contentEdgeInsets = UIEdgeInsetsMake(3, 6, 3, 6);
    [_logFullToggleButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_logFullToggleButton addTarget:self action:@selector(toggleLogFullMode) forControlEvents:UIControlEventTouchUpInside];

    _logResetButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_logResetButton setTitle:@"清零" forState:UIControlStateNormal];
    [_logResetButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _logResetButton.titleLabel.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightMedium];
    _logResetButton.backgroundColor = [UIColor colorWithRed:0.94 green:0.27 blue:0.38 alpha:0.38];
    _logResetButton.layer.cornerRadius = 6.0;
    _logResetButton.layer.borderWidth = 0.6;
    _logResetButton.layer.borderColor = [UIColor colorWithRed:0.99 green:0.60 blue:0.66 alpha:0.42].CGColor;
    _logResetButton.contentEdgeInsets = UIEdgeInsetsMake(3, 6, 3, 6);
    [_logResetButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_logResetButton addTarget:self action:@selector(resetTelemetryFromLogOverlay) forControlEvents:UIControlEventTouchUpInside];

    _logCopyButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_logCopyButton setTitle:@"复制" forState:UIControlStateNormal];
    [_logCopyButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _logCopyButton.titleLabel.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightMedium];
    _logCopyButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    _logCopyButton.layer.cornerRadius = 6.0;
    _logCopyButton.contentEdgeInsets = UIEdgeInsetsMake(3, 6, 3, 6);
    [_logCopyButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_logCopyButton addTarget:self action:@selector(copyDiagnostics) forControlEvents:UIControlEventTouchUpInside];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [closeBtn setTitle:@"✕" forState:UIControlStateNormal];
    [closeBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightBold];
    closeBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    closeBtn.layer.cornerRadius = 9.5;
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn.widthAnchor constraintEqualToConstant:19.0].active = YES;
    [closeBtn.heightAnchor constraintEqualToConstant:19.0].active = YES;
    [closeBtn addTarget:self action:@selector(closeLogOverlay) forControlEvents:UIControlEventTouchUpInside];

    [header addArrangedSubview:_logStatusDot];
    [header addArrangedSubview:titleLbl];
    [header addArrangedSubview:verLbl];
    [header addArrangedSubview:[self spacer]];
    [header addArrangedSubview:_logFullToggleButton];
    [header addArrangedSubview:_logResetButton];
    [header addArrangedSubview:_logCopyButton];
    [header addArrangedSubview:closeBtn];
    [stack addArrangedSubview:header];

    UIView *divider = [[UIView alloc] init];
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    divider.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    [divider.heightAnchor constraintEqualToConstant:0.6].active = YES;
    [stack addArrangedSubview:divider];

    _logScrollView = [[UIScrollView alloc] init];
    _logScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _logScrollView.showsVerticalScrollIndicator = YES;
    _logScrollView.showsHorizontalScrollIndicator = NO;
    _logScrollView.alwaysBounceVertical = NO;
    _logScrollView.scrollEnabled = NO;
    _logScrollView.indicatorStyle = UIScrollViewIndicatorStyleWhite;

    _logBodyStack = [[UIStackView alloc] init];
    _logBodyStack.axis = UILayoutConstraintAxisVertical;
    _logBodyStack.spacing = 6.0;
    _logBodyStack.translatesAutoresizingMaskIntoConstraints = NO;
    [_logScrollView addSubview:_logBodyStack];

    _logMainLabel = VCamMakeLabel(@"等待相机数据…", [UIFont monospacedSystemFontOfSize:9.5 weight:UIFontWeightRegular], [UIColor colorWithWhite:1.0 alpha:0.95]);
    _logMainLabel.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.70];
    _logMainLabel.shadowOffset = CGSizeMake(0, 0.8);
    [_logBodyStack addArrangedSubview:_logMainLabel];

    _logAlertBox = [[UIView alloc] init];
    _logAlertBox.translatesAutoresizingMaskIntoConstraints = NO;
    _logAlertBox.backgroundColor = [UIColor colorWithRed:0.86 green:0.18 blue:0.28 alpha:0.32];
    _logAlertBox.layer.cornerRadius = 8.0;
    _logAlertBox.layer.borderWidth = 0.8;
    _logAlertBox.layer.borderColor = [UIColor colorWithRed:0.98 green:0.44 blue:0.52 alpha:0.55].CGColor;
    _logAlertBox.hidden = YES;

    _logAlertLabel = VCamMakeLabel(@"", [UIFont monospacedSystemFontOfSize:9.2 weight:UIFontWeightMedium], [UIColor colorWithRed:1.0 green:0.89 blue:0.90 alpha:1.0]);
    _logAlertLabel.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.70];
    _logAlertLabel.shadowOffset = CGSizeMake(0, 0.8);
    [_logAlertBox addSubview:_logAlertLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_logAlertLabel.leadingAnchor constraintEqualToAnchor:_logAlertBox.leadingAnchor constant:7.0],
        [_logAlertLabel.trailingAnchor constraintEqualToAnchor:_logAlertBox.trailingAnchor constant:-7.0],
        [_logAlertLabel.topAnchor constraintEqualToAnchor:_logAlertBox.topAnchor constant:5.0],
        [_logAlertLabel.bottomAnchor constraintEqualToAnchor:_logAlertBox.bottomAnchor constant:-5.0]
    ]];
    [_logBodyStack addArrangedSubview:_logAlertBox];

    [NSLayoutConstraint activateConstraints:@[
        [_logBodyStack.leadingAnchor constraintEqualToAnchor:_logScrollView.contentLayoutGuide.leadingAnchor],
        [_logBodyStack.trailingAnchor constraintEqualToAnchor:_logScrollView.contentLayoutGuide.trailingAnchor],
        [_logBodyStack.topAnchor constraintEqualToAnchor:_logScrollView.contentLayoutGuide.topAnchor],
        [_logBodyStack.bottomAnchor constraintEqualToAnchor:_logScrollView.contentLayoutGuide.bottomAnchor],
        [_logBodyStack.widthAnchor constraintEqualToAnchor:_logScrollView.frameLayoutGuide.widthAnchor]
    ]];

    _logScrollHeightConstraint = [_logScrollView.heightAnchor constraintEqualToConstant:110.0];
    _logScrollHeightConstraint.priority = UILayoutPriorityDefaultHigh;
    _logScrollHeightConstraint.active = YES;
    [_logScrollView.heightAnchor constraintLessThanOrEqualToConstant:300.0].active = YES;
    [stack addArrangedSubview:_logScrollView];

    [self.view addSubview:container];
    CGFloat screenW = UIScreen.mainScreen.bounds.size.width;
    CGFloat logW = MIN(MAX(256.0, screenW - 18.0), 286.0);
    _logLeadingConstraint = [container.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:10.0];
    _logTopConstraint = [container.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:54.0];
    [NSLayoutConstraint activateConstraints:@[
        _logLeadingConstraint,
        _logTopConstraint,
        [container.widthAnchor constraintEqualToConstant:logW]
    ]];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragLogOverlay:)];
    pan.cancelsTouchesInView = NO;
    pan.delegate = (id<UIGestureRecognizerDelegate>)self;
    _logOverlayPan = pan;
    [container addGestureRecognizer:pan];
}

- (void)dragLogOverlay:(UIPanGestureRecognizer *)gesture {
    if (!_logOverlayView || _logOverlayView.hidden || !_logLeadingConstraint || !_logTopConstraint) return;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _isDraggingLogOverlay = YES;
        _logDragLead = _logLeadingConstraint.constant;
        _logDragTop = _logTopConstraint.constant;
        [self.view bringSubviewToFront:_logOverlayView];
        return;
    }
    if (gesture.state == UIGestureRecognizerStateChanged ||
        gesture.state == UIGestureRecognizerStateEnded ||
        gesture.state == UIGestureRecognizerStateCancelled) {
        CGPoint translation = [gesture translationInView:self.view];
        CGFloat viewW = CGRectGetWidth(self.view.bounds);
        CGFloat viewH = CGRectGetHeight(self.view.bounds);
        CGFloat logW = MAX(CGRectGetWidth(_logOverlayView.bounds), 220.0);
        CGFloat logH = MAX(CGRectGetHeight(_logOverlayView.bounds), 96.0);
        CGFloat maxL = MAX(8.0, viewW - logW - 8.0);
        CGFloat maxT = MAX(32.0, viewH - logH - 20.0);
        _logLeadingConstraint.constant = MAX(8.0, MIN(maxL, _logDragLead + translation.x));
        _logTopConstraint.constant = MAX(32.0, MIN(maxT, _logDragTop + translation.y));
        if (gesture.state != UIGestureRecognizerStateChanged) {
            _isDraggingLogOverlay = NO;
        }
    }
}

- (void)updateLogsToggleButton {
    BOOL open = (_logOverlayView && !_logOverlayView.hidden);
    if (!_logsButton) return;
    [_logsButton setTitle:(open ? @"日志浮窗：已开 ✓" : @"日志浮窗：已关") forState:UIControlStateNormal];
    _logsButton.backgroundColor = open
        ? [UIColor colorWithRed:0.06 green:0.55 blue:0.86 alpha:0.90]
        : [UIColor colorWithWhite:1.0 alpha:0.12];
}

- (void)updateDiagnosticTimerState {
    BOOL needTimer = (_panel && !_panel.hidden) || (_logOverlayView && !_logOverlayView.hidden);
    if (needTimer) {
        if (!_diagnosticTimer) {
            _diagnosticTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                               target:self
                                                             selector:@selector(refreshStatusTimer:)
                                                             userInfo:nil
                                                              repeats:YES];
        }
    } else {
        [_diagnosticTimer invalidate];
        _diagnosticTimer = nil;
    }
}

- (void)closeLogOverlay {
    if (_logOverlayView) _logOverlayView.hidden = YES;
    [self updateLogsToggleButton];
    [self updateDiagnosticTimerState];
}

- (void)toggleLogFullMode {
    _logFullMode = !_logFullMode;
    if (_logFullToggleButton) {
        [_logFullToggleButton setTitle:(_logFullMode ? @"精简" : @"完整") forState:UIControlStateNormal];
        _logFullToggleButton.backgroundColor = _logFullMode
            ? [UIColor colorWithRed:0.06 green:0.55 blue:0.86 alpha:0.85]
            : [UIColor colorWithWhite:1.0 alpha:0.16];
    }
    if (_logScrollView) {
        [_logScrollView setContentOffset:CGPointZero animated:NO];
    }
    [self updateLogOverlayContent];
}

- (void)resetTelemetryFromLogOverlay {
    VCamRequestTelemetryReset();
    if (_logResetButton) {
        [_logResetButton setTitle:@"已清" forState:UIControlStateNormal];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            VCamMenuViewController *strongSelf = weakSelf;
            if (strongSelf && strongSelf->_logResetButton) {
                [strongSelf->_logResetButton setTitle:@"清零" forState:UIControlStateNormal];
            }
        });
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        VCamMenuViewController *strongSelf = weakSelf;
        if (strongSelf) [strongSelf updateLogOverlayContent];
    });
}

- (void)buildLogCompact:(NSString **)compactOut
                   full:(NSString **)fullOut
                 alerts:(NSString **)alertsOut
               hasError:(BOOL *)hasErrorOut {
    NSDictionary *combined = VCamCopyRuntimeStatus();
    NSDictionary *daemonStatuses = [combined[@"daemonStatuses"] isKindOfClass:[NSDictionary class]] ? combined[@"daemonStatuses"] : @{};
    NSDictionary *runtime = nil;
    BOOL mediaLoaded = NO;
    for (NSString *daemonName in @[@"cameracaptured", @"mediaserverd"]) {
        NSDictionary *candidate = [daemonStatuses[daemonName] isKindOfClass:[NSDictionary class]] ? daemonStatuses[daemonName] : nil;
        if (![candidate[@"daemonLoaded"] boolValue]) continue;
        BOOL candidateSawFrames = [candidate[@"cameraFramesSeen"] boolValue];
        BOOL currentSawFrames = [runtime[@"cameraFramesSeen"] boolValue];
        if (!runtime || (candidateSawFrames && !currentSawFrames)) {
            runtime = candidate;
            mediaLoaded = YES;
        }
    }
    if (!runtime) runtime = combined;

    NSString *daemonProcess = [runtime[@"daemonProcess"] isKindOfClass:[NSString class]] ? runtime[@"daemonProcess"] : @"mediaserverd";
    long long heartbeatAge = [runtime[@"heartbeatAgeSeconds"] respondsToSelector:@selector(longLongValue)] ? [runtime[@"heartbeatAgeSeconds"] longLongValue] : -1;
    NSString *hookState = [runtime[@"hookState"] isKindOfClass:[NSString class]] ? runtime[@"hookState"] : @"unknown";
    BOOL framesSeen = [runtime[@"cameraFramesSeen"] boolValue];
    NSString *cameraFrameSize = [runtime[@"cameraFrameSize"] isKindOfClass:[NSString class]] ? runtime[@"cameraFrameSize"] : @"";
    BOOL rendered = [runtime[@"replacementRendered"] boolValue];
    NSString *renderedFrameSize = [runtime[@"renderedFrameSize"] isKindOfClass:[NSString class]] ? runtime[@"renderedFrameSize"] : @"";
    BOOL enabled = [VCamCopySetting(VCamEnabledKey) boolValue];
    NSString *mediaState = [runtime[@"mediaState"] isKindOfClass:[NSString class]] ? runtime[@"mediaState"] : @"";
    NSString *mediaDetail = [runtime[@"mediaDetail"] isKindOfClass:[NSString class]] ? runtime[@"mediaDetail"] : @"";
    NSString *renderError = [runtime[@"renderError"] isKindOfClass:[NSString class]] ? runtime[@"renderError"] : @"";
    NSString *videoPlayerError = [runtime[@"videoPlayerError"] isKindOfClass:[NSString class]] ? runtime[@"videoPlayerError"] : @"";
    NSString *streamError = [runtime[@"streamError"] isKindOfClass:[NSString class]] ? runtime[@"streamError"] : @"";
    NSString *faceScanError = [runtime[@"faceScanError"] isKindOfClass:[NSString class]] ? runtime[@"faceScanError"] : @"";
    NSString *focusLockError = [runtime[@"focusLockError"] isKindOfClass:[NSString class]] ? runtime[@"focusLockError"] : @"";
    NSString *focusLockState = [runtime[@"focusLockState"] isKindOfClass:[NSString class]] ? runtime[@"focusLockState"] : @"";
    NSString *focusLensPosition = [runtime[@"focusLensPosition"] isKindOfClass:[NSString class]] ? runtime[@"focusLensPosition"] : @"";
    NSString *daemonVersion = [runtime[@"runtimeVersion"] isKindOfClass:[NSString class]] ? runtime[@"runtimeVersion"] : @"";
    NSString *rawFileAccess = [runtime[@"mediaFileAccess"] isKindOfClass:[NSString class]] ? runtime[@"mediaFileAccess"] : @"";
    BOOL selectionReceived = [runtime[@"mediaSelectionReceived"] boolValue];

    NSString *appID = [runtime[@"clientAppID"] isKindOfClass:[NSString class]] ? runtime[@"clientAppID"] : @"";
    if (appID.length == 0) appID = VCamCurrentFrontmostBundleID() ?: @"—";

    id pathVal = VCamCopySetting(VCamMediaPathKey);
    id typeVal = VCamCopySetting(VCamMediaTypeKey);
    id streamVal = VCamCopySetting(VCamStreamURLKey);
    NSString *path = [pathVal isKindOfClass:NSString.class] ? pathVal : @"";
    NSString *mediaType = [typeVal isKindOfClass:NSString.class] ? typeVal : @"";
    NSString *streamURL = [streamVal isKindOfClass:NSString.class] ? streamVal : @"";
    NSString *sourceDesc = @"未选素材";
    if ([mediaType isEqualToString:@"stream"] && streamURL.length > 0) {
        NSURL *u = [NSURL URLWithString:streamURL];
        sourceDesc = [NSString stringWithFormat:@"OBS %@", u.host ?: streamURL];
    } else if (path.length > 0) {
        sourceDesc = VCamShortDisplayNameForPath(path, mediaType);
    }

    double camFps = [runtime[@"cameraFps"] respondsToSelector:@selector(doubleValue)] ? [runtime[@"cameraFps"] doubleValue] : 0.0;
    double subFps = [runtime[@"submitFps"] respondsToSelector:@selector(doubleValue)] ? [runtime[@"submitFps"] doubleValue] : 0.0;
    double renderMs = [runtime[@"renderCostMs"] respondsToSelector:@selector(doubleValue)] ? [runtime[@"renderCostMs"] doubleValue] : 0.0;
    double renderAvgMs = [runtime[@"renderAvgMs"] respondsToSelector:@selector(doubleValue)] ? [runtime[@"renderAvgMs"] doubleValue] : renderMs;
    double renderPeakMs = [runtime[@"renderPeakMs"] respondsToSelector:@selector(doubleValue)] ? [runtime[@"renderPeakMs"] doubleValue] : renderMs;
    double blitMs = [runtime[@"blitCostMs"] respondsToSelector:@selector(doubleValue)] ? [runtime[@"blitCostMs"] doubleValue] : 0.0;
    double blitPeakMs = [runtime[@"blitPeakMs"] respondsToSelector:@selector(doubleValue)] ? [runtime[@"blitPeakMs"] doubleValue] : blitMs;
    long long prepared = [runtime[@"preparedFrames"] respondsToSelector:@selector(longLongValue)] ? [runtime[@"preparedFrames"] longLongValue] : 0;
    long long skipped = [runtime[@"skippedFrames"] respondsToSelector:@selector(longLongValue)] ? [runtime[@"skippedFrames"] longLongValue] : 0;
    long long blitFailures = [runtime[@"blitFailures"] respondsToSelector:@selector(longLongValue)] ? [runtime[@"blitFailures"] longLongValue] : 0;
    long long refused = [runtime[@"geometryRefused"] respondsToSelector:@selector(longLongValue)] ? [runtime[@"geometryRefused"] longLongValue] : 0;
    long long switches = [runtime[@"geometrySwitches"] respondsToSelector:@selector(longLongValue)] ? [runtime[@"geometrySwitches"] longLongValue] : 0;

    NSArray *rings = [runtime[@"geometryRings"] isKindOfClass:NSArray.class] ? runtime[@"geometryRings"] : nil;
    long ringMax = [runtime[@"geometryMax"] respondsToSelector:@selector(longValue)] ? [runtime[@"geometryMax"] longValue] : 5;

    // 1. Compact always-on lines (NO source/light rows, detailed performance + rings)
    NSMutableArray<NSString *> *compactLines = [NSMutableArray arrayWithArray:@[
        [NSString stringWithFormat:@"App   %@", appID],
        [NSString stringWithFormat:@"帧率  相机 %.1f · 提交 %.1ffps", camFps, subFps],
        [NSString stringWithFormat:@"渲染  %.1fms · 均%.1f · 峰%.1fms", renderMs, renderAvgMs, renderPeakMs],
        [NSString stringWithFormat:@"拷贝  %.1fms(峰%.1f) · %lld帧", blitMs, blitPeakMs, prepared]
    ]];
    if (rings.count > 0) {
        [compactLines addObject:[NSString stringWithFormat:@"─── 活跃缓冲环 (%lu/%ld) ───", (unsigned long)rings.count, ringMax]];
        for (id item in rings) {
            if ([item isKindOfClass:NSString.class]) [compactLines addObject:(NSString *)item];
        }
    } else {
        [compactLines addObject:[NSString stringWithFormat:@"─── 活跃缓冲环 (0/%ld) ───", ringMax]];
        [compactLines addObject:@"等待新帧…"];
    }

    // 2. Alerts (shown in red box when non-empty)
    NSMutableArray<NSString *> *alerts = [NSMutableArray array];
    if (!mediaLoaded) {
        [alerts addObject:@"• 未收到相机服务心跳"];
    } else if (daemonVersion.length > 0 && ![daemonVersion isEqualToString:VCamRuntimeVersion]) {
        [alerts addObject:[NSString stringWithFormat:@"• 服务版本未同步(%@≠%@)", daemonVersion, VCamRuntimeVersion]];
    }
    if (mediaLoaded && ![hookState isEqualToString:@"installed"]) {
        [alerts addObject:[NSString stringWithFormat:@"• 钩子异常：%@", hookState]];
    }
    if (mediaLoaded && !framesSeen) {
        [alerts addObject:@"• 等待相机预览帧"];
    }
    if (!enabled) {
        [alerts addObject:@"• 画面替换已停用"];
    } else if (!selectionReceived && path.length == 0 && streamURL.length == 0) {
        [alerts addObject:@"• 尚未选择替换素材"];
    }
    if ([rawFileAccess isEqualToString:@"failed"] || [mediaState isEqualToString:@"file-not-readable"]) {
        [alerts addObject:@"• 素材文件不可读取"];
    }
    if (enabled && framesSeen && !rendered) {
        [alerts addObject:@"• 缓冲区尚未提交回写"];
    }
    if (skipped > 10) {
        [alerts addObject:[NSString stringWithFormat:@"• 跳过 %lld 帧", skipped]];
    }
    if (blitFailures > 0) {
        NSString *detail = [runtime[@"blitFailDetail"] isKindOfClass:NSString.class] ? runtime[@"blitFailDetail"] : @"锁失败";
        [alerts addObject:[NSString stringWithFormat:@"• 拷贝失败 %lld次 (%@)", blitFailures, detail]];
    }
    if (refused > 0) {
        NSString *rDetail = [runtime[@"refusedDetail"] isKindOfClass:NSString.class] ? runtime[@"refusedDetail"] : @"环已满";
        [alerts addObject:[NSString stringWithFormat:@"• 几何拒绝 %lld次 (%@)", refused, rDetail]];
    }
    if (focusLockError.length > 0) [alerts addObject:[@"• 对焦失败：" stringByAppendingString:focusLockError]];
    if (renderError.length > 0) [alerts addObject:[@"• 渲染错：" stringByAppendingString:renderError]];
    if (videoPlayerError.length > 0) [alerts addObject:[@"• 播放错：" stringByAppendingString:videoPlayerError]];
    if (streamError.length > 0) [alerts addObject:[@"• OBS错：" stringByAppendingString:streamError]];
    if (faceScanError.length > 0) [alerts addObject:[@"• 扫脸错：" stringByAppendingString:faceScanError]];

    NSString *alertBlock = (alerts.count > 0)
        ? [@"⚠ 异常告警：\n" stringByAppendingString:[alerts componentsJoinedByString:@"\n"]]
        : @"";

    // 3. Full diagnostic lines (used for Full toggle mode AND default full Copy)
    BOOL lightOn = [VCamCopySetting(VCamFaceLightEnabledKey) boolValue];
    NSString *lightFull = @"关闭";
    if (lightOn) {
        long faces = [runtime[@"faceCount"] respondsToSelector:@selector(longValue)] ? [runtime[@"faceCount"] longValue] : 0;
        long facePct = [runtime[@"faceSizePct"] respondsToSelector:@selector(longValue)] ? [runtime[@"faceSizePct"] longValue] : 0;
        long scanMs = [runtime[@"faceScanMs"] respondsToSelector:@selector(longValue)] ? [runtime[@"faceScanMs"] longValue] : 0;
        NSString *hex = [runtime[@"faceLightColor"] isKindOfClass:NSString.class] ? runtime[@"faceLightColor"] : @"#FFFFFF";
        lightFull = [NSString stringWithFormat:@"开启 (%ld脸 · %ld%% · 扫脸%ldms · %@)", faces, facePct, scanMs, hex];
    }
    NSString *hbText = (mediaLoaded && heartbeatAge >= 0) ? [NSString stringWithFormat:@"正常 (%lld秒前)", heartbeatAge] : @"未收到";
    NSString *focusText = focusLockState.length > 0
        ? [NSString stringWithFormat:@"%@%@", focusLockState, focusLensPosition.length ? [@" · 镜头 " stringByAppendingString:focusLensPosition] : @""]
        : @"未锁定";
    NSString *geomText = [runtime[@"cameraGeometry"] isKindOfClass:NSString.class] ? runtime[@"cameraGeometry"] : @"—";

    NSMutableArray<NSString *> *fullLines = [NSMutableArray arrayWithArray:@[
        [NSString stringWithFormat:@"服务注入：%@ (%@) · v%@", mediaLoaded ? @"正常" : @"未检测到", daemonProcess, daemonVersion.length ? daemonVersion : VCamRuntimeVersion],
        [NSString stringWithFormat:@"服务心跳：%@ · 钩子：%@", hbText, [hookState isEqualToString:@"installed"] ? @"已安装" : hookState],
        [NSString stringWithFormat:@"归属 App：%@", appID],
        [NSString stringWithFormat:@"画面替换：%@ · 媒体：%@", enabled ? @"已启用" : @"已停用", mediaState.length ? mediaState : @"—"],
        [NSString stringWithFormat:@"素材来源：%@%@", sourceDesc, mediaDetail.length ? [@" · " stringByAppendingString:mediaDetail] : @""],
        [NSString stringWithFormat:@"相机帧流：%@ · 回写：%@", framesSeen ? (cameraFrameSize.length ? cameraFrameSize : @"已接收") : @"无", rendered ? (renderedFrameSize.length ? renderedFrameSize : @"已提交") : @"未提交"],
        [NSString stringWithFormat:@"帧率统计：相机 %.1f · 提交 %.1ffps", camFps, subFps],
        [NSString stringWithFormat:@"渲染耗时：%.1fms · 均%.1fms · 峰%.1fms", renderMs, renderAvgMs, renderPeakMs],
        [NSString stringWithFormat:@"拷贝耗时：%.1fms (峰%.1fms) · 共%lld帧", blitMs, blitPeakMs, prepared],
        [NSString stringWithFormat:@"补光状态：%@", lightFull],
        [NSString stringWithFormat:@"对焦锁定：%@", focusText],
        [NSString stringWithFormat:@"缓冲统计：%@ · 切换%lld · 跳过%lld · 拒绝%lld · 拷败%lld", geomText, switches, skipped, refused, blitFailures]
    ]];
    [fullLines addObject:[NSString stringWithFormat:@"─── 活跃缓冲环 (%lu/%ld) ───", (unsigned long)rings.count, ringMax]];
    if (rings.count > 0) {
        for (id item in rings) {
            if ([item isKindOfClass:NSString.class]) [fullLines addObject:(NSString *)item];
        }
    } else {
        [fullLines addObject:@"无活跃环"];
    }
    if (alerts.count == 0) {
        [fullLines addObject:@"状态：全部正常，无异常报错"];
    }

    if (compactOut) *compactOut = [compactLines componentsJoinedByString:@"\n"];
    if (fullOut) *fullOut = [fullLines componentsJoinedByString:@"\n"];
    if (alertsOut) *alertsOut = alertBlock;
    if (hasErrorOut) *hasErrorOut = (alerts.count > 0);
}

- (NSString *)diagnosticText {
    // Copy button ALWAYS copies the complete full diagnostic log.
    NSString *fullTxt = nil;
    NSString *alertTxt = nil;
    [self buildLogCompact:NULL full:&fullTxt alerts:&alertTxt hasError:NULL];
    if (alertTxt.length > 0) {
        return [NSString stringWithFormat:@"VCam v%@\n%@\n%@", VCamRuntimeVersion, fullTxt ?: @"", alertTxt];
    }
    return [NSString stringWithFormat:@"VCam v%@\n%@", VCamRuntimeVersion, fullTxt ?: @""];
}

- (void)updateLogOverlayContent {
    if (!_logOverlayView || _logOverlayView.hidden) return;
    NSString *compactTxt = nil;
    NSString *fullTxt = nil;
    NSString *alertTxt = nil;
    BOOL hasErr = NO;
    [self buildLogCompact:&compactTxt full:&fullTxt alerts:&alertTxt hasError:&hasErr];
    _logMainLabel.text = _logFullMode ? fullTxt : compactTxt;
    _logAlertLabel.text = alertTxt;
    _logAlertBox.hidden = !hasErr;
    _logStatusDot.backgroundColor = hasErr
        ? [UIColor colorWithRed:0.98 green:0.44 blue:0.52 alpha:1.0]
        : [UIColor colorWithRed:0.20 green:0.83 blue:0.60 alpha:1.0];

    if (_logBodyStack && _logScrollView && _logScrollHeightConstraint) {
        CGFloat bodyW = CGRectGetWidth(_logScrollView.bounds);
        if (bodyW < 100.0) {
            CGFloat screenW = UIScreen.mainScreen.bounds.size.width;
            bodyW = MIN(MAX(256.0, screenW - 18.0), 286.0) - 20.0;
        }
        _logMainLabel.preferredMaxLayoutWidth = bodyW;
        _logAlertLabel.preferredMaxLayoutWidth = MAX(60.0, bodyW - 14.0);
        [_logBodyStack layoutIfNeeded];
        CGSize fit = [_logBodyStack systemLayoutSizeFittingSize:CGSizeMake(bodyW, UILayoutFittingCompressedSize.height)
                                  withHorizontalFittingPriority:UILayoutPriorityRequired
                                        verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
        CGFloat maxH = 300.0;
        CGFloat targetH = MIN(maxH, MAX(44.0, ceil(fit.height) + 2.0));
        if (fabs(_logScrollHeightConstraint.constant - targetH) > 0.5) {
            _logScrollHeightConstraint.constant = targetH;
        }
        _logScrollView.scrollEnabled = (fit.height > maxH + 1.0);
    }
}

- (void)refreshStatusTimer:(NSTimer *)timer {
    (void)timer;
    [self refreshStatus];
}

- (void)refreshStatus {
    id pathValue = VCamCopySetting(VCamMediaPathKey);
    id streamValue = VCamCopySetting(VCamStreamURLKey);
    id typeValue = VCamCopySetting(VCamMediaTypeKey);
    NSString *path = [pathValue isKindOfClass:NSString.class] ? pathValue : @"";
    NSString *streamURL = [streamValue isKindOfClass:NSString.class] ? streamValue : @"";
    NSString *mediaType = [typeValue isKindOfClass:NSString.class] ? typeValue : @"";
    BOOL enabled = [VCamCopySetting(VCamEnabledKey) boolValue];
    BOOL streamSelected = [mediaType isEqualToString:@"stream"];
    if (streamSelected && streamURL.length > 0) {
        NSURL *url = [NSURL URLWithString:streamURL];
        NSString *sourceName = url.host ?: streamURL;
        _statusLabel.text = [NSString stringWithFormat:@"推流：%@ · %@", sourceName, enabled ? @"已启用" : @"已停用"];
        [_obsButton setTitle:@"WHEP / H.264 / HLS 推流设置" forState:UIControlStateNormal];
    } else if (path.length > 0) {
        NSString *shortName = VCamShortDisplayNameForPath(path, mediaType);
        _statusLabel.text = [NSString stringWithFormat:@"当前：%@ · %@", shortName, enabled ? @"已启用" : @"已停用"];
        [_obsButton setTitle:@"WHEP / H.264 / HLS 推流" forState:UIControlStateNormal];
    } else {
        _statusLabel.text = @"尚未选择替换素材";
        [_obsButton setTitle:@"WHEP / H.264 / HLS 推流" forState:UIControlStateNormal];
    }
    [_toggleButton setTitle:(enabled ? @"停用画面替换" : @"启用画面替换") forState:UIControlStateNormal];
    _toggleButton.backgroundColor = enabled ? [UIColor colorWithRed:0.10 green:0.65 blue:0.42 alpha:1]
                                            : [UIColor colorWithWhite:0.32 alpha:1];
    UIColor *dotColor = enabled ? [UIColor colorWithRed:0.20 green:0.83 blue:0.60 alpha:1]
                                : [UIColor colorWithWhite:0.55 alpha:1];
    _mainStatusDot.backgroundColor = dotColor;
    _pillStatusDot.backgroundColor = dotColor;
    [self updateLogsToggleButton];
    [self updateLogOverlayContent];
    [self updateVideoButton];
    [self updateFaceLightButtons];
    [self refreshLightReadout];
}

- (void)updateMainScrollLock {
    _mainScrollView.scrollEnabled = NO;
    _mainScrollView.alwaysBounceVertical = NO;
    [_mainScrollView setContentOffset:CGPointZero animated:NO];
}

- (void)toggleLogs {
    if (!_logOverlayView) return;
    _logOverlayView.hidden = !_logOverlayView.hidden;
    if (!_logOverlayView.hidden) {
        [self.view bringSubviewToFront:_logOverlayView];
        if (!_colorPickerView.hidden) [self.view bringSubviewToFront:_colorPickerView];
        [self updateLogOverlayContent];
    }
    [self updateLogsToggleButton];
    [self updateDiagnosticTimerState];
}

- (void)copyDiagnostics {
    UIPasteboard.generalPasteboard.string = [self diagnosticText];
    if (_logCopyButton) {
        [_logCopyButton setTitle:@"已复制" forState:UIControlStateNormal];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            VCamMenuViewController *strongSelf = weakSelf;
            if (strongSelf && strongSelf->_logCopyButton) {
                [strongSelf->_logCopyButton setTitle:@"复制" forState:UIControlStateNormal];
            }
        });
    }
}

- (void)setMenuVisible:(BOOL)visible {
    if (!self.isViewLoaded) return;
    sMenuVisible = visible;
    if (visible) {
        _submenuMode = VCamSubmenuModeMain;
        _mainScrollView.hidden = NO;
        _adjustView.hidden = YES;
        _lightView.hidden = YES;
        _slotsView.hidden = YES;
        // Pass touches outside the main menu panel straight to underlying apps.
        _passThroughView.menuVisible = NO;
        _backdrop.hidden = YES;
        _panel.hidden = NO;
        _floatingControl.hidden = YES;
        [_pillDimTimer invalidate];
        _pillDimTimer = nil;
        [self updateMainScrollLock];
        [self updatePanelForDeviceOrientation:UIDevice.currentDevice.orientation];
        [self refreshStatus];
        [self.view bringSubviewToFront:_panel];
        if (_logOverlayView && !_logOverlayView.hidden) [self.view bringSubviewToFront:_logOverlayView];
        if (!_colorPickerView.hidden) [self.view bringSubviewToFront:_colorPickerView];
        [self releaseKeyWindowForPassThroughIfNeeded];
        [self updateDiagnosticTimerState];
    } else {
        _submenuMode = VCamSubmenuModeMain;
        _passThroughView.menuVisible = NO;
        _backdrop.hidden = YES;
        _panel.hidden = YES;
        _floatingControl.hidden = NO;
        [self.view bringSubviewToFront:_floatingControl];
        if (_logOverlayView && !_logOverlayView.hidden) [self.view bringSubviewToFront:_logOverlayView];
        if (!_colorPickerView.hidden) [self.view bringSubviewToFront:_colorPickerView];
        [self schedulePillAutoDim];
        [self updateDiagnosticTimerState];
    }
}

- (void)closeMenu {
    [VCamMenuPresenter hideMenu];
}

- (void)configureOBSStream {
    if (self.presentedViewController) return;
    NSString *mediaType = VCamCopySetting(VCamMediaTypeKey);
    id storedURL = VCamCopySetting(VCamStreamURLKey);
    NSString *currentURL = [storedURL isKindOfClass:NSString.class] ? storedURL : @"";
    BOOL streamSelected = [mediaType isKindOfClass:NSString.class] && [mediaType isEqualToString:@"stream"];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"WHEP / H.264 / HLS 推流输入"
                                                                   message:@"推荐 WebRTC WHEP（毫秒级）：whep://电脑IP:8889/vcam（或 http://电脑IP:8889/vcam/whep）。也支持裸 H.264：h264://电脑IP:9000 与 HLS。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.text = currentURL.length > 0 ? currentURL : @"whep://";
        textField.placeholder = @"whep://电脑IP:8889/vcam";
        textField.keyboardType = UIKeyboardTypeURL;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"连接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        (void)action;
        VCamMenuViewController *strongSelf = weakSelf;
        if (!strongSelf) return;

        NSString *rawURL = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSURLComponents *components = [NSURLComponents componentsWithString:rawURL ?: @""];
        NSString *scheme = components.scheme.lowercaseString;
        NSString *lowerPath = components.path.lowercaseString ?: @"";
        BOOL isWHEP = [scheme isEqualToString:@"whep"] || [scheme isEqualToString:@"wheps"] ||
            (([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) &&
             ([lowerPath hasSuffix:@"/whep"] || (components.port.unsignedIntegerValue == 8889 && ![lowerPath hasSuffix:@".m3u8"])));
        BOOL isRawH264 = [scheme isEqualToString:@"h264"] || [scheme isEqualToString:@"tcp"];
        BOOL isHTTP = [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];
        BOOL supported = (isWHEP || isRawH264 || isHTTP) && components.host.length > 0;
        if (!supported) {
            UIAlertController *errorAlert = [UIAlertController alertControllerWithTitle:@"地址无效"
                                                                                message:@"请输入 whep://电脑IP:8889/vcam（WebRTC）、h264://电脑IP:9000（裸流）或 HTTP/HTTPS HLS 地址。不支持直接打开 rtmp://。"
                                                                         preferredStyle:UIAlertControllerStyleAlert];
            [errorAlert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                (void)a;
                strongSelf->_passThroughView.menuVisible = NO;
                [strongSelf releaseKeyWindowForPassThroughIfNeeded];
            }]];
            strongSelf->_passThroughView.menuVisible = YES;
            [strongSelf acquireKeyWindowForModal];
            [strongSelf presentViewController:errorAlert animated:YES completion:nil];
            return;
        }

        strongSelf->_passThroughView.menuVisible = NO;
        [strongSelf releaseKeyWindowForPassThroughIfNeeded];
        VCamSaveCurrentTransformForActiveVideoSlot();
        NSString *normalizedURL = components.URL.absoluteString;
        VCamSetSetting(VCamStreamURLKey, normalizedURL);
        VCamSetSetting(VCamMediaTypeKey, @"stream");
        VCamSetSetting(VCamVideoPausedKey, @NO);
        VCamSetSetting(VCamEnabledKey, @YES);
        strongSelf->_statusLabel.text = isWHEP ? @"正在连接 WebRTC WHEP…" : (isRawH264 ? @"正在连接裸 H.264…" : @"正在连接 OBS 直播…");
        [strongSelf refreshStatus];
    }]];

    if (streamSelected && currentURL.length > 0) {
        [alert addAction:[UIAlertAction actionWithTitle:@"断开直播" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            (void)action;
            VCamMenuViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_passThroughView.menuVisible = NO;
            [strongSelf releaseKeyWindowForPassThroughIfNeeded];
            VCamSetSetting(VCamVideoPausedKey, @NO);
            VCamSetSetting(VCamEnabledKey, @NO);
            strongSelf->_statusLabel.text = @"OBS 直播已断开";
            [strongSelf refreshStatus];
        }]];
    }

    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        (void)action;
        VCamMenuViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_passThroughView.menuVisible = NO;
        [strongSelf releaseKeyWindowForPassThroughIfNeeded];
    }]];
    _passThroughView.menuVisible = YES;
    [self acquireKeyWindowForModal];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    PHPickerResult *result = results.firstObject;
    NSInteger slotIndex = _pendingImportSlotIndex;
    BOOL expectVideo = _pendingImportIsVideo;
    [picker dismissViewControllerAnimated:YES completion:^{
        self->_passThroughView.menuVisible = NO;
        [self releaseKeyWindowForPassThroughIfNeeded];
        if (result) [self importProvider:result.itemProvider intoSlot:slotIndex expectVideo:expectVideo];
    }];
}

- (NSMutableSet<NSString *> *)preservedSlotFilenames {
    NSMutableSet<NSString *> *keep = [NSMutableSet set];
    for (NSInteger i = 0; i < VCAM_MEDIA_SLOT_COUNT; i++) {
        id pVal = VCamCopySetting(VCamPhotoSlotKey(i));
        if ([pVal isKindOfClass:NSString.class] && [(NSString *)pVal length] > 0) {
            [keep addObject:[(NSString *)pVal lastPathComponent]];
        }
        id vVal = VCamCopySetting(VCamVideoSlotKey(i));
        if ([vVal isKindOfClass:NSString.class] && [(NSString *)vVal length] > 0) {
            [keep addObject:[(NSString *)vVal lastPathComponent]];
        }
    }
    return keep;
}

- (void)finishImportAtPath:(NSString *)path
                 mediaType:(NSString *)mediaType
                  filename:(NSString *)filename
                 slotIndex:(NSInteger)slotIndex {
    NSFileManager *fileManager = NSFileManager.defaultManager;
    BOOL isVideo = [mediaType isEqualToString:@"video"];
    NSInteger previousVideoSlot = VCamActiveVideoSlotIndex();
    if (previousVideoSlot >= 0 && (!isVideo || previousVideoSlot != slotIndex)) {
        VCamSaveTransformForVideoSlot(previousVideoSlot, VCamCurrentVideoTransform());
    }

    if (slotIndex >= 0 && slotIndex < VCAM_MEDIA_SLOT_COUNT) {
        NSString *slotKey = isVideo ? VCamVideoSlotKey(slotIndex) : VCamPhotoSlotKey(slotIndex);
        VCamSetSetting(slotKey, path);
    }

    if (isVideo && slotIndex >= 0 && slotIndex < VCAM_MEDIA_SLOT_COUNT) {
        VCamVideoTransform defaultTransform = VCamDefaultVideoTransform();
        VCamSaveTransformForVideoSlot(slotIndex, defaultTransform);
        VCamApplyVideoTransform(defaultTransform);
    }

    VCamSetSetting(VCamMediaTypeKey, mediaType);
    VCamSetSetting(VCamVideoPausedKey, @NO);
    VCamSetSetting(VCamMediaPathKey, path);
    VCamSetSetting(VCamEnabledKey, @YES);

    NSMutableSet<NSString *> *keepNames = [self preservedSlotFilenames];
    if (filename.length) [keepNames addObject:filename];
    NSString *directory = VCamMediaDirectory();
    for (NSString *existingName in [fileManager contentsOfDirectoryAtPath:directory error:nil]) {
        if (![existingName hasPrefix:@"media-"] || [keepNames containsObject:existingName]) continue;
        NSString *existingPath = [directory stringByAppendingPathComponent:existingName];
        [fileManager removeItemAtPath:existingPath error:nil];
    }
    if (!VCamCopySetting(VCamZoomKey)) VCamSetSetting(VCamZoomKey, @1.0);
    if (!VCamCopySetting(VCamOffsetXKey)) VCamSetSetting(VCamOffsetXKey, @0.0);
    if (!VCamCopySetting(VCamOffsetYKey)) VCamSetSetting(VCamOffsetYKey, @0.0);
    if (!VCamCopySetting(VCamRotationKey)) VCamSetSetting(VCamRotationKey, @0);

    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshSlotsGrid];
        [self refreshAdjustQuickBar];
        [self refreshStatus];
        [self updateVideoButton];
    });
}

- (void)optimizeVideoAtPath:(NSString *)sourcePath
                 outputPath:(NSString *)outputPath
                   filename:(NSString *)filename
                  slotIndex:(NSInteger)slotIndex {
    NSURL *sourceURL = [NSURL fileURLWithPath:sourcePath];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:sourceURL options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @NO }];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *videoTrack = tracks.firstObject;
    NSArray<NSString *> *compatiblePresets = [AVAssetExportSession exportPresetsCompatibleWithAsset:asset];

    NSString *preset = nil;
    if ([compatiblePresets containsObject:AVAssetExportPresetHighestQuality]) {
        preset = AVAssetExportPresetHighestQuality;
    }

    if (!videoTrack || !preset || !CMTIME_IS_NUMERIC(asset.duration) || CMTimeGetSeconds(asset.duration) <= 0.0) {
        [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.text = @"该视频格式无法转换";
            [self refreshStatus];
        });
        return;
    }

    AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:asset presetName:preset];
    if (!session) {
        [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.text = @"无法初始化视频转换器";
            [self refreshStatus];
        });
        return;
    }

    CGRect sourceRect = CGRectApplyAffineTransform(
        CGRectMake(0.0, 0.0, videoTrack.naturalSize.width, videoTrack.naturalSize.height),
        videoTrack.preferredTransform);
    CGFloat renderWidth = fabs(sourceRect.size.width);
    CGFloat renderHeight = fabs(sourceRect.size.height);
    if (renderWidth < 2.0 || renderHeight < 2.0) {
        [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.text = @"视频尺寸无效";
            [self refreshStatus];
        });
        return;
    }

    CGFloat maxDimension = 2304.0;
    CGFloat downscale = MIN(1.0, maxDimension / MAX(renderWidth, renderHeight));
    CGFloat outputWidth = floor(renderWidth * downscale / 2.0) * 2.0;
    CGFloat outputHeight = floor(renderHeight * downscale / 2.0) * 2.0;
    if (outputWidth < 2.0 || outputHeight < 2.0) {
        [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.text = @"视频尺寸过小";
            [self refreshStatus];
        });
        return;
    }

    AVMutableVideoComposition *videoComposition = [AVMutableVideoComposition videoComposition];
    videoComposition.renderSize = CGSizeMake(outputWidth, outputHeight);
    int32_t targetFPS = (videoTrack.nominalFrameRate > 35.0f) ? 60 : 30;
    videoComposition.frameDuration = CMTimeMake(1, targetFPS);
    AVMutableVideoCompositionInstruction *instruction = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    instruction.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);
    AVMutableVideoCompositionLayerInstruction *layerInstruction =
        [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:videoTrack];
    CGAffineTransform preferred = videoTrack.preferredTransform;
    CGAffineTransform normalizedTransform = CGAffineTransformMake(
        preferred.a * downscale,
        preferred.b * downscale,
        preferred.c * downscale,
        preferred.d * downscale,
        (preferred.tx - CGRectGetMinX(sourceRect)) * downscale,
        (preferred.ty - CGRectGetMinY(sourceRect)) * downscale);
    [layerInstruction setTransform:normalizedTransform atTime:kCMTimeZero];
    instruction.layerInstructions = @[layerInstruction];
    videoComposition.instructions = @[instruction];
    videoComposition.renderScale = 1.0;
    videoComposition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2;
    videoComposition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2;
    videoComposition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2;
    session.videoComposition = videoComposition;

    AVFileType selectedOutputType = nil;
    if ([session.supportedFileTypes containsObject:AVFileTypeMPEG4]) {
        selectedOutputType = AVFileTypeMPEG4;
        outputPath = [[outputPath stringByDeletingPathExtension] stringByAppendingPathExtension:@"mp4"];
    } else if ([session.supportedFileTypes containsObject:AVFileTypeQuickTimeMovie]) {
        selectedOutputType = AVFileTypeQuickTimeMovie;
        outputPath = [[outputPath stringByDeletingPathExtension] stringByAppendingPathExtension:@"mov"];
        filename = outputPath.lastPathComponent;
    } else {
        [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.text = @"没有可用的视频输出格式";
            [self refreshStatus];
        });
        return;
    }

    NSURL *outputURL = [NSURL fileURLWithPath:outputPath];
    [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
    session.outputURL = outputURL;
    session.outputFileType = selectedOutputType;
    session.shouldOptimizeForNetworkUse = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_slotsMenuIsVideo && slotIndex >= 0 && slotIndex < VCAM_MEDIA_SLOT_COUNT) {
            self->_slotLabels[slotIndex].text = @"正在转码…";
        }
        self->_statusLabel.text = [NSString stringWithFormat:@"正在优化视频 %ld…", (long)(slotIndex + 1)];
    });

    [session exportAsynchronouslyWithCompletionHandler:^{
        NSDictionary *outputAttributes = [[NSFileManager defaultManager] attributesOfItemAtPath:outputPath error:nil];
        BOOL exported = session.status == AVAssetExportSessionStatusCompleted &&
            [outputAttributes[NSFileType] isEqualToString:NSFileTypeRegular] &&
            [outputAttributes[NSFileSize] unsignedLongLongValue] > 0;
        if (exported) {
            chmod(outputPath.fileSystemRepresentation, 0644);
            [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
            [self finishImportAtPath:outputPath mediaType:@"video" filename:filename slotIndex:slotIndex];
        } else {
            [[NSFileManager defaultManager] removeItemAtPath:outputPath error:nil];
            [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self refreshSlotsGrid];
                [self refreshStatus];
            });
        }
    }];
}

- (void)importProvider:(NSItemProvider *)provider intoSlot:(NSInteger)slotIndex expectVideo:(BOOL)expectVideo {
    NSString *typeIdentifier = nil;
    if (expectVideo) {
        if ([provider hasItemConformingToTypeIdentifier:VCamMovieTypeIdentifier]) {
            typeIdentifier = VCamMovieTypeIdentifier;
        }
    } else {
        if ([provider hasItemConformingToTypeIdentifier:VCamImageTypeIdentifier]) {
            typeIdentifier = VCamImageTypeIdentifier;
        }
    }
    if (!typeIdentifier) {
        _statusLabel.text = expectVideo ? @"仅限添加视频文件" : @"仅限添加照片文件";
        return;
    }

    if (slotIndex >= 0 && slotIndex < VCAM_MEDIA_SLOT_COUNT) {
        _slotLabels[slotIndex].text = @"导入中…";
    }
    _statusLabel.text = @"正在导入素材…";
    [provider loadFileRepresentationForTypeIdentifier:typeIdentifier completionHandler:^(NSURL *temporaryURL, NSError *error) {
        if (!temporaryURL || error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self refreshSlotsGrid];
                self->_statusLabel.text = @"无法导入所选素材";
            });
            return;
        }

        NSString *directory = VCamMediaDirectory();
        NSFileManager *fileManager = NSFileManager.defaultManager;
        NSError *directoryError = nil;
        [fileManager createDirectoryAtPath:directory
               withIntermediateDirectories:YES
                                attributes:@{ NSFilePosixPermissions: @0755 }
                                     error:&directoryError];
        if (directoryError) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self refreshSlotsGrid];
                self->_statusLabel.text = @"无法创建共享素材目录";
            });
            return;
        }

        NSString *extension = temporaryURL.pathExtension.lowercaseString;
        if (extension.length == 0) extension = expectVideo ? @"mov" : @"jpg";
        NSString *slotPrefix = expectVideo ? @"video" : @"photo";
        NSString *filename = [NSString stringWithFormat:@"media-%@-slot%ld-%@.%@",
                              slotPrefix,
                              (long)(slotIndex + 1),
                              [[[NSUUID UUID] UUIDString] substringToIndex:8],
                              extension];
        NSString *destination = [directory stringByAppendingPathComponent:filename];
        [fileManager removeItemAtPath:destination error:nil];
        NSError *copyError = nil;
        [fileManager copyItemAtURL:temporaryURL toURL:[NSURL fileURLWithPath:destination] error:&copyError];
        if (copyError) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self refreshSlotsGrid];
                self->_statusLabel.text = @"无法保存所选素材";
            });
            return;
        }

        chmod(directory.fileSystemRepresentation, 0755);
        chmod(destination.fileSystemRepresentation, 0644);
        NSDictionary *attributes = [fileManager attributesOfItemAtPath:destination error:nil];
        if (![attributes[NSFileType] isEqualToString:NSFileTypeRegular]) {
            [fileManager removeItemAtPath:destination error:nil];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self refreshSlotsGrid];
                self->_statusLabel.text = @"所选素材不是普通文件";
            });
            return;
        }

        if (expectVideo) {
            NSString *optimizedFilename = [[filename stringByDeletingPathExtension] stringByAppendingString:@"-opt.mp4"];
            NSString *optimizedPath = [directory stringByAppendingPathComponent:optimizedFilename];
            [self optimizeVideoAtPath:destination outputPath:optimizedPath filename:optimizedFilename slotIndex:slotIndex];
        } else {
            [self finishImportAtPath:destination mediaType:@"image" filename:filename slotIndex:slotIndex];
        }
    }];
}

- (void)toggleReplacement {
    BOOL enabled = [VCamCopySetting(VCamEnabledKey) boolValue];
    VCamSetSetting(VCamEnabledKey, @(!enabled));
    [self refreshStatus];
}

- (void)adjustOffsetX:(CGFloat)delta {
    CGFloat value = [VCamCopySetting(VCamOffsetXKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamOffsetXKey) doubleValue] : 0.0;
    VCamSetSetting(VCamOffsetXKey, @(MAX(-1.0, MIN(1.0, value + delta))));
    VCamSaveCurrentTransformForActiveVideoSlot();
}
- (void)adjustOffsetY:(CGFloat)delta {
    CGFloat value = [VCamCopySetting(VCamOffsetYKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamOffsetYKey) doubleValue] : 0.0;
    VCamSetSetting(VCamOffsetYKey, @(MAX(-1.0, MIN(1.0, value + delta))));
    VCamSaveCurrentTransformForActiveVideoSlot();
}
// 方向键必须跟着画面旋转走。
// 渲染时 offset 是加在「内容自己的坐标系」上的，而 rotation 会把这个坐标系
// 整体转 90/180/270 度。之前四个方向写死改 X/Y，转 90 度之后 buffer 的 Y 轴
// 在屏幕上指向左右，按「上」就看到画面往左右跑 —— 用户说的「上下变左右」。
// 这里按当前旋转把屏幕方向换算成内容方向。
- (void)moveScreenX:(CGFloat)dx screenY:(CGFloat)dy {
    NSInteger rot = (( [VCamCopySetting(VCamRotationKey) integerValue] % 360) + 360) % 360;
    CGFloat contentDX = dx, contentDY = dy;
    switch (rot) {
        case 90:                       // 内容转了 90：屏幕 X → 内容 Y，屏幕 Y → 内容 -X
            contentDX = dy;
            contentDY = -dx;
            break;
        case 180:
            contentDX = -dx;
            contentDY = -dy;
            break;
        case 270:                      // 270：屏幕 X → 内容 -Y，屏幕 Y → 内容 X
            contentDX = -dy;
            contentDY = dx;
            break;
        default:
            break;
    }
    if (contentDX != 0.0) [self adjustOffsetX:contentDX];
    if (contentDY != 0.0) [self adjustOffsetY:contentDY];
}
- (void)moveLeft  { [self moveScreenX:-VCamDefaultMoveStep screenY:0.0]; }
- (void)moveRight { [self moveScreenX: VCamDefaultMoveStep screenY:0.0]; }
- (void)moveUp    { [self moveScreenX:0.0 screenY:-VCamDefaultMoveStep]; }
- (void)moveDown  { [self moveScreenX:0.0 screenY: VCamDefaultMoveStep]; }
- (void)resetPosition {
    VCamSetSetting(VCamOffsetXKey, @0.0);
    VCamSetSetting(VCamOffsetYKey, @0.0);
    VCamSaveCurrentTransformForActiveVideoSlot();
}
- (void)rotateLeft {
    NSInteger value = [VCamCopySetting(VCamRotationKey) integerValue];
    VCamSetSetting(VCamRotationKey, @((value + 90) % 360));
    VCamSaveCurrentTransformForActiveVideoSlot();
}
- (void)rotateRight {
    NSInteger value = [VCamCopySetting(VCamRotationKey) integerValue];
    VCamSetSetting(VCamRotationKey, @((value - 90 + 360) % 360));
    VCamSaveCurrentTransformForActiveVideoSlot();
}
- (void)zoomIn {
    CGFloat value = [VCamCopySetting(VCamZoomKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamZoomKey) doubleValue] : 1.0;
    VCamSetSetting(VCamZoomKey, @(MIN(10.0, value + VCamDefaultZoomStep)));
    VCamSaveCurrentTransformForActiveVideoSlot();
}
- (void)zoomOut {
    CGFloat value = [VCamCopySetting(VCamZoomKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamZoomKey) doubleValue] : 1.0;
    VCamSetSetting(VCamZoomKey, @(MAX(0.1, value - VCamDefaultZoomStep)));
    VCamSaveCurrentTransformForActiveVideoSlot();
}
@end

@implementation VCamMenuPresenter
+ (void)toggleMenu {
    if (sMenuVisible || sPendingMenuPresentation) [self hideMenu];
    else [self showMenu];
}

+ (UIWindowScene *)springBoardWindowScene {
    Class controllerClass = objc_getClass("SBUIController");
    if (controllerClass && [controllerClass respondsToSelector:sel_registerName("sharedInstance")]) {
        id controller = ((id (*)(id, SEL))objc_msgSend)(controllerClass, sel_registerName("sharedInstance"));
        if ([controller respondsToSelector:sel_registerName("windowScene")]) {
            id springBoardScene = ((id (*)(id, SEL))objc_msgSend)(controller, sel_registerName("windowScene"));
            if ([springBoardScene isKindOfClass:UIWindowScene.class]) return springBoardScene;
        }
    }

    UIWindowScene *fallback = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)candidate;
        if (windowScene.activationState == UISceneActivationStateForegroundActive) return windowScene;
        if (!fallback) fallback = windowScene;
    }
    return fallback;
}

+ (BOOL)ensureOverlayWindow {
    if (sOverlayWindow && sOverlayWindow.windowScene) return YES;

    UIWindowScene *scene = [self springBoardWindowScene];
    if (!scene) return NO;

    VCamOverlayWindow *window = [[VCamOverlayWindow alloc] initWithWindowScene:scene];
    window.frame = scene.coordinateSpace.bounds;
    window.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    window.windowLevel = UIWindowLevelAlert + 500.0;
    window.backgroundColor = UIColor.clearColor;
    window.opaque = NO;
    window.allowsKeyWindow = NO;
    window.rootViewController = [[VCamMenuViewController alloc] init];
    sOverlayWindow = window;
    NSLog(@"[VCam] Overlay window attached to SpringBoard scene %@", scene);
    return YES;
}

+ (void)presentOverlayIfReady {
    if (![self ensureOverlayWindow]) return;

    VCamMenuViewController *controller = (VCamMenuViewController *)sOverlayWindow.rootViewController;
    (void)controller.view;
    sOverlayWindow.hidden = NO;

    if (sPendingMenuPresentation) {
        UIWindowScene *scene = sOverlayWindow.windowScene;
        for (UIWindow *candidate in scene.windows) {
            if (candidate != sOverlayWindow && candidate.isKeyWindow) {
                sPreviousKeyWindow = candidate;
                break;
            }
        }
    }

    [controller setMenuVisible:sPendingMenuPresentation];
    sPendingMenuPresentation = NO;
}

+ (void)installOverlay {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self ensureOverlayWindow]) {
            if (sOverlayInstallAttempts < 120) {
                sOverlayInstallAttempts++;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC / 2)),
                               dispatch_get_main_queue(), ^{
                    [self installOverlay];
                });
            } else {
                NSLog(@"[VCam] Could not create overlay: SpringBoard window scene unavailable");
            }
            return;
        }
        sOverlayInstallAttempts = 0;
        [self presentOverlayIfReady];
    });
}

+ (void)showMenu {
    dispatch_async(dispatch_get_main_queue(), ^{
        sPendingMenuPresentation = YES;
        if (![self ensureOverlayWindow]) {
            [self installOverlay];
            return;
        }
        [self presentOverlayIfReady];
    });
}

+ (void)hideMenu {
    dispatch_async(dispatch_get_main_queue(), ^{
        sPendingMenuPresentation = NO;
        if (!sOverlayWindow) return;
        [(VCamMenuViewController *)sOverlayWindow.rootViewController setMenuVisible:NO];
        sOverlayWindow.allowsKeyWindow = NO;
        if (sOverlayWindow.isKeyWindow) {
            [sOverlayWindow resignKeyWindow];
            UIWindow *previousWindow = sPreviousKeyWindow;
            if (previousWindow && !previousWindow.hidden && previousWindow.windowScene == sOverlayWindow.windowScene) {
                [previousWindow makeKeyWindow];
            }
        }
        sPreviousKeyWindow = nil;
    });
}
@end

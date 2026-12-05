# S3Cam = vcam 的换帧能力 + 三色光照应答
#
# 基线是 ldcspace/vCam-tinysweet（选图/选视频/移动缩放旋转/悬浮窗/音量键菜单），
# 三色只做一件事：在 vcam 写好替换帧之后，按屏幕当前打的颜色把画面重新照亮。
# 调用点就一行（Tweak.x:51），三色关掉时零开销。
#
#   S3Cam      → /usr/sbin/mediaserverd   换帧 + 三色光照
#   S3CamMenu  → com.apple.springboard    菜单 + 屏幕光采样发布
#
# 部署：
#   make package THEOS_PACKAGE_SCHEME=roothide    ← Dopamine-roothide / Bootstrap
#   make package THEOS_PACKAGE_SCHEME=rootless    ← Dopamine 3.x / palera1n
#   make package                                  ← checkra1n rootful

TARGET := iphone:clang:16.5:15.0
ARCHS = arm64 arm64e

INSTALL_TARGET_PROCESSES = SpringBoard mediaserverd

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = S3Cam S3CamMenu

# ── 采集侧 ────────────────────────────────────────────────────────────
S3Cam_FILES = Tweak.x \
              image_utils.m \
              VCamVideoReader.m \
              VCamPhotoBuffer.m \
              vcam_shared.m \
              core/S3TriColor.m \
              core/S3Config.m \
              core/S3Capability.m \
              core/S3IPC.m \
              core/S3LightFeed.m \
              core/S3Metadata.m \
              core/S3Photometry.m \
              core/S3Illumination.m \
              core/S3FaceMask.m

S3Cam_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
S3Cam_FRAMEWORKS = Foundation UIKit CoreGraphics CoreVideo AVFoundation CoreMedia \
                   CoreImage ImageIO QuartzCore VideoToolbox Accelerate Vision

# ── 菜单侧 ────────────────────────────────────────────────────────────
S3CamMenu_FILES = Menu.x \
                  menu_ui.m \
                  vcam_shared.m \
                  core/S3ScreenProbe.m \
                  core/S3LightPublisher.m \
                  core/S3Menu.m \
                  core/S3Config.m \
                  core/S3Capability.m \
                  core/S3IPC.m

S3CamMenu_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
S3CamMenu_FRAMEWORKS = Foundation UIKit PhotosUI QuartzCore AVFoundation CoreMedia

# ── roothide ──────────────────────────────────────────────────────────
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
S3Cam_CFLAGS      += -DROOTHIDE
S3CamMenu_CFLAGS  += -DROOTHIDE
S3Cam_LDFLAGS     += -Xlinker -rpath -Xlinker @loader_path/.jbroot/Library/Frameworks
S3CamMenu_LDFLAGS += -Xlinker -rpath -Xlinker @loader_path/.jbroot/Library/Frameworks
endif

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard mediaserverd 2>/dev/null; true"

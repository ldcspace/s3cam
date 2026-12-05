# S3Cam = vcam（换帧）+ 三色劫持（光照应答）
#
# 两件事分开验证，不要一次上：
#
#   make package TRICOLOR=0   →  纯 vcam，只有换帧。先把基线跑通再谈三色。
#   make package TRICOLOR=1   →  vcam + 三色（默认）
#
# TRICOLOR=0 时 S3TriColor.m 根本不参与编译，Tweak.x 里那行调用靠
# -DS3_TRICOLOR_OFF 编译开关屏蔽掉，产物是原样的 vcam。
#
# 注入点：
#   S3Cam      → /usr/sbin/mediaserverd   换帧（+ 三色）
#   S3CamMenu  → SpringBoard              菜单（+ 屏幕光采样）

TARGET := iphone:clang:16.5:15.0
ARCHS = arm64 arm64e

TRICOLOR ?= 1

INSTALL_TARGET_PROCESSES = SpringBoard mediaserverd

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = S3Cam S3CamMenu

# ── 采集侧：vcam 换帧 +（可选）三色 ───────────────────────────────────
S3Cam_FILES = Tweak.x \
              image_utils.m \
              VCamVideoReader.m \
              VCamPhotoBuffer.m \
              vcam_shared.m

S3Cam_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
S3Cam_FRAMEWORKS = Foundation UIKit CoreGraphics CoreVideo AVFoundation CoreMedia \
                   CoreImage ImageIO QuartzCore VideoToolbox

ifeq ($(TRICOLOR),1)
S3Cam_FILES += core/S3TriColor.m \
               core/S3Config.m \
               core/S3Capability.m \
               core/S3IPC.m \
               core/S3LightFeed.m \
               core/S3Metadata.m \
               core/S3Photometry.m \
               core/S3Illumination.m \
               core/S3FaceMask.m
S3Cam_FRAMEWORKS += Accelerate Vision
else
S3Cam_CFLAGS += -DS3_TRICOLOR_OFF
endif

# ── 菜单侧：vcam 菜单 +（可选）屏幕光采样 ─────────────────────────────
S3CamMenu_FILES = Menu.x \
                  menu_ui.m \
                  vcam_shared.m

S3CamMenu_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
S3CamMenu_FRAMEWORKS = Foundation UIKit PhotosUI QuartzCore AVFoundation CoreMedia

ifeq ($(TRICOLOR),1)
S3CamMenu_FILES += core/S3ScreenProbe.m \
                   core/S3LightPublisher.m \
                   core/S3Menu.m \
                   core/S3Config.m \
                   core/S3Capability.m \
                   core/S3IPC.m
else
S3CamMenu_CFLAGS += -DS3_TRICOLOR_OFF
endif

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

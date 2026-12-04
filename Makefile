# S3Cam — 目标：iOS 15.x
#
# 三条部署路径都能编：
#   1) roothide（Dopamine-roothide / roothide Bootstrap）
#        make package THEOS_PACKAGE_SCHEME=roothide
#   2) rootless（Dopamine 3.x / palera1n rootless）
#        make package THEOS_PACKAGE_SCHEME=rootless
#   3) rootful（checkra1n rootful / Cydia Substrate）
#        make package                    （不指定 scheme）
#
# 架构说明：
#   roothide Dopamine 3.x 只支持 A12+（arm64e），iPhone 7 是 A10（arm64），
#   跑不了 Dopamine —— 那个位置只能由 roothide Bootstrap（TrollStore）顶。
#   所以这里出双架构，一份源码覆盖两种设备。

TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

INSTALL_TARGET_PROCESSES = Camera SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = S3Cam

S3Cam_FILES = Tweak.xm \
              core/S3Config.m \
              core/S3Capability.m \
              core/S3IPC.m \
              core/S3ScreenProbe.m \
              core/S3FramebufferProbe.m \
              core/S3Photometry.m \
              core/S3Illumination.m \
              core/S3FaceMask.m \
              core/S3FrameSource.m \
              core/S3Pipeline.m \
              core/S3Menu.m

S3Cam_FRAMEWORKS = Foundation UIKit AVFoundation CoreMedia CoreVideo CoreImage \
                   QuartzCore Accelerate Vision IOSurface
# IOMobileFramebuffer 走 dlopen，不硬链

S3Cam_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
S3Cam_LIBRARIES = substrate

# ── roothide ────────────────────────────────────────────────────────────
# jbroot() 走 dlsym 弱取（见 S3Capability.m:S3JbrootSymbol），不硬链
# libroothide —— 这样同一份二进制在 rootless / rootful 上也能跑，
# 编 roothide 包时不需要装 roothide 的 tbd。rpath 留着备将来用。
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
S3Cam_CFLAGS += -DROOTHIDE
S3Cam_LDFLAGS += -Xlinker -rpath -Xlinker @loader_path/.jbroot/Library/Frameworks
endif

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 Camera SpringBoard 2>/dev/null; true"

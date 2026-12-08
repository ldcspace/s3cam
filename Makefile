# S3Cam = vcam（换帧）+ 三色光照应答
#
# 两个独立可验证的产物：
#   make package TRICOLOR=0   纯 vcam + 远程视频通道（先把换帧跑通）
#   make package TRICOLOR=1   vcam + 三色（默认）
#
# 注入点：
#   S3Cam      → /usr/sbin/mediaserverd   换帧（+ 三色）
#   S3CamMenu  → SpringBoard              菜单 + 屏幕光采样 + 视频解码

TARGET := iphone:clang:16.5:15.0
ARCHS = arm64 arm64e

TRICOLOR ?= 1

INSTALL_TARGET_PROCESSES = SpringBoard mediaserverd

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = S3Cam S3CamMenu

# ── 采集侧 ────────────────────────────────────────────────────────────
# mediaserverd 里 AVAssetReader 会 -11800（VideoToolbox 的 XPC 打回自身），
# 所以视频帧不在这里解，改由 SpringBoard 解码后经共享内存送过来。
S3Cam_FILES = Tweak.x \
              image_utils.m \
              VCamVideoReader.m \
              VCamPhotoBuffer.m \
              vcam_shared.m \
              core/S3RemoteVideo.m \
              core/S3VideoIPC.m \
              core/S3MediaGate.m \
              core/S3MjpegReader.m \
              core/S3H264Decoder.m \
              core/S3StreamReceiver.m \
              core/S3Blit.m

S3Cam_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function -Wno-unused-variable -Wno-unused-const-variable
S3Cam_FRAMEWORKS = Foundation UIKit CoreGraphics CoreVideo AVFoundation CoreMedia Accelerate \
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

# ── 菜单侧 ────────────────────────────────────────────────────────────
# SpringBoard 有完整 AVFoundation 权限，视频在这里解码并投进共享内存。
S3CamMenu_FILES = Menu.x \
                  menu_ui.m \
                  vcam_shared.m \
                  core/S3VideoIPC.m \
                  core/S3MediaGate.m \

S3CamMenu_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
S3CamMenu_FRAMEWORKS = Foundation UIKit PhotosUI QuartzCore AVFoundation CoreMedia \
                       CoreImage CoreVideo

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

# S3Cam — 系统级相机注入 + 三色应答
#
# 两个 tweak，两个进程，各干一件事：
#   S3Cam       → /usr/sbin/mediaserverd   采集帧原地覆盖（系统级，全 App 生效）
#   S3CamMenu   → com.apple.springboard    屏幕光采样 + 共享内存发布 + 面板
#
# 部署路径：
#   make package THEOS_PACKAGE_SCHEME=roothide    ← Dopamine-roothide / roothide Bootstrap
#   make package THEOS_PACKAGE_SCHEME=rootless    ← Dopamine 3.x / palera1n
#   make package                                  ← checkra1n rootful

TARGET := iphone:clang:16.5:15.0
ARCHS = arm64 arm64e

INSTALL_TARGET_PROCESSES = SpringBoard mediaserverd

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = S3Cam S3CamMenu

# ── 采集侧：mediaserverd ───────────────────────────────────────────────
# 只管"拿帧 → 对齐相位 → 渲染回原 buffer"，不碰 UI。
S3Cam_FILES = S3Capture.xm \
              core/S3Config.m \
              core/S3Capability.m \
              core/S3IPC.m \
              core/S3LightFeed.m \
              core/S3Metadata.m \
              core/S3Photometry.m \
              core/S3Illumination.m \
              core/S3FaceMask.m \
              core/S3FrameSource.m \
              core/S3Pipeline.m

S3Cam_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
S3Cam_FRAMEWORKS = Foundation UIKit AVFoundation CoreMedia CoreVideo CoreImage \
                   QuartzCore Accelerate Vision

# ── 菜单侧：SpringBoard ────────────────────────────────────────────────
# 采样必须在有 UIWindow 的进程里做，mediaserverd 没有图层树可遍历。
S3CamMenu_FILES = S3MenuTweak.xm \
                  core/S3Config.m \
                  core/S3Capability.m \
                  core/S3IPC.m \
                  core/S3ScreenProbe.m \
                  core/S3Menu.m

S3CamMenu_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
S3CamMenu_FRAMEWORKS = Foundation UIKit QuartzCore

# ── roothide ──────────────────────────────────────────────────────────
# jbroot() 走 dlsym 弱取（见 S3Capability.m），不硬链 libroothide，
# 同一份二进制在 rootless / rootful 上也能跑。
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
S3Cam_CFLAGS     += -DROOTHIDE
S3CamMenu_CFLAGS += -DROOTHIDE
S3Cam_LDFLAGS     += -Xlinker -rpath -Xlinker @loader_path/.jbroot/Library/Frameworks
S3CamMenu_LDFLAGS += -Xlinker -rpath -Xlinker @loader_path/.jbroot/Library/Frameworks
endif

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard mediaserverd 2>/dev/null; true"

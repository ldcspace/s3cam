ARCHS = arm64 arm64e
TARGET := iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME ?= rootless

INSTALL_TARGET_PROCESSES = SpringBoard mediaserverd cameracaptured

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = vcam vcam_menu

# The camera hook runs in the iOS camera/media daemons and does not load the Photos picker UI.
vcam_FILES = Tweak.x image_utils.m vcam_shared.m vcam_shm.m
vcam_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
vcam_FRAMEWORKS = Foundation UIKit CoreGraphics CoreVideo AVFoundation CoreMedia CoreImage ImageIO QuartzCore Vision
vcam_PRIVATE_FRAMEWORKS = IOSurface

# The floating control panel, volume-button sequence, and live stream decoders live only in SpringBoard.
vcam_menu_FILES = Menu.x menu_ui.m vcam_shared.m vcam_shm.m frame_publisher.m h264_tcp_decoder.m webrtc_whep_decoder.m core/S3ScreenProbe.m
vcam_menu_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
vcam_menu_FRAMEWORKS = Foundation UIKit PhotosUI QuartzCore AVFoundation CoreMedia CoreVideo CoreGraphics CoreImage ImageIO VideoToolbox Security
vcam_menu_PRIVATE_FRAMEWORKS = IOSurface

ifdef LIBDATACHANNEL_PREFIX
vcam_menu_CFLAGS += -DVCAM_ENABLE_WEBRTC=1 -DRTC_STATIC -DRTC_ENABLE_MEDIA=1 -DRTC_ENABLE_WEBSOCKET=0 -I$(LIBDATACHANNEL_PREFIX)/include
vcam_menu_LDFLAGS += -L$(LIBDATACHANNEL_PREFIX)/lib -ldatachannel -ljuice -lsrtp2 -lusrsctp -lmbedtls -lmbedx509 -lmbedcrypto -lc++
endif

include $(THEOS_MAKE_PATH)/tweak.mk

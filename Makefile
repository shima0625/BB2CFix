ARCHS = armv7
TARGET = iphone:clang:9.3:6.0
FINALPACKAGE = 1
THEOS_PACKAGE_SCHEME =
THEOS_PLATFORM_DEB_COMPRESSION_TYPE = gzip

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = BB2CFix
BB2CFix_FILES = Tweak.xm
BB2CFix_FRAMEWORKS = Foundation UIKit CoreFoundation CFNetwork
BB2CFix_CFLAGS = -fno-objc-arc

include $(THEOS_MAKE_PATH)/tweak.mk

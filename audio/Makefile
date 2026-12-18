# rctlaudio: guarded mediaserverd system-audio agent.
#
# Built from the top-level package stage as an inactive payload. rctld copies it
# into the active MobileSubstrate path only while browser audio capture is enabled.

include ../mk/native-target.mk
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

LIBCPP := $(if $(wildcard $(ISYSROOT)/usr/include/c++/v1/__config),$(ISYSROOT),$(shell xcrun --sdk iphoneos --show-sdk-path))/usr/include/c++/v1

TWEAK_NAME = rctlaudio
rctlaudio_FILES = rctlaudio.xm
rctlaudio_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -I../core
rctlaudio_CCFLAGS = -std=gnu++17 -isystem $(LIBCPP)
rctlaudio_FRAMEWORKS = Foundation CoreFoundation AudioToolbox

include $(THEOS)/makefiles/tweak.mk

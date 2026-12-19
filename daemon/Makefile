# rctld — root daemon (transport + automation API). Installed to /usr/local/bin,
# launched by /Library/LaunchDaemons/com.greatlove.rctld.plist (shipped via layout/).

include ../mk/native-target.mk
# Keep the daemon arm64-only. On iOS 14 arm64e devices, the arm64e tool slice
# can hit pointer-auth failures while loading Objective-C metadata from the
# optional relay client. The SpringBoard tweaks still build arm64e separately.
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

# WebRTC DataChannels + media/RTP (libdatachannel + deps), DTLS (Mbed TLS) and the
# Opus codec, cross-compiled for iOS by third_party/webrtc/build-ios.sh. Build them
# with `make deps` from the repo root; the .a output under .lib/ is gitignored and
# reproducible from pinned upstream sources.
WEBRTC := ../third_party/webrtc
DC := $(WEBRTC)/.lib/libdatachannel
MBED := $(WEBRTC)/.lib/ios/mbedtls-install
OPUS := $(WEBRTC)/.lib/ios/opus-install
ifeq ($(wildcard $(DC)/build-ios/libdatachannel.a),)
$(error WebRTC static libs not found; run 'make deps' first - see third_party/webrtc/README.md)
endif
ICE_PATCH_DIGEST := $(shell shasum -a 256 $(WEBRTC)/patches/libjuice-ice-role-presence.patch | awk '{print $$1}')
ICE_BUILT_PATCH_DIGEST := $(shell cat $(DC)/build-ios/rctl-ice-patch.sha256 2>/dev/null)
ifeq ($(strip $(ICE_PATCH_DIGEST)),)
$(error Cannot verify WebRTC ICE patch digest; shasum is required)
endif
ifneq ($(ICE_PATCH_DIGEST),$(ICE_BUILT_PATCH_DIGEST))
$(error WebRTC ICE patch changed or is not built; run 'make deps' before packaging)
endif
# Prefer the selected SDK's libc++ headers. Older stripped SDKs need the Xcode
# fallback; mixing both header sets causes Clang module-definition conflicts.
LIBCPP := $(if $(wildcard $(ISYSROOT)/usr/include/c++/v1/__config),$(ISYSROOT),$(shell xcrun --sdk iphoneos --show-sdk-path))/usr/include/c++/v1

TOOL_NAME = rctld
rctld_FILES = main.mm \
              ../core/config/LocalAccess.mm \
              ../core/config/RelayInstall.mm \
              ../core/protocol/Capabilities.mm \
              ../core/security/DestructiveActions.mm \
              ../core/update/UpdateLauncher.mm \
              ../core/net/RelayClient.mm \
              ../core/net/HttpStreamServer.mm \
              ../core/net/LocalDiscovery.mm \
              ../core/net/Term.mm \
              ../core/net/WebRTCBridge.cpp \
              ../core/net/GuestDispatcher.mm \
              ../core/net/ControllerDispatcher.cpp \
              ../core/net/ControllerTransfer.cpp \
              ../core/net/ControllerTerminal.cpp \
              ../core/net/RootShell.cpp \
              ../core/security/ControllerFiles.cpp \
              ../core/net/WebRTCPermissions.cpp \
              ../core/net/CameraIngest.mm \
              ../core/net/MpegTsRecorder.cpp \
              ../core/net/MediaLibrary.mm \
              ../core/net/VirtualMicServer.mm \
              ../core/ipc/Ipc.c
RCTL_PRODUCT_VERSION := $(shell awk '/^Version:/{print $$2; exit}' ../control)
rctld_CFLAGS = -fobjc-arc -I../core -Wno-deprecated-declarations -DRCTL_VERSION='"$(RCTL_PRODUCT_VERSION)"' -DRCTL_PACKAGE_VERSION='"$(or $(PACKAGE_VERSION),$(RCTL_PRODUCT_VERSION))"'
rctld_CCFLAGS = -std=gnu++17 -isystem $(LIBCPP) -I$(DC)/include -I$(DC)/deps/json/single_include -I$(OPUS)/include
rctld_LDFLAGS = $(DC)/build-ios/libdatachannel.a \
                $(DC)/build-ios/deps/libsrtp/libsrtp2.a \
                $(DC)/build-ios/deps/libjuice/libjuice.a \
                $(DC)/build-ios/deps/usrsctp/usrsctplib/libusrsctp.a \
                $(MBED)/lib/libmbedtls.a $(MBED)/lib/libmbedx509.a $(MBED)/lib/libmbedcrypto.a \
                $(OPUS)/lib/libopus.a \
                -lc++ -lsqlite3
rctld_FRAMEWORKS = Foundation IOKit AudioToolbox AVFoundation ImageIO CoreGraphics CoreMedia
rctld_INSTALL_PATH = /usr/local/bin
ifeq ($(THEOS_PACKAGE_SCHEME),rootless)
rctld_CODESIGN_FLAGS = -Sentitlements.plist
endif

include $(THEOS)/makefiles/tool.mk

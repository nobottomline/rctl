# rctl — aggregate project. Builds every component into one Debian package:
#   springboard/  -> rctlsbcap.dylib  (thin SpringBoard agent: capture/encode/inject)
#   daemon/       -> rctld            (root daemon: transport + automation API)   [added in P2.5b]
#   app/          -> rctlapp.dylib    (small UIKit loader + still-camera hooks)
#                 -> rctlappmedia.dylib (foreground live camera + virtual mic)
#   audio/        -> rctlaudio.dylib  (inactive mediaserverd audio payload)
# Extra payload (web client, LaunchDaemon plist) ships via layout/.
#
#   make deps              build every pinned native dependency (run once, first)
#   make deps-device       the iOS WebRTC static libs for the device package
#   make deps-mobile       libghostty-vt for the native iOS controller (Xcode only)
#   make package           build the .deb into ./packages/
#   make package-relay     build a private relay-enabled .deb into ./personalized/
#   scripts/deploy.sh      build and safely install over SSH (USB tunnel by default)
#
# Install over the USB tunnel (iproxy 2222:22):
#   scripts/deploy.sh

export ARCHS = arm64 arm64e
include mk/native-target.mk
export TARGET

# IMPORTANT: deploy with scripts/deploy.sh (remove + fresh install), NOT
# `make package install`. Upgrading the dylib in place over a running SpringBoard
# leaves a stale code-signing state (__TEXT becomes non-executable) and crashes
# SpringBoard at load; a clean remove + fresh install avoids it.

# Default install target = the USB tunnel (see ~/.ssh/config Host rctl-device).
# Override for Wi-Fi with an SSH config alias: RCTL_SSH=<device-alias> scripts/deploy.sh
export THEOS_DEVICE_IP ?= rctl-device
export THEOS_DEVICE_PORT ?= 2222

# The native controller and dependency targets need only Xcode, not Theos.
RCTL_XCODE_GOALS := deps deps-device deps-mobile protocol-generate protocol-check \
	mobile-ios-test mobile-ios-build mobile-ios-app-test mobile-ios-typecheck-ios13 mobile-test
ifneq ($(MAKECMDGOALS),)
ifeq ($(filter-out $(RCTL_XCODE_GOALS),$(MAKECMDGOALS)),)
RCTL_WITHOUT_THEOS := 1
endif
endif

ifndef RCTL_WITHOUT_THEOS
include $(THEOS)/makefiles/common.mk

SUBPROJECTS += springboard
SUBPROJECTS += daemon
SUBPROJECTS += app
SUBPROJECTS += updater

include $(THEOS)/makefiles/aggregate.mk
endif

ifeq ($(THEOS_PACKAGE_SCHEME),rootless)
RCTL_WEB_STAGE = usr/local/share/rctl/web
else
RCTL_WEB_STAGE = var/mobile/rctl
endif

# Stage the React/Vite control client (web/) as the device control page.
# Always rebuild: Vite also consumes control/protocol versions, configuration,
# and dependencies outside web/src. A cached HTML must not mask a build failure.
# The old vanilla page is kept under web/legacy/ for reference.
after-stage::
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/$(RCTL_WEB_STAGE)"$(ECHO_END)
	$(ECHO_NOTHING) ( cd web && { [ -d node_modules ] || npm ci; } && npm run build )$(ECHO_END)
	$(ECHO_NOTHING)cp web/dist/index.html "$(THEOS_STAGING_DIR)/$(RCTL_WEB_STAGE)/index.html"$(ECHO_END)
	$(ECHO_NOTHING)test -s "$(THEOS_STAGING_DIR)/$(RCTL_WEB_STAGE)/index.html" || { echo "error: required control client is missing or empty" >&2; exit 1; }$(ECHO_END)
	$(ECHO_NOTHING)cp "$(THEOS_OBJ_DIR)/rctlappmedia.dylib" "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/rctlappmedia.dylib"$(ECHO_END)
	$(ECHO_NOTHING)$(MAKE) -C audio$(ECHO_END)
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/usr/local/lib/rctl/audio"$(ECHO_END)
	$(ECHO_NOTHING)cp "$(THEOS_OBJ_DIR)/rctlaudio.dylib" "$(THEOS_STAGING_DIR)/usr/local/lib/rctl/audio/rctlaudio.dylib"$(ECHO_END)
	$(ECHO_NOTHING)cp audio/rctlaudio.plist "$(THEOS_STAGING_DIR)/usr/local/lib/rctl/audio/rctlaudio.plist"$(ECHO_END)

before-package::
	$(ECHO_NOTHING)python3 scripts/stage_package.py "$(THEOS_STAGING_DIR)" "$(THEOS_PACKAGE_SCHEME)"$(ECHO_END)

.PHONY: package-relay
package-relay: package
	@echo "==> Personalizing built .deb with relay.env"
	@scripts/personalize_deb.sh "$(_THEOS_DEB_PACKAGE_FILENAME)"

.PHONY: smoke-relay
smoke-relay:
	@scripts/smoke_relay.sh

.PHONY: release-check
release-check:
	@scripts/release_check.sh

.PHONY: verify-update-key
verify-update-key:
	@scripts/verify-update-signing-key.sh

.PHONY: test-release-scripts
test-release-scripts:
	@bash scripts/test_release_scripts.sh
	@bash scripts/test_release_tooling.sh

.PHONY: test-personalize
test-personalize:
	@python3 scripts/test_build_packages.py
	@scripts/test_personalize_deb.sh

.PHONY: deps deps-device deps-mobile
deps: deps-device deps-mobile

deps-device:
	@third_party/webrtc/build-ios.sh

deps-mobile:
	@bash scripts/build-libghostty-vt.sh

.PHONY: test-camera-recorder
test-camera-recorder:
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/MpegTsRecorderTest.cpp core/net/MpegTsRecorder.cpp -o /tmp/rctl-camera-recorder-test
	@/tmp/rctl-camera-recorder-test

.PHONY: test-media-activity
test-media-activity:
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/MediaActivityPolicyTest.cpp \
		-o /tmp/rctl-media-activity-test
	@/tmp/rctl-media-activity-test

.PHONY: test-media-library
test-media-library:
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Wno-deprecated-declarations -Icore \
		-DRCTL_MEDIA_ROOT='"/tmp/rctl-media-library-test/root"' \
		-DRCTL_GUEST_MEDIA_BOUNDARY_ROOT='"/tmp/rctl-media-library-test"' \
		-DRCTL_MEDIA_CACHE_ROOT='"/tmp/rctl-media-library-test/cache"' \
		tests/MediaLibraryTest.mm core/net/MediaLibrary.mm -lsqlite3 \
		-framework Foundation -framework AVFoundation -framework ImageIO \
		-framework CoreGraphics -framework CoreMedia -o /tmp/rctl-media-library-test-bin
	@/tmp/rctl-media-library-test-bin

.PHONY: test-virtual-mic
test-virtual-mic:
	@xcrun --sdk macosx clang++ -std=c++17 -DRCTL_VIRTUAL_MIC_PORT=38082 -Icore tests/VirtualMicServerTest.cpp \
		core/net/VirtualMicServer.mm -o /tmp/rctl-virtual-mic-test
	@/tmp/rctl-virtual-mic-test
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/VirtualMicDSPTest.cpp \
		core/audio/VirtualMicDSP.cpp -o /tmp/rctl-virtual-mic-dsp-test
	@/tmp/rctl-virtual-mic-dsp-test

.PHONY: test-webrtc-permissions
test-webrtc-permissions:
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/WebRTCPermissionsTest.cpp \
		core/net/WebRTCPermissions.cpp -o /tmp/rctl-webrtc-permissions-test
	@/tmp/rctl-webrtc-permissions-test

.PHONY: test
test: test-guest-dispatcher test-controller-dispatcher test-retained-state test-release-scripts
.PHONY: test-controller-dispatcher
RCTL_CONTROLLER_SOURCES = core/net/ControllerTransfer.cpp core/net/ControllerTerminal.cpp core/net/RootShell.cpp \
	core/security/ControllerFiles.cpp core/security/DestructiveActions.mm
test-controller-dispatcher:
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore \
		-Ithird_party/webrtc/.lib/libdatachannel/deps/json/single_include \
		tests/ControllerDispatcherTest.cpp $(RCTL_CONTROLLER_SOURCES) -framework Foundation -o /tmp/rctl-controller-dispatcher-test
	@/tmp/rctl-controller-dispatcher-test protocol/fixtures/controller-operations-v1.json
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore \
		-Ithird_party/webrtc/.lib/libdatachannel/deps/json/single_include \
		tests/ControllerChannelsTest.cpp $(RCTL_CONTROLLER_SOURCES) -framework Foundation -o /tmp/rctl-controller-channels-test
	@/tmp/rctl-controller-channels-test protocol/fixtures
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/CaptureResourcesTest.cpp -o /tmp/rctl-capture-resources-test
	@/tmp/rctl-capture-resources-test
.PHONY: test-retained-state
test-retained-state:
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore \
		tests/RetainedStateTest.mm -framework Foundation -o /tmp/rctl-retained-state-test
	@/tmp/rctl-retained-state-test
.PHONY: test-guest-dispatcher
test-guest-dispatcher:
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/VirtualMicOwnershipTest.mm \
		-framework Foundation -o /tmp/rctl-vmic-ownership-test
	@/tmp/rctl-vmic-ownership-test
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/CameraOwnershipTest.mm \
		core/net/CameraIngest.mm core/net/MpegTsRecorder.cpp -o /tmp/rctl-camera-ownership-test
	@/tmp/rctl-camera-ownership-test
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/GuestFilesTest.cpp -o /tmp/rctl-guest-files-test
	@/tmp/rctl-guest-files-test
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore \
		-Ithird_party/webrtc/.lib/libdatachannel/deps/json/single_include \
		tests/GuestDispatcherTest.mm core/net/RootShell.cpp -framework Foundation -o /tmp/rctl-guest-dispatcher-test
	@/tmp/rctl-guest-dispatcher-test

test: test-camera-recorder test-media-activity test-media-library test-virtual-mic test-webrtc-permissions test-destructive-actions test-local-access test-personalize test-update-signing-key test-apt-publish test-package-stage test-rootless-paths test-display-geometry test-capture-pcm test-script-validation test-game-keyboard test-http-headers

.PHONY: test-game-keyboard test-http-headers test-game-pointer
test: test-game-pointer
test-game-pointer:
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/PointerEventsTest.mm -framework Foundation -o /tmp/rctl-pointer-events-test
	@/tmp/rctl-pointer-events-test
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/PointerLeaseTest.cpp -o /tmp/rctl-pointer-lease-test
	@/tmp/rctl-pointer-lease-test
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore tests/GamePointerValidationTest.mm core/input/GamePointer.mm -framework Foundation -framework QuartzCore -o /tmp/rctl-pointer-validation-test
	@/tmp/rctl-pointer-validation-test

test-game-keyboard:
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/KeyboardLeaseTest.cpp -o /tmp/rctl-keyboard-lease-test
	@/tmp/rctl-keyboard-lease-test
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore tests/GameKeyboardValidationTest.mm core/input/GameKeyboard.mm -framework Foundation -framework QuartzCore -o /tmp/rctl-game-keyboard-validation-test
	@/tmp/rctl-game-keyboard-validation-test

test-http-headers:
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/HttpHeadersTest.cpp -o /tmp/rctl-http-headers-test
	@/tmp/rctl-http-headers-test

.PHONY: test-capture-pcm
.PHONY: test-script-validation
test-script-validation:
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore tests/ScriptValidationTest.mm -framework Foundation -o /tmp/rctl-script-validation-test
	@/tmp/rctl-script-validation-test

test-capture-pcm:
	@clang++ -std=c++17 -Icore tests/CapturePCMTest.cpp -o /tmp/rctl-capture-pcm-test
	@/tmp/rctl-capture-pcm-test

.PHONY: test-display-geometry
test-display-geometry:
	@xcrun --sdk macosx clang++ -std=c++17 -Icore tests/DisplayGeometryTest.cpp \
		-framework Accelerate -o /tmp/rctl-display-geometry-test
	@/tmp/rctl-display-geometry-test

.PHONY: test-package-stage
test-package-stage:
	@PYTHONDONTWRITEBYTECODE=1 python3 scripts/test_stage_package.py

.PHONY: test-rootless-paths
test-rootless-paths:
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore -I$(THEOS)/vendor/include \
		-DRCTL_ROOTLESS=1 -DTHEOS_PACKAGE_INSTALL_PREFIX='"/private/preboot/rctl-test/jb"' \
		tests/DestructiveActionsTest.mm core/security/DestructiveActions.mm \
		-framework Foundation -o /tmp/rctl-rootless-paths-test
	@/tmp/rctl-rootless-paths-test
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore -I$(THEOS)/vendor/include \
		-DRCTL_ROOTLESS=1 -DTHEOS_PACKAGE_INSTALL_PREFIX='""' -DRCTL_TEST_UNRESOLVED_BOOTSTRAP=1 \
		tests/DestructiveActionsTest.mm core/security/DestructiveActions.mm \
		-framework Foundation -o /tmp/rctl-rootless-unresolved-test
	@/tmp/rctl-rootless-unresolved-test
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore -I$(THEOS)/vendor/include -DRCTL_ROOTLESS=1 \
		-DTHEOS_PACKAGE_INSTALL_PREFIX='"/private/preboot/rctl-test/jb"' \
		tests/RootlessUpdateTest.mm core/update/UpdateLauncher.mm core/protocol/Capabilities.mm \
		-framework Foundation -o /tmp/rctl-rootless-update-test
	@/tmp/rctl-rootless-update-test
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore tests/UpdatePolicyTest.mm \
		-framework Foundation -o /tmp/rctl-update-policy-test
	@/tmp/rctl-update-policy-test

.PHONY: protocol-generate protocol-check mobile-ios-test mobile-ios-app-test mobile-ios-build mobile-ios-typecheck-ios13 mobile-test
protocol-generate:
	@node protocol/generate.mjs

protocol-check:
	@node protocol/generate.mjs --check
	@cd protocol && { [ -d node_modules ] || npm ci; } && npm test

mobile-ios-test: protocol-check deps-mobile
	@swift test --package-path mobile/ios/Modules/RctlProtocol
	@swift test --package-path mobile/ios/Modules/RctlClient
	@swift test --package-path mobile/ios/Modules/RctlRealtime
	@swift test --package-path mobile/ios/Modules/RctlTerminal

mobile-ios-build: deps-mobile
	@xcodebuild -project mobile/ios/Rctl.xcodeproj -scheme Rctl \
		-configuration Debug -destination 'generic/platform=iOS Simulator' \
		-derivedDataPath mobile/ios/.derivedData CODE_SIGNING_ALLOWED=NO build
	@xcodebuild -project mobile/ios/Rctl.xcodeproj -scheme Rctl \
		-configuration Release -destination 'generic/platform=iOS' \
		-derivedDataPath mobile/ios/.derivedData CODE_SIGNING_ALLOWED=NO build

mobile-ios-app-test:
	@bash scripts/test-mobile-ios.sh

mobile-ios-typecheck-ios13:
	@bash scripts/typecheck-mobile-ios13.sh

mobile-test: mobile-ios-test mobile-ios-build mobile-ios-typecheck-ios13 mobile-ios-app-test

.PHONY: test-update-signing-key
test-update-signing-key:
	@scripts/test_verify_update_signing_key.sh

.PHONY: test-apt-publish
test-apt-publish:
	@scripts/test_publish_apt_release.sh

.PHONY: test-destructive-actions
test-destructive-actions:
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore \
		tests/DestructiveActionsTest.mm core/security/DestructiveActions.mm \
		-framework Foundation -o /tmp/rctl-destructive-actions-test
	@/tmp/rctl-destructive-actions-test

.PHONY: test-local-access
.PHONY: test-relay-install
test: test-relay-install
test-relay-install:
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore \
		tests/RelayInstallTest.mm core/config/RelayInstall.mm -framework Foundation -o /tmp/rctl-relay-install-test
	@/tmp/rctl-relay-install-test

.PHONY: test-local-discovery
test: test-local-discovery
test-local-discovery:
	@clang++ -std=c++17 -fobjc-arc -Icore tests/local_discovery_test.mm core/net/LocalDiscovery.mm -framework Foundation -o /tmp/rctl-local-discovery-test
	@/tmp/rctl-local-discovery-test

test-local-access:
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Icore \
		-DRCTL_RELAY_CONFIG_PLIST='@"/tmp/rctl-local-access-test.plist"' \
		tests/LocalAccessTest.mm core/config/LocalAccess.mm \
		-framework Foundation -o /tmp/rctl-local-access-test-bin
	@/tmp/rctl-local-access-test-bin

.PHONY: test-daemon-rest
test: test-daemon-rest
# daemon/main.mm's REST handler on the host; the WebRTC bridge and the relay
# client are iOS builds and are replaced by inert definitions in the test.
RCTL_DAEMON_HOST_SOURCES = core/config/LocalAccess.mm core/config/RelayInstall.mm core/protocol/Capabilities.mm \
	core/security/DestructiveActions.mm core/update/UpdateLauncher.mm core/net/HttpStreamServer.mm \
	core/net/LocalDiscovery.mm core/net/Term.mm core/net/GuestDispatcher.mm core/net/ControllerDispatcher.cpp \
	core/net/ControllerTransfer.cpp core/net/ControllerTerminal.cpp core/net/RootShell.cpp \
	core/security/ControllerFiles.cpp core/net/WebRTCPermissions.cpp core/net/CameraIngest.mm \
	core/net/MpegTsRecorder.cpp core/net/MediaLibrary.mm core/net/VirtualMicServer.mm
test-daemon-rest:
	@xcrun --sdk macosx clang -std=c11 -Icore -c core/ipc/Ipc.c -o /tmp/rctl-daemon-rest-ipc.o
	@xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Wno-deprecated-declarations -Icore -Idaemon \
		-Ithird_party/webrtc/.lib/libdatachannel/deps/json/single_include \
		tests/DaemonRestHandlerTest.mm $(RCTL_DAEMON_HOST_SOURCES) /tmp/rctl-daemon-rest-ipc.o -lsqlite3 \
		-framework Foundation -framework IOKit -framework AudioToolbox -framework AVFoundation \
		-framework ImageIO -framework CoreGraphics -framework CoreMedia -o /tmp/rctl-daemon-rest-test
	@/tmp/rctl-daemon-rest-test

.PHONY: test-daemon-regression bench-daemon
test: test-daemon-regression
test-daemon-regression:
	@set -e; TMPDIR=$$(mktemp -d /tmp/rctl-daemon-reg.XXXXXX); trap 'rm -rf "$$TMPDIR"' EXIT; \
		xcrun --sdk macosx clang -std=c11 -O2 -DNDEBUG -Wall -Werror -Icore -c core/ipc/Ipc.c -o "$$TMPDIR/Ipc.o"; \
		xcrun --sdk macosx clang++ -std=c++17 -O2 -DNDEBUG -fobjc-arc -Wall -Werror -Wno-deprecated-declarations -Icore \
			-DRCTL_CAMERA_INGEST_PORT=48081 \
			-DRCTL_RELAY_CONFIG_PLIST="@\"$$TMPDIR/local-access.plist\"" \
			-DRCTL_MEDIA_ROOT="\"$$TMPDIR/media/root\"" \
			-DRCTL_GUEST_MEDIA_BOUNDARY_ROOT="\"$$TMPDIR/media\"" \
			-DRCTL_MEDIA_CACHE_ROOT="\"$$TMPDIR/media/cache\"" \
			tests/BenchDaemonRegression.mm "$$TMPDIR/Ipc.o" core/net/Term.mm core/net/RootShell.cpp core/net/HttpStreamServer.mm \
			core/net/MpegTsRecorder.cpp core/net/CameraIngest.mm core/net/MediaLibrary.mm \
			core/config/LocalAccess.mm core/security/DestructiveActions.mm \
			-lsqlite3 -framework Foundation -framework AVFoundation -framework ImageIO \
			-framework CoreGraphics -framework CoreMedia -o "$$TMPDIR/bench-daemon-reg"; \
		"$$TMPDIR/bench-daemon-reg"

bench-daemon:
	@set -e; TMPDIR=$$(mktemp -d /tmp/rctl-daemon-bench.XXXXXX); trap 'rm -rf "$$TMPDIR"' EXIT; \
		xcrun --sdk macosx clang -std=c11 -O2 -Wall -Werror -Icore -c core/ipc/Ipc.c -o "$$TMPDIR/Ipc.o"; \
		xcrun --sdk macosx clang++ -std=c++17 -O2 -fobjc-arc -Wno-deprecated-declarations -Icore \
			-DRCTL_VIRTUAL_MIC_PORT=48082 \
			-DRCTL_MEDIA_ROOT='"/tmp/rctl-bench-media/root"' \
			-DRCTL_GUEST_MEDIA_BOUNDARY_ROOT='"/tmp/rctl-bench-media"' \
			-DRCTL_MEDIA_CACHE_ROOT='"/tmp/rctl-bench-media/cache"' \
			tests/BenchDaemon.mm "$$TMPDIR/Ipc.o" core/net/Term.mm core/net/RootShell.cpp core/net/HttpStreamServer.mm \
			core/net/MpegTsRecorder.cpp core/net/VirtualMicServer.mm core/net/WebRTCPermissions.cpp \
			core/net/MediaLibrary.mm core/security/DestructiveActions.mm \
			-lsqlite3 -framework Foundation -framework AVFoundation -framework ImageIO \
			-framework CoreGraphics -framework CoreMedia -o "$$TMPDIR/bench-daemon"; \
		"$$TMPDIR/bench-daemon"

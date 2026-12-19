#!/bin/bash
# Type-checks the iOS controller against the iOS 13.0 SDK availability
# baseline it ships for.
#
# Recent Xcode releases refuse IPHONEOS_DEPLOYMENT_TARGET=13.0 in xcodebuild,
# so the regular builds run at 15.0 and would accept an API introduced in
# iOS 14 or 15 without complaint. swiftc still accepts an iOS 13 target: this
# script builds the four local packages as modules for
# arm64-apple-ios13.0-simulator (Swift 6, as SwiftPM builds them) and
# type-checks every file under App/ in Debug (-D DEBUG) and Release
# configurations with Swift 6 and warnings as errors, like the app target.
#
# It proves that declarations used without an `#available` guard exist on
# iOS 13. It does not link, run SIL diagnostics, or prove runtime behaviour
# on an iOS 13 device.
#
# The WebRTC binary framework (a dependency of RctlRealtime) is taken from
# the resolved Swift package in mobile/ios/.derivedData/SourcePackages, from
# build products under mobile/ios/.derivedData, or from
# RCTL_WEBRTC_XCFRAMEWORK when set. libghostty-vt (a dependency of
# RctlTerminal) is built first by scripts/build-libghostty-vt.sh, which returns
# at once when the pinned artifact exists.
set -euo pipefail

cd "$(dirname "$0")/.."
ios="mobile/ios"
bash scripts/build-libghostty-vt.sh
target="arm64-apple-ios13.0-simulator"

work=$(mktemp -d "${TMPDIR:-/tmp}/rctl-ios13.XXXXXX")
cleanup() { rm -rf "$work"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
swiftc=(xcrun --sdk iphonesimulator swiftc)

find_webrtc() {
    if [[ -n "${RCTL_WEBRTC_XCFRAMEWORK:-}" ]]; then
        printf '%s\n' "$RCTL_WEBRTC_XCFRAMEWORK"
        return
    fi
    # Only the resolved package artifact holds the xcframework; build
    # products contain a bare framework for one platform.
    local root="$ios/.derivedData/SourcePackages/artifacts"
    [[ -d "$root" ]] || return 0
    find "$root" -type d -name "LiveKitWebRTC.xcframework" -print -quit 2>/dev/null || true
}

xcframework=$(find_webrtc)
if [[ -z "$xcframework" || ! -d "$xcframework" ]]; then
    echo "LiveKitWebRTC.xcframework was not found." >&2
    echo "Resolve the packages first (make mobile-ios-build, or seed $ios/.derivedData/SourcePackages" >&2
    echo "from another checkout with cp -cR), or set RCTL_WEBRTC_XCFRAMEWORK." >&2
    exit 1
fi
slice=$(find "$xcframework" -maxdepth 1 -type d -name "ios-*simulator" -print -quit)
if [[ -z "$slice" || ! -d "$slice/LiveKitWebRTC.framework" ]]; then
    echo "$xcframework has no iOS simulator slice with LiveKitWebRTC.framework." >&2
    exit 1
fi

ghostty_slice=$(find "$ios/.derivedData/libghostty-vt/GhosttyVt.xcframework" -maxdepth 1 -type d -name "ios-*simulator" -print -quit)
ghostty_headers="$ghostty_slice/Headers"
if [[ -z "$ghostty_slice" || ! -f "$ghostty_headers/module.modulemap" ]]; then
    echo "GhosttyVt.xcframework has no iOS simulator headers. Run: make deps-mobile" >&2
    exit 1
fi

common=(
    -target "$target" -sdk "$sdk" -swift-version 6
    -module-cache-path "$work/module-cache" -I "$work/modules" -F "$slice" -I "$ghostty_headers"
)
mkdir -p "$work/modules"

sources() {
    find "$1" -name "*.swift" -type f | LC_ALL=C sort
}

build_module() {
    local name=$1
    local files=()
    while IFS= read -r file; do files+=("$file"); done < <(sources "$ios/Modules/$name/Sources/$name")
    echo "Module $name (${#files[@]} files)"
    "${swiftc[@]}" "${common[@]}" -suppress-warnings -parse-as-library -module-name "$name" \
        -emit-module -emit-module-path "$work/modules/$name.swiftmodule" "${files[@]}"
}

build_module RctlProtocol
build_module RctlClient
build_module RctlRealtime
build_module RctlTerminal

app=()
while IFS= read -r file; do app+=("$file"); done < <(sources "$ios/App")

echo "App, Debug (${#app[@]} files)"
"${swiftc[@]}" "${common[@]}" -warnings-as-errors -parse-as-library -module-name Rctl -typecheck -D DEBUG "${app[@]}"
echo "App, Release (${#app[@]} files)"
"${swiftc[@]}" "${common[@]}" -warnings-as-errors -parse-as-library -module-name Rctl -typecheck "${app[@]}"
echo "iOS 13 type check passed."

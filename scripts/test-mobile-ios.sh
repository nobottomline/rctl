#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
# The terminal's VT engine; returns at once when the pinned build exists.
bash scripts/build-libghostty-vt.sh
simulator=""
boot_pid=""
boot_log=""
cleanup() {
    if [[ -n "$boot_pid" ]]; then
        kill "$boot_pid" >/dev/null 2>&1 || true
        wait "$boot_pid" >/dev/null 2>&1 || true
    fi
    if [[ -n "$boot_log" ]]; then
        rm -f "$boot_log"
    fi
    if [[ -n "$simulator" ]]; then
        xcrun simctl shutdown "$simulator" >/dev/null 2>&1 || true
        xcrun simctl delete "$simulator" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# A fresh simulator prevents the hosted app from restoring a developer's real
# relay profile before XCTest starts. Do not reuse or erase personal simulators.
# By default the newest iOS 16+ runtime is used. RCTL_IOS_TEST_RUNTIME selects an
# exact installed version the app supports (iOS 13+), e.g. 15.5 to exercise
# back-deployed Swift concurrency.
selection=$(xcrun simctl list runtimes --json | node -e '
    const fs = require("node:fs");
    const requested = process.env.RCTL_IOS_TEST_RUNTIME;
    const major = r => Number(r.version.split(".")[0]);
    const runtimes = JSON.parse(fs.readFileSync(0, "utf8")).runtimes
        .filter(r => r.isAvailable && r.name.startsWith("iOS ")
            && (requested ? r.version === requested && major(r) >= 13 : major(r) >= 16))
        .sort((a, b) => b.version.localeCompare(a.version, "en", { numeric: true }));
    for (const runtime of runtimes) {
        const phone = runtime.supportedDeviceTypes?.find(d => d.productFamily === "iPhone");
        if (phone) {
            process.stdout.write(`${runtime.identifier} ${phone.identifier}`);
            process.exit(0);
        }
    }
    console.error(requested
        ? `No installed iOS ${requested} simulator runtime (iOS 13+) with an iPhone device type.`
        : "Install an iOS 16+ simulator runtime in Xcode before running controller tests.");
    process.exit(1);
')
read -r runtime device_type <<< "$selection"
simulator=$(xcrun simctl create "rctl iOS Tests" "$device_type" "$runtime")
host_arch=$(uname -m)
destination="platform=iOS Simulator,arch=$host_arch,id=$simulator"

# Boot the isolated simulator in the background while Xcode compiles the app and
# test bundles so simulator cold-start overlaps with compilation.
boot_log=$(mktemp "${TMPDIR:-/tmp}/rctl-sim-boot.XXXXXX")
(
    xcrun simctl boot "$simulator"
    xcrun simctl bootstatus "$simulator" -b
    # bootstatus can return before launchd and installd in a fresh simulator are
    # ready to spawn processes or install the test runner under host CPU load.
    ready=0
    for _ in $(seq 1 60); do
        if xcrun simctl spawn "$simulator" launchctl print system >/dev/null 2>&1 \
            && xcrun simctl listapps "$simulator" >/dev/null 2>&1; then
            ready=1
            break
        fi
        sleep 1
    done
    if [[ "$ready" -ne 1 ]]; then
        echo "Timed out waiting for simulator $simulator launchd/installd readiness." >&2
        exit 1
    fi
) >"$boot_log" 2>&1 &
boot_pid=$!

build_args=()
for arg in "$@"; do
    case "$arg" in
        *=*|-only-testing:*|-skip-testing:*)
            build_args+=("$arg")
            ;;
    esac
done

# Ad-hoc simulator signing supplies the application identity needed by Keychain.
# No Apple account, development team, device, or provisioning profile is used.
common_xcode_args=(
    -project mobile/ios/Rctl.xcodeproj
    -scheme Rctl
    -configuration Debug
    -destination "$destination"
    -derivedDataPath mobile/ios/.derivedData
    CODE_SIGNING_ALLOWED=YES
    CODE_SIGN_IDENTITY=-
    DEVELOPMENT_TEAM=
)
xcodebuild "${common_xcode_args[@]}" ONLY_ACTIVE_ARCH=YES build-for-testing \
    ${build_args[@]+"${build_args[@]}"}

if ! wait "$boot_pid"; then
    boot_pid=""
    cat "$boot_log" >&2
    exit 1
fi
boot_pid=""

if [[ -n "${RCTL_LAN_TEST_ADDRESS:-}" ]]; then
    # Opt-in, view-only qualification against an operator-supplied device.
    xcrun simctl spawn "$simulator" launchctl setenv RCTL_LAN_TEST_ADDRESS "$RCTL_LAN_TEST_ADDRESS"
fi

xcodebuild "${common_xcode_args[@]}" -parallel-testing-enabled NO \
    test-without-building "$@"

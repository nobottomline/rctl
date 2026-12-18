#!/bin/bash
# Builds libghostty-vt (Ghostty's terminal emulation library, MIT) as
# GhosttyVt.xcframework for the iOS controller's RctlTerminal package.
#
# The source is pinned to one commit, and the Zig packages it needs are pinned
# by the hashes in that commit's deps/packages.json and build.zig.zon files.
# The artifact goes to a git-ignored directory and is reused while its stamp
# matches the pinned commit and flags, so the documented build and test
# commands can call this script every time.
#
#   RCTL_GHOSTTY_SOURCE  a local Ghostty git checkout to clone from instead of
#                        fetching the pinned commit from GitHub.
#   RCTL_GHOSTTY_FORCE=1 rebuild even when the artifact is current.
#
# Needs only Xcode and curl. When Zig 0.17.1 is not on PATH, the official
# release tarball for this Mac is downloaded into mobile/ios/.derivedData/tools
# and checked against the SHA-256 pinned below. Nothing is installed
# system-wide.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly ghostty_commit="58deb5fb92503433c9da25047f9e7932b0ef1a2c"
readonly ghostty_tag="vt-1.1.0"
readonly ghostty_remote="https://github.com/ghostty-org/ghostty.git"
readonly zig_pinned="0.17.1"
# From https://ziglang.org/download/index.json.
readonly zig_sha256_aarch64="75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d"
readonly zig_sha256_x86_64="9af07b20319fbd0c92ee46ad23e81d6a782b1aaea2cfb8dcbff35f1d2c7ddbb7"
readonly build_flags=(-Demit-lib-vt=true -Demit-xcframework=true -Doptimize=ReleaseFast -Dstrip=true)
# Ghostty's XCFramework has an arm64-only simulator slice. Intel Macs and
# generic simulator builds also link x86_64, built here and merged in.
readonly x86_simulator_flags=(-Demit-lib-vt=true -Dtarget=x86_64-ios-simulator -Doptimize=ReleaseFast -Dstrip=true)

out="$PWD/mobile/ios/.derivedData/libghostty-vt"
tools="$PWD/mobile/ios/.derivedData/tools"
artifact="$out/GhosttyVt.xcframework"
stamp="$out/GhosttyVt.stamp"
expected_stamp="commit=$ghostty_commit zig=$zig_pinned flags=${build_flags[*]} simulator-x86_64=${x86_simulator_flags[*]}"

artifact_sha() {
    (cd "$artifact" && find . -type f ! -name '.DS_Store' -print0 | LC_ALL=C sort -z \
        | xargs -0 shasum -a 256) | shasum -a 256 | cut -d' ' -f1
}

if [[ "${RCTL_GHOSTTY_FORCE:-0}" != 1 && -d "$artifact" && -f "$stamp" ]] \
    && [[ "$(head -n1 "$stamp")" == "$expected_stamp" ]]; then
    echo "libghostty-vt $ghostty_tag is current: ${artifact#"$PWD/"}"
    echo "sha256 $(artifact_sha)"
    exit 0
fi

fail() {
    echo "build-libghostty-vt: $*" >&2
    exit 1
}

command -v xcrun >/dev/null 2>&1 && xcrun --find xcodebuild >/dev/null 2>&1 \
    || fail "Xcode is required. Install it, then run: sudo xcode-select -s /Applications/Xcode.app"
xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1 \
    && xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1 \
    || fail "the iOS and iOS Simulator SDKs are missing. Install the iOS platform in Xcode > Settings > Components."
command -v curl >/dev/null 2>&1 || fail "curl is required to download the pinned sources."

# Zig: the pinned release from PATH, or a private copy under $tools.
zig="$tools/zig-$zig_pinned/zig"
if command -v zig >/dev/null 2>&1 && [[ "$(zig version 2>/dev/null)" == "$zig_pinned" ]]; then
    zig=$(command -v zig)
elif [[ ! -x "$zig" ]]; then
    case "$(uname -m)" in
        arm64) zig_arch=aarch64 zig_sha256=$zig_sha256_aarch64 ;;
        x86_64) zig_arch=x86_64 zig_sha256=$zig_sha256_x86_64 ;;
        *) fail "no pinned Zig $zig_pinned download for $(uname -m)." ;;
    esac
    zig_url="https://ziglang.org/download/$zig_pinned/zig-$zig_arch-macos-$zig_pinned.tar.xz"
    echo "Downloading Zig $zig_pinned ($zig_arch-macos)"
    mkdir -p "$tools"
    zig_tmp=$(mktemp -d "$tools/.zig.XXXXXX")
    trap 'rm -rf "$zig_tmp"' EXIT
    curl --fail --silent --show-error --location --proto '=https' --retry 3 \
        --output "$zig_tmp/zig.tar.xz" "$zig_url" \
        || fail "could not download $zig_url. Check the network, or put Zig $zig_pinned on PATH."
    [[ "$(shasum -a 256 "$zig_tmp/zig.tar.xz" | cut -d' ' -f1)" == "$zig_sha256" ]] \
        || fail "the Zig download does not match its pinned SHA-256; nothing was installed."
    mkdir "$zig_tmp/zig"
    tar -xJf "$zig_tmp/zig.tar.xz" -C "$zig_tmp/zig" --strip-components 1
    rm -rf "$tools/zig-$zig_pinned"
    mv "$zig_tmp/zig" "$tools/zig-$zig_pinned"
    rm -rf "$zig_tmp"
    trap - EXIT
fi
[[ "$("$zig" version)" == "$zig_pinned" ]] || fail "$zig is not Zig $zig_pinned."
zig_version=$zig_pinned

# Source at the pinned commit, with no local changes.
mkdir -p "$out"
src="$out/src"
if [[ ! -d "$src/.git" ]]; then
    rm -rf "$src"
    if [[ -n "${RCTL_GHOSTTY_SOURCE:-}" ]]; then
        git clone --quiet --no-checkout "$RCTL_GHOSTTY_SOURCE" "$src"
    else
        git init --quiet "$src"
        git -C "$src" remote add origin "$ghostty_remote"
    fi
fi
if ! git -C "$src" cat-file -e "$ghostty_commit^{commit}" 2>/dev/null; then
    git -C "$src" fetch --quiet --depth 1 origin "$ghostty_commit" \
        || fail "could not fetch Ghostty $ghostty_commit. Check the network."
fi
git -C "$src" checkout --quiet --force --detach "$ghostty_commit"
git -C "$src" clean -fdxq
head=$(git -C "$src" rev-parse HEAD)
[[ "$head" == "$ghostty_commit" ]] || fail "the Ghostty checkout is at $head, expected $ghostty_commit."

# Zig packages. Zig 0.17's fetcher cannot go through an HTTP proxy, and
# `zig fetch` only stores archives that `zig build` does not read back
# reliably, so the archives libghostty-vt needs (deps/libghostty-vt.txt) are
# downloaded with curl and unpacked by `zig build --fetch` from file URLs.
# Zig checks every package against its pinned hash (deps/packages.json, the
# same values as the build.zig.zon files). Packages live under $out, never in
# ~/.cache/zig.
pkgs="$out/zig-pkgs"
downloads="$out/zig-downloads"
shim="$out/zig-fetch"
mkdir -p "$pkgs" "$downloads"
rm -rf "$shim"
mkdir -p "$shim"

package_for_url() {
    awk -v url="    \"url\": \"$1\"" '
        /^  "[^"]*": \{/ { key = $0; sub(/^  "/, "", key); sub(/".*/, "", key) }
        index($0, url) == 1 { print key; exit }
    ' "$src/deps/packages.json"
}

pending=0
printf 'pub fn build(_: *@import("std").Build) void {}\n' > "$shim/build.zig"
{
    printf '.{\n    .name = .fetch_shim,\n    .version = "0.0.0",\n'
    # Zig requires the fingerprint it derives from the name fetch_shim.
    printf '    .fingerprint = 0x5d559c7454d9543b,\n    .paths = .{""},\n    .dependencies = .{\n'
    while IFS= read -r url || [[ -n "$url" ]]; do
        [[ -z "$url" ]] && continue
        [[ "$url" == https://* ]] || fail "unexpected dependency URL $url."
        package=$(package_for_url "$url")
        [[ -n "$package" ]] || fail "no pinned hash for $url in deps/packages.json."
        [[ -d "$pkgs/$package" ]] && continue
        file="$downloads/${url##*/}"
        if [[ ! -f "$file" ]]; then
            echo "Downloading ${url##*/}" >&2
            curl --fail --silent --show-error --location --proto '=https' --retry 3 \
                --output "$file.part" "$url" || fail "could not download $url. Check the network."
            mv "$file.part" "$file"
        fi
        printf '        .d%d = .{ .url = "file://%s", .hash = "%s" },\n' "$pending" "$file" "$package"
        pending=$((pending + 1))
    done < "$src/deps/libghostty-vt.txt"
    printf '    },\n}\n'
} > "$shim/build.zig.zon"

# A private global cache: Zig 0.17 can crash when ~/.cache/zig holds an
# archive of a package, and the build must not depend on what is there.
export ZIG_GLOBAL_CACHE_DIR="$out/zig-global"
if (( pending > 0 )); then
    (cd "$shim" && "$zig" build --fetch=needed --pkg-dir "$pkgs" --cache-dir "$shim/.zig-cache") \
        || { rm -rf "$downloads"; fail "a Zig package did not match its pinned hash; the downloads were removed."; }
fi
rm -rf "$shim"

echo "Building libghostty-vt $ghostty_tag ($ghostty_commit) with Zig $zig_version"
prefix="$out/zig-out"
rm -rf "$prefix"
(cd "$src" && "$zig" build "${build_flags[@]}" --pkg-dir "$pkgs" \
    --prefix "$prefix" --cache-dir "$out/zig-cache")

built="$prefix/lib/ghostty-vt.xcframework"
[[ -f "$built/Info.plist" ]] || fail "the build did not produce $built."
for platform in ios-arm64 ios-arm64-simulator macos-arm64_x86_64; do
    [[ -d "$built/$platform" ]] || fail "$built has no $platform slice."
done

x86_prefix="$out/zig-out-x86_64-simulator"
rm -rf "$x86_prefix"
(cd "$src" && "$zig" build "${x86_simulator_flags[@]}" --pkg-dir "$pkgs" \
    --prefix "$x86_prefix" --cache-dir "$out/zig-cache")
[[ -f "$x86_prefix/lib/libghostty-vt.a" ]] || fail "the x86_64 simulator build produced no library."

# The device and x86_64 simulator slices must load on iOS 13. (The arm64
# simulator starts at 14.0, the first release that had one.)
minimum_ios() { otool -l "$1" | awk '/minos/ { print $2 }' | sort -u; }
[[ "$(minimum_ios "$built"/ios-arm64/*.a)" == "13.0" ]] || fail "the iOS device slice does not target iOS 13.0."
[[ "$(minimum_ios "$x86_prefix/lib/libghostty-vt.a")" == "13.0" ]] || fail "the x86_64 simulator slice does not target iOS 13.0."

slices="$out/slices"
assembled="$out/GhosttyVt.new.xcframework"
rm -rf "$slices" "$assembled"
mkdir -p "$slices/ios" "$slices/simulator" "$slices/macos"
cp "$built"/ios-arm64/*.a "$slices/ios/libghostty-vt.a"
lipo -create "$built"/ios-arm64-simulator/*.a "$x86_prefix/lib/libghostty-vt.a" -output "$slices/simulator/libghostty-vt.a"
cp "$built"/macos-arm64_x86_64/*.a "$slices/macos/libghostty-vt.a"
headers="$built/ios-arm64/Headers"
[[ -f "$headers/module.modulemap" ]] || fail "the build produced no GhosttyVt module map."
xcodebuild -create-xcframework \
    -library "$slices/ios/libghostty-vt.a" -headers "$headers" \
    -library "$slices/simulator/libghostty-vt.a" -headers "$headers" \
    -library "$slices/macos/libghostty-vt.a" -headers "$headers" \
    -output "$assembled" >/dev/null || fail "xcodebuild could not assemble the XCFramework."

rm -rf "$artifact"
mv "$assembled" "$artifact"
printf '%s\n' "$expected_stamp" > "$stamp"
# Intermediate build products are large and are rebuilt only for a new pin.
rm -rf "$prefix" "$x86_prefix" "$slices" "$out/zig-cache" "$out/zig-global" "$downloads"
echo "Built ${artifact#"$PWD/"}"
echo "sha256 $(artifact_sha)"

#!/bin/bash
# Provides libghostty-vt (Ghostty's terminal emulation library, MIT) as
# GhosttyVt.xcframework for the iOS controller's RctlTerminal package.
#
# The source is pinned to one commit, the Zig packages it needs are pinned by
# the hashes in that commit's deps/packages.json and build.zig.zon files, and
# one local patch (third_party/libghostty-vt/patches) is pinned by its SHA-256.
# The artifact goes to a git-ignored directory and is reused while its stamp
# matches those inputs, so the documented build and test commands can call this
# script every time.
#
# When the artifact is missing or stale, the script first tries the prebuilt
# GhosttyVt.xcframework.zip published as a GitHub release asset for exactly
# these inputs. It installs it only when the download matches the SHA-256
# pinned below and the archive holds the expected stamp and slices; on any
# mismatch, missing asset or network error it builds from source instead.
# Maintainers publish the asset with scripts/publish-libghostty-vt.sh.
#
#   RCTL_GHOSTTY_SOURCE  a local Ghostty git checkout to clone from instead of
#                        fetching the pinned commit from GitHub.
#   RCTL_GHOSTTY_FORCE=1 reinstall even when the artifact is current.
#   RCTL_GHOSTTY_OFFICIAL_ZIG=1
#                        build with the official Zig tarball even when Zig
#                        0.17.1 is on PATH (used for published archives).
#   RCTL_GHOSTTY_PREBUILT=0
#                        skip the prebuilt download and build from source.
#   RCTL_GHOSTTY_PREBUILT_URL, RCTL_GHOSTTY_PREBUILT_SHA256
#                        use another https:// or file:// copy of the archive
#                        and its checksum (a mirror, or a maintainer checking
#                        an archive before publishing it).
#
#   --release-info       print the release tag, asset name and URL for the
#                        pinned inputs, then exit.
#
# A source build needs only Xcode and curl. When Zig 0.17.1 is not on PATH, the
# official release tarball for this Mac is downloaded into
# mobile/ios/.derivedData/tools and checked against the SHA-256 pinned below.
# Nothing is installed system-wide.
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
# Keeps libSystem's private __ulock_wait/__ulock_wake and the iOS 14 preadv
# out of the library. See the patch header and docs/TERMINAL.md.
readonly patch_file="third_party/libghostty-vt/patches/tinyio-apple-ios13.patch"
readonly patch_sha256="0ec710bc835622f84c36ac7af11d32deec2c9c8df47fb718be29b775aded05a9"

# The published prebuilt archive for the inputs above. Set prebuilt_sha256 to
# the value scripts/publish-libghostty-vt.sh prints once the asset is uploaded.
# Anything that is not a 64-digit SHA-256 skips the download.
readonly prebuilt_repo="nobottomline/rctl"
readonly prebuilt_asset="GhosttyVt.xcframework.zip"
readonly prebuilt_sha256="UNPUBLISHED"

out="$PWD/mobile/ios/.derivedData/libghostty-vt"
tools="$PWD/mobile/ios/.derivedData/tools"
artifact="$out/GhosttyVt.xcframework"
stamp="$out/GhosttyVt.stamp"
expected_stamp="commit=$ghostty_commit zig=$zig_pinned flags=${build_flags[*]} simulator-x86_64=${x86_simulator_flags[*]} patch=$patch_sha256"
# A short digest of every input names the release, so an archive built for
# other inputs is never looked up.
inputs_key=$(printf '%s\n' "$expected_stamp" | shasum -a 256 | cut -c1-16)
prebuilt_tag="libghostty-$ghostty_tag-$inputs_key"
prebuilt_url="https://github.com/$prebuilt_repo/releases/download/$prebuilt_tag/$prebuilt_asset"

if [[ "${1:-}" == "--release-info" ]]; then
    printf 'tag=%s\nasset=%s\nurl=%s\nstamp=%s\n' \
        "$prebuilt_tag" "$prebuilt_asset" "$prebuilt_url" "$expected_stamp"
    exit 0
elif [[ $# -gt 0 ]]; then
    echo "usage: $0 [--release-info]" >&2
    exit 2
fi

fail() {
    echo "build-libghostty-vt: $*" >&2
    exit 1
}

[[ "$(shasum -a 256 "$patch_file" | cut -d' ' -f1)" == "$patch_sha256" ]] \
    || fail "$patch_file does not match its pinned SHA-256. Update patch_sha256 with the patch."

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

command -v xcrun >/dev/null 2>&1 && xcrun --find xcodebuild >/dev/null 2>&1 \
    || fail "Xcode is required. Install it, then run: sudo xcode-select -s /Applications/Xcode.app"
xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1 \
    && xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1 \
    || fail "the iOS and iOS Simulator SDKs are missing. Install the iOS platform in Xcode > Settings > Components."
command -v curl >/dev/null 2>&1 || fail "curl is required to download the pinned sources."

# Downloads retry every failure, including a transfer cut short, and restart
# from an empty file. Callers still check every result against its pin.
download() {
    local proto=$1 url=$2 output=$3
    shift 3
    curl --fail --silent --show-error --location --proto "$proto" --proto-redir '=https' \
        --connect-timeout 30 --retry 4 --retry-delay 2 --retry-all-errors \
        "$@" --output "$output" "$url"
}

# The checks every artifact must pass, built here or downloaded. Prints each
# problem and returns 1.
minimum_ios() { otool -arch "$2" -l "$1" | awk '/minos/ { print $2 }' | sort -u; }

# Every libSystem function a slice imports must exist on the slice's minimum
# iOS, because the app imports them strongly. A C file references each import
# through the SDK headers below, and clang's availability check rejects any
# that is newer. An import none of these headers declares fails as well, so a
# new one is reviewed before it ships. _availability_version_check is
# compiler-rt's (iOS 13+, declared in no header).
readonly libsystem_headers=(errno.h fcntl.h libkern/OSCacheControl.h malloc/malloc.h math.h
    stdlib.h string.h strings.h sys/mman.h sys/stat.h sys/sysctl.h sys/uio.h time.h unistd.h)
check_imports() {
    local lib=$1 arch=$2 sdk=$3 target=$4 probe result=0
    probe=$(mktemp -d "${TMPDIR:-/tmp}/rctl-ghostty-imports.XXXXXX") || return 1
    {
        printf '#include <%s>\n' "${libsystem_headers[@]}"
        printf 'void rctl_imports(void) {\n    void *volatile p;\n'
        comm -23 <(nm -u -arch "$arch" "$lib" | grep -v -e ':$' -e '^$' | sort -u) \
            <(nm -g -U -arch "$arch" "$lib" | awk 'NF == 3 { print $3 }' | sort -u) \
            | sed -e 's/^_//' -e 's/[$].*//' | grep -v -x '_availability_version_check' \
            | sort -u | sed 's/.*/    p = (void *)\&&;/'
        printf '}\n'
    } > "$probe/imports.c"
    if ! xcrun --sdk "$sdk" clang -x c -target "$target" -fsyntax-only \
        -Werror=unguarded-availability -Werror=unguarded-availability-new \
        "$probe/imports.c" 2> "$probe/log"; then
        echo "  ${lib#"$PWD/"} ($arch) imports functions that $target lacks:" >&2
        grep -E 'error:' "$probe/log" | sed 's/^.*error: /    /' >&2
        result=1
    fi
    rm -rf "$probe"
    return "$result"
}
verify_artifact() {
    local xcf=$1 ok=0 platform lib
    [[ -f "$xcf/Info.plist" ]] || { echo "  no Info.plist" >&2; return 1; }
    for platform in ios-arm64 ios-arm64_x86_64-simulator macos-arm64_x86_64; do
        lib="$xcf/$platform/libghostty-vt.a"
        [[ -f "$lib" && -f "$xcf/$platform/Headers/module.modulemap" ]] \
            || { echo "  no $platform slice with a GhosttyVt module" >&2; ok=1; continue; }
        # Private libSystem futex calls; see patch_file.
        if nm -u "$lib" 2>/dev/null | grep -q '___ulock_'; then
            echo "  $platform references __ulock_wait/__ulock_wake" >&2
            ok=1
        fi
    done
    (( ok == 0 )) || return 1
    [[ "$(lipo -archs "$xcf/ios-arm64/libghostty-vt.a")" == "arm64" ]] \
        || { echo "  the device slice is not arm64 only" >&2; ok=1; }
    [[ "$(lipo -archs "$xcf/ios-arm64_x86_64-simulator/libghostty-vt.a" | tr ' ' '\n' | sort | xargs)" \
        == "arm64 x86_64" ]] || { echo "  the simulator slice is not arm64 and x86_64" >&2; ok=1; }
    # The device and x86_64 simulator slices must load on iOS 13. (The arm64
    # simulator starts at 14.0, the first release that had one.)
    [[ "$(minimum_ios "$xcf/ios-arm64/libghostty-vt.a" arm64)" == "13.0" ]] \
        || { echo "  the device slice does not target iOS 13.0" >&2; ok=1; }
    [[ "$(minimum_ios "$xcf/ios-arm64_x86_64-simulator/libghostty-vt.a" x86_64)" == "13.0" ]] \
        || { echo "  the x86_64 simulator slice does not target iOS 13.0" >&2; ok=1; }
    check_imports "$xcf/ios-arm64/libghostty-vt.a" arm64 iphoneos arm64-apple-ios13.0 || ok=1
    check_imports "$xcf/ios-arm64_x86_64-simulator/libghostty-vt.a" x86_64 iphonesimulator \
        x86_64-apple-ios13.0-simulator || ok=1
    check_imports "$xcf/ios-arm64_x86_64-simulator/libghostty-vt.a" arm64 iphonesimulator \
        arm64-apple-ios14.0-simulator || ok=1
    return "$ok"
}

mkdir -p "$out"

# Prebuilt archive. Runs in a subshell so its temporary directory is always
# removed; any failure returns 1 and the source build runs.
install_prebuilt() (
    url=${RCTL_GHOSTTY_PREBUILT_URL:-$prebuilt_url}
    sha=${RCTL_GHOSTTY_PREBUILT_SHA256:-$prebuilt_sha256}
    skip() { echo "Prebuilt libghostty-vt not used: $*. Building from source." >&2; exit 1; }

    [[ "${RCTL_GHOSTTY_PREBUILT:-1}" != 0 ]] || skip "RCTL_GHOSTTY_PREBUILT=0"
    [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || skip "no archive is published for these inputs yet"
    case "$url" in
        https://*) proto='=https' ;;
        file://*) proto='=file' ;;
        *) skip "$url is not an https:// or file:// URL" ;;
    esac

    tmp=$(mktemp -d "$out/.prebuilt.XXXXXX") || skip "could not create a temporary directory"
    trap 'rm -rf "$tmp"' EXIT
    echo "Downloading prebuilt libghostty-vt $ghostty_tag ($prebuilt_tag)"
    download "$proto" "$url" "$tmp/archive.zip" --max-filesize 268435456 \
        || skip "could not download $url"
    [[ "$(shasum -a 256 "$tmp/archive.zip" | cut -d' ' -f1)" == "$sha" ]] \
        || skip "the download does not match its pinned SHA-256"

    # The checksum is pinned, but the archive is still checked before and
    # after unpacking: regular files, only the expected top-level entries
    # (the XCFramework, its stamp and Ghostty's license).
    names=$(/usr/bin/unzip -Z1 "$tmp/archive.zip") || skip "the archive is not a zip file"
    while IFS= read -r name; do
        [[ "$name" == GhosttyVt.stamp || "$name" == GhosttyVt.LICENSE \
            || "$name" == GhosttyVt.xcframework/* ]] \
            && [[ "$name" != *..* && "$name" != *//* ]] \
            || skip "the archive contains an unexpected entry"
    done <<< "$names"
    mkdir "$tmp/x" && /usr/bin/unzip -q "$tmp/archive.zip" -d "$tmp/x" \
        || skip "the archive could not be unpacked"
    [[ -z "$(find "$tmp/x" ! -type f ! -type d)" ]] || skip "the archive contains links or special files"
    [[ -f "$tmp/x/GhosttyVt.stamp" && "$(head -n1 "$tmp/x/GhosttyVt.stamp")" == "$expected_stamp" ]] \
        || skip "the archive was built from other inputs"
    verify_artifact "$tmp/x/GhosttyVt.xcframework" || skip "the archive failed verification"

    rm -rf "$artifact"
    mv "$tmp/x/GhosttyVt.xcframework" "$artifact" || skip "the archive could not be installed"
    printf '%s\nsource=prebuilt archive-sha256=%s\n' "$expected_stamp" "$sha" > "$stamp"
)

if install_prebuilt; then
    echo "Installed ${artifact#"$PWD/"} from the prebuilt archive"
    echo "sha256 $(artifact_sha)"
    exit 0
fi

# Zig: the pinned release from PATH, or the official tarball under $tools.
# Builds of the same version from other sources (Homebrew, for one) embed their
# own compiler identification and paths, so archives for publishing always use
# the official tarball (RCTL_GHOSTTY_OFFICIAL_ZIG=1).
zig="$tools/zig-$zig_pinned/zig"
if [[ "${RCTL_GHOSTTY_OFFICIAL_ZIG:-0}" != 1 ]] && command -v zig >/dev/null 2>&1 \
    && [[ "$(zig version 2>/dev/null)" == "$zig_pinned" ]]; then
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
    download '=https' "$zig_url" "$zig_tmp/zig.tar.xz" \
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

# Source at the pinned commit with the pinned patch and no other changes.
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
    for attempt in 1 2 3 4 5; do
        git -C "$src" fetch --quiet --depth 1 origin "$ghostty_commit" && break
        (( attempt < 5 )) || fail "could not fetch Ghostty $ghostty_commit. Check the network."
        echo "Fetching Ghostty failed; retrying ($attempt of 4)" >&2
        sleep $((attempt * 2))
    done
fi
git -C "$src" checkout --quiet --force --detach "$ghostty_commit"
git -C "$src" clean -fdxq
head=$(git -C "$src" rev-parse HEAD)
[[ "$head" == "$ghostty_commit" ]] || fail "the Ghostty checkout is at $head, expected $ghostty_commit."
git -C "$src" apply "$PWD/$patch_file" || fail "$patch_file does not apply to $ghostty_commit."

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
            download '=https' "$url" "$file.part" || fail "could not download $url. Check the network."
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
# xcodebuild lists the libraries in a different order from run to run. Sort
# them, and their architectures, so the same inputs give the same bytes.
/usr/bin/python3 -I - "$assembled/Info.plist" <<'PY' || fail "could not normalize $assembled/Info.plist."
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    info = plistlib.load(f)
info["AvailableLibraries"].sort(key=lambda library: library["LibraryIdentifier"])
for library in info["AvailableLibraries"]:
    library["SupportedArchitectures"].sort()
with open(sys.argv[1], "wb") as f:
    plistlib.dump(info, f, sort_keys=True)
PY
verify_artifact "$assembled" || fail "the built XCFramework failed the checks above."

rm -rf "$artifact"
mv "$assembled" "$artifact"
printf '%s\nsource=build\n' "$expected_stamp" > "$stamp"
# Intermediate build products are large and are rebuilt only for a new pin.
rm -rf "$prefix" "$x86_prefix" "$slices" "$out/zig-cache" "$out/zig-global" "$downloads"
echo "Built ${artifact#"$PWD/"}"
echo "sha256 $(artifact_sha)"

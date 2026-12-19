#!/bin/bash
# Maintainer tool: prepares the prebuilt GhosttyVt.xcframework.zip that
# scripts/build-libghostty-vt.sh downloads, so contributors do not need Zig.
#
# It builds libghostty-vt from source for the pinned inputs with the official
# Zig tarball, packs the XCFramework, its stamp and Ghostty's license into a
# deterministic zip, installs that zip back through the download path to prove
# it is accepted, and prints the SHA-256 and the `gh` commands that publish it.
# It never publishes anything itself.
#
#   scripts/publish-libghostty-vt.sh [output-directory]
#
# The default output directory is mobile/ios/.derivedData/libghostty-vt-dist.
set -euo pipefail

cd "$(dirname "$0")/.."

fail() {
    echo "publish-libghostty-vt: $*" >&2
    exit 1
}

build_script=scripts/build-libghostty-vt.sh
dist=${1:-mobile/ios/.derivedData/libghostty-vt-dist}
out=mobile/ios/.derivedData/libghostty-vt

info=$(bash "$build_script" --release-info)
field() { sed -n "s/^$1=//p" <<< "$info"; }
tag=$(field tag)
asset=$(field asset)
url=$(field url)
expected_stamp=$(field stamp)
[[ -n "$tag" && -n "$asset" && -n "$expected_stamp" ]] || fail "$build_script --release-info printed nothing usable."

# Always a clean source build with the official Zig tarball: a prebuilt
# archive must never be republished, and other Zig builds embed their own
# compiler identification, so their output differs byte for byte.
RCTL_GHOSTTY_FORCE=1 RCTL_GHOSTTY_PREBUILT=0 RCTL_GHOSTTY_OFFICIAL_ZIG=1 bash "$build_script"
[[ "$(sed -n 2p "$out/GhosttyVt.stamp")" == "source=build" ]] || fail "the artifact was not built from source."

# Deterministic zip: fixed member order, permissions and timestamps, and no
# extra attributes, so the same artifact always gives the same SHA-256. (Zig
# itself is not bit-for-bit reproducible; see docs/TERMINAL.md.)
mkdir -p "$dist"
dist=$(cd "$dist" && pwd)
stage=$(mktemp -d "$dist/.stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
cp -R "$out/GhosttyVt.xcframework" "$stage/"
printf '%s\n' "$expected_stamp" > "$stage/GhosttyVt.stamp"
# The archive redistributes Ghostty's code, so it carries Ghostty's license.
cp "$out/src/LICENSE" "$stage/GhosttyVt.LICENSE" || fail "the Ghostty checkout has no LICENSE."
find "$stage" -name '.DS_Store' -delete
chmod -R u=rwX,go=rX "$stage"
find "$stage" -exec touch -h -t 198001010000.00 {} +
zip="$dist/$asset"
rm -f "$zip" "$zip.part"
(cd "$stage" && find GhosttyVt.LICENSE GhosttyVt.stamp GhosttyVt.xcframework -type f | LC_ALL=C sort \
    | TZ=UTC /usr/bin/zip -X -q -@ "$zip.part") || fail "zip failed."
mv "$zip.part" "$zip"
sha=$(shasum -a 256 "$zip" | cut -d' ' -f1)

# Install the archive through the download path, exactly as a contributor would.
RCTL_GHOSTTY_FORCE=1 RCTL_GHOSTTY_PREBUILT_URL="file://$zip" RCTL_GHOSTTY_PREBUILT_SHA256="$sha" \
    bash "$build_script"
[[ "$(sed -n 2p "$out/GhosttyVt.stamp")" == "source=prebuilt archive-sha256=$sha" ]] \
    || fail "the archive was not accepted by $build_script."

cat <<EOF

Archive: $zip
SHA-256: $sha
Release: $tag

Nothing was published. To publish, review the archive, then run:

  gh release create '$tag' --repo nobottomline/rctl --latest=false \\
    --title '$tag' \\
    --notes 'Prebuilt GhosttyVt.xcframework for scripts/build-libghostty-vt.sh. Inputs: $expected_stamp. SHA-256: $sha'
  gh release upload '$tag' '$zip' --repo nobottomline/rctl

Then set prebuilt_sha256="$sha" in $build_script and commit it.
Contributors will download:
  $url
EOF

#!/usr/bin/env bash
# Audit a public package and the repository's secret hygiene.
#
# Usage: scripts/release_check.sh [PATH.deb]
#        scripts/release_check.sh --git-only [REPO_ROOT]
#
# --git-only runs only the tracked/staged secret checks, without a package.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GIT_ONLY=0
if [[ "${1:-}" == "--git-only" ]]; then
  GIT_ONLY=1
  if [[ -n "${2:-}" ]]; then
    ROOT="$(cd "$2" && pwd)"
  fi
  DEB=""
else
  DEB="${1:-}"
fi
WORK=""

cleanup() {
  if [[ -n "${WORK}" ]]; then
    rm -rf "${WORK}"
  fi
}
trap cleanup EXIT

say() {
  printf '==> %s\n' "$*"
}

fail() {
  printf 'release check failed: %s\n' "$*" >&2
  exit 1
}

require() {
  command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

check_git_hygiene() {
  say "checking git-tracked secret paths"
  local tracked_secret_paths staged_paths staged_secret_paths
  tracked_secret_paths="$(
    git -C "${ROOT}" ls-files \
      '.env' '.env.*' 'relay/.env' 'relay.env' 'personalized/**' \
      '*.secret' '*.token' '*.pem' '*_ed25519' '*_ed25519.pub' \
      'relay-config.plist' '*.p12' '*.mobileprovision' | \
      grep -vx 'layout/usr/local/share/rctl/update-public-key.pem' || true
  )"
  if [[ -n "${tracked_secret_paths}" ]]; then
    printf '%s\n' "${tracked_secret_paths}" >&2
    fail "secret or personalized paths are tracked by git"
  fi

  say "checking staged files"
  staged_paths="$(git -C "${ROOT}" diff --cached --name-only)"
  staged_secret_paths="$(printf '%s\n' "${staged_paths}" | \
    grep -E '(^|/)(\.env|relay\.env|relay-config\.plist)$|^personalized/|\.(secret|token|pem|p12|mobileprovision)$|_ed25519(\.pub)?$' | \
    grep -vx 'layout/usr/local/share/rctl/update-public-key.pem' || true)"
  if [[ -n "${staged_secret_paths}" ]]; then
    printf '%s\n' "${staged_secret_paths}" >&2
    fail "secret or personalized paths are staged"
  fi

  say "checking working tree tracked diff for obvious relay secrets"
  if git -C "${ROOT}" diff --cached --unified=0 -- . \
    ':(exclude)docs/**' ':(exclude)scripts/smoke_relay.sh' \
    ':(exclude)scripts/release_check.sh' ':(exclude)relay/internal/relay/webdist/**' | \
    grep '^+' | \
    grep -E 'ENROLL_TOKEN=[^[:space:]]+|DeviceSecret[^[:space:]]*[=:][^[:space:]]{20,}|string>[^<]*(wss://|enroll_|dev_|sess_)' >/dev/null; then
    fail "staged diff contains a value that looks like a relay credential"
  fi
}

require git

if [[ "${GIT_ONLY}" == 1 ]]; then
  check_git_hygiene
  say "git hygiene check passed: ${ROOT}"
  exit 0
fi

require dpkg-deb
require nm
WORK="$(mktemp -d "${TMPDIR:-/private/tmp}/rctl-release-check.XXXXXX")"

if [[ -z "${DEB}" ]]; then
  DEB="$(ls -t "${ROOT}"/packages/*.deb 2>/dev/null | head -1 || true)"
fi

[[ -n "${DEB}" ]] || fail "no .deb found; run make package or pass a .deb path"
[[ -f "${DEB}" ]] || fail "deb not found: ${DEB}"

case "${DEB}" in
  *"/personalized/"*|*"+relay.deb")
    fail "refusing personalized relay package as a public release artifact: ${DEB}"
    ;;
esac

say "checking public package artifact"
dpkg-deb -R "${DEB}" "${WORK}/pkg"

ARCHITECTURE="$(dpkg-deb -f "${DEB}" Architecture)"
PREFIX=""
case "$ARCHITECTURE" in
  iphoneos-arm) CONTROL_CLIENT="var/mobile/rctl/index.html" ;;
  iphoneos-arm64)
    PREFIX="var/jb/"
    CONTROL_CLIENT="${PREFIX}usr/local/share/rctl/web/index.html"
    grep -Fx "RCTL_PREFIX='/var/jb'" "${WORK}/pkg/DEBIAN/postinst" >/dev/null || fail "missing rootless install prefix"
    grep -Fx 'Depends: ellekit, firmware (>= 15.0)' "${WORK}/pkg/DEBIAN/control" >/dev/null || fail "invalid rootless dependencies"
    [[ ! -e "${WORK}/pkg/Library" && ! -e "${WORK}/pkg/usr" && ! -e "${WORK}/pkg/var/mobile" ]] || \
      fail "rootless package contains unprefixed payload"
    ;;
  *) fail "unsupported package architecture: $ARCHITECTURE" ;;
esac
[[ -s "${WORK}/pkg/${CONTROL_CLIENT}" ]] || \
  fail "public .deb is missing the non-empty control client: ${CONTROL_CLIENT}"
if [[ -z "$PREFIX" ]]; then
  grep -Fx 'WEB_CLIENT=/var/mobile/rctl/index.html' "${WORK}/pkg/DEBIAN/postinst" >/dev/null || \
    fail "postinst does not validate the required control client"
else
  grep -Fx 'WEB_CLIENT=$RCTL_PREFIX/usr/local/share/rctl/web/index.html' "${WORK}/pkg/DEBIAN/postinst" >/dev/null || \
    fail "postinst does not validate the rootless control client"
fi
grep -F '[ ! -s "$WEB_CLIENT" ]' "${WORK}/pkg/DEBIAN/postinst" >/dev/null || \
  fail "postinst control-client validation does not reject empty files"

RELAY_PLIST="var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist"
if [[ -e "${WORK}/pkg/${RELAY_PLIST}" ]]; then
  fail "public .deb contains relay config plist: ${RELAY_PLIST}"
fi
if [[ -e "${WORK}/pkg/${PREFIX}${RELAY_PLIST}" ]]; then
  fail "public .deb contains prefixed relay configuration"
fi

if find "${WORK}/pkg/var/mobile/Library/Preferences" -name 'com.greatlove.rctl.relay.plist' -print -quit 2>/dev/null | grep -q .; then
  fail "public .deb contains relay preference plist"
fi

APP_PAYLOAD="${PREFIX}Library/MobileSubstrate/DynamicLibraries"
for path in \
  "${APP_PAYLOAD}/rctlapp.dylib" \
  "${APP_PAYLOAD}/rctlapp.plist" \
  "${APP_PAYLOAD}/rctlappmedia.dylib"; do
  [[ -f "${WORK}/pkg/${path}" ]] || fail "public .deb is missing app payload: ${path}"
done
[[ ! -e "${WORK}/pkg/${APP_PAYLOAD}/rctlappmedia.plist" ]] || \
  fail "rctlappmedia must be loaded by rctlapp, not injected by MobileSubstrate"
[[ ! -e "${WORK}/pkg/${PREFIX}usr/local/lib/rctl/app/rctlappmedia.dylib" ]] || \
  fail "obsolete app media payload path is present"
grep -q '/Library/MobileSubstrate/DynamicLibraries/rctlappmedia.dylib' \
  "${WORK}/pkg/DEBIAN/postinst" || fail "postinst does not sign rctlappmedia"
strings "${WORK}/pkg/${APP_PAYLOAD}/rctlapp.dylib" | \
  grep -F 'com.greatlove.rctl.vmic.active' >/dev/null || \
  fail "rctlapp has no lazy virtual-mic activation hook"
nm -gU "${WORK}/pkg/${APP_PAYLOAD}/rctlappmedia.dylib" | \
  grep -F '_rctl_virtual_mic_activate' >/dev/null || \
  fail "rctlappmedia has no virtual-mic activation entry point"
if strings "${WORK}/pkg/${APP_PAYLOAD}/rctlappmedia.dylib" | grep -F 'MSHookFunction' >/dev/null; then
  fail "rctlappmedia must not install Substrate hooks from the manually loaded image"
fi
strings "${WORK}/pkg/${PREFIX}usr/local/bin/rctld" | \
  grep -F 'jetsam hard limit configured:' >/dev/null || \
  fail "rctld binary has no runtime jetsam limit configuration"
if nm -u "${WORK}/pkg/${PREFIX}usr/local/bin/rctld" | grep -Eq '(^|[[:space:]])_sendfile$'; then
  fail "rctld imports sendfile(), which terminates with SIGSYS on iOS"
fi
UPDATE_BINARY="${PREFIX}usr/local/libexec/rctl-updater"
UPDATE_PUBLIC_KEY="${PREFIX}usr/local/share/rctl/update-public-key.pem"
[[ -x "${WORK}/pkg/${UPDATE_BINARY}" ]] || fail "public .deb is missing executable updater"
[[ -f "${WORK}/pkg/${UPDATE_PUBLIC_KEY}" ]] || fail "public .deb is missing update public key"
grep -qx -- '-----BEGIN PUBLIC KEY-----' "${WORK}/pkg/${UPDATE_PUBLIC_KEY}" || \
  fail "update key is not a PEM public key"
if grep -q -- 'PRIVATE KEY' "${WORK}/pkg/${UPDATE_PUBLIC_KEY}"; then
  fail "update key payload contains private key material"
fi
strings "${WORK}/pkg/${PREFIX}usr/local/bin/rctld" | \
  grep -F '/v1/media_delete_token' >/dev/null || \
  fail "rctld has no confirmed media-delete endpoint"
strings "${WORK}/pkg/${APP_PAYLOAD}/rctlsbcap.dylib" | \
  grep -F 'PHPhotoLibrary' >/dev/null || \
  fail "SpringBoard payload has no PhotoKit media-delete owner"

check_git_hygiene

say "release check passed: ${DEB}"

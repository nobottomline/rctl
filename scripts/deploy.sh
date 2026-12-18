#!/usr/bin/env bash
# Safe deploy: build the .deb, then REMOVE + FRESH INSTALL on the device.
#
# Why not `make package install`? Upgrading the dylib in place over a running
# SpringBoard leaves a stale code-signing state — the kernel keeps the old file's
# page hashes, so the freshly re-signed __TEXT comes up non-executable and
# SpringBoard SIGBUS-crashes at load (and can crash-loop into Substitute safe
# mode). A clean `dpkg -r` (respring with no tweak) before `dpkg -i` avoids it.
#
# Installs under a watchdog: if SpringBoard crashes after install, the dylib is
# moved aside and SpringBoard resprung immediately, so one bad build can't loop
# the device into safe mode.
#
# Usage: scripts/deploy.sh                         (USB tunnel: iproxy 2222:22 8080:8080)
#        RCTL_SSH=<device-alias> scripts/deploy.sh (over Wi-Fi)
#        RCTL_DEB=personalized/...+relay.deb scripts/deploy.sh
set -euo pipefail

THEOS="${THEOS:-$HOME/theos}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOST="${RCTL_SSH:-rctl-device}"        # ~/.ssh/config alias

if [[ "${THEOS_PACKAGE_SCHEME:-}" == "rootless" ]]; then
  echo "[deploy] use scripts/build-rootless.sh and the documented manual test install" >&2
  exit 1
fi

if [[ -n "${RCTL_DEB:-}" ]]; then
  DEB="$RCTL_DEB"
  case "$DEB" in
    /*) ;;
    *) DEB="$ROOT/$DEB" ;;
  esac
  [[ -f "$DEB" ]] || { echo "[deploy] RCTL_DEB not found: $DEB" >&2; exit 1; }
else
  [[ -f "$THEOS/makefiles/common.mk" ]] || {
    echo "[deploy] Theos not found at $THEOS; set THEOS to your Theos installation" >&2
    exit 1
  }
  make -C "$ROOT" THEOS="$THEOS" package
  # sed -n 1p (not head -1) drains ls fully -- head closes the pipe early and,
  # once packages/ holds many .debs, that SIGPIPEs ls and pipefail aborts the deploy.
  # shellcheck disable=SC2012 # Theos names packages; newest-by-mtime is the point
  DEB="$(ls -t "$ROOT"/packages/*.deb | sed -n '1p')"
fi
if [[ "$(dpkg-deb -f "$DEB" Architecture)" != "iphoneos-arm" ]]; then
  echo "[deploy] rootless recovery deployment is not qualified; use the documented manual test install" >&2
  exit 1
fi
if [[ "$(ssh "$HOST" 'dpkg --print-architecture')" != "iphoneos-arm" ]]; then
  echo "[deploy] target is not rootful; refusing to remove or replace its packages" >&2
  exit 1
fi
echo "[deploy] $DEB -> $HOST"
scp -q "$DEB" "$HOST:/tmp/rctl.deb"

ssh "$HOST" 'bash -s' <<'REMOTE'
set -e
PKG=com.greatlove.rctl
CRDIR=/var/mobile/Library/Logs/CrashReporter
DYLIB=/Library/MobileSubstrate/DynamicLibraries/rctlsbcap.dylib
RELAY_PREF=/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist
RELAY_PREF_BACKUP=/tmp/com.greatlove.rctl.relay.plist.rctl-preserve

probe_sb_ipc() {
  command -v curl >/dev/null 2>&1 &&
    curl -fsS --max-time 3 http://127.0.0.1:8080/v1/deviceinfo >/dev/null 2>&1
}

connection_count() {
  local count
  count=$(grep -c "SB connected" /tmp/rctld.log 2>/dev/null || true)
  # grep emits nothing when the log does not exist yet.
  printf '%s\n' "${count:-0}"
}

# 1) Remove any existing install (clean respring clears the codesign cache).
# Foundation may rewrite this plist in binary form after enrollment. Do not
# inspect it with grep: binary plists can contain a valid DeviceSecret without a
# searchable plaintext key. Preserve every non-empty dedicated relay config.
if [ -s "$RELAY_PREF" ]; then
  cp "$RELAY_PREF" "$RELAY_PREF_BACKUP" 2>/dev/null || true
  chmod 0600 "$RELAY_PREF_BACKUP" 2>/dev/null || true
fi
if dpkg -l | grep -q "$PKG"; then dpkg -r "$PKG" >/dev/null 2>&1 || true; sleep 8; fi

# 2) Fresh install, watched.
BEFORE=$(ls "$CRDIR" 2>/dev/null | grep -c SpringBoard || true)
CONN0=$(connection_count)
INSTALL_LOG=$(mktemp /tmp/rctl-install.XXXXXX)
chmod 0600 "$INSTALL_LOG"
if dpkg -i /tmp/rctl.deb >"$INSTALL_LOG" 2>&1; then
  grep -iE "Setting up|error" "$INSTALL_LOG" || true
  rm -f "$INSTALL_LOG"
else
  grep -iE "Setting up|error" "$INSTALL_LOG" || true
  rm -f "$INSTALL_LOG"
  echo "DEPLOY=FAILED — package installation failed; IPC is not acceptance of an old install"
  exit 1
fi
if [ -s "$RELAY_PREF_BACKUP" ]; then
  # A personalized package may intentionally install a replacement config. It
  # wins when non-empty; a public package installs none, so restore the backup.
  if [ ! -s "$RELAY_PREF" ]; then
    cp "$RELAY_PREF_BACKUP" "$RELAY_PREF" 2>/dev/null || true
    chown mobile:mobile "$RELAY_PREF" 2>/dev/null || chown mobile:501 "$RELAY_PREF" 2>/dev/null || true
    chmod 0600 "$RELAY_PREF" 2>/dev/null || true
    launchctl unload /Library/LaunchDaemons/com.greatlove.rctld.plist 2>/dev/null || true
    launchctl load /Library/LaunchDaemons/com.greatlove.rctld.plist 2>/dev/null || true
  fi
fi

i=0
while [ "$i" -lt 30 ]; do
  i=$((i+1)); sleep 1
  NOW=$(ls "$CRDIR" 2>/dev/null | grep -c SpringBoard || true)
  CONN=$(connection_count)
  if [ "$NOW" -gt "$BEFORE" ]; then
    # SpringBoard left a fresh crash report: a tweak crash. Disable the dylib and
    # respring so the device comes up clean instead of crash-looping.
    mv "$DYLIB" /tmp/rctlsbcap.crashed.dylib 2>/dev/null || true
    killall -9 SpringBoard 2>/dev/null || true
    echo "DEPLOY=CRASHED — rolled back at ${i}s (dylib disabled)"; exit 1
  fi
  if [ "$CONN" -gt "$CONN0" ] && probe_sb_ipc; then
    echo "DEPLOY=OK — SpringBoard IPC verified at ${i}s"; exit 0
  fi
done
# A connect log line or live processes are insufficient: a broken Substitute
# payload can leave both processes alive while the command IPC is unavailable.
if ps -ax | grep -q "[S]pringBoard.app/SpringBoard" &&
   ps -ax | grep -q "[r]ctld" && probe_sb_ipc; then
  echo "DEPLOY=OK — SpringBoard IPC verified after ${i}s"; exit 0
fi
# A render/media wedge (e.g. the daemon thrashing mediaserverd) shows NO crash
# report and a respring can't clear it -- only a userspace reboot can, and that
# kills this SSH session, so leave it to the operator rather than execute blind.
echo "DEPLOY=SUSPECT — SpringBoard IPC not verified after ${i}s."
echo "  If the screen is black/stuck, recover WITHOUT losing the jailbreak:"
echo "    ssh $HOST 'launchctl reboot userspace'"
exit 2
REMOTE

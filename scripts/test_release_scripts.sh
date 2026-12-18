#!/usr/bin/env bash
# Offline tests for the release and relay deploy scripts.
#
# release.sh runs against a temporary Git repository. deploy-relay.sh runs
# against fake gh/ssh/sudo/systemctl/curl commands and a temporary directory
# standing in for the host's root filesystem. Nothing here touches GitHub,
# a VPS, or this checkout's Git state.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELEASE="$ROOT/scripts/release.sh"
DEPLOY="$ROOT/scripts/deploy-relay.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/rctl-release-tests.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; [[ -z "${2:-}" ]] || printf '%s\n' "$2" | sed 's/^/     /'; }

# expect NAME STATUS PATTERN -- COMMAND...: exit status and combined output.
expect() {
  local name="$1" want="$2" pattern="$3" out status
  shift 4
  set +e
  out="$("$@" 2>&1)"
  status=$?
  set -e
  if [[ "$status" != "$want" ]]; then
    bad "$name (exit $status, want $want)" "$out"
  elif [[ -n "$pattern" ]] && ! printf '%s\n' "$out" | grep -qE -- "$pattern"; then
    bad "$name (output lacks /$pattern/)" "$out"
  else
    ok "$name"
  fi
}

# --- Static checks -----------------------------------------------------------

scripts=(
  "$ROOT/scripts/release.sh"
  "$ROOT/scripts/deploy-relay.sh"
  "$ROOT/scripts/deploy.sh"
  "$ROOT/scripts/release_check.sh"
  "$ROOT/scripts/test_release_scripts.sh"
)
for script in "${scripts[@]}"; do
  expect "bash -n ${script##*/}" 0 "" -- bash -n "$script"
done
awk "/^  cat <<'REMOTE'\$/ {inside=1; next} /^REMOTE\$/ {inside=0} inside" "$DEPLOY" >"$TMP/remote.sh"
expect "bash -n deploy-relay.sh remote script" 0 "" -- bash -n "$TMP/remote.sh"
if command -v shellcheck >/dev/null 2>&1; then
  for script in "${scripts[@]}"; do
    case "$script" in
      */release_check.sh) level=warning ;; # pre-existing info-level notes
      *) level=style ;;
    esac
    expect "shellcheck ${script##*/}" 0 "" -- shellcheck -S "$level" "$script"
  done
  expect "shellcheck deploy-relay.sh remote script" 0 "" -- shellcheck -s bash "$TMP/remote.sh"
else
  printf 'skip shellcheck (not installed)\n'
fi

# --- release.sh --------------------------------------------------------------

expect "release.sh --help" 0 "prune-candidates" -- "$RELEASE" --help
expect "release.sh without command" 2 "usage" -- "$RELEASE"
expect "release.sh unknown command" 2 "unknown command" -- "$RELEASE" nope
expect "preflight rejects v-prefixed version" 1 "invalid version" -- "$RELEASE" preflight v1.2.3
expect "prepare rejects partial version" 1 "invalid version" -- "$RELEASE" prepare 1.2
expect "cut rejects malformed rollback list" 1 "invalid tag" -- \
  "$RELEASE" cut 1.2.3 --rollback-tags v1.2.0,1.1.0
expect "verify rejects malformed tag" 1 "invalid tag" -- "$RELEASE" verify 1.2.3
expect "publish requires a report" 1 "--report FILE is required" -- "$RELEASE" publish v1.2.3
expect "prune-candidates validates --keep" 1 "non-negative" -- "$RELEASE" prune-candidates --keep x

repo="$TMP/repo"
mkdir -p "$repo/scripts"
cp "$ROOT/scripts/release.sh" "$ROOT/scripts/release_check.sh" "$repo/scripts/"
(
  cd "$repo"
  git init -q -b main
  git config user.name "Test Maintainer"
  git config user.email "maintainer@example.invalid"
  git config commit.gpgsign false
  git config tag.gpgsign false
  printf 'Package: com.example.test\nVersion: 1.2.3\nArchitecture: iphoneos-arm\n' >control
  cat >CHANGELOG.md <<'EOF'
# Changelog

## Unreleased

### Fixed

- A visible fix.

## 1.2.3

- Older entry.
EOF
  git add -A
  git commit -q -m "chore: initial"
)

in_repo() { (cd "$repo" && "$@"); }

expect "preflight fails before prepare" 1 "control Version is '1.2.3', expected 1.2.4" -- \
  in_repo scripts/release.sh preflight 1.2.4 --offline
expect "prepare refuses an older version" 1 "not newer than 1.2.3" -- \
  in_repo scripts/release.sh prepare 1.2.2
expect "prepare refuses an existing version" 1 "not newer" -- \
  in_repo scripts/release.sh prepare 1.2.3
printf 'scratch\n' >"$repo/scratch.txt"
expect "prepare refuses a dirty tree" 1 "not clean" -- in_repo scripts/release.sh prepare 1.2.4
rm "$repo/scratch.txt"

expect "prepare 1.2.4" 0 "prepare 1.2.4" -- in_repo scripts/release.sh prepare 1.2.4
if [[ "$(git -C "$repo" log -1 --format=%s)" == "chore(release): prepare 1.2.4" ]]; then
  ok "prepare commit subject"
else
  bad "prepare commit subject" "$(git -C "$repo" log -1 --format=%B)"
fi
if git -C "$repo" log -1 --format=%B | grep -qi 'co-authored-by'; then
  bad "prepare commit has no trailers"
else
  ok "prepare commit has no trailers"
fi
if [[ "$(sed -n 's/^Version: //p' "$repo/control")" == 1.2.4 ]]; then
  ok "prepare bumps control"
else
  bad "prepare bumps control" "$(cat "$repo/control")"
fi
expected_changelog='# Changelog

## Unreleased

## 1.2.4

### Fixed

- A visible fix.

## 1.2.3

- Older entry.'
if [[ "$(cat "$repo/CHANGELOG.md")" == "$expected_changelog" ]]; then
  ok "prepare promotes Unreleased"
else
  bad "prepare promotes Unreleased" "$(cat "$repo/CHANGELOG.md")"
fi
if [[ -z "$(git -C "$repo" status --porcelain)" ]]; then
  ok "prepare leaves a clean tree"
else
  bad "prepare leaves a clean tree" "$(git -C "$repo" status --short)"
fi

expect "prepare refuses an empty Unreleased" 1 "Unreleased' section is empty" -- \
  in_repo scripts/release.sh prepare 1.2.5
expect "preflight passes after prepare" 0 "preflight passed for v1.2.4" -- \
  in_repo scripts/release.sh preflight 1.2.4 --offline

git -C "$repo" tag -a v1.2.4 -m "test tag"
expect "preflight rejects an existing tag" 1 "already exists locally" -- \
  in_repo scripts/release.sh preflight 1.2.4 --offline
git -C "$repo" tag -d v1.2.4 >/dev/null

mkdir -p "$repo/personalized"
printf 'x\n' >"$repo/personalized/device.deb"
git -C "$repo" add -f personalized/device.deb
expect "preflight rejects staged personalized packages" 1 "secret hygiene check failed" -- \
  in_repo scripts/release.sh preflight 1.2.4 --offline
git -C "$repo" rm -q --cached personalized/device.deb
rm -rf "$repo/personalized"

# --- deploy-relay.sh: arguments ----------------------------------------------

no_ssh() { env -u RCTL_RELAY_SSH "$DEPLOY" "$@"; }
expect "deploy-relay.sh --help" 0 "--candidate TAG" -- "$DEPLOY" --help
expect "deploy-relay.sh without arguments" 2 "usage" -- no_ssh
expect "deploy-relay.sh requires RCTL_RELAY_SSH" 1 "set RCTL_RELAY_SSH or pass --ssh" -- \
  no_ssh --candidate relay-candidate-0123456789ab
expect "deploy-relay.sh requires a mode" 1 "choose one of" -- no_ssh --ssh relay-host
expect "deploy-relay.sh rejects two modes" 1 "exactly one" -- \
  no_ssh --ssh relay-host --local-build --candidate relay-candidate-0123456789ab
expect "deploy-relay.sh validates the candidate tag" 1 "relay-candidate-<12 hex>" -- \
  no_ssh --ssh relay-host --candidate v1.2.3
expect "deploy-relay.sh validates the backup name" 1 "backups/<YYYYMMDDTHHMMSSZ>" -- \
  no_ssh --ssh relay-host --rollback '../../etc'
expect "deploy-relay.sh rejects option-like SSH hosts" 1 "invalid SSH destination" -- \
  no_ssh --ssh -oProxyCommand=x --rollback 20260101T000000Z
expect "deploy-relay.sh rejects --version outside local builds" 1 "apply only to --local-build" -- \
  no_ssh --ssh relay-host --candidate relay-candidate-0123456789ab --version 1.2.3
expect "deploy-relay.sh validates --version" 1 "invalid --version" -- \
  no_ssh --ssh relay-host --local-build --version 'x;y'
expect "deploy-relay.sh validates --keep" 1 "positive integer" -- \
  no_ssh --ssh relay-host --rollback 20260101T000000Z --keep 0

# --- deploy-relay.sh: fake host ----------------------------------------------

bin="$TMP/bin"
host="$TMP/host"
fixtures="$TMP/fixtures"
mkdir -p "$bin" "$fixtures"
sha="0123456789abcdef0123456789abcdef01234567"
tag="relay-candidate-${sha:0:12}"

make_relay() {
  # make_relay PATH VERSION: an x86-64 ELF header followed by the version.
  printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\076\000' >"$1"
  printf '\nrelay-version=%s\n' "$2" >>"$1"
}

make_candidate() {
  # make_candidate VERSION: fixture release assets for the fake gh.
  rm -rf "${fixtures:?}"/*
  make_relay "$fixtures/rctl-relay_linux_amd64" "$1"
  printf '<!doctype html><title>control</title>\n' >"$fixtures/control.html"
  printf '%s\n' "$sha" >"$fixtures/SOURCE_COMMIT"
  (cd "$fixtures" && shasum -a 256 SOURCE_COMMIT control.html rctl-relay_linux_amd64 >SHA256SUMS)
  printf 'Relay candidate %s\n' "$1" >"$fixtures/NAME"
}

reset_host() {
  rm -rf "$host"
  mkdir -p "$host/usr/local/bin" "$host/etc/rctl-relay" "$host/opt/rctl-relay/web" \
    "$host/var/lib/rctl-relay" "$host/state"
  make_relay "$host/usr/local/bin/rctl-relay" 0.4.5-candidate.aaaaaaaaaaaa
  chmod 0755 "$host/usr/local/bin/rctl-relay"
  printf '<!doctype html><title>old</title>\n' >"$host/opt/rctl-relay/web/index.html"
  cat >"$host/etc/rctl-relay/relay.env" <<'EOF'
RCTL_RELAY_LISTEN=127.0.0.1:18080
RCTL_RELAY_PUBLIC_URL=https://relay.example.invalid
RCTL_RELAY_DB=/var/lib/rctl-relay/rctl-relay.db
RCTL_RELAY_WEB_DIR=/opt/rctl-relay/web
RCTL_RELAY_ADMIN_SECRET=test-only-not-a-secret
EOF
  if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$host/var/lib/rctl-relay/rctl-relay.db" \
      "CREATE TABLE marker (value TEXT); INSERT INTO marker VALUES ('database-v1');"
  else
    printf 'database-v1\n' >"$host/var/lib/rctl-relay/rctl-relay.db"
  fi
  touch "$host/state/unit"
  "$bin/systemctl" start rctl-relay.service
}

cat >"$bin/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\$1 \$2" in
  "release download")
    dir=""
    while ((\$#)); do [[ "\$1" == --dir ]] && dir="\$2"; shift; done
    mkdir -p "\$dir"
    cp "$fixtures/rctl-relay_linux_amd64" "$fixtures/control.html" \
      "$fixtures/SOURCE_COMMIT" "$fixtures/SHA256SUMS" "\$dir/"
    ;;
  "attestation verify") [[ ! -e "$fixtures/ATTESTATION_FAILS" ]] ;;
  "release view") cat "$fixtures/NAME" ;;
  *) echo "fake gh: unsupported: \$*" >&2; exit 1 ;;
esac
EOF

cat >"$bin/ssh" <<'EOF'
#!/usr/bin/env bash
# Fake ssh: drop options and the destination, run the command locally.
while (($#)); do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) break ;;
  esac
done
shift # destination
exec bash -c "$*"
EOF

cat >"$bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == -n ]] && shift
exec "$@"
EOF

cat >"$bin/sha256sum" <<'EOF'
#!/usr/bin/env bash
exec shasum -a 256 "$@"
EOF

cat >"$bin/systemctl" <<EOF
#!/usr/bin/env bash
# Fake systemd: "start" reads the installed binary's version into state.
state="$host/state"
bin="$host/usr/local/bin/rctl-relay"
[[ "\$1" == is-active && "\$2" == --quiet ]] && set -- is-active "\$3"
case "\$1" in
  cat) [[ -e "\$state/unit" ]] ;;
  is-active) [[ -e "\$state/active" ]] ;;
  stop) rm -f "\$state/active" ;;
  start)
    sed -n 's/^relay-version=//p' "\$bin" >"\$state/version"
    case "\$(cat "\$state/version")" in
      *startfail*) exit 1 ;;
    esac
    touch "\$state/active"
    ;;
  *) echo "fake systemctl: unsupported: \$*" >&2; exit 1 ;;
esac
EOF

cat >"$bin/curl" <<EOF
#!/usr/bin/env bash
# Fake relay: healthy unless the running binary's version contains "broken".
state="$host/state"
url="\${!#}"
[[ -e "\$state/active" ]] || exit 7
version="\$(cat "\$state/version")"
case "\$version" in *broken*) exit 22 ;; esac
case "\$url" in
  */healthz) printf '{"ok":true}\n' ;;
  */v1/capabilities) printf '{"component":"relay","relay":{"version":"%s"}}\n' "\$version" ;;
  *) exit 22 ;;
esac
EOF
chmod +x "$bin"/*

fake() {
  env PATH="$bin:$PATH" RCTL_RELAY_SSH=relay-host RCTL_RELAY_REMOTE_PREFIX="$host" \
    RCTL_REPO=example/rctl "$DEPLOY" "$@"
}

good="0.4.6-candidate.${sha:0:12}"

make_candidate "$good"
reset_host
expect "dry run verifies and leaves the host unchanged" 0 "dry run complete" -- \
  fake --candidate "$tag" --dry-run
if [[ ! -d "$host/opt/rctl-relay/backups" ]] && grep -q 0.4.5 "$host/state/version"; then
  ok "dry run made no backup or change"
else
  bad "dry run made no backup or change"
fi

expect "candidate deploy succeeds" 0 "DEPLOYED_VERSION=$good" -- fake --candidate "$tag" --yes
if [[ "$(cat "$host/state/version")" == "$good" ]]; then
  ok "host runs the candidate"
else
  bad "host runs the candidate" "$(cat "$host/state/version")"
fi
if grep -q '<title>control' "$host/opt/rctl-relay/web/index.html"; then
  ok "control client replaced"
else
  bad "control client replaced"
fi
backup="$(find "$host/opt/rctl-relay/backups" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
if [[ -f "$backup/rctl-relay" && -f "$backup/web/index.html" && -f "$backup/rctl-relay.db" &&
  "$(stat -c '%a' "$backup/relay.env" 2>/dev/null || stat -f '%Lp' "$backup/relay.env")" == 600 ]] &&
  grep -q '^version=0.4.5-candidate.aaaaaaaaaaaa$' "$backup/MANIFEST"; then
  ok "backup holds binary, web, database, and a 0600 env copy"
else
  bad "backup holds binary, web, database, and a 0600 env copy" "$(ls -lR "$backup" 2>&1)"
fi
if find "$host" -name '._*' | grep -q .; then bad "no AppleDouble files on the host"; else ok "no AppleDouble files on the host"; fi
if find /tmp -maxdepth 1 -name 'rctl-relay-deploy.*' -newer "$fixtures/NAME" 2>/dev/null | grep -q .; then
  bad "remote staging directory removed"
else
  ok "remote staging directory removed"
fi

make_candidate "0.4.6-broken.${sha:0:12}"
reset_host
expect "failed acceptance rolls back and exits non-zero" 1 "rolled back to 0.4.5-candidate.aaaaaaaaaaaa" -- \
  fake --candidate "$tag" --yes
if [[ "$(cat "$host/state/version")" == 0.4.5-candidate.aaaaaaaaaaaa ]]; then
  ok "previous relay restored"
else
  bad "previous relay restored" "$(cat "$host/state/version")"
fi
if grep -q '<title>old' "$host/opt/rctl-relay/web/index.html"; then
  ok "previous control client restored"
else
  bad "previous control client restored"
fi
if LC_ALL=C grep -aq 'database-v1' "$host/var/lib/rctl-relay/rctl-relay.db"; then
  ok "database restored"
else
  bad "database restored"
fi

make_candidate "0.4.6-startfail.${sha:0:12}"
reset_host
expect "systemctl start failure still rolls back" 1 "rolled back to 0.4.5-candidate.aaaaaaaaaaaa" -- \
  fake --candidate "$tag" --yes
if [[ "$(cat "$host/state/version")" == 0.4.5-candidate.aaaaaaaaaaaa ]]; then
  ok "previous relay restored after systemctl start failure"
else
  bad "previous relay restored after systemctl start failure" "$(cat "$host/state/version")"
fi

failbin="$TMP/failbin"
mkdir -p "$failbin"
printf '#!/usr/bin/env bash\necho "Error: disk I/O error" >&2\nexit 1\n' >"$failbin/sqlite3"
chmod +x "$failbin/sqlite3"
make_candidate "$good"
reset_host
expect "database backup failure stops before any change" 1 "sqlite3 database backup failed" -- \
  env PATH="$failbin:$bin:$PATH" RCTL_RELAY_SSH=relay-host RCTL_RELAY_REMOTE_PREFIX="$host" \
  RCTL_REPO=example/rctl "$DEPLOY" --candidate "$tag" --yes
if grep -q 0.4.5 "$host/state/version" && grep -q '<title>old' "$host/opt/rctl-relay/web/index.html"; then
  ok "backup failure left the relay running unchanged"
else
  bad "backup failure left the relay running unchanged"
fi
if [[ "$(find "$host/opt/rctl-relay/backups" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')" == 0 ]]; then
  ok "failed backup removed incomplete backup directory"
else
  bad "failed backup removed incomplete backup directory"
fi

if command -v sqlite3 >/dev/null 2>&1; then
  sqliterc_home="$TMP/sqliterc-home"
  mkdir -p "$sqliterc_home"
  printf '.headers on\n.mode column\n' >"$sqliterc_home/.sqliterc"
  make_candidate "$good"
  reset_host
  expect "deploy ignores formatted host .sqliterc during integrity check" 0 "DEPLOYED_VERSION=$good" -- \
    env HOME="$sqliterc_home" PATH="$bin:$PATH" RCTL_RELAY_SSH=relay-host RCTL_RELAY_REMOTE_PREFIX="$host" \
    RCTL_REPO=example/rctl "$DEPLOY" --candidate "$tag" --yes
fi

make_candidate "$good"
printf 'tampered\n' >>"$fixtures/control.html"
reset_host
expect "checksum mismatch stops before the host" 1 "checksum mismatch: control.html" -- \
  fake --candidate "$tag" --yes
if [[ ! -d "$host/opt/rctl-relay/backups" ]]; then
  ok "checksum failure left the host untouched"
else
  bad "checksum failure left the host untouched"
fi

make_candidate "$good"
touch "$fixtures/ATTESTATION_FAILS"
expect "provenance failure stops before the host" 1 "provenance verification failed" -- \
  fake --candidate "$tag" --yes
rm -f "$fixtures/ATTESTATION_FAILS"

make_candidate "0.4.6-candidate.ffffffffffff"
expect "candidate version must match its tag" 1 "unexpected candidate version" -- \
  fake --candidate "$tag" --yes

make_candidate "$good"
reset_host
mkdir -p "$host/var/lib/rctl/setup"
printf '{}\n' >"$host/var/lib/rctl/setup/ownership.json"
expect "wizard-managed hosts are refused" 1 "use rctl-setup upgrade" -- fake --candidate "$tag" --yes
if [[ ! -d "$host/opt/rctl-relay/backups" ]]; then
  ok "wizard-managed host left untouched"
else
  bad "wizard-managed host left untouched"
fi

reset_host
expect "deploy before rollback" 0 "DEPLOYED_VERSION=$good" -- fake --candidate "$tag" --yes
backup="$(find "$host/opt/rctl-relay/backups" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
sleep 1 # backups are named by the second
expect "explicit rollback restores a backup" 0 "DEPLOYED_VERSION=0.4.5-candidate.aaaaaaaaaaaa" -- \
  fake --rollback "/opt/rctl-relay/backups/${backup##*/}" --yes
if [[ "$(cat "$host/state/version")" == 0.4.5-candidate.aaaaaaaaaaaa ]]; then
  ok "rollback restored the relay"
else
  bad "rollback restored the relay"
fi
if [[ "$(find "$host/opt/rctl-relay/backups" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')" == 2 ]]; then
  ok "rollback kept a pre-rollback backup"
else
  bad "rollback kept a pre-rollback backup"
fi

reset_host
mkdir -p "$host/opt/rctl-relay/backups"
for stamp in 20260101T000001Z 20260101T000002Z 20260101T000003Z; do
  mkdir "$host/opt/rctl-relay/backups/$stamp"
done
expect "deploy with --keep 2" 0 "pruned backup" -- fake --candidate "$tag" --yes --keep 2
remaining="$(find "$host/opt/rctl-relay/backups" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
if [[ "$remaining" == 2 && -d "$host/opt/rctl-relay/backups/20260101T000003Z" ]]; then
  ok "pruning keeps the newest backups"
else
  bad "pruning keeps the newest backups" "$(ls "$host/opt/rctl-relay/backups")"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" == 0 ]]

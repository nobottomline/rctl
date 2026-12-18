#!/usr/bin/env bash
# Deploy a verified relay binary and control client to an unmanaged systemd host.
#
# The host must run rctl-relay.service from the manual layout in docs/RELAY.md.
# Wizard-managed hosts are refused: they upgrade through `rctl-setup upgrade`.
# Every change is preceded by a timestamped backup and followed by acceptance
# checks; any failure restores that backup and exits non-zero.
# See docs/RELEASING.md.
set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO="${RCTL_REPO:-nobottomline/rctl}"
SSH_HOST="${RCTL_RELAY_SSH:-}"
# Test-only: prefix for every remote path, used by scripts/test_release_scripts.sh
# with a fake ssh. Never set this for a real deployment.
REMOTE_PREFIX="${RCTL_RELAY_REMOTE_PREFIX:-}"
MODE=""
CANDIDATE=""
LOCAL_VERSION=""
ALLOW_DIRTY=0
ROLLBACK_DIR=""
DRY_RUN=0
YES=0
KEEP=5
WORK=""

usage() {
  cat <<'EOF'
usage: scripts/deploy-relay.sh MODE [OPTIONS]

Modes (exactly one):
  --candidate TAG          Deploy a relay-candidate-<sha12> draft after verifying
                           its checksums and build provenance.
  --local-build            Build from this checkout (clean, on origin/main).
      --version VER        Relay version to embed (default <control>-local.<sha12>).
      --allow-dirty        Permit uncommitted changes (version gets ".dirty").
  --rollback BACKUP        Restore /opt/rctl-relay/backups/<UTC> on the host.

Options:
  --ssh ALIAS              SSH destination (default: $RCTL_RELAY_SSH; required).
  --dry-run                Verify locally and run read-only host checks only.
  --keep N                 Backups to keep after a verified deploy (default 5).
  --yes                    Do not ask for confirmation.
  -h, --help               Show this help.

Environment:
  RCTL_RELAY_SSH           SSH destination, typically an ~/.ssh/config alias.
  RCTL_REPO                GitHub repository (default nobottomline/rctl).

The SSH user must be root or have passwordless sudo on the host.
EOF
}

say() { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die() {
  printf 'deploy-relay: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [[ -n "$WORK" ]]; then
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

set_mode() {
  [[ -z "$MODE" ]] || die "choose exactly one of --candidate, --local-build, --rollback"
  MODE="$1"
}

parse_args() {
  [[ $# -gt 0 ]] || { usage >&2; exit 2; }
  while (($#)); do
    case "$1" in
      --candidate)
        set_mode candidate
        CANDIDATE="${2:-}"
        shift
        ;;
      --local-build) set_mode local ;;
      --version)
        LOCAL_VERSION="${2:-}"
        shift
        ;;
      --allow-dirty) ALLOW_DIRTY=1 ;;
      --rollback)
        set_mode rollback
        ROLLBACK_DIR="${2:-}"
        shift
        ;;
      --ssh)
        SSH_HOST="${2:-}"
        shift
        ;;
      --dry-run) DRY_RUN=1 ;;
      --keep)
        KEEP="${2:-}"
        shift
        ;;
      --yes) YES=1 ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) die "unknown argument: $1 (see --help)" ;;
    esac
    shift
  done

  [[ -n "$MODE" ]] || die "choose one of --candidate, --local-build, --rollback"
  [[ -n "$SSH_HOST" ]] || die "set RCTL_RELAY_SSH or pass --ssh ALIAS"
  [[ "$SSH_HOST" =~ ^[A-Za-z0-9._@:-]+$ && "$SSH_HOST" != -* ]] ||
    die "invalid SSH destination"
  [[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || die "--keep must be a positive integer"

  if [[ "$MODE" != local ]]; then
    [[ -z "$LOCAL_VERSION" && "$ALLOW_DIRTY" == 0 ]] ||
      die "--version and --allow-dirty apply only to --local-build"
  fi
  case "$MODE" in
    candidate)
      [[ "$CANDIDATE" =~ ^relay-candidate-[0-9a-f]{12}$ ]] ||
        die "candidate tag must be relay-candidate-<12 hex>"
      ;;
    local)
      if [[ -n "$LOCAL_VERSION" ]]; then
        [[ "$LOCAL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.+~-][0-9A-Za-z.+~-]{1,48})?$ ]] ||
          die "invalid --version: $LOCAL_VERSION"
      fi
      ;;
    rollback)
      ROLLBACK_DIR="${ROLLBACK_DIR%/}"
      ROLLBACK_DIR="${ROLLBACK_DIR##*/}"
      [[ "$ROLLBACK_DIR" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] ||
        die "--rollback takes a backup under /opt/rctl-relay/backups/<YYYYMMDDTHHMMSSZ>"
      ;;
  esac
}

confirm() {
  [[ "$YES" == 1 ]] && return 0
  [[ -t 0 ]] || die "$1: refusing without a terminal; pass --yes to confirm"
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "$answer" == y || "$answer" == Y || "$answer" == yes ]] || die "cancelled"
}

# --- Local artifact preparation ---------------------------------------------

check_checksums() {
  # Every listed file must exist and match; nothing else may be listed.
  local dir="$1" expected_files="$2" hash name listed
  listed="$(awk '{print $2}' "$dir/SHA256SUMS" | sed 's/^\*//' | LC_ALL=C sort | tr '\n' ' ')"
  [[ "$listed" == "$expected_files" ]] ||
    die "SHA256SUMS lists unexpected files: $listed"
  while read -r hash name; do
    name="${name#\*}"
    [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || die "malformed SHA256SUMS entry for $name"
    [[ -f "$dir/$name" && ! -L "$dir/$name" ]] || die "missing artifact: $name"
    [[ "$(sha256_of "$dir/$name")" == "$hash" ]] || die "checksum mismatch: $name"
  done <"$dir/SHA256SUMS"
}

check_payload() {
  local dir="$1" version="$2" head
  [[ -s "$dir/rctl-relay_linux_amd64" ]] || die "relay binary is empty"
  [[ -s "$dir/control.html" ]] || die "control client is empty"
  # ELF64, little-endian, x86-64 (e_machine 0x3e).
  head="$(od -An -tx1 -N20 "$dir/rctl-relay_linux_amd64" | tr -d ' \n')"
  [[ "${head:0:12}" == 7f454c460201 && "${head:36:4}" == 3e00 ]] ||
    die "relay binary is not a Linux x86-64 ELF executable"
  LC_ALL=C grep -aqF "$version" "$dir/rctl-relay_linux_amd64" ||
    die "relay binary does not embed version $version"
  LC_ALL=C head -c 512 "$dir/control.html" | LC_ALL=C grep -aqi '<!doctype html' ||
    die "control client is not an HTML document"
  if find "$dir" -name '._*' | grep -q .; then
    die "AppleDouble files in the payload"
  fi
}

prepare_candidate() {
  require_cmd gh
  local sha12="${CANDIDATE#relay-candidate-}" source_sha name version
  say "downloading $CANDIDATE from $REPO"
  gh release download "$CANDIDATE" --repo "$REPO" --dir "$WORK/payload" \
    --pattern rctl-relay_linux_amd64 --pattern control.html \
    --pattern SOURCE_COMMIT --pattern SHA256SUMS >/dev/null ||
    die "cannot download $CANDIDATE"
  check_checksums "$WORK/payload" "SOURCE_COMMIT control.html rctl-relay_linux_amd64 "
  source_sha="$(tr -d '[:space:]' <"$WORK/payload/SOURCE_COMMIT")"
  [[ "$source_sha" =~ ^[0-9a-f]{40}$ ]] || die "SOURCE_COMMIT is not a commit SHA"
  [[ "${source_sha:0:12}" == "$sha12" ]] || die "SOURCE_COMMIT does not match $CANDIDATE"

  say "verifying build provenance"
  for name in rctl-relay_linux_amd64 control.html SOURCE_COMMIT SHA256SUMS; do
    gh attestation verify "$WORK/payload/$name" \
      --repo "$REPO" \
      --signer-workflow "$REPO/.github/workflows/relay-candidate.yml" \
      --source-ref refs/heads/main \
      --source-digest "$source_sha" \
      --deny-self-hosted-runners >/dev/null ||
      die "provenance verification failed for $name"
  done
  note "checksums and provenance verified for source ${source_sha:0:12}"

  version="$(gh release view "$CANDIDATE" --repo "$REPO" --json name --jq .name)" ||
    die "cannot read $CANDIDATE"
  version="${version#Relay candidate }"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[a-z]+\.$sha12$ ]] ||
    die "unexpected candidate version '$version'"
  EXPECTED_VERSION="$version"
}

prepare_local() {
  require_cmd git
  require_cmd go
  require_cmd npm
  local sha base dirty=""
  cd "$ROOT"
  if [[ -n "$(git status --porcelain)" ]]; then
    [[ "$ALLOW_DIRTY" == 1 ]] || die "working tree is not clean (use --allow-dirty to override)"
    dirty=".dirty"
  fi
  sha="$(git rev-parse HEAD)"
  git fetch -q origin main
  if ! git merge-base --is-ancestor "$sha" origin/main; then
    [[ "$ALLOW_DIRTY" == 1 ]] || die "HEAD ${sha:0:12} is not on origin/main"
    printf 'warning: HEAD %s is not on origin/main\n' "${sha:0:12}" >&2
  fi
  base="$(sed -n 's/^Version: //p' control)"
  EXPECTED_VERSION="${LOCAL_VERSION:-$base-local.${sha:0:12}$dirty}"

  say "building relay $EXPECTED_VERSION from ${sha:0:12}"
  (cd relay/web-admin && npm ci && npm run build)
  (cd web && npm ci && npm run build)
  (cd relay && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath \
    -ldflags="-s -w -X github.com/nobottomline/rctl/relay/internal/relay.Version=$EXPECTED_VERSION" \
    -o "$WORK/payload/rctl-relay_linux_amd64" ./cmd/rctl-relay)
  install -m 0644 web/dist/index.html "$WORK/payload/control.html"
  printf '%s\n' "$sha" >"$WORK/payload/SOURCE_COMMIT"
  (
    cd "$WORK/payload"
    for name in SOURCE_COMMIT control.html rctl-relay_linux_amd64; do
      printf '%s  %s\n' "$(sha256_of "$name")" "$name"
    done
  ) >"$WORK/SHA256SUMS"
  mv "$WORK/SHA256SUMS" "$WORK/payload/SHA256SUMS"
  check_checksums "$WORK/payload" "SOURCE_COMMIT control.html rctl-relay_linux_amd64 "
}

# --- Remote execution --------------------------------------------------------

remote_script() {
  cat <<'REMOTE'
set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true
P="${RCTL_P:-}"
UNIT=rctl-relay.service
BIN="$P/usr/local/bin/rctl-relay"
ENV_FILE="$P/etc/rctl-relay/relay.env"
BACKUPS="$P/opt/rctl-relay/backups"
MANIFEST="$P/var/lib/rctl/setup/ownership.json"
STAGE=""
BACKUP_DIR=""
TRIES=30
[[ -z "$P" ]] || TRIES=3

fail() { printf 'remote: %s\n' "$*" >&2; exit 1; }
log() { printf '    host: %s\n' "$*"; }

env_value() {
  local v
  v="$(sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1)"
  v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
  printf '%s' "$v"
}

own() {
  # own MODE OWNER PATH...; ownership is skipped in test mode.
  local mode="$1" owner="$2"
  shift 2
  chmod "$mode" "$@"
  [[ -n "$P" ]] || chown "$owner" "$@"
}

load_layout() {
  [[ -z "$P" && "$(id -u)" != 0 ]] && fail "needs root"
  [[ ! -e "$MANIFEST" ]] || fail "wizard-managed host (ownership manifest present); use rctl-setup upgrade"
  systemctl cat "$UNIT" >/dev/null 2>&1 || fail "$UNIT is not installed"
  [[ -x "$BIN" ]] || fail "missing $BIN"
  [[ -f "$ENV_FILE" ]] || fail "missing $ENV_FILE"
  WEB_DIR="$(env_value RCTL_RELAY_WEB_DIR)"
  WEB_DIR="$P${WEB_DIR:-/opt/rctl-relay/web}"
  DB="$(env_value RCTL_RELAY_DB)"
  [[ "$DB" == /* ]] || fail "RCTL_RELAY_DB must be an absolute path in $ENV_FILE"
  DB="$P$DB"
  [[ -d "$WEB_DIR" ]] || fail "missing web directory"
  local listen port
  listen="$(env_value RCTL_RELAY_LISTEN)"
  listen="${listen:-:8080}"
  port="${listen##*:}"
  [[ "$port" =~ ^[0-9]+$ ]] || fail "cannot parse RCTL_RELAY_LISTEN"
  case "$listen" in
    \[*\]:*) LOOPBACK="http://[::1]:$port" ;;
    *) LOOPBACK="http://127.0.0.1:$port" ;;
  esac
  PUBLIC="$(env_value RCTL_RELAY_PUBLIC_URL)"
  PUBLIC="${PUBLIC%/}"
}

relay_version() {
  local body
  body="$(curl -fsS --max-time 5 "$1/v1/capabilities" 2>/dev/null)" || return 1
  printf '%s' "$body" | grep -o '"relay":{"version":"[^"]*"' | sed 's/.*"version":"//; s/"$//'
}

healthy() {
  # healthy EXPECTED_VERSION: unit active, loopback and public checks pass.
  local want="$1" got
  systemctl is-active --quiet "$UNIT" || return 1
  curl -fsS --max-time 5 "$LOOPBACK/healthz" 2>/dev/null | grep -q '"ok":true' || return 1
  got="$(relay_version "$LOOPBACK")" || return 1
  [[ "$got" == "$want" ]] || return 1
  if [[ "$PUBLIC" == https://* ]]; then
    curl -fsS --max-time 10 "$PUBLIC/healthz" 2>/dev/null | grep -q '"ok":true' || return 1
    got="$(relay_version "$PUBLIC")" || return 1
    [[ "$got" == "$want" ]] || return 1
  fi
}

wait_healthy() {
  local want="$1"
  for _ in $(seq 1 "$TRIES"); do
    healthy "$want" && return 0
    sleep 1
  done
  return 1
}

file_meta() { stat -c '%a %u:%g' "$1" 2>/dev/null || stat -f '%Lp %u:%g' "$1"; }

backup() {
  # backup CURRENT_VERSION: sets BACKUP_DIR. Not called through $(...), so
  # every failure below stops the script before anything is replaced.
  local stamp dir mode_owner integrity
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  dir="$BACKUPS/$stamp"
  [[ ! -e "$dir" ]] || fail "backup $stamp already exists"
  mkdir -p "$BACKUPS" || fail "cannot create $BACKUPS"
  own 0700 root:root "$BACKUPS"
  mkdir -m 0700 "$dir" || fail "cannot create backup $stamp"
  cp -p "$BIN" "$dir/rctl-relay" || { rm -rf "$dir"; fail "cannot back up the binary"; }
  cp -pR "$WEB_DIR" "$dir/web" || { rm -rf "$dir"; fail "cannot back up the web client"; }
  install -m 0600 "$ENV_FILE" "$dir/relay.env" || { rm -rf "$dir"; fail "cannot back up relay.env"; }
  : >"$dir/MANIFEST"
  chmod 0600 "$dir/MANIFEST"
  if [[ -f "$DB" ]]; then
    mode_owner="$(file_meta "$DB")" || { rm -rf "$dir"; fail "cannot read database metadata"; }
    if command -v sqlite3 >/dev/null 2>&1; then
      sqlite3 -batch -init /dev/null "$DB" ".backup '$dir/rctl-relay.db'" || { rm -rf "$dir"; fail "sqlite3 database backup failed"; }
      [[ -s "$dir/rctl-relay.db" ]] || { rm -rf "$dir"; fail "sqlite3 database backup is empty"; }
      integrity="$(sqlite3 -batch -init /dev/null "$dir/rctl-relay.db" 'PRAGMA integrity_check;')" || {
        rm -rf "$dir"; fail "cannot check the database backup"
      }
      [[ "$integrity" == ok ]] || { rm -rf "$dir"; fail "database backup failed its integrity check"; }
      chmod 0600 "$dir/rctl-relay.db"
      echo "db_method=sqlite3" >>"$dir/MANIFEST"
    else
      echo "db_method=stopped-copy" >>"$dir/MANIFEST"
    fi
    echo "db_meta=$mode_owner" >>"$dir/MANIFEST"
  fi
  {
    echo "version=$1"
    echo "created=$stamp"
  } >>"$dir/MANIFEST"
  BACKUP_DIR="$dir"
}

copy_db_stopped() {
  # The service is stopped by the caller.
  local dir="$1"
  if grep -qx 'db_method=stopped-copy' "$dir/MANIFEST" 2>/dev/null; then
    cp -p "$DB" "$dir/rctl-relay.db" || return 1
    chmod 0600 "$dir/rctl-relay.db"
  fi
}

restore() {
  # restore BACKUP_DIR: put binary, web client and database back. Service stopped.
  local dir="$1" meta
  install -m 0755 "$dir/rctl-relay" "$BIN.rollback"
  own 0755 root:root "$BIN.rollback"
  mv -f "$BIN.rollback" "$BIN"
  rm -rf "$WEB_DIR.rollback"
  cp -pR "$dir/web" "$WEB_DIR.rollback"
  rm -rf "$WEB_DIR.old"
  mv "$WEB_DIR" "$WEB_DIR.old"
  mv "$WEB_DIR.rollback" "$WEB_DIR"
  rm -rf "$WEB_DIR.old"
  if [[ -f "$dir/rctl-relay.db" ]]; then
    meta="$(sed -n 's/^db_meta=//p' "$dir/MANIFEST")"
    rm -f "$DB-wal" "$DB-shm"
    cp "$dir/rctl-relay.db" "$DB.rollback"
    own "${meta%% *}" "${meta##* }" "$DB.rollback"
    mv -f "$DB.rollback" "$DB"
  fi
}

prune() {
  local keep="$1" old
  old="$(find "$BACKUPS" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*T[0-9]*Z' | sort -r | tail -n +"$((keep + 1))")"
  [[ -n "$old" ]] || return 0
  printf '%s\n' "$old" | while IFS= read -r d; do rm -rf "$d"; log "pruned backup ${d##*/}"; done
}

cmd_preflight() {
  load_layout
  local current
  current="$(relay_version "$LOOPBACK" || true)"
  echo "CURRENT_VERSION=${current:-unknown}"
  if systemctl is-active --quiet "$UNIT"; then echo "SERVICE=active"; else echo "SERVICE=inactive"; fi
  if command -v sqlite3 >/dev/null 2>&1; then echo "SQLITE3=yes"; else echo "SQLITE3=no"; fi
  if [[ "$PUBLIC" == https://* ]]; then echo "PUBLIC_CHECK=yes"; else echo "PUBLIC_CHECK=no"; fi
  echo "BACKUPS=$(find "$BACKUPS" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
  for tool in curl sha256sum stat install; do
    command -v "$tool" >/dev/null 2>&1 || fail "missing $tool on the host"
  done
}

cmd_apply() {
  local stage="$1" want="$2" bin_sha="$3" html_sha="$4" keep="$5"
  STAGE="$stage"
  trap 'rm -rf "$STAGE"' EXIT
  load_layout
  [[ -d "$stage" ]] || fail "missing staging directory"
  if find "$stage" -name '._*' | grep -q .; then fail "AppleDouble files in the staged payload"; fi
  [[ "$(find "$stage" -mindepth 1 | wc -l | tr -d ' ')" == 2 ]] || fail "unexpected staged files"
  [[ "$(sha256sum "$stage/rctl-relay_linux_amd64" | awk '{print $1}')" == "$bin_sha" ]] ||
    fail "staged binary checksum differs from the verified artifact"
  [[ "$(sha256sum "$stage/control.html" | awk '{print $1}')" == "$html_sha" ]] ||
    fail "staged control client checksum differs from the verified artifact"
  log "staged checksums match"

  local previous dir
  previous="$(relay_version "$LOOPBACK" || true)"
  previous="${previous:-unknown}"
  backup "$previous"
  dir="$BACKUP_DIR"
  log "backup ${dir##*/} (previous version $previous)"

  install -m 0755 "$stage/rctl-relay_linux_amd64" "$BIN.new"
  own 0755 root:root "$BIN.new"
  install -m 0644 "$stage/control.html" "$WEB_DIR/.index.html.new"
  own 0644 root:root "$WEB_DIR/.index.html.new"

  systemctl stop "$UNIT"
  if ! copy_db_stopped "$dir"; then
    systemctl start "$UNIT" || true
    rm -f "$BIN.new" "$WEB_DIR/.index.html.new"
    fail "database copy failed; nothing was replaced"
  fi
  mv -f "$BIN.new" "$BIN"
  mv -f "$WEB_DIR/.index.html.new" "$WEB_DIR/index.html"

  if systemctl start "$UNIT" && wait_healthy "$want"; then
    log "service active; loopback and public checks report $want"
    prune "$keep"
    echo "BACKUP=${dir#"$P"}"
    echo "DEPLOYED_VERSION=$want"
    return 0
  fi

  log "acceptance failed; restoring backup ${dir##*/}"
  systemctl stop "$UNIT" || true
  restore "$dir"
  systemctl start "$UNIT" || true
  if [[ "$previous" != unknown ]] && wait_healthy "$previous"; then
    log "rolled back to $previous"
  else
    log "restored files from ${dir##*/}, but the previous version did not pass acceptance"
  fi
  echo "BACKUP=${dir#"$P"}"
  fail "deployment of $want failed and was rolled back"
}

cmd_rollback() {
  local name="$1" dir want safety
  load_layout
  dir="$BACKUPS/$name"
  [[ -f "$dir/MANIFEST" && -f "$dir/rctl-relay" && -d "$dir/web" ]] || fail "backup $name is incomplete"
  want="$(sed -n 's/^version=//p' "$dir/MANIFEST")"
  local current
  current="$(relay_version "$LOOPBACK" || true)"
  backup "${current:-unknown}"
  safety="$BACKUP_DIR"
  [[ "$safety" != "$dir" ]] || fail "backup name collision; retry in a second"
  log "pre-rollback backup ${safety##*/}"
  systemctl stop "$UNIT"
  copy_db_stopped "$safety" || { systemctl start "$UNIT" || true; fail "database copy failed; nothing was restored"; }
  restore "$dir"
  if systemctl start "$UNIT" && [[ "$want" != unknown ]] && wait_healthy "$want"; then
    log "rolled back to $want"
    echo "BACKUP=${safety#"$P"}"
    echo "DEPLOYED_VERSION=$want"
    return 0
  fi
  echo "BACKUP=${safety#"$P"}"
  fail "restored $name, but acceptance for '$want' failed; ${safety##*/} holds the state before rollback"
}

cmd="$1"
shift
case "$cmd" in
  preflight) cmd_preflight ;;
  apply) cmd_apply "$@" ;;
  rollback) cmd_rollback "$@" ;;
  *) fail "unknown remote command" ;;
esac
REMOTE
}

remote() {
  # remote COMMAND [ARGS...]: run the embedded script on the host as root.
  # Arguments are validated by the caller and contain no shell metacharacters.
  local wrapper
  wrapper="if [ \"\$(id -u)\" = 0 ]; then exec env RCTL_P='$REMOTE_PREFIX' bash -s -- $*; else exec sudo -n env RCTL_P='$REMOTE_PREFIX' bash -s -- $*; fi"
  remote_script | ssh -o BatchMode=yes -- "$SSH_HOST" "$wrapper"
}

stage_payload() {
  # Copies the binary and control client into a private remote directory.
  local stage
  stage="$(ssh -o BatchMode=yes -- "$SSH_HOST" 'umask 077 && mktemp -d /tmp/rctl-relay-deploy.XXXXXX')" ||
    die "cannot create a staging directory on the host"
  [[ "$stage" =~ ^/tmp/rctl-relay-deploy\.[A-Za-z0-9]+$ ]] || die "unexpected staging path"
  COPYFILE_DISABLE=1 tar -C "$WORK/payload" -cf - rctl-relay_linux_amd64 control.html |
    ssh -o BatchMode=yes -- "$SSH_HOST" "tar -xf - -C '$stage'" ||
    die "transfer failed"
  printf '%s\n' "$stage"
}

main() {
  parse_args "$@"
  require_cmd ssh
  EXPECTED_VERSION=""

  if [[ "$MODE" != rollback ]]; then
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/rctl-deploy-relay.XXXXXX")"
    mkdir "$WORK/payload"
    if [[ "$MODE" == candidate ]]; then
      prepare_candidate
    else
      prepare_local
    fi
    check_payload "$WORK/payload" "$EXPECTED_VERSION"
    note "relay version $EXPECTED_VERSION"
    note "binary sha256 $(sha256_of "$WORK/payload/rctl-relay_linux_amd64")"
  fi

  say "read-only host checks on $SSH_HOST"
  local preflight
  preflight="$(remote preflight)" || die "host preflight failed"
  printf '%s\n' "$preflight" | sed 's/^/    /'

  if [[ "$DRY_RUN" == 1 ]]; then
    say "dry run complete; the host was not changed"
    return 0
  fi

  local result
  if [[ "$MODE" == rollback ]]; then
    confirm "Restore backup $ROLLBACK_DIR on $SSH_HOST?"
    result="$(remote rollback "$ROLLBACK_DIR")" || {
      printf '%s\n' "${result:-}"
      die "rollback failed"
    }
    printf '%s\n' "$result"
    say "rollback complete"
    return 0
  fi

  confirm "Deploy relay $EXPECTED_VERSION to $SSH_HOST?"
  local stage bin_sha html_sha
  bin_sha="$(sha256_of "$WORK/payload/rctl-relay_linux_amd64")"
  html_sha="$(sha256_of "$WORK/payload/control.html")"
  say "transferring payload"
  stage="$(stage_payload)"
  say "applying on the host"
  if ! result="$(remote apply "$stage" "$EXPECTED_VERSION" "$bin_sha" "$html_sha" "$KEEP")"; then
    printf '%s\n' "$result"
    if printf '%s\n' "$result" | grep -q '^BACKUP='; then
      die "deployment failed; the host was rolled back to its backup"
    fi
    die "deployment failed before replacing the service"
  fi
  printf '%s\n' "$result"
  say "relay $EXPECTED_VERSION deployed and verified"
}

main "$@"

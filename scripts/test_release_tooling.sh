#!/usr/bin/env bash
# Focused host tests for release artifact listing, assembly, and draft verification guards.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rctl-release-tooling-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  local expected=$1 actual=$2 msg=$3
  if [[ "$expected" != "$actual" ]]; then
    printf 'FAIL: %s\n  expected:\n%s\n  actual:\n%s\n' "$msg" "$expected" "$actual" >&2
    exit 1
  fi
}

assert_fails_with() {
  local expected_err=$1 msg=$2
  shift 2
  local stderr_file="$WORK/stderr.log"
  if "$@" >/dev/null 2>"$stderr_file"; then
    fail "expected failure ($msg): $*"
  fi
  if ! grep -Fq -- "$expected_err" "$stderr_file"; then
    printf 'FAIL: %s\n  expected stderr containing: %s\n  actual stderr:\n%s\n' \
      "$msg" "$expected_err" "$(cat "$stderr_file")" >&2
    exit 1
  fi
}

# 1. --list returns sorted canonical release set for a version
expected_full=$'install.sh\nrctl-host-stable.json\nrctl-relay_linux_amd64\nrctl-relay_linux_arm64\nrctl-setup_linux_amd64\nrctl-setup_linux_arm64\nrctl-update-rootless-stable.json\nrctl-update-stable.json\nrctl_0.4.6_iphoneos-arm.deb\nrctl_0.4.6_iphoneos-arm64.deb'
actual_full="$("$ROOT/scripts/assemble_release_set.sh" --list 0.4.6)"
assert_eq "$expected_full" "$actual_full" "assemble_release_set --list full set"

# 2. --list respects opt-out env vars (legacy rootful-only sets)
expected_min=$'install.sh\nrctl-relay_linux_amd64\nrctl-relay_linux_arm64\nrctl-setup_linux_amd64\nrctl-setup_linux_arm64\nrctl_0.4.6_iphoneos-arm.deb'
actual_min="$(RCTL_REQUIRE_HOST_CATALOG=0 RCTL_REQUIRE_UPDATE_CATALOG=0 RCTL_REQUIRE_ROOTLESS=0 \
  "$ROOT/scripts/assemble_release_set.sh" --list 0.4.6)"
assert_eq "$expected_min" "$actual_min" "assemble_release_set --list minimal set"

# 3. --list rejects malformed versions with exact errors
assert_fails_with "invalid release version: v0.4.6" "v-prefixed version in --list" \
  "$ROOT/scripts/assemble_release_set.sh" --list v0.4.6
assert_fails_with "invalid release version: 0.4.6-rc1" "prerelease suffix in --list" \
  "$ROOT/scripts/assemble_release_set.sh" --list 0.4.6-rc1
assert_fails_with "usage:" "missing version in --list" \
  "$ROOT/scripts/assemble_release_set.sh" --list

# 4. verify_release_draft.sh fail-closed argument guards (checked against exact error text)
valid_digest="sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
assert_fails_with "--tag is required" "missing required args" \
  "$ROOT/scripts/verify_release_draft.sh"
assert_fails_with "tag must be vMAJOR.MINOR.PATCH" "invalid tag" \
  "$ROOT/scripts/verify_release_draft.sh" --tag 0.4.6 --image-digest "$valid_digest"
assert_fails_with "invalid image digest" "invalid digest" \
  "$ROOT/scripts/verify_release_draft.sh" --tag v0.4.6 --image-digest sha256:short
assert_fails_with "invalid qualification report SHA-256" "invalid report sha" \
  "$ROOT/scripts/verify_release_draft.sh" --tag v0.4.6 --image-digest "$valid_digest" --report-sha256 nothex
assert_fails_with "invalid repository slug" "invalid repo slug" \
  "$ROOT/scripts/verify_release_draft.sh" --tag v0.4.6 --image-digest "$valid_digest" --repo "bad/repo/extra"
assert_fails_with "--skip-oci is forbidden in GitHub Actions" "--skip-oci forbidden in CI" \
  env GITHUB_ACTIONS=true "$ROOT/scripts/verify_release_draft.sh" --tag v0.4.6 --image-digest "$valid_digest" --skip-oci

# 5. Syntax checks
bash -n "$ROOT/scripts/assemble_release_set.sh"
bash -n "$ROOT/scripts/verify_release_draft.sh"

printf 'PASS: release tooling tests\n'

#!/usr/bin/env bash
# Release helper for the tag-bound GitHub release workflows.
#
# The workflows own building, signing, and publication. This script prepares
# the source, checks the gates an operator would otherwise check by hand, and
# dispatches the workflows with validated inputs. It never reads signing keys
# or secrets. See docs/RELEASING.md.
set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${RCTL_REPO:-nobottomline/rctl}"
CI_TIMEOUT="${RCTL_CI_TIMEOUT:-3600}"
YES=0
CLEANUP_PATHS=""

cleanup() {
  local path
  while IFS= read -r path; do
    if [[ -n "$path" ]]; then
      rm -rf "$path"
    fi
  done <<<"$CLEANUP_PATHS"
  return 0
}
trap cleanup EXIT

make_temp_dir() {
  local dir
  dir="$(mktemp -d "${TMPDIR:-/tmp}/rctl-release.XXXXXX")"
  CLEANUP_PATHS="$CLEANUP_PATHS
$dir"
  printf '%s\n' "$dir"
}

usage() {
  cat <<'EOF'
usage: scripts/release.sh COMMAND [ARGS]

Commands:
  preflight VERSION [--offline]
      Check the tree, control, CHANGELOG, tag availability, and secret hygiene.
  prepare VERSION
      Bump control, promote "## Unreleased" to "## VERSION", and commit
      "chore(release): prepare VERSION". Does not push.
  rollback-tags [--exclude TAG] [--include-prereleases]
      List verified published releases as rootful and rootless rollback tags.
  cut VERSION [--rollback-tags LIST] [--rootless-rollback-tags LIST] [--yes]
      Wait for green CI, push the annotated tag, and dispatch release-draft.yml.
  verify TAG [--report FILE] [--skip-oci]
      Verify the draft with scripts/verify_release_draft.sh.
  preview TAG [--yes]
      Publish the verified draft as an opt-in prerelease.
  publish TAG --report FILE [--yes]
      Verify and attach the qualification report, then publish as stable.
  status [TAG]
      Summarize tag, CI, workflow runs, and release state.
  candidate [SHA]
      Dispatch relay-candidate.yml for main HEAD or an exact commit on main.
  prune-candidates [--keep N] [--yes]
      List relay candidate drafts older than the newest N (default 3);
      delete them only with --yes.

VERSION is MAJOR.MINOR.PATCH without "v"; TAG is vMAJOR.MINOR.PATCH.

Environment:
  RCTL_REPO        GitHub repository (default nobottomline/rctl)
  RCTL_CI_TIMEOUT  seconds to wait for ci.yml (default 3600)
EOF
}

say() { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
  printf 'release: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

repo_root() {
  git rev-parse --show-toplevel 2>/dev/null || die "run inside the rctl repository"
}

validate_version() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
    die "invalid version '$1': expected MAJOR.MINOR.PATCH without a v prefix"
}

validate_tag() {
  [[ "$1" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
    die "invalid tag '$1': expected vMAJOR.MINOR.PATCH"
}

validate_tag_list() {
  local list="$1" item
  [[ -n "$list" ]] || return 0
  local IFS=','
  for item in $list; do
    validate_tag "$item"
  done
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# Return success when version $1 is strictly greater than $2.
version_gt() {
  local a1 a2 a3 b1 b2 b3
  IFS=. read -r a1 a2 a3 <<<"$1"
  IFS=. read -r b1 b2 b3 <<<"$2"
  ((a1 != b1)) && { ((a1 > b1)); return; }
  ((a2 != b2)) && { ((a2 > b2)); return; }
  ((a3 > b3))
}

control_version() {
  sed -n 's/^Version: //p' "$1/control"
}

require_clean_tree() {
  local root="$1"
  if [[ -n "$(git -C "$root" status --porcelain)" ]]; then
    git -C "$root" status --short >&2
    die "working tree is not clean"
  fi
}

confirm() {
  [[ "$YES" == 1 ]] && return 0
  [[ -t 0 ]] || die "$1: refusing without a terminal; pass --yes to confirm"
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "$answer" == y || "$answer" == Y || "$answer" == yes ]] || die "cancelled"
}

has_origin() {
  git -C "$1" remote get-url origin >/dev/null 2>&1
}

remote_tag_commit() {
  # Prints the commit a remote tag points to (peeled), or nothing if absent.
  local root="$1" tag="$2" out peeled
  out="$(git -C "$root" ls-remote --tags origin "refs/tags/$tag*")" ||
    die "cannot query origin for tag $tag"
  peeled="$(printf '%s\n' "$out" | awk -v want="refs/tags/$tag^{}" '$2 == want {print $1}')"
  if [[ -n "$peeled" ]]; then
    printf '%s\n' "$peeled"
  else
    printf '%s\n' "$out" | awk -v want="refs/tags/$tag" '$2 == want {print $1}'
  fi
}

release_json() {
  gh release view "$1" --repo "$REPO" --json "$2" --jq "$3"
}

draft_image_digest() {
  local tag="$1" body digest
  body="$(release_json "$tag" body .body)" || die "cannot read release notes for $tag"
  digest="$(printf '%s\n' "$body" | grep -F 'Relay candidate image:' |
    grep -oE 'sha256:[0-9a-f]{64}' | head -n 1 || true)"
  [[ -n "$digest" ]] || die "release notes for $tag have no 'Relay candidate image:' digest"
  printf '%s\n' "$digest"
}

require_draft() {
  local tag="$1"
  [[ "$(release_json "$tag" isDraft .isDraft)" == true ]] ||
    die "$tag is not a draft release"
}

ci_state() {
  # Prints "success", "pending", "failure", or "none" for ci.yml on a commit.
  local sha="$1" runs
  runs="$(gh run list --repo "$REPO" --workflow ci.yml --commit "$sha" --limit 20 \
    --json status,conclusion --jq '.[] | "\(.status) \(.conclusion)"')" ||
    die "cannot list ci.yml runs"
  if [[ -z "$runs" ]]; then
    echo none
  elif printf '%s\n' "$runs" | grep -q '^completed success$'; then
    echo success
  elif printf '%s\n' "$runs" | grep -qv '^completed '; then
    echo pending
  else
    echo failure
  fi
}

wait_for_ci() {
  local sha="$1" waited=0 state
  say "waiting for a successful ci.yml run on ${sha:0:12}"
  while :; do
    state="$(ci_state "$sha")"
    case "$state" in
      success)
        note "ci.yml passed"
        return 0
        ;;
      failure) die "ci.yml failed on $sha; fix it before releasing" ;;
    esac
    ((waited < CI_TIMEOUT)) || die "timed out waiting for ci.yml on $sha ($state)"
    sleep 30
    waited=$((waited + 30))
  done
}

dispatch_and_find_run() {
  # dispatch_and_find_run WORKFLOW REF [gh workflow run args...]
  # Finds the new run by ID rather than by time, so clock skew cannot pick an
  # older run.
  local workflow="$1" ref="$2" before id _
  shift 2
  before="$(gh run list --repo "$REPO" --workflow "$workflow" --limit 1 \
    --json databaseId --jq '.[0].databaseId // 0')" || die "cannot list $workflow runs"
  gh workflow run "$workflow" --repo "$REPO" --ref "$ref" "$@" >/dev/null ||
    die "cannot dispatch $workflow"
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    sleep 5
    id="$(gh run list --repo "$REPO" --workflow "$workflow" --event workflow_dispatch \
      --limit 20 --json databaseId,headBranch \
      --jq "[.[] | select(.headBranch == \"$ref\" and .databaseId > $before)] | sort_by(.databaseId) | last | .databaseId // empty")" || true
    if [[ -n "$id" ]]; then
      printf '%s\n' "$id"
      return 0
    fi
  done
  die "dispatched $workflow but could not find its run; check GitHub Actions"
}

run_url() {
  gh run view "$1" --repo "$REPO" --json url --jq .url
}

post_publish_verify() {
  local tag="$1" expect_prerelease="$2" work state name
  say "verifying the published release"
  state="$(release_json "$tag" isDraft,isPrerelease '"\(.isDraft) \(.isPrerelease)"')"
  [[ "$state" == "false $expect_prerelease" ]] ||
    die "$tag has unexpected state (isDraft isPrerelease): $state"
  gh release verify "$tag" --repo "$REPO" >/dev/null || die "gh release verify failed for $tag"
  work="$(make_temp_dir)"
  gh release download "$tag" --repo "$REPO" --dir "$work" >/dev/null
  for name in "$work"/*; do
    gh release verify-asset "$tag" "$name" --repo "$REPO" >/dev/null ||
      die "asset does not match the release attestation: ${name##*/}"
  done
  note "release attestation and $(find "$work" -type f | wc -l | tr -d ' ') assets verified"
}

discover_rollback_tags() {
  # Prints "ROOTFUL_LIST ROOTLESS_LIST" (comma-separated, "-" when empty).
  local exclude="$1" prereleases="$2" filter tags tag version assets rootful="" rootless=""
  if [[ "$prereleases" == 1 ]]; then
    filter='.[] | select(.isDraft | not) | .tagName'
  else
    filter='.[] | select((.isDraft | not) and (.isPrerelease | not)) | .tagName'
  fi
  tags="$(gh release list --repo "$REPO" --limit 100 \
    --json tagName,isDraft,isPrerelease --jq "$filter")" || die "cannot list releases"
  tags="$(printf '%s\n' "$tags" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' |
    sort -t. -k1.2,1nr -k2,2nr -k3,3nr || true)"
  for tag in $tags; do
    [[ "$tag" == "$exclude" ]] && continue
    version="${tag#v}"
    if ! gh release verify "$tag" --repo "$REPO" >/dev/null 2>&1; then
      warn "skipping $tag: gh release verify failed (not an immutable attested release)"
      continue
    fi
    assets="$(release_json "$tag" assets '.assets[].name')" || die "cannot read assets of $tag"
    if printf '%s\n' "$assets" | grep -qxF "rctl_${version}_iphoneos-arm.deb"; then
      rootful="${rootful:+$rootful,}$tag"
    fi
    if printf '%s\n' "$assets" | grep -qxF "rctl_${version}_iphoneos-arm64.deb"; then
      rootless="${rootless:+$rootless,}$tag"
    fi
  done
  printf '%s %s\n' "${rootful:--}" "${rootless:--}"
}

cmd_preflight() {
  local version="" offline=0 root tag local_commit remote lists
  while (($#)); do
    case "$1" in
      --offline) offline=1 ;;
      -*) die "preflight: unknown option $1" ;;
      *) [[ -z "$version" ]] || die "preflight: unexpected argument $1"; version="$1" ;;
    esac
    shift
  done
  [[ -n "$version" ]] || die "preflight: VERSION is required"
  validate_version "$version"
  root="$(repo_root)"
  tag="v$version"
  local failed=0

  say "preflight for $tag in $root"
  if [[ -n "$(git -C "$root" status --porcelain)" ]]; then
    warn "working tree is not clean"
    failed=1
  else
    note "working tree is clean"
  fi

  if [[ "$(control_version "$root")" == "$version" ]]; then
    note "control Version is $version"
  else
    warn "control Version is '$(control_version "$root")', expected $version"
    failed=1
  fi

  if grep -qxF "## $version" "$root/CHANGELOG.md"; then
    note "CHANGELOG.md has '## $version'"
  else
    warn "CHANGELOG.md has no '## $version' heading"
    failed=1
  fi

  local_commit="$(git -C "$root" rev-parse -q --verify "refs/tags/$tag^{commit}" || true)"
  if [[ -n "$local_commit" ]]; then
    warn "tag $tag already exists locally at ${local_commit:0:12}"
    failed=1
  else
    note "tag $tag does not exist locally"
  fi

  if [[ "$offline" == 1 ]]; then
    note "offline: skipped remote tag and rollback checks"
  elif has_origin "$root"; then
    remote="$(remote_tag_commit "$root" "$tag")"
    if [[ -n "$remote" ]]; then
      warn "tag $tag already exists on origin at ${remote:0:12}"
      failed=1
    else
      note "tag $tag does not exist on origin"
    fi
  else
    note "no origin remote: skipped remote tag check"
  fi

  if "$SCRIPT_DIR/release_check.sh" --git-only "$root" >/dev/null; then
    note "secret hygiene check passed"
  else
    warn "secret hygiene check failed; run scripts/release_check.sh --git-only"
    failed=1
  fi

  if [[ "$offline" == 0 ]]; then
    require_cmd gh
    lists="$(discover_rollback_tags "$tag" 0)"
    note "rollback tags (rootful):  ${lists%% *}"
    note "rollback tags (rootless): ${lists##* }"
  fi

  [[ "$failed" == 0 ]] || die "preflight failed for $tag"
  say "preflight passed for $tag"
}

cmd_prepare() {
  [[ $# -eq 1 ]] || die "prepare: expected VERSION"
  local version="$1" root current body tmp
  validate_version "$version"
  root="$(repo_root)"
  require_clean_tree "$root"
  git -C "$root" symbolic-ref -q HEAD >/dev/null || die "prepare: HEAD is detached"

  current="$(control_version "$root")"
  [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "control has an invalid Version: '$current'"
  version_gt "$version" "$current" || die "prepare: $version is not newer than $current"
  grep -qxF "## $version" "$root/CHANGELOG.md" && die "CHANGELOG.md already has '## $version'"
  grep -qxF "## Unreleased" "$root/CHANGELOG.md" || die "CHANGELOG.md has no '## Unreleased' heading"

  body="$(awk '/^## Unreleased$/ {inside=1; next} inside && /^## / {exit} inside && NF {print}' "$root/CHANGELOG.md")"
  [[ -n "$body" ]] || die "the '## Unreleased' section is empty; describe the release first"

  tmp="$(make_temp_dir)/edit"
  awk -v v="$version" '{ print } /^## Unreleased$/ && !done { print ""; print "## " v; done=1 }' \
    "$root/CHANGELOG.md" >"$tmp"
  cat "$tmp" >"$root/CHANGELOG.md"
  awk -v v="$version" '/^Version: / { print "Version: " v; next } { print }' "$root/control" >"$tmp"
  cat "$tmp" >"$root/control"

  [[ "$(control_version "$root")" == "$version" ]] || die "failed to update control"
  git -C "$root" add control CHANGELOG.md
  git -C "$root" commit -q -m "chore(release): prepare $version"
  say "committed chore(release): prepare $version ($(git -C "$root" rev-parse --short HEAD))"
  note "review the commit, push it to main, then run: scripts/release.sh cut $version"
}

cmd_rollback_tags() {
  local exclude="" prereleases=0 lists
  while (($#)); do
    case "$1" in
      --exclude) exclude="${2:-}"; validate_tag "$exclude"; shift ;;
      --include-prereleases) prereleases=1 ;;
      *) die "rollback-tags: unknown argument $1" ;;
    esac
    shift
  done
  require_cmd gh
  lists="$(discover_rollback_tags "$exclude" "$prereleases")"
  local rootful="${lists%% *}" rootless="${lists##* }"
  [[ "$rootful" == - ]] && rootful=""
  [[ "$rootless" == - ]] && rootless=""
  printf 'ROLLBACK_TAGS=%s\n' "$rootful"
  printf 'ROOTLESS_ROLLBACK_TAGS=%s\n' "$rootless"
}

cmd_cut() {
  local version="" rootful="" rootless="" rootful_set=0 rootless_set=0
  while (($#)); do
    case "$1" in
      --rollback-tags) rootful="${2:-}"; rootful_set=1; shift ;;
      --rootless-rollback-tags) rootless="${2:-}"; rootless_set=1; shift ;;
      --yes) YES=1 ;;
      -*) die "cut: unknown option $1" ;;
      *) [[ -z "$version" ]] || die "cut: unexpected argument $1"; version="$1" ;;
    esac
    shift
  done
  [[ -n "$version" ]] || die "cut: VERSION is required"
  validate_version "$version"
  validate_tag_list "$rootful"
  validate_tag_list "$rootless"
  require_cmd gh
  local root tag sha local_commit remote lists run
  root="$(repo_root)"
  tag="v$version"
  require_clean_tree "$root"

  say "fetching origin"
  git -C "$root" fetch -q origin main --tags
  sha="$(git -C "$root" rev-parse HEAD)"
  git -C "$root" merge-base --is-ancestor "$sha" origin/main ||
    die "HEAD ${sha:0:12} is not on origin/main; push the release commit first"
  [[ "$(control_version "$root")" == "$version" ]] ||
    die "control Version is not $version; run scripts/release.sh prepare $version"
  grep -qxF "## $version" "$root/CHANGELOG.md" || die "CHANGELOG.md has no '## $version'"

  wait_for_ci "$sha"

  local_commit="$(git -C "$root" rev-parse -q --verify "refs/tags/$tag^{commit}" || true)"
  remote="$(remote_tag_commit "$root" "$tag")"
  if [[ -n "$local_commit" && "$local_commit" != "$sha" ]]; then
    die "local tag $tag points to ${local_commit:0:12}, not HEAD ${sha:0:12}"
  fi
  if [[ -n "$remote" && "$remote" != "$sha" ]]; then
    die "origin tag $tag points to ${remote:0:12}, not HEAD ${sha:0:12}"
  fi

  if [[ "$rootful_set" == 0 || "$rootless_set" == 0 ]]; then
    say "discovering rollback tags"
    lists="$(discover_rollback_tags "$tag" 0)"
    [[ "$rootful_set" == 1 ]] || { rootful="${lists%% *}"; [[ "$rootful" == - ]] && rootful=""; }
    [[ "$rootless_set" == 1 ]] || { rootless="${lists##* }"; [[ "$rootless" == - ]] && rootless=""; }
  fi
  [[ -n "$rootful" ]] || die "no rootful rollback tags; pass --rollback-tags"
  [[ -n "$rootless" ]] || die "no rootless rollback tags; pass --rootless-rollback-tags"

  say "release plan"
  note "tag:                    $tag -> ${sha:0:12}"
  note "rollback_tags:          $rootful"
  note "rootless_rollback_tags: $rootless"
  note "repository:             $REPO"
  confirm "Push $tag and dispatch release-draft.yml?"

  if [[ -z "$local_commit" ]]; then
    git -C "$root" tag -a "$tag" -m "rctl $version" "$sha"
    note "created annotated tag $tag"
  fi
  if [[ -z "$remote" ]]; then
    git -C "$root" push -q origin "refs/tags/$tag"
    note "pushed $tag"
  fi

  run="$(dispatch_and_find_run release-draft.yml "$tag" \
    -f tag="$tag" -f rollback_tags="$rootful" -f rootless_rollback_tags="$rootless")"
  say "release-draft.yml dispatched: $(run_url "$run")"
  note "the catalog jobs wait for approval of the protected release-signing environment"
  note "after the draft is created, run: scripts/release.sh verify $tag"
}

cmd_verify() {
  local tag="" report="" skip_oci=0
  while (($#)); do
    case "$1" in
      --report) report="${2:-}"; shift ;;
      --skip-oci) skip_oci=1 ;;
      -*) die "verify: unknown option $1" ;;
      *) [[ -z "$tag" ]] || die "verify: unexpected argument $1"; tag="$1" ;;
    esac
    shift
  done
  [[ -n "$tag" ]] || die "verify: TAG is required"
  validate_tag "$tag"
  require_cmd gh
  local verifier="$SCRIPT_DIR/verify_release_draft.sh" digest out checksums version
  [[ -x "$verifier" ]] || die "missing $verifier"
  require_draft "$tag"
  digest="$(draft_image_digest "$tag")"
  version="${tag#v}"
  local args=(--tag "$tag" --image-digest "$digest" --repo "$REPO")
  if [[ -n "$report" ]]; then
    [[ -f "$report" ]] || die "report not found: $report"
    args+=(--report-sha256 "$(sha256_of "$report")")
  fi
  [[ "$skip_oci" == 1 ]] && args+=(--skip-oci)

  say "verifying draft $tag"
  out="$("$verifier" "${args[@]}")" || die "draft verification failed for $tag"
  printf '%s\n' "$out"
  checksums="$(printf '%s\n' "$out" | sed -n 's/^CHECKSUMS_SHA256=//p' | tail -n 1)"
  say "draft $tag verified"
  printf 'IMAGE_DIGEST=%s\n' "$digest"
  printf 'CHECKSUMS_SHA256=%s\n' "$checksums"
  note "opt-in prerelease:  scripts/release.sh preview $tag"
  note "stable publication: scripts/release.sh publish $tag --report rctl-qualification_${version}.json"
}

cmd_preview() {
  local tag=""
  while (($#)); do
    case "$1" in
      --yes) YES=1 ;;
      -*) die "preview: unknown option $1" ;;
      *) [[ -z "$tag" ]] || die "preview: unexpected argument $1"; tag="$1" ;;
    esac
    shift
  done
  [[ -n "$tag" ]] || die "preview: TAG is required"
  validate_tag "$tag"
  require_cmd gh
  local digest run
  require_draft "$tag"
  if release_json "$tag" assets '.assets[].name' | grep -q '^rctl-qualification_'; then
    die "$tag carries a qualification report; use scripts/release.sh publish for stable"
  fi
  digest="$(draft_image_digest "$tag")"

  say "preview plan"
  note "tag:          $tag (prerelease, not latest, no APT)"
  note "image_digest: $digest"
  confirm "Publish $tag as an opt-in prerelease?"
  run="$(dispatch_and_find_run release-publish.yml "$tag" \
    -f tag="$tag" -f channel=preview -f image_digest="$digest" \
    -f qualification_sha256= -f confirm="preview-$tag")"
  say "release-publish.yml dispatched: $(run_url "$run")"
  gh run watch "$run" --repo "$REPO" --exit-status || die "release-publish.yml failed; see $(run_url "$run")"
  post_publish_verify "$tag" true
  say "$tag published as a prerelease"
}

cmd_publish() {
  local tag="" report=""
  while (($#)); do
    case "$1" in
      --report) report="${2:-}"; shift ;;
      --yes) YES=1 ;;
      -*) die "publish: unknown option $1" ;;
      *) [[ -z "$tag" ]] || die "publish: unexpected argument $1"; tag="$1" ;;
    esac
    shift
  done
  [[ -n "$tag" ]] || die "publish: TAG is required"
  [[ -n "$report" ]] || die "publish: --report FILE is required"
  validate_tag "$tag"
  [[ -f "$report" ]] || die "report not found: $report"
  require_cmd gh
  require_cmd go
  local root version name digest image source_sha work report_sha checksums attached run
  root="$(repo_root)"
  version="${tag#v}"
  name="rctl-qualification_${version}.json"
  require_draft "$tag"
  digest="$(draft_image_digest "$tag")"
  image="ghcr.io/$(printf '%s' "${REPO%%/*}" | tr '[:upper:]' '[:lower:]')/rctl-relay@$digest"

  git -C "$root" fetch -q origin "refs/tags/$tag:refs/tags/$tag" 2>/dev/null || true
  source_sha="$(git -C "$root" rev-parse -q --verify "refs/tags/$tag^{commit}" || true)"
  [[ "$source_sha" =~ ^[0-9a-f]{40}$ ]] || die "cannot resolve the commit of $tag"

  work="$(make_temp_dir)"
  cp "$report" "$work/$name"
  report_sha="$(sha256_of "$work/$name")"
  gh release download "$tag" --repo "$REPO" --pattern SHA256SUMS --dir "$work" >/dev/null
  checksums="$(sha256_of "$work/SHA256SUMS")"

  say "verifying the qualification report locally"
  (cd "$root/relay" && go run ./cmd/rctl-verify-qualification \
    --file "$work/$name" --tag "$tag" --source-sha "$source_sha" \
    --relay-image "$image" --checksums-sha256 "$checksums" \
    --report-sha256 "$report_sha") || die "qualification report verification failed"

  attached=0
  if release_json "$tag" assets '.assets[].name' | grep -qxF "$name"; then
    mkdir "$work/attached"
    gh release download "$tag" --repo "$REPO" --pattern "$name" --dir "$work/attached" >/dev/null
    [[ "$(sha256_of "$work/attached/$name")" == "$report_sha" ]] ||
      die "$tag already carries a different $name; reports are never replaced"
    attached=1
  fi

  say "stable publication plan"
  note "tag:                  $tag -> ${source_sha:0:12}"
  note "image_digest:         $digest"
  note "qualification_sha256: $report_sha"
  if [[ "$attached" == 1 ]]; then
    note "report already attached"
  else
    note "report will be uploaded as $name"
  fi
  confirm "Publish $tag as the stable release?"
  if [[ "$attached" == 0 ]]; then
    gh release upload "$tag" "$work/$name" --repo "$REPO" >/dev/null
    note "uploaded $name"
  fi
  run="$(dispatch_and_find_run release-publish.yml "$tag" \
    -f tag="$tag" -f channel=stable -f image_digest="$digest" \
    -f qualification_sha256="$report_sha" -f confirm="publish-$tag")"
  say "release-publish.yml dispatched: $(run_url "$run")"
  gh run watch "$run" --repo "$REPO" --exit-status || die "release-publish.yml failed; see $(run_url "$run")"
  post_publish_verify "$tag" false
  say "$tag published as stable"
}

latest_run_line() {
  local workflow="$1" filter_flag="$2" filter_value="$3"
  gh run list --repo "$REPO" --workflow "$workflow" "$filter_flag" "$filter_value" --limit 1 \
    --json status,conclusion,url --jq '.[0] // empty | "\(.status) \(.conclusion // "") \(.url)"' 2>/dev/null |
    sed 's/  */ /g' || true
}

cmd_status() {
  [[ $# -le 1 ]] || die "status: expected at most one TAG"
  require_cmd gh
  local root tag sha remote line
  root="$(repo_root)"
  tag="${1:-v$(control_version "$root")}"
  validate_tag "$tag"
  sha="$(git -C "$root" rev-parse -q --verify "refs/tags/$tag^{commit}" || true)"
  remote=""
  has_origin "$root" && remote="$(remote_tag_commit "$root" "$tag" 2>/dev/null || true)"

  printf '%-16s %s\n' "repository" "$REPO"
  printf '%-16s %s\n' "control" "$(control_version "$root")"
  printf '%-16s local=%s origin=%s\n' "tag $tag" "${sha:0:12}" "${remote:0:12}"
  [[ -n "$sha" ]] || sha="$remote"
  if [[ -n "$sha" ]]; then
    line="$(latest_run_line ci.yml --commit "$sha")"
    printf '%-16s %s\n' "ci.yml" "${line:--}"
  fi
  line="$(latest_run_line release-draft.yml --branch "$tag")"
  printf '%-16s %s\n' "release-draft" "${line:--}"
  line="$(latest_run_line release-publish.yml --branch "$tag")"
  printf '%-16s %s\n' "release-publish" "${line:--}"
  line="$(gh release view "$tag" --repo "$REPO" --json isDraft,isPrerelease,publishedAt,assets \
    --jq '"draft=\(.isDraft) prerelease=\(.isPrerelease) published=\(.publishedAt // "-") assets=\(.assets | length)"' 2>/dev/null || true)"
  printf '%-16s %s\n' "release" "${line:-none}"
  if [[ -n "$line" ]]; then
    gh release view "$tag" --repo "$REPO" --json assets --jq '.assets[].name' 2>/dev/null |
      sed 's/^/                 /' || true
  fi
  line="$(gh release view --repo "$REPO" --json tagName --jq .tagName 2>/dev/null || true)"
  printf '%-16s %s\n' "latest" "${line:--}"
}

cmd_candidate() {
  [[ $# -le 1 ]] || die "candidate: expected at most one SHA"
  require_cmd gh
  local sha="${1:-}" compare run
  if [[ -z "$sha" ]]; then
    sha="$(gh api "repos/$REPO/commits/main" --jq .sha)" || die "cannot resolve main"
  elif [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    sha="$(git rev-parse -q --verify "$sha^{commit}" 2>/dev/null || true)"
  fi
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "candidate: SHA must name a full commit"
  compare="$(gh api "repos/$REPO/compare/$sha...main" --jq .status)" ||
    die "cannot compare $sha with main"
  [[ "$compare" == identical ]] ||
    die "${sha:0:12} is not main HEAD (status: $compare); relay-candidate.yml builds current main HEAD only"
  wait_for_ci "$sha"
  run="$(dispatch_and_find_run relay-candidate.yml main -f source_sha="$sha")"
  say "relay-candidate.yml dispatched: $(run_url "$run")"
  note "draft tag: relay-candidate-${sha:0:12}"
  note "deploy after it completes: scripts/deploy-relay.sh --candidate relay-candidate-${sha:0:12}"
}

cmd_prune_candidates() {
  local keep=3 drafts old tag count=0
  while (($#)); do
    case "$1" in
      --keep) keep="${2:-}"; shift ;;
      --yes) YES=1 ;;
      *) die "prune-candidates: unknown argument $1" ;;
    esac
    shift
  done
  [[ "$keep" =~ ^[0-9]+$ ]] || die "--keep must be a non-negative integer"
  require_cmd gh
  drafts="$(gh release list --repo "$REPO" --limit 200 --json tagName,isDraft,createdAt \
    --jq '[.[] | select(.isDraft and (.tagName | test("^relay-candidate-[0-9a-f]{12}$")))] | sort_by(.createdAt) | reverse | .[].tagName')" ||
    die "cannot list releases"
  old="$(printf '%s\n' "$drafts" | sed '/^$/d' | tail -n +"$((keep + 1))")"
  if [[ -z "$old" ]]; then
    say "nothing to prune (keeping the newest $keep)"
    return 0
  fi
  say "relay candidate drafts older than the newest $keep:"
  printf '%s\n' "$old" | sed 's/^/    /'
  if [[ "$YES" != 1 ]]; then
    note "dry run; pass --yes to delete these draft releases"
    return 0
  fi
  for tag in $old; do
    gh release delete "$tag" --repo "$REPO" --yes
    count=$((count + 1))
  done
  say "deleted $count draft releases"
}

main() {
  local cmd="${1:-}"
  [[ $# -gt 0 ]] && shift
  case "$cmd" in
    preflight) cmd_preflight "$@" ;;
    prepare) cmd_prepare "$@" ;;
    rollback-tags) cmd_rollback_tags "$@" ;;
    cut) cmd_cut "$@" ;;
    verify) cmd_verify "$@" ;;
    preview) cmd_preview "$@" ;;
    publish) cmd_publish "$@" ;;
    status) cmd_status "$@" ;;
    candidate) cmd_candidate "$@" ;;
    prune-candidates) cmd_prune_candidates "$@" ;;
    -h | --help | help) usage ;;
    "") usage >&2; exit 2 ;;
    *) printf 'release: unknown command %s\n\n' "$cmd" >&2; usage >&2; exit 2 ;;
  esac
}

main "$@"

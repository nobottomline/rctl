#!/usr/bin/env bash
# Verify a tag-bound release draft: file set, checksums, signed device/host
# catalogs, optional qualification report, anonymous OCI digest/SBOM, and
# repository-bound build provenance attestations.
#
# Shared by .github/workflows/release-publish.yml and local scripts/release.sh.
set -euo pipefail

usage() {
  cat >&2 <<EOF
usage: $0 --tag TAG --image-digest sha256:... [options]

Options:
  --tag TAG                 Required vMAJOR.MINOR.PATCH tag
  --image-digest DIGEST     Required candidate relay OCI digest (sha256:...)
  --source-sha SHA          Expected 40-hex source commit (default: tag target in git)
  --report-sha256 SHA       Require and verify rctl-qualification_<ver>.json with this SHA-256
  --repo OWNER/REPO         Repository slug (default: GITHUB_REPOSITORY or nobottomline/rctl)
  --work-dir DIR            Keep downloaded/verified files under DIR (default: temp dir)
  --require-exec-check      Fail if linux/amd64 setup binary cannot be executed here
  --skip-oci                Skip docker imagetools/oci attestation checks (local hosts without Docker)
  -h, --help                Show this help
EOF
  exit 2
}

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

tag=""
image_digest=""
source_sha=""
report_sha256=""
repo="${GITHUB_REPOSITORY:-nobottomline/rctl}"
work_dir=""
require_exec_check=0
skip_oci=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) [[ $# -ge 2 ]] || usage; tag=$2; shift 2 ;;
    --image-digest) [[ $# -ge 2 ]] || usage; image_digest=$2; shift 2 ;;
    --source-sha) [[ $# -ge 2 ]] || usage; source_sha=$2; shift 2 ;;
    --report-sha256) [[ $# -ge 2 ]] || usage; report_sha256=$2; shift 2 ;;
    --repo) [[ $# -ge 2 ]] || usage; repo=$2; shift 2 ;;
    --work-dir) [[ $# -ge 2 ]] || usage; work_dir=$2; shift 2 ;;
    --require-exec-check) require_exec_check=1; shift ;;
    --skip-oci) skip_oci=1; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument: $1" >&2; usage ;;
  esac
done

fail() {
  printf 'draft verification failed: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

sha256_check_strict() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum --check --strict "$1" >/dev/null
  else
    shasum -a 256 --check --strict "$1" >/dev/null
  fi
}

[[ -n $tag ]] || fail "--tag is required"
[[ -n $image_digest ]] || fail "--image-digest is required"
[[ $tag =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || fail "tag must be vMAJOR.MINOR.PATCH: $tag"
[[ $image_digest =~ ^sha256:[0-9a-f]{64}$ ]] || fail "invalid image digest: $image_digest"
[[ $repo =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || fail "invalid repository slug: $repo"
if [[ -n $report_sha256 ]]; then
  [[ $report_sha256 =~ ^[0-9a-f]{64}$ ]] || fail "invalid qualification report SHA-256: $report_sha256"
fi
if [[ $skip_oci -eq 1 && ${GITHUB_ACTIONS:-} == true ]]; then
  fail "--skip-oci is forbidden in GitHub Actions"
fi

require_cmd gh
require_cmd git
require_cmd jq
require_cmd go
require_cmd dpkg-deb
if [[ $skip_oci -eq 0 ]]; then
  require_cmd docker
fi

version="${tag#v}"
if [[ -z $source_sha ]]; then
  source_sha="$(git -C "$ROOT" rev-list -n1 "$tag" 2>/dev/null || true)"
fi
[[ $source_sha =~ ^[0-9a-f]{40}$ ]] || fail "could not resolve 40-hex source commit for $tag"

repo_owner="${repo%%/*}"
image_name="ghcr.io/$(printf '%s' "$repo_owner" | tr '[:upper:]' '[:lower:]')/rctl-relay"
image="${image_name}@${image_digest}"

if [[ $skip_oci -eq 0 ]]; then
  docker buildx imagetools inspect "$image" >/dev/null || \
    fail "candidate image is not anonymously accessible: $image"
fi

created_work=0
if [[ -z $work_dir ]]; then
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/rctl-verify-draft.XXXXXX")"
  created_work=1
else
  [[ ! -L $work_dir ]] || fail "--work-dir must not be a symlink: $work_dir"
  mkdir -p "$work_dir"
  work_dir="$(cd "$work_dir" && pwd)"
fi
cleanup() {
  if [[ $created_work -eq 1 ]]; then
    rm -rf "$work_dir"
  fi
}
trap cleanup EXIT

downloaded="$work_dir/downloaded"
assembled="$work_dir/assembled"
rm -rf "$downloaded" "$assembled"
mkdir -p "$downloaded" "$assembled"

gh release download "$tag" --repo "$repo" --dir "$downloaded"

release_artifacts=()
while IFS= read -r name; do
  release_artifacts+=("$name")
done < <(RCTL_REQUIRE_HOST_CATALOG=1 RCTL_REQUIRE_UPDATE_CATALOG=1 RCTL_REQUIRE_ROOTLESS=1 \
  "$ROOT/scripts/assemble_release_set.sh" --list "$version")

report_file="rctl-qualification_${version}.json"
expected=("${release_artifacts[@]}" SHA256SUMS)
if [[ -n $report_sha256 ]]; then
  expected+=("$report_file")
fi

wanted=()
while IFS= read -r name; do
  wanted+=("$name")
done < <(printf '%s\n' "${expected[@]}" | LC_ALL=C sort)

actual=()
while IFS= read -r name; do
  actual+=("$name")
done < <(find "$downloaded" -mindepth 1 -maxdepth 1 -type f -exec basename {} \; | LC_ALL=C sort)

if [[ ${#actual[@]} -ne ${#wanted[@]} ]]; then
  printf 'draft asset count mismatch (expected %d, got %d):\n' "${#wanted[@]}" "${#actual[@]}" >&2
  printf '  expected: %s\n' "${wanted[*]}" >&2
  printf '  actual:   %s\n' "${actual[*]}" >&2
  exit 1
fi
for idx in "${!wanted[@]}"; do
  if [[ ${actual[$idx]} != "${wanted[$idx]}" ]]; then
    fail "draft asset mismatch at index $idx: expected ${wanted[$idx]}, got ${actual[$idx]}"
  fi
done

for name in "${release_artifacts[@]}"; do
  cp "$downloaded/$name" "$assembled/$name"
done
chmod 0755 "$assembled/install.sh" "$assembled"/rctl-relay_linux_* "$assembled"/rctl-setup_linux_*

RCTL_REQUIRE_EXECUTABLE_CHECK="$require_exec_check" \
RCTL_REQUIRE_UPDATE_CATALOG=1 \
RCTL_REQUIRE_ROOTLESS=1 \
RCTL_REQUIRE_HOST_CATALOG=1 \
  "$ROOT/scripts/assemble_release_set.sh" "$assembled" "$version" "$source_sha" >/dev/null

cmp -s "$assembled/SHA256SUMS" "$downloaded/SHA256SUMS" || \
  fail "reassembled SHA256SUMS does not match draft SHA256SUMS"

checksums_sha256="$(sha256_file "$downloaded/SHA256SUMS")"
(
  cd "$downloaded"
  sha256_check_strict SHA256SUMS
)

"$ROOT/scripts/verify_update_catalog.sh" \
  "$downloaded/rctl-update-stable.json" \
  "$downloaded/rctl_${version}_iphoneos-arm.deb" >/dev/null
"$ROOT/scripts/verify_update_catalog.sh" \
  "$downloaded/rctl-update-rootless-stable.json" \
  "$downloaded/rctl_${version}_iphoneos-arm64.deb" >/dev/null

(
  cd "$ROOT/relay"
  go run ./cmd/rctl-host-manifest \
    -dir "$downloaded" \
    -version "$version" \
    -verify "$downloaded/rctl-host-stable.json" >/dev/null
  if [[ -n $report_sha256 ]]; then
    go run ./cmd/rctl-verify-qualification \
      --file "$downloaded/$report_file" \
      --tag "$tag" \
      --source-sha "$source_sha" \
      --relay-image "$image" \
      --checksums-sha256 "$checksums_sha256" \
      --report-sha256 "$report_sha256" >/dev/null
  fi
)

signer="${repo}/.github/workflows/release-draft.yml"
while IFS= read -r artifact; do
  gh attestation verify "$artifact" \
    --repo "$repo" \
    --signer-workflow "$signer" \
    --signer-digest "$source_sha" \
    --source-ref "refs/tags/$tag" \
    --source-digest "$source_sha" \
    --deny-self-hosted-runners >/dev/null
done < <(find "$downloaded" -mindepth 1 -maxdepth 1 -type f ! -name 'rctl-qualification_*.json' -print | LC_ALL=C sort)

if [[ $skip_oci -eq 0 ]]; then
  gh attestation verify "oci://$image" \
    --repo "$repo" \
    --signer-workflow "$signer" \
    --signer-digest "$source_sha" \
    --source-ref "refs/tags/$tag" \
    --source-digest "$source_sha" \
    --deny-self-hosted-runners >/dev/null
  docker buildx imagetools inspect "$image" --format '{{ json .SBOM }}' | \
    jq -e 'type == "object" and length > 0' >/dev/null || \
    fail "OCI image is missing BuildKit SBOM attestation: $image"
fi

printf 'VERSION=%s\n' "$version"
printf 'SOURCE_SHA=%s\n' "$source_sha"
printf 'IMAGE=%s\n' "$image"
printf 'CHECKSUMS_SHA256=%s\n' "$checksums_sha256"

# Releasing

This is the operator runbook for a device release and for relay candidate
deployments. [QUALIFICATION.md](QUALIFICATION.md) defines the gates and the
qualification report; this page covers the order of operations. Each command
prints what it is about to do and asks before it pushes, dispatches, uploads,
or deletes anything. `--yes` skips the prompt for unattended runs.

## Prerequisites

- An authenticated `gh` with write access to the repository, plus `git` and
  `go` (`npm` too for `--local-build`). `RCTL_REPO` overrides the repository
  (default `nobottomline/rctl`).
- The repository's protected environments hold every secret: `release-signing`
  (`RCTL_UPDATE_SIGNING_KEY_B64`) and `apt-repository-publish`
  (`RCTL_APT_REPO_DEPLOY_KEY`). Never copy these values to a workstation.
- A release needs an approver for the `release-signing` environment and,
  for stable, a clean-host qualification run on the exact draft.
- Relay deployment needs `RCTL_RELAY_SSH`, an SSH alias whose user is root or
  has passwordless sudo on the host.

## Prepare

```sh
scripts/release.sh prepare 1.2.3     # bump control, promote ## Unreleased, commit
git push origin main                 # after review
scripts/release.sh preflight 1.2.3   # clean tree, versions, tag free, secret hygiene
```

`prepare` refuses a dirty tree, an older version, or an empty `## Unreleased`
section, and does not push. `preflight` also prints the rollback tags that
`cut` will propose.

## Cut and Draft

```sh
scripts/release.sh cut 1.2.3
```

`cut` requires the release commit on `origin/main`, waits for a green `ci.yml`
run on that exact commit, creates and pushes the annotated tag `v1.2.3`, and
dispatches `release-draft.yml` from the tag. Rollback tags default to the
published releases that pass `gh release verify`, split by package
architecture; override them with `--rollback-tags` and
`--rootless-rollback-tags`. Include a tag only if devices may be on that
version: a device whose installed version is missing from the catalog cannot
update. `scripts/release.sh rollback-tags --include-prereleases` lists preview
releases as well.

Approve the `release-signing` environment when the catalog jobs ask. Approval
signs the catalogs; it does not publish anything.

## Qualify

```sh
scripts/release.sh verify v1.2.3 [--skip-oci]
```

`verify` reads the candidate image digest from the draft notes and runs
`scripts/verify_release_draft.sh`: assets, checksums, update and host catalogs,
OCI digest and SBOM, and build provenance. It prints `IMAGE_DIGEST` and
`CHECKSUMS_SHA256` for the report. Use `--skip-oci` only on a machine without a
Docker daemon, and run the full check elsewhere before publishing.

Run the clean-host qualification against the exact draft as described in
[QUALIFICATION.md](QUALIFICATION.md#qualification-report).

## Preview or Stable Publication

A preview is an opt-in prerelease. It is excluded from latest, the stable
OCI tag, and APT, and it must not carry a qualification report:

```sh
scripts/release.sh preview v1.2.3
```

Stable publication requires a passing report:

```sh
scripts/release.sh publish v1.2.3 --report rctl-qualification_1.2.3.json
```

`publish` validates the report locally with `rctl-verify-qualification`,
uploads it if the draft does not carry it yet, and refuses a draft that already
has a different report. Both commands dispatch `release-publish.yml` from the
tag with the matching `channel` and `confirm` value, then watch the run.

## Post-verify

After the run succeeds, `preview` and `publish` check the release state and run
`gh release verify` and `gh release verify-asset` on every downloaded asset.
For a stable release, also repeat the anonymous one-line installer on a clean
host. `scripts/release.sh status v1.2.3` summarizes the tag, CI, workflow
runs, release state and assets on one screen.

## APT Retry

`release-publish.yml` ends with the `apt` job. If only that job failed, re-run
it from the Actions page, or run `apt-publish.yml` manually for the tag. The
publisher is idempotent; see [APT publication](APT-REPOSITORY.md). Never re-run
publication itself for a release that is already public.

## Relay Candidate and Unmanaged VPS Deploy

A relay candidate is a draft built from `main` for an owner-managed host. It
never changes public packages, catalogs, APT or the installer.

```sh
scripts/release.sh candidate                 # main HEAD, after green CI
scripts/deploy-relay.sh --candidate relay-candidate-<sha12> --dry-run
scripts/deploy-relay.sh --candidate relay-candidate-<sha12>
scripts/release.sh prune-candidates --keep 3 # dry run; add --yes to delete
```

`deploy-relay.sh` verifies the candidate's checksums and build provenance
before it contacts the host. On the host it refuses wizard-managed
installations, which upgrade through `rctl-setup upgrade`. It then backs up the
binary, web client, `relay.env` and database under
`/opt/rctl-relay/backups/<UTC>/`, replaces the binary and control client
atomically, and restarts `rctl-relay.service`. Acceptance requires an active
unit and the exact version from loopback and public `/healthz` and
`/v1/capabilities`. Any failure restores the backup and exits non-zero. The
newest five backups are kept by default (`--keep N`).

`--local-build` builds the same payload from a clean checkout on `origin/main`
for an authorized deployment without a candidate draft.

## Recovery

- Draft workflow failed: fix the cause on `main` and cut a new patch version.
  A pushed release tag is never moved.
- Publication failed before the `publish` job: re-run the failed job, or
  dispatch the same command again. The draft is unchanged.
- Bad relay deploy that passed acceptance:
  `scripts/deploy-relay.sh --rollback /opt/rctl-relay/backups/<UTC>`. It takes a
  fresh backup first, so the rollback can itself be reversed.
- A public release cannot be edited or replaced. Ship a new version.

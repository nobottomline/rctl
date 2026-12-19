# Maintainer Scripts

Scripts here build, deploy, personalize, audit, qualify, and release rctl. Prefer
the documented wrapper over ad hoc package or server mutation.

`deploy.sh` is the supported device deployment path. `install.sh` is the small
public bootstrap for the Go VPS wizard. Release scripts must fail closed on
unexpected files, mutable identities, checksum differences, or missing
provenance. Never add credentials or personal endpoints to script defaults.

`publish_apt_release.sh` is the idempotent cross-repository ledger publisher
used only after an immutable release passes qualification and publication. Its
SSH deploy key must remain scoped to the public distribution repository.

## Release and relay deployment

[docs/RELEASING.md](../docs/RELEASING.md) is the runbook for these scripts.

- `release.sh` prepares a version, checks release gates, pushes the tag, and
  dispatches the release and relay-candidate workflows with validated inputs.
  It never handles signing keys; the workflows' protected environments do.
- `verify_release_draft.sh` independently verifies a draft's assets,
  checksums, catalogs, OCI image, and build provenance before publication.
- `deploy-relay.sh` deploys a verified relay candidate or local build to an
  unmanaged systemd host with a backup, acceptance checks, and automatic
  rollback. It refuses wizard-managed hosts.
- `release_check.sh --git-only` runs only the tracked and staged secret checks.

`bash scripts/test_release_scripts.sh` exercises these scripts offline, using
a temporary repository and a fake host.

`ci_changed_jobs.py` maps changed repository paths to affected GitHub Actions CI
jobs (failing closed to all jobs on unknown files or ambiguous diffs); run
`python3 scripts/test_ci_changed_jobs.py` after updating path rules or adding a
new top-level component.

# Release Qualification and Publication

This document defines the enforced transition from a release candidate to a
public immutable stable rctl release. It contains no production hostname, address,
credential, device identifier, or private test result. The step-by-step operator
procedure and its helper commands are in [RELEASING.md](RELEASING.md).

## Owner deployment candidates

`relay-candidate.yml` is a separate, manually dispatched path for an authorized
owner deployment of a reviewed relay commit. It builds `main` HEAD, or an exact
`source_sha` on `main`, runs protocol/browser/relay checks, and creates the
draft prerelease `relay-candidate-<sha12>` with version
`<base>-candidate.<sha12>`. The draft contains the Linux amd64 relay, control
client, source commit and SHA-256 checksums. All files receive repository-bound GitHub build provenance.
It does not change public stable packages, update catalogs, APT or installer
assets, and does not qualify native device builds.

`scripts/deploy-relay.sh --candidate TAG` downloads that exact draft set
privately and verifies its checksums and `gh attestation verify` with the
repository, signer workflow, `refs/heads/main`, source digest and hosted-runner
policy before it contacts the host. It then performs the unmanaged-host backup,
atomic replacement, runtime acceptance and automatic rollback. It refuses
wizard-managed hosts, which upgrade through `rctl-setup upgrade`. A draft deployment candidate cannot enter the stable publication
path below or substitute for a complete release qualification report.

## Owner-authorized preview releases

When the owner explicitly defers runtime qualification, a complete tagged draft
may be published as a GitHub prerelease for opt-in testing. This is separate from
stable promotion and requires all of the artifact checks first: exact-source CI,
version-matched release files, checksums, clean public-package audits, signed
device/host catalogs, tag/source/workflow-bound build attestations, anonymous OCI
digest access, and linked SBOMs for both image architectures.

Release notes must identify the exact source and artifact set and disclose the
unqualified device and host scenarios. Missing runtime evidence must remain
missing; do not create an all-passed report or relabel old evidence. The draft
must not contain a qualification report. A preview stays marked prerelease, is
excluded from latest, retains the candidate image digest, and leaves stable OCI
tags, catalogs and APT selection unchanged. The catalog filenames retain the
release-set contract; they do not make a preview eligible for the default stable
update channel.

After the checks and owner authorization, publish through the same workflow
with `channel: preview`, an empty `qualification_sha256`, and
`confirm: preview-TAG`. `scripts/release.sh preview TAG` checks the draft,
dispatches the run, and verifies the immutable release afterward:

```sh
gh workflow run release-publish.yml --ref "$TAG" \
  -f tag="$TAG" -f channel=preview \
  -f image_digest="sha256:<candidate-digest>" \
  -f qualification_sha256= -f confirm="preview-$TAG"
```

Verify immutable-release attestation and anonymous asset downloads afterward.
A public preview is immutable: later stable publication
requires a new version and its own complete qualification report, rather than
changing the preview flag or replacing its artifacts.

## Security boundary

`release-draft.yml` and `release-publish.yml` must both be dispatched with
`--ref <tag>`. They reject a workflow ref or SHA that differs from the requested
`vMAJOR.MINOR.PATCH` tag. The tagged commit must be reachable from `main`, and
the package version in `control` must match the tag.

Draft creation builds and pushes only:

```text
ghcr.io/nobottomline/rctl-relay:candidate-<source-commit>
ghcr.io/nobottomline/rctl-relay@sha256:<candidate-digest>
```

It does not create the stable GHCR version tag. The setup binaries embed the
immutable candidate digest, so a qualified draft can be exercised without a
mutable image reference.

The draft takes required `rollback_tags` and `rootless_rollback_tags` lists of
prior immutable published tags and validates them before building. The draft's
update-catalog jobs use the protected `release-signing`
environment. When it requires a reviewer, approving it grants those jobs access
to the update-signing key; it does not publish the release. This is a deliberate
project policy, not a requirement of GitHub Releases. Keep it separate from the
final publication decision and never bypass it by moving the signing key into
an unprotected repository secret.

The publication report must come from the public candidate image. Because a
GitHub draft's assets are never anonymously readable, the reversible
pre-publication run uses the complete locally staged draft set after checksum
and repository-bound provenance verification. The clean host receives no
GitHub or registry credential, and pulls the candidate image anonymously. A
private-GHCR rehearsal using a temporary package token is useful engineering
evidence but cannot satisfy `bootstrap` or replace the final clean-VPS run.

Stable publication (`channel: stable`) refuses to proceed unless all of these
are true. Preview publication applies the same checks except the report
(items 4, 8 and 9), and requires that no report is attached:

1. The repository is public and the release still exists as a draft.
2. The candidate image digest is anonymously readable before any registry
   credentials are configured in the publication job.
3. The exact tagged source commit has a successful `CI` workflow run.
4. The draft contains exactly the version-matched release set, `SHA256SUMS`,
   and one `rctl-qualification_<version>.json` report.
5. Reassembling the release set produces byte-identical checksums.
6. Every release artifact and the OCI image has repository-bound build
   provenance from the tag-bound draft workflow.
7. The OCI image exposes its BuildKit SBOM attestation.
8. The qualification report matches the tag, source commit, image digest,
   checksum-set digest, supported profile, freshness window, and report digest
   supplied by the operator.
9. Every required clean-VPS, TURN, device, lifecycle, and LAN check passed.

Only after those checks does publication promote the candidate digest to the
stable GHCR version tag. A pre-existing version tag is accepted only when it
already resolves to the exact qualified digest. Any mismatch aborts. The draft
is then published, allowing GitHub immutable releases to lock the tag and all
assets.

## Qualification report

The report is privacy-safe evidence binding the external acceptance run to the
exact artifacts under review. Schema 5 retains rootless acceptance and adds the
managed host-update service. Schema-4 and older reports do not establish the new
checks and are rejected; changing only their schema number is not qualification.
APT distributes verified stable artifacts without a separate rootless report;
see [APT publication](APT-REPOSITORY.md). Source release report validation is
strict: unknown fields, trailing
JSON, symlinks, oversized input, malformed identities, reports older than 30
days, reports over five minutes in the future, and any false or missing check
are rejected.

```json
{
  "schema": 5,
  "product": "rctl",
  "tag": "v1.2.3",
  "version": "1.2.3",
  "source_sha": "0123456789abcdef0123456789abcdef01234567",
  "relay_image": "ghcr.io/nobottomline/rctl-relay@sha256:...",
  "checksums_sha256": "...",
  "deployment_profile": "dedicated-domain",
  "completed_at": "2026-08-21T20:00:00Z",
  "checks": {
    "bootstrap": true,
    "bootstrap_idempotent": true,
    "acme": true,
    "acme_renewal": true,
    "https_wss": true,
    "turn_udp": true,
    "turn_tcp": true,
    "forced_turn": true,
    "package_personalization": true,
    "device_enrollment": true,
    "relay_control": true,
    "lan_control": true,
    "relay_restart": true,
    "doctor": true,
    "backup_restore": true,
    "relay_upgrade": true,
    "upgrade_rollback": true,
    "reset_admin": true,
    "interrupted_recovery": true,
    "device_update": true,
    "device_update_rollback": true,
    "package_manager_upgrade": true,
    "package_manager_recovery": true,
    "uninstall_keep_data": true,
    "uninstall_delete_data": true,
    "rootless_install": false,
    "rootless_package_manager_upgrade": false,
    "rootless_personalization": false,
    "rootless_relay_control": false,
    "rootless_device_update": false,
    "rootless_device_rollback": false,
    "host_update_bootstrap": false,
    "host_update_admin": false,
    "host_update_automatic": false,
    "host_update_restart": false,
    "host_update_recovery": false
  }
}
```

The checks have the following minimum evidence contract:

- `host_update_bootstrap`: the verified bootstrap activates the actual systemd
  update service on a fresh host and on an existing wizard-managed deployment.
  An authenticated admin can read its status through the relay container, and
  automatic installation is off until explicit consent. Check both installation
  paths; mocked systemctl results are insufficient.
- `host_update_admin`: the admin **Update relay** button installs a newer signed
  release through the host supervisor. Reload the page during downtime; it must
  recover without another login. Verify target version, preserved credentials,
  device bindings and persistent data, and post-update relay/TURN health.
- `host_update_automatic`: on a disposable host, enable a maintenance window
  through the admin UI, observe a real scheduled installation, and verify that
  disabling the policy prevents it. A failed target must not loop unattended.
  Confirm that this policy never installs a device package on an iPad.
- `host_update_restart`: restart and separately stop/start the actual update
  service without recreating the relay container. Status/check must reconnect
  through its existing Unix-socket directory bind mount. Reboot the host and
  verify recovery of policy, last job and verified release discovery.
- `host_update_recovery`: make a target unhealthy after application and observe
  rollback to the previous healthy deployment. Separately interrupt installation
  after mutation; restart the supervisor and verify checkpoint recovery before
  accepting further work. Confirm data/identity preservation and an honest final
  job state. Unresolved recovery must block installation, and successful operator
  recovery followed by service restart must unblock it. Faults belong only on a
  disposable host with a verified recovery path, never in stable artifacts.

- `bootstrap`: a clean host installed from the complete checksum- and
  provenance-verified draft asset set and pulled the exact digest-pinned
  candidate image anonymously, without pre-existing rctl or registry
  credentials; `bootstrap_idempotent`: repeating the same command verified the
  owned deployment without rotating identity or secrets. Publication then
  anonymously downloads every immutable GitHub Release asset, compares it
  byte-for-byte with the qualified draft, and verifies the release attestation.
- `acme`: the public origin obtained a trusted certificate from the configured
  ACME issuer; `acme_renewal`: a forced renewal or staging-equivalent renewal
  completed and the renewed certificate was served afterward.
- `https_wss`: external HTTPS, authenticated admin session, protected device
  WebSocket routing, security headers, and relay restart persistence passed.
- `turn_udp` and `turn_tcp`: authenticated allocations and relayed traffic
  passed from an off-host client over each transport, including the configured
  relay port range; `forced_turn`: browser/device media and control passed with
  host and server-reflexive ICE candidates disabled or rejected.
- `package_personalization`: an authenticated admin request generated a
  no-store, version-matched package containing only the expected relay
  bootstrap plist, and unauthenticated generation was rejected;
  `device_enrollment`: that package completed one-time enrollment and explicit
  browser approval without on-device setup UI or reusable enrollment secrets.
- `relay_control`, `lan_control`, and `relay_restart`: real screen, input, and
  at least one non-screen control worked through the relay, independently over
  LAN with relay configuration installed, and again after relay restart.
- `doctor`: the installed deployment produced no failed checks after the other
  lifecycle tests.
- `backup_restore`: a changed persistent state was restored byte-for-byte from
  a verified backup; `relay_upgrade`: a newer valid relay release upgraded and
  retained identity, secrets, device state, and connectivity;
  `upgrade_rollback`: an applied target was made unhealthy and automatic
  rollback restored the previous release and cleared its checkpoint.
- `reset_admin`: admin/session secrets rotated, prior sessions stopped working,
  deployment identity and TURN secret remained stable, and the new login
  survived restart; `interrupted_recovery`: the lifecycle process was killed
  after target state was applied and `recover` restored a verified prior state.
- `device_update`: the external updater installed a newer signed/checksummed
  public package while preserving relay identity and both control paths;
  `device_update_rollback`: an injected post-install verification failure made
  the watchdog restore the prior working package and reconnect automatically.
- `package_manager_upgrade`: the prior public package and a personalized relay
  package were each upgraded through the real Cydia/Sileo/Zebra APT/dpkg path on
  the supported jailbreak, with package version, SpringBoard IPC, LAN control,
  relay identity, and relay control verified afterward; `package_manager_recovery`:
  an injected failed package-manager update left SpringBoard bootable and the
  documented signed updater or SSH recovery path restored a verified package.
- `uninstall_keep_data` and `uninstall_delete_data`: each explicit retention
  mode removed only owned resources, produced a valid recovery backup, and
  respectively preserved or removed the managed data directory.
- `rootless_install`, `rootless_package_manager_upgrade`,
  `rootless_personalization`, and `rootless_relay_control`: repeat their
  corresponding device/package checks on ordinary Dopamine rootless with the
  exact `iphoneos-arm64` artifact, not a relabeled rootful DEB. Preserve the
  relay identity and independent LAN control through the package-manager path.
- `rootless_device_update` and `rootless_device_rollback`: exercise the relay
  admin Update action and external-watchdog recovery with an architecture-bound
  catalog on the rootless target. Check the exact dpkg and runtime package
  versions, configured package state, SpringBoard IPC and automatic reconnection.
  A manually installed bootstrap is not an updater transaction; a successful
  update alone is not rollback evidence. The example leaves these checks false
  intentionally and is not a publishable qualification report.

The `relay_image` value is copied from the draft release notes.
`checksums_sha256` is the SHA-256 digest of the downloaded `SHA256SUMS` file,
not one of the entries inside it. The report itself must be named exactly
`rctl-qualification_<version>.json` and uploaded to the draft without replacing
another report:

```sh
gh release upload "$TAG" "rctl-qualification_${VERSION}.json"
report_sha256="$(sha256sum "rctl-qualification_${VERSION}.json" | awk '{print $1}')"
```

`scripts/release.sh publish TAG --report FILE` validates the report locally with
`rctl-verify-qualification`, performs this upload when the draft does not yet
carry it, and passes the digest to the workflow.

The report contains conclusions, not secrets or raw diagnostics. Keep detailed
command logs in the maintainer's access-controlled qualification record. Never
include a hostname, IP address, admin cookie, token, device identity, database
row, certificate private key, or package secret.

## Publishing

After reviewing the draft, report, and retained detailed evidence, dispatch the
publication workflow from the same tag:

```sh
gh workflow run release-publish.yml --ref "$TAG" \
  -f tag="$TAG" -f channel=stable \
  -f image_digest="sha256:<qualified-digest>" \
  -f qualification_sha256="$report_sha256" \
  -f confirm="publish-$TAG"
```

The workflow runs as resumable jobs: `verify`, `publish`, `post-verify`, then
`apt`. A failed later job can be re-run without repeating publication. After
success, independently download the public assets and run
`gh release verify "$TAG"` plus `gh release verify-asset "$TAG" <path>` for
each file. Confirm that `ghcr.io/nobottomline/rctl-relay:<version>` and the
digest recorded in the immutable release notes resolve to the same OCI index.
Repeat the documented anonymous one-line on a clean host. GitHub makes release
assets public only when the immutable release is published, so this final UX
check cannot truthfully be a pre-publication report field.

Until this workflow succeeds and those post-publication checks are retained,
the candidate is not a supported public release.

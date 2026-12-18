# Self-Hosted Setup Qualification

This record distinguishes implemented behavior from release qualification. It
contains no private hostname, address, credential, device identity, or package.
Newest first; version-scoped evidence.

## 2026-09-17: Exact 0.4.4 Candidate

This run used the tag-bound `v0.4.4` draft at
`672e4bb3793a05769a3ff05a287047f2045e240e`, not a local rebuild. All eleven
release files passed checksums and repository/workflow/tag/source-bound GitHub
provenance verification before transfer. The pinned image is
`ghcr.io/nobottomline/rctl-relay@sha256:2d935a096ba6ae2b42f35c5eba439f687159bf93a1f54be12bca5969244004e8`.
The draft's checksum-set digest and device acceptance are recorded in
[ROOTLESS-RELEASE.md](ROOTLESS-RELEASE.md#044-candidate-checkpoint-2026-09-17).

On the operator-authorized temporary Ubuntu amd64 VPS:

- The verified staged bootstrap upgraded the owned `0.4.3` installation to
  `0.4.4`, created its recovery backup, and passed trusted HTTPS/WebSocket,
  admin authentication and relay-restart persistence checks. The existing admin
  session survived; the rootless device reconnected. The real update service
  reported active with automatic installation still disabled.
- A reversible, test-only device-catalog override enabled the actual admin
  Update actions for both device architectures. Exact target bytes, successful
  installation and preserved bindings were checked independently. The original
  environment was restored byte-for-byte afterward; the wizard ownership
  manifest was never altered to conceal the temporary override.
- Off-host `turnutils_uclient` tests used short-lived credentials and exchanged
  20 of 20 packets separately over UDP and TCP. This verifies TURN allocation
  and relayed traffic, not forced-TURN browser/device media acceptance.
- `uninstall --keep-data` removed managed services/configuration while retaining
  the database and a verified backup. `restore` recovered the deployment from
  that backup. The host update service was explicitly reactivated with
  `rctl-setup updates enable` after restoration; do not describe that operator
  step as automatic recovery.
- `uninstall --delete-data` removed the live data directory and retained the
  verified recovery archives. A fresh bootstrap correctly refused the still
  present backup directory before mutation. The original deployment was
  restored and passed doctor after that refusal.
- For a second fresh-install rehearsal, all former managed rctl data and
  backups were moved out of the installation namespace into protected recovery
  storage. The VPS OS and Docker installation were reused, not reimaged. With
  an empty Docker credential directory and no GitHub credentials, the complete
  staged draft set installed the pinned image, obtained trusted HTTPS, passed
  public-route verification and activated the systemd update supervisor.
  Automatic installation was off by default.
- Repeating the exact bootstrap succeeded without rotating the new deployment's
  secrets. Fresh-install doctor passed. The disposable fresh deployment was
  then removed through the supported delete-data path and the original relay
  restored from its verified archive. Its original supervisor state/source
  were restored and the service was reactivated.
- Independent read-only database checks passed `quick_check` and comparisons
  of device identities/approvals, controller keys/scopes and relay metadata
  against the archive. Relay/TURN configuration matched byte-for-byte. The
  existing browser session remained authenticated after reload and the rootless
  device was online. Final doctor passed without failed checks; it retained the
  documented warning that local inspection alone cannot verify external TURN.

No permanent relay service, VPN setting, or device sleep policy was changed.
Temporary public device catalogs and artifacts were removed. The temporary
rootful enrollment was revoked after its device entry was removed, preserving
its original permanent-relay access. Both test devices remain on `0.4.4`.

This closes the scoped successful-upgrade, staged bootstrap/idempotence,
fresh/existing supervisor activation, backup/restore and both uninstall paths.
It does not qualify forced-TURN device media, certificate renewal, faulted
host/device rollback, or the UI/scheduled host-update matrix for these exact
candidate bytes. Earlier version-scoped results below remain separate; no
all-passed schema-5 report or stable publication is implied.

## Managed host updater: qualification prereleases

Local verification covers signed catalog verification and replay/expiry
rejection; artifact hash/size checks before execution; serialized durable jobs;
opt-in scheduling and failed-release retry suppression; and interrupted-job
recovery. The relay boundary tests reject unauthenticated, cross-origin,
oversized, and arbitrary-command requests. Linux tests exercise actual Unix
peer credentials, permitting the intended UID and rejecting another UID;
the worker independently requires the current relay credential.

The full Go race suite, admin lint/build, shell syntax checks, and workflow
lint passed. Setup upgrade/rollback and host updater tests also passed in an
isolated Linux container without network access. A local browser fixture
exercised update confirmation, temporary updater unavailability, final status,
automatic-install consent, and a narrow viewport without horizontal overflow.
Reloading during an injected API `503` showed reconnecting and restored the
existing admin session once the API recovered, without another login.
The fixture deliberately substitutes installation outcomes: it is not evidence
of a real server upgrade, Docker restart, or signed release publication.

Before enabling this in a stable release, qualify two downloadable signed
release sets on a disposable wizard-managed VPS: update through the admin
button; reopen the page during restart; confirm preserved credentials, device
bindings and data; exercise failed health verification and restart recovery;
and verify an opted-in maintenance-window install. Test the first bootstrap
activation on a clean host and migration of an existing wizard installation.
Device updates require their own rootful/rootless acceptance and are not
automatically installed by the host policy. Existing version-scoped device and
server qualification below does not qualify this new host supervisor.

Follow-up restart regressions cover a recent catalog timestamp after process
restart, a stale job phase with a pending lifecycle checkpoint, failed recovery
preserving staged evidence, and operator recovery unblocking the next service
start. The runtime-directory contract now preserves the Docker-bound directory
across stop/start; the real systemd/container rehearsal is recorded below.
A unit assertion alone is not runtime proof. Publication report schema 5 requires the
five host-update acceptance checks in [QUALIFICATION.md](QUALIFICATION.md).

### 2026-09-16 temporary-host rehearsal

Published `v0.4.2` (source `9775071`, workflow `35135214845`) and `v0.4.3`
(source `6fcfb7e`, workflow `35135447428`) as qualification-only prereleases,
explicitly excluding `latest` and APT promotion. Stable remained `v0.3.2`.
Downloaded release checksums, signed host catalogs, and GitHub provenance
were verified against the exact source tags; `v0.4.3` CI passed. These two
versions share runtime code: the version transition is intentional test input.

On an existing wizard-managed Ubuntu amd64 VPS, with both public package lanes
configured and device updates disabled:

- The verified bootstrap upgraded the existing preview to `0.4.2`, created its
  pre-upgrade backup, verified HTTPS/WebSocket/admin authentication and relay
  restart persistence, and activated the real systemd supervisor.
- The root-managed source selected the official `v0.4.3` signed host catalog.
  The admin UI discovered the newer version with automatic installation off.
  **Update relay** and **Install update** installed `0.4.3`; reloading during
  restart retained the admin session. The UI showed the completed job, the
  existing device reconnected, and relay/TURN were healthy. Device update
  policy remained off; no device package was installed.
- Separate supervisor restart and stop/start retained the inode of its
  Docker-bound socket directory. While stopped, the reloaded admin page showed
  service unavailability without logging out; status recovered after start.
  Rapid test restarts exhausted systemd's five-start/300-second guard once;
  an operator reset of that counter restored the supervisor. This intervention
  is not counted as unattended restart success.
- After a verified restore to `0.4.2`, the supervisor service cgroup was killed
  only after the upgrade checkpoint and target manifest existed. Its automatic
  restart recovered the backup, cleared the checkpoint, and returned healthy
  `0.4.2`. The persisted job and UI reported an interrupted/recovered update.
- A separate retry stopped only the newly applied `0.4.3` relay container.
  Failed runtime verification automatically rolled back to healthy `0.4.2`;
  the checkpoint cleared and the UI retained a failed job instead of claiming
  success. Fault injection changed neither release artifacts nor the iPad.
- Enabling automatic installation in the current UTC window after that failure
  did not retry the failed target, including after a supervisor restart and a
  scheduler tick. The UI could disable the policy again. An unauthenticated
  request to the deployed host-update API returned `401`.
- For an independent scheduler test, the failed-job state was archived with the
  supervisor stopped, then a fresh supervisor state was created against the
  same signed B source and restored A deployment. Relay data, credentials, and
  release artifacts were not reset. UI opt-in followed by opt-out prevented a
  new job throughout a 65-second interval in the current maintenance window.
  After explicit UI opt-in again, a scheduler tick installed `0.4.3` without
  pressing **Update relay**. Relay, setup, and supervisor reported `0.4.3`, the
  job succeeded, and the supervisor restarted without operator intervention.
- Read-only SQLite integrity and comparisons against the pre-test backup
  confirmed retained device identities/approvals, controller public keys/scopes,
  and relay metadata. Admin/session/TURN secrets were unchanged.
- A real VPS reboot restored the relay, TURN, and supervisor without operator
  startup commands. The signed catalog was rechecked, the successful job and
  enabled schedule survived, and the existing admin session reopened the page.
  The test finished on `0.4.3` with automatic installation disabled and the
  maintenance hour restored to `03:00` UTC. Device updates remained disabled.
- Final `doctor` checks passed for ownership, managed permissions, protected
  secrets, Compose, service health, HTTPS and WebSocket routes. Its external
  TURN-allocation warning remains: this host-updater rehearsal did not retest
  off-host TURN traffic or device media/control behavior.

This is scoped engineering evidence, not a complete schema-5 publication report.
Fresh-host supervisor activation and the remaining release-wide acceptance
checks still need explicit evidence. The existing-install migration above must
not be reported as a clean-host bootstrap, and prerelease results do not qualify
different stable artifacts automatically.

## 2026-08-21 through 2026-08-22 engineering qualification

Qualification target: the immutable commit referenced by tag `v0.3.0`. Several
draft candidates were intentionally invalidated after real-host qualification
found defects; no stable release was published.

### Passed locally

- Go release toolchain `1.26.6`: `go test ./...`, `go vet ./...`, setup race
  tests, Linux amd64/arm64 setup cross-build, and `govulncheck v1.7.0`.
  `govulncheck` reported zero reachable or imported vulnerabilities; one
  required-module advisory was not called by the program.
- Hermetic execution of the real `scripts/install.sh`: fresh install, owned
  upgrade, failed-upgrade binary preservation, dry-run non-activation, release
  checksum enforcement, and successful atomic binary activation. The private
  qualification path also passed from a local verified asset directory without
  network access and rejected a symlinked asset directory.
- Setup lifecycle failure tests: ownership conflict, backup tampering and size
  limits, restore rollback, upgrade rollback, keep/delete-data uninstall,
  uninstalled recovery, interrupted fresh install/backup/restore/upgrade, and
  SQLite session persistence checks. Upgrade rollback was also exercised after
  the target verifier performed a real SQLite schema migration and data write;
  the old schema and row were restored without the target column.
- Upgrade, restore, uninstall, and admin credential rotation now hold one
  lifecycle lock continuously across live verification, complete stack stop,
  the final stopped-state snapshot, apply, and commit or rollback. A test wrote
  new SQLite state immediately before stop and confirmed that exact state was
  present in the rollback archive. A separate test changed a managed file
  during stop; setup rejected it before snapshot, restarted the prior services,
  and cleared the temporary recovery checkpoint.
- Admin recovery rotates independent admin and session secrets while preserving
  TURN credentials, deployment identity, device state, and SQLite data. Tests
  cover dry-run, CSPRNG failure before maintenance, successful restart and
  persistence verification, failed-new-login rollback, interrupted-operation
  recovery, and blocking a second lifecycle operation.
- Container readiness tests reject missing, duplicate, stopped, starting, and
  unhealthy required services. Relay and coturn healthchecks are mandatory;
  install and doctor no longer accept Docker's `running/unhealthy` state.
- A failed fresh install now preserves its redacted journal and can be retried
  successfully without manual cleanup. Symlinked journal paths and retained
  unowned backup state are rejected before mutation.
- Upgrade cancellation during target verification was exercised explicitly.
  Automatic rollback used a fresh bounded recovery context, restored the old
  deployment, and did not inherit the cancelled command context.
- Cross-configuration restore rollback was exercised with a TURN-only target
  file. Failed target verification removed that file and restored the original
  non-TURN manifest. Restore now stops the complete stack before replacement so
  coturn cannot retain an old shared secret across a successful restore.
- Relay Go tests and race-sensitive setup tests; control client production
  build; relay admin lint and production build; production dependency audits
  for both web projects with zero reported vulnerabilities.
- Native host tests, iOS 14 arm64/arm64e debug package build, public-package
  secret audit, and rejection of a personalized package by the public release
  gate.
- Relay OCI image build and localhost runtime: capabilities, authenticated
  admin login, `package.personalization`, no-store response headers, generated
  Debian package validation, and public-release-gate rejection of that private
  package. An insecure `ws://` personalization attempt was rejected before the
  production-form `wss://` case passed.
- The final source baseline was rebuilt as a production relay image from the
  pinned base images and passed an isolated container smoke test reporting
  relay `0.3.0` and protocol `1.0` through `/v1/capabilities`.
- `actionlint v1.7.12`; pinned Caddy and coturn image indexes exist and include
  both `linux/amd64` and `linux/arm64` manifests.
- A complete local release set was assembled from the production `.deb` and
  four cross-compiled Linux binaries. Exact names, executable modes, Debian
  metadata, ELF architectures, setup version/source metadata, sorted SHA-256
  checksums, and checksum verification passed. Repository-level GitHub
  immutable releases were enabled and read back through the administration API.
- Before the first public release, qualification found that the private half of
  the previously generated device-update key had not been durably retained. No
  public user package existed, so the pin was safely replaced once. The new
  P-256 private key is a mode-0600 maintainer file outside the repository; its
  derived public key matches the package pin and the production `.deb` passed
  the secret audit. A maintainer helper verifies curve, mode, and exact pin
  equality and rejects both loose permissions and a different private key.
- Setup now owns the optional signed device-update catalog URL. Strict config
  validation, CLI/config-file parsing, ownership serialization, relay
  environment rendering, and verified release-upgrade replacement passed Go
  tests. Operators no longer need to edit the managed secret environment file
  to enable the admin page's transactional update action.
- Release publication is now separate from draft assembly. Draft builds use
  only a source-addressed candidate image tag. The publication workflow gates
  stable GHCR tag promotion and immutable release publication on successful CI
  for the exact tagged commit, exact remote assets and checksums,
  repository/workflow/ref/commit-bound provenance, a hosted runner, OCI SBOM,
  and a fresh-VPS qualification report bound to the same artifacts.
- Publication inspects the candidate digest before configuring registry
  credentials, so a private GHCR package cannot pass as the anonymous
  production bootstrap. A private rehearsal must use an isolated ephemeral
  Docker credential directory and is explicitly insufficient for publication.
- The strict qualification verifier and CLI passed positive identity binding,
  digest binding, unknown/trailing JSON, symlink, stale/future report, profile,
  and every incomplete-check rejection test. All Go tests, `go vet`, shell
  syntax validation, and `actionlint v1.7.12` passed after the workflow changes.

### Passed on temporary VPS infrastructure

- A clean Ubuntu 24.04 amd64 VPS with approximately 2 GiB RAM passed aggregated
  host, DNS, port, Docker, Compose, storage, memory, clock, and ownership
  preflight checks. A second Ubuntu host with an unrelated service on port 443,
  no Docker, and DNS pointing elsewhere reported all conflicts without creating
  rctl files, networks, or containers.
- Fresh installation obtained a real Let's Encrypt certificate and exposed the
  relay only through Caddy. External HTTPS returned HTTP/2 200 with HSTS, CSP,
  no-sniff, and no direct relay port. Relay and coturn became healthy, and relay
  authentication state survived the install verifier's forced restart.
- Two failed install attempts exposed production-only defects before commit:
  the non-root coturn process could not read its mode-0600 configuration, and
  its file capability could not execute after dropping the entire capability
  bounding set. Install rolled back all managed state in both cases. Commit
  `8993f02` assigns the configuration to the pinned image's non-root UID/GID,
  reapplies ownership after upgrade/restore/recovery, and grants only
  `NET_BIND_SERVICE` after `cap_drop: ALL`.
- The route verifier originally rejected the relay's correct anonymous `401`
  response on the protected device WebSocket. Commit `8993f02` now accepts
  either a successful upgrade or explicit authentication rejection while still
  failing every other status or transport error.
- A verified backup, restore dry run, live restore, already-current upgrade,
  and post-restore doctor all passed. Doctor reported valid ownership and
  permissions, protected secrets, valid Compose, healthy services, local relay,
  and public HTTPS/WebSocket routes.
- Admin and session secret rotation completed with its mandatory backup,
  restarted relay, verified the new login, and passed doctor without exposing
  the new secret. Uninstall with retained data preserved the data directory and
  restored successfully from its automatic backup. Uninstall with deleted data
  removed the managed data directory and left a backup that passed an
  uninstalled-state restore dry run.
- A qualification-only `0.3.1` upgrade used a pullable but invalid relay image,
  so candidate validation and backup completed and the target relay container
  was recreated before health verification failed. Automatic rollback restored
  the `0.3.0` manifest, healthy relay/Caddy/coturn stack, valid doctor result,
  and no pending recovery checkpoint.
- A separate upgrade was killed with `SIGKILL` after its checkpoint existed and
  target Compose state had been written. `recover --dry-run` identified the
  interrupted upgrade without mutation; `recover --yes` restored and verified
  `0.3.0`, then removed the checkpoint. Qualification deployments, generated
  packages, credentials, backups, logs, containers, and probe tools were
  removed from both temporary hosts afterward.
- A second off-host client completed a real UDP STUN request through the public
  coturn endpoint and received its expected reflexive address. This proves
  external UDP reachability to the STUN listener, but not authenticated TURN
  allocation, the relay port range, TCP allocation, or forced-TURN media.
- An authenticated admin session generated an in-memory personalized package.
  Its Debian package id, version, and relay plist were verified, then the test
  enrollment, cookie, and downloaded package were deleted.
- The E2E wizard included `8993f02`, while the digest-pinned relay image and
  public package came from the immediately preceding `0.3.0` candidate. This is
  strong engineering evidence, but not the final exact-commit qualification
  required by the publication workflow.
- A later exact-candidate run began from a host with no ownership manifest and
  no managed containers. The first preflight correctly rejected retained,
  unowned backup state without mutation. After the prior recovery data was
  preserved outside managed paths, the complete locally staged and verified
  draft set installed successfully with an anonymous pull of the digest-pinned
  image, real ACME, Caddy, relay, coturn, and device-package support.
- Repeating the identical bootstrap command selected the already-current path,
  left the environment and ownership manifests byte-identical, and verified the
  deployment. Supplying changed bootstrap identity data failed closed and left
  both files byte-identical. Doctor passed owned-file modes, secrets, Compose,
  service health, relay health, and trusted HTTPS/WebSocket routing.
- The real admin API rejected unauthenticated package generation, accepted an
  authenticated request, returned a version-matched package with `no-store,
  private`, and embedded a `Relays` entry and one-time `EnrollToken` without a
  `DeviceSecret`. The enrollment, session, and package were removed afterward.
- A live SQLite marker was created, captured by `backup`, deleted through the
  API, and restored by `restore`; API readback proved absence before restore and
  presence afterward. Admin reset made the old credential return `401`, allowed
  the new credential, and retained a verified pre-reset backup.
- A second off-host VPS completed authenticated relayed traffic through the
  public TURN endpoint over both UDP and TCP client transports. Each path sent
  and received five 100-byte messages through an external echo peer with zero
  loss. Only short-lived REST credentials crossed the SSH channel; the shared
  TURN secret never left the relay host and probe files were deleted.
- That external test exposed obsolete coturn 4.17 directives. The pinned image
  rejects `no-loopback-peers`, while CLI and DTLS are disabled by default and
  their negative options are deprecated. The generator now omits all three,
  retains explicit loopback/private `denied-peer-ip` ranges, and its rendered
  configuration started the pinned coturn image with no configuration warning.
- A later exact-source fresh-host run found that dedicated-host preflight
  checked TCP 443 but not the UDP 443 listener used by Caddy HTTP/3. The
  corrected wizard rejected independently occupied TCP and UDP 443 before
  creating managed state. After the unrelated listeners were stopped, the same
  verified asset set completed fresh install, real ACME, doctor, and an
  idempotent second bootstrap without changing secrets or ownership metadata.
- The real admin API rejected anonymous package generation and produced a
  version-matched, no-store personalized package for an authenticated session.
  A clean iOS install claimed its single-use enrollment, appeared pending,
  required explicit approval, and reconnected as an approved protocol-1
  device. Independent LAN control, relay HTTP control, toast, and the control
  page passed. Browser WebRTC rendered a live 834 by 1112 stream and one click
  emitted the expected pair of control DataChannel messages.
- Relay restart preserved the browser session, approved device identity, and
  live stream. Backup/restore recovered a deleted SQLite enrollment marker;
  admin reset invalidated the old password and sessions while preserving the
  device; keep-data and delete-data uninstall modes both removed the runtime
  and restored successfully from verified recovery backups.
- A qualification-only valid 0.3.1 target exercised a real newer-version relay
  upgrade while preserving SQLite state and the connected device. A deliberately
  mismatched 0.3.2 target then exposed that route verification accepted a
  healthy 0.3.1 runtime under a 0.3.2 ownership manifest. Setup now requires the
  runtime capability version to equal the managed release.
- The same mismatch exposed a second rollback defect when target and rollback
  used one image digest: state replacement could occur while the target still
  held SQLite/WAL handles, causing the persistence probe session to disappear
  after restart. All rollback paths now stop and remove the complete target
  stack before applying a snapshot. Real-host retest rejected the mismatch,
  completed automatic rollback, removed the recovery checkpoint, and passed
  doctor. The retained checkpoint from the first failed attempt also passed
  both `recover --dry-run` and `recover --yes`.

### Hosted workflow status

The repository was temporarily made public for qualification because the
private-repository Actions allowance was exhausted. The first exact-commit CI
and draft assembly at `9b648fb` passed, including all build, package, checksum,
provenance, and container smoke-test jobs. Independent verification of that
draft then found that qualification schema 1 could pass without
explicit evidence for certificate renewal, idempotent bootstrap, doctor,
authenticated package personalization, successful relay upgrade, or device
update and watchdog rollback. Commit `80021ff` replaces it with strict schema 2,
defines minimum evidence semantics for every check, and tests that every schema
field is represented in the mandatory failed-check set. The schema 1 draft was
deleted before publication.

Exact-commit CI then passed again for schema 2 candidate `c45b0c4`: Go tests,
vet, reachable-vulnerability scan, actionlint, both web builds, setup
cross-build, container build, and container smoke test all succeeded. Its
tag-bound workflow rebuilt and attested the multi-architecture OCI image, iOS
package, four Linux binaries, and complete seven-file draft release set. An
independent download verified every checksum, ELF architecture, public-package
gate, and absence of qualification host data or relay secrets.

Sigstore verification enforced the exact draft workflow, tag ref, source
commit, repository identity, GitHub-hosted runner, and SHA-256 subject for all
seven schema 2 draft assets. The new OCI index provenance bundle was retrieved
by digest from the GitHub Attestations API and passed the same policy against
GitHub's trusted root with an isolated empty Docker credential configuration.
API readback confirmed the repository was returned to private immediately after
the workflow.

The GHCR package was subsequently made intentionally public while the source
repository remained private. A later exact tagged candidate passed CI and draft
assembly again. With an empty Docker configuration, independent checks read the
OCI index and pulled both `linux/amd64` and `linux/arm64` manifests by digest.
The index contained two BuildKit attestation manifests; anonymous inspection
returned two SPDX 2.3 documents. GitHub/Sigstore verification bound the OCI
provenance and all seven draft assets to the exact tag, source commit, hosted
draft workflow, repository, and SHA-256 subjects. Every draft checksum and the
public package release gate passed.

Real-host testing then found and fixed idempotent bootstrap flag handling,
backup file-mode preservation under an operator `umask 077`, and the obsolete
coturn options described above. Local release review then found and fixed the
missing durable update-signing key and managed catalog wiring. Each discovery
invalidated the prior draft rather than weakening qualification. Only a later
tag rebuild from the corrected source is eligible; exact runtime checks must be
repeated before a report can be signed.

### Passed on a physical iOS 14 device

- The installed iOS 14 package exposed the transactional updater binary, pinned
  public key, protocol `1.0` capabilities, SpringBoard IPC, LAN HTTP service,
  and one authenticated relay connection at the same time. The updater state
  directory was root-owned and mode `0700`; no relay credential was read or
  copied during qualification.
- Two signed debug-package updates completed through the detached updater's real
  `dpkg -r` plus `dpkg -i` path. The latest transaction moved from package
  revision 315 to 316, reported `complete`, and left the daemon version,
  SpringBoard IPC, LAN service, and relay connection healthy. No updater or
  watchdog process remained after commit.
- A qualification-only package whose runtime deliberately failed verification
  exercised the external watchdog rollback. Device logs show the target package
  was installed, removed, and replaced by the verified previous package; the
  transaction recorded `rollback_complete`. A later successful update confirms
  the device remained recoverable and paired.
- These tests qualify the device transaction design and real iOS execution path.
  They used signed debug revisions, not the immutable public `v0.3.0` candidate,
  so they do not satisfy the publication report's exact-artifact device checks.

### Final `v0.3.0` qualification

The exact tagged source `13c8845c24599f3c78cf4e32958bb174c2bd92b8`
completed the remaining gates on 2026-08-23:

- Exact-commit CI and tag-bound draft assembly passed. The seven build assets
  and multi-architecture OCI image passed checksum, architecture, public-package,
  repository-bound Sigstore provenance, hosted-runner, source-ref, source-digest,
  and SBOM verification. Anonymous pulls resolved both relay architectures from
  the qualified OCI digest.
- A clean dedicated-domain host passed bootstrap and repeat bootstrap, trusted
  ACME issuance and forced renewal, HTTPS/WSS security checks, authenticated TURN
  over UDP and TCP, forced-TURN browser media/control, package personalization,
  enrollment, relay and independent LAN control, relay restart, doctor,
  backup/restore, successful upgrade, automatic rollback, interrupted recovery,
  admin reset, and both uninstall retention modes.
- The exact public `0.3.0` device package updated a physical rootful iOS 14
  arm64e device from `0.2.9`. The detached updater verified daemon version,
  SpringBoard IPC, LAN control, and relay reconnect before reporting `complete`.
  A separately signed manifest containing an intentionally invalid target then
  exercised clean-install failure and external-watchdog rollback; the device
  returned to exact `0.3.0` with LAN and relay control connected.
- The privacy-safe schema 2 qualification report was bound to the final source,
  OCI digest, and exact `SHA256SUMS`, validated by the repository verifier, and
  included in the immutable release without host or device identifiers.
- GitHub published and locked `v0.3.0`, promoted `rctl-relay:0.3.0` to the
  qualified OCI digest, and generated the signed release attestation. Every
  release asset was then downloaded without authentication and passed checksum
  plus `gh release verify-asset`; `gh release verify` and version-tag digest
  verification also passed.

The first publication job reported a post-publication failure because it asked
GitHub for the asynchronous release attestation immediately after locking the
release. The attestation appeared normally and all independent checks passed.
The workflow now polls for that bounded eventual-consistency window so later
releases do not report the same false failure. No release asset or tag was
replaced during recovery.

This qualifies the `v0.3.0` dedicated-domain profile on the tested platform.
The portability and bare-IP profiles retain their separate gates; this record
does not generalize support beyond the matrix in `PORTABILITY.md`.

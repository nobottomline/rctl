# Internet Relay Plan

The public release `.deb` is LAN-only. It must not contain a relay domain, VPS IP,
admin secret, enrollment token, or any maintainer-owned infrastructure value.

Internet access is opt-in through a per-user package generated after the normal
build. The generated package embeds only that user's relay URL and enrollment
token, so it must never be published as a GitHub release artifact.

## User Flow

The supported release flow is:

1. User deploys their own relay on a domain with HTTPS/WSS using the release
   bootstrap and `rctl-setup`. The bootstrap also supplies the version-matched,
   verified public LAN-only package to the wizard.
2. User opens `https://rctl.example.com/admin`, chooses **Pair device**, enters a
   display name, and downloads the generated private `.deb`.
3. User installs that one package on the jailbroken iPad. No settings page,
   token entry, or other on-device setup exists.
4. The device appears as pending in relay admin. User approves it, after which
   the one-time enrollment token is replaced by a long-lived per-relay device
   secret.
5. Local LAN control continues to work independently; remote control uses
   `https://rctl.example.com/control/devices/{device_id}`.

The personalized download is generated in bounded memory and is never stored on
the VPS. It embeds only the user's relay URL, one-time enrollment token, and
device display name. It is never a GitHub Release asset.

### Package variants

An advanced deployment may load two independent public bases:
`RCTL_RELAY_PUBLIC_PACKAGE` for `iphoneos-arm` (rootful), and optional
`RCTL_RELAY_ROOTLESS_PACKAGE` for `iphoneos-arm64` (ordinary Dopamine rootless).
Use absolute paths readable by the relay process; container deployments must
mount the files explicitly. Startup rejects a path containing the other
architecture. The setup/release bootstrap can provision both public artifacts
when the signed release set includes them; direct wizard invocation accepts
`--public-package` and `--rootless-public-package`. See `SETUP.md` for owned
paths and upgrade requirements. Runtime qualification remains separate from
package provisioning.

For an existing systemd deployment, add the optional package path in a separate
service drop-in instead of rewriting the secret environment file. Verify that
the actual service account can traverse every parent directory and read the
public DEB before restarting. A dedicated public-package directory can use
`0755` with a root-owned `0644` DEB; do not put personalized packages or secrets
there. A root-owned `0700` directory makes the package unreadable to an
unprivileged relay even when the DEB itself is `0644`.

Back up the current service configuration and database, and use a timed rollback
for this configuration change. After restart, verify trusted external HTTPS,
the advertised architecture, and the existing approved devices' authenticated
tunnels before accepting it. Restore the previous drop-in state on failure;
adding a public package does not require replacing the binary or database.

`GET /api/admin/status` reports `device_packages` as architecture/version pairs.
Pair device offers only those variants. `POST /api/admin/device-package` accepts
`architecture`; omission preserves the rootful API contract. A missing requested
variant fails before an enrollment is created, without choosing another package.
The download filename uses the actual Debian architecture. Neither selection
nor personalization enables the rootless transactional updater; see `ROOTLESS.md`.

Both personalizers reject an existing relay plist (including a relocated copy)
and mismatched daemon layout. The injected plist is mode `0600` at the shared
unprefixed identity path. The local CLI also writes private output files with
mode `0600`. Do not use personalized packages as public base artifacts.

### Advanced manual flow

Maintainers and custom deployments can still run the lower-level flow:

1. Deploy the relay manually on a domain with HTTPS/WSS.

   ```sh
   cd relay
   cp .env.example .env
   $EDITOR .env
   docker compose up -d --build
   ```

   Put Caddy, Nginx, or another TLS reverse proxy in front of
   `127.0.0.1:8080`. The repository includes production-oriented examples:
   `relay/Caddyfile.example`, `relay/nginx.conf.example`, and
   `relay/nginx_proxy_params.example`.

2. Open the admin panel and create an enrollment token:

   ```text
   https://rctl.example.com/admin
   ```

   The admin panel supports login, device listing, enrollment creation, approve,
   and revoke. The same operations are also available over HTTP API:

   ```sh
   curl -sS -c /tmp/rctl.cookies \
     -H 'Content-Type: application/json' \
     -d '{"secret":"your-admin-secret"}' \
     https://rctl.example.com/api/admin/login

   curl -sS -b /tmp/rctl.cookies \
     -X POST https://rctl.example.com/api/admin/enrollments
   ```

3. Create a local device package config:

   ```sh
   cp relay.env.example relay.env
   $EDITOR relay.env
   ```

   Example:

   ```text
   RELAY_URL=wss://rctl.example.com/device
   ENROLL_TOKEN=token-returned-by-the-relay
   DEVICE_NAME=iPad Air 3
   ```

4. Build a private relay-enabled package:

   ```sh
   make package-relay
   ```

5. Install the generated package from `personalized/`.
6. The device appears in the relay admin panel as pending.
7. Approve the device from the browser. After approval, the relay issues a
   long-lived device secret and the enrollment token is no longer accepted.
8. Open the relay-hosted control page:

   ```text
   https://rctl.example.com/control/devices/{device_id}
   ```

   The relay serves the same browser client as local LAN mode, but injects
   authenticated proxy and stream paths for that device.

The iPad does not need any on-device setup after installing the personalized
package. The package installs the relay config file and the existing `postinst`
reloads `rctld`, so the daemon reads the config on startup.

`scripts/personalize_deb.sh` is the lower-level command behind
`make package-relay`. It can still be used directly by automation or CI.

The [setup wizard](SETUP.md) is the recommended self-hosted install path. For
an operator-managed host, the relay is a normal Go binary that can also run
under Docker Compose or systemd; see
[Manual VPS Deployment](#manual-vps-deployment-unmanaged).

## Versions and updates

The device hello advertises daemon/browser versions, protocol major/minor, and
feature flags. Relay stores that snapshot and the admin panel warns about legacy
or incompatible devices. Missing protocol metadata from pre-negotiation builds
is temporarily treated as protocol major 1 so the relay can be upgraded first;
future explicit major mismatches are rejected without consuming an enrollment
token.

One-click device updates are optional. Set
`RCTL_RELAY_UPDATE_MANIFEST_URL` only after publishing a catalog signed by the
public key pinned in the package. The admin update action remains hidden when it
is unset. See `docs/UPDATES.md` for release generation, rollback invariants, and
the device verification sequence.

## Manual VPS Deployment (unmanaged)

The [setup wizard](SETUP.md) is the recommended deployment: it owns TLS, TURN,
backups, upgrades, and recovery. Use this section only for an operator-managed
host that the wizard does not own. Once a host has a wizard ownership manifest,
use `rctl-setup upgrade` instead of any manual step below.

### Docker Compose

```sh
cd relay
cp .env.example .env
openssl rand -base64 48
openssl rand -base64 48
$EDITOR .env
docker compose up -d --build
```

Set these values in `.env`:

```text
RCTL_RELAY_PUBLIC_URL=https://rctl.example.com
RCTL_RELAY_ADMIN_SECRET=<first openssl value>
RCTL_RELAY_SESSION_SECRET=<second openssl value>
RCTL_RELAY_TRUST_PROXY_HEADERS=1
RCTL_RELAY_ALLOW_INSECURE=0
```

`compose.yaml` publishes the relay only on `127.0.0.1:8080`. Keep it that way
on a public VPS. The public internet should reach only the TLS reverse proxy on
ports 80 and 443.

### Binary/Systemd Deployment

Use this when Docker is unavailable or the VPS already runs another service on
ports 80/443. The relay can run as a normal Linux binary behind a dedicated
Nginx TLS proxy.

Build the binary from the repository:

```sh
cd relay
( cd web-admin && npm ci && npm run build )
GOOS=linux GOARCH=amd64 CGO_ENABLED=0 \
  go build -trimpath -ldflags='-s -w' -o rctl-relay ./cmd/rctl-relay
```

Install on the VPS:

```sh
sudo install -m 0755 rctl-relay /usr/local/bin/rctl-relay
sudo useradd --system --home-dir /var/lib/rctl-relay --shell /usr/sbin/nologin rctl-relay
sudo install -d -m 0750 -o rctl-relay -g rctl-relay /var/lib/rctl-relay
sudo install -d -m 0755 /opt/rctl-relay
( cd ../web && npm ci && npm run build )
sudo rm -rf /opt/rctl-relay/web
sudo cp -R ../web/dist /opt/rctl-relay/web
sudo install -d -m 0700 /etc/rctl-relay
sudo cp rctl-relay.env.example /etc/rctl-relay/relay.env
sudo chmod 0640 /etc/rctl-relay/relay.env
sudo chown root:rctl-relay /etc/rctl-relay/relay.env
sudo $EDITOR /etc/rctl-relay/relay.env
sudo cp rctl-relay.service.example /etc/systemd/system/rctl-relay.service
sudo systemctl daemon-reload
sudo systemctl enable --now rctl-relay
```

For a normal clean domain, set:

```text
RCTL_RELAY_LISTEN=127.0.0.1:8080
RCTL_RELAY_PUBLIC_URL=https://rctl.example.com
```

and use the regular Caddy or Nginx examples below.

For a side-by-side VPS where another process already owns 80/443, use a
dedicated TLS port:

```text
RCTL_RELAY_LISTEN=127.0.0.1:18080
RCTL_RELAY_PUBLIC_URL=https://rctl.example.com:9443
```

Then install the dedicated Nginx proxy:

```sh
sudo cp nginx_proxy_params.example /etc/nginx/rctl_proxy_params
sudo cp nginx_dedicated_tls.conf.example /etc/nginx/rctl-relay-nginx.conf
sudo $EDITOR /etc/nginx/rctl-relay-nginx.conf
sudo cp rctl-relay-proxy.service.example /etc/systemd/system/rctl-relay-proxy.service
sudo systemctl daemon-reload
sudo systemctl enable --now rctl-relay-proxy
```

The dedicated proxy runs its own Nginx master with `-c
/etc/nginx/rctl-relay-nginx.conf`, so it does not start or reload the system's
default Nginx configuration. That matters on shared VPS hosts where the default
Nginx config may contain `listen 80` blocks that would conflict with an existing
service.

### Caddy

Use Caddy when possible. It gets and renews certificates automatically.

```sh
sudo cp relay/Caddyfile.example /etc/caddy/Caddyfile
sudo $EDITOR /etc/caddy/Caddyfile
sudo systemctl reload caddy
```

The Caddy example overwrites forwarding headers before traffic reaches the
relay, so `RCTL_RELAY_TRUST_PROXY_HEADERS=1` is safe with that topology.

### Nginx

Nginx is also supported, but certificate automation is separate.

```sh
sudo cp relay/nginx_proxy_params.example /etc/nginx/rctl_proxy_params
sudo cp relay/nginx.conf.example /etc/nginx/sites-available/rctl
sudo ln -s /etc/nginx/sites-available/rctl /etc/nginx/sites-enabled/rctl
sudo nginx -t
sudo systemctl reload nginx
```

The Nginx example overwrites `X-Forwarded-For` and `X-Real-IP` with
`$remote_addr`; do not replace that with `$proxy_add_x_forwarded_for`.

### Smoke Checks

Before touching a VPS, run the local relay smoke test:

```sh
make smoke-relay
```

It starts a temporary local relay, creates an enrollment, connects a synthetic
device, approves it, checks the control page, HTTP tunnel, stream tunnel,
sessions API, and device revocation.

After DNS and TLS are active:

```sh
curl -fsS https://rctl.example.com/healthz
curl -I https://rctl.example.com/admin
```

Then open:

```text
https://rctl.example.com/admin
```

Choose **Pair device**, download and install the private package, approve the
pending device, then use the `Open` button in the admin panel. On a manual
deployment without a wizard-provisioned public package, create an enrollment
token and use `make package-relay` instead.

### Production Checklist

- DNS `A`/`AAAA` record points to the VPS.
- Only ports 80 and 443 are public; relay port 8080 is bound to `127.0.0.1`.
- `RCTL_RELAY_PUBLIC_URL` is the final `https://` origin that browsers use,
  with no path, query, fragment, or credentials; the relay refuses to start
  otherwise.
- `RCTL_RELAY_ALLOW_INSECURE=0`.
- `RCTL_RELAY_TRUST_PROXY_HEADERS=1` only when using a proxy config that
  overwrites `X-Forwarded-For` and `X-Real-IP`.
- `RCTL_RELAY_ADMIN_SECRET` and `RCTL_RELAY_SESSION_SECRET` are long random
  values and are not reused anywhere else.
- Public `.deb` files come only from the tag-bound release workflow; see
  [RELEASING.md](RELEASING.md) and [QUALIFICATION.md](QUALIFICATION.md). Never
  upload a locally built package to a release.
- The private relay-enabled `.deb` from `personalized/` is never uploaded to a
  public release.

To replace the relay binary and control client on an unmanaged systemd host
with backup, acceptance checks, and automatic rollback, use
`scripts/deploy-relay.sh`; see [RELEASING.md](RELEASING.md#relay-candidate-and-unmanaged-vps-deploy).

## Single Domain Routing

One domain is enough, even for many devices:

```text
https://rctl.example.com/healthz
https://rctl.example.com/api/admin/login
https://rctl.example.com/api/admin/devices
https://rctl.example.com/api/admin/sessions
https://rctl.example.com/control/devices/{device_id}
https://rctl.example.com/proxy/devices/{device_id}/v1/info
https://rctl.example.com/stream/devices/{device_id}/stream
https://rctl.example.com/api/controller/devices
wss://rctl.example.com/device
wss://rctl.example.com/client/devices/{device_id}
wss://rctl.example.com/api/controller/devices/{device_id}/signal
```

The relay stores devices in SQLite and keeps online WebSocket connections in
memory by `device_id`. Hundreds of mostly idle devices are realistic on a small
VPS. Video traffic is the real limit: active viewers consume bandwidth and CPU
because the relay forwards encrypted streams between browser and device.

`RCTL_RELAY_DB` defaults to `./data/rctl-relay.db`. For a database outside the
working directory, set an absolute path. The relay creates missing parent
directories with private permissions. Relative directory creation stays
within the working directory. SQLite handles `file:` URIs directly, so create
their parent directories before startup.

Subdomains are not required. They can be added later for hosted multi-tenant
deployments, but path-based routing is simpler and better for self-hosted users.

## HTTP Tunnel

The relay exposes an authenticated request/response tunnel:

```text
/proxy/devices/{device_id}/{local_path...}
```

Example:

```sh
curl -b cookies.txt \
  https://rctl.example.com/proxy/devices/ipad-air-3/v1/info
```

The relay sends a bounded `http_request` message to the online device over the
device WebSocket. `rctld` performs the request against its local LAN server at
`http://127.0.0.1:8080/{local_path...}` and returns `http_response`. This is for
normal REST/control requests first. Long-lived streaming endpoints such as
`/stream` need a separate streaming tunnel so one large response cannot block the
control plane.

Chunked responses are reassembled per request id up to a 128 MB backstop, and
one device connection holds at most 128 concurrent tunnel requests and 256 MB
of accumulated response bytes in total. A response or connection that crosses
its limit fails with `502 device_response_too_large` instead of delivering a
truncated body; further concurrent tunnel requests are answered with
`503 device_busy`. Large downloads belong on the stream tunnel, not this one.

## Stream Tunnel

Long-lived streams use a separate authenticated endpoint:

```text
/stream/devices/{device_id}/{local_path...}
```

Example:

```sh
curl -b cookies.txt \
  https://rctl.example.com/stream/devices/ipad-air-3/stream
```

The relay sends `stream_open` over the device WebSocket. `rctld` opens the local
LAN stream at `http://127.0.0.1:8080/{local_path...}` using a streaming
`NSURLSessionDataDelegate` and forwards `stream_start`, `stream_chunk`, and
`stream_end` messages back to the relay. If the browser disconnects, the relay
sends `stream_cancel` so the device closes the local stream.

The same tunnel carries large file downloads from
`/v1/pull_stream?path=...`. The device opens the file once, validates it as a
regular file, and forwards it with a fixed 64 KiB read buffer. `rctld` pauses the
local `NSURLSession` while each relay WebSocket chunk is in flight; the relay
then streams each chunk directly to the HTTP response. `Content-Length` and a
sanitized `Content-Disposition` are propagated only after header validation, so
the browser download manager can write incrementally without a whole-file
allocation in the device, relay, or control page.

For video, this stream tunnel is a compatibility and debug path. It is reliable
and TCP-based, so it is not the preferred production transport for internet video.
The current low-latency path is WebRTC via `libdatachannel` in `rctld`:
H.264 RTP video track plus DataChannels for input/audio/bounded file operations.
The Go relay is kept for auth, signaling, TURN coordination, large-download
streaming, HTTP/terminal fallback, and admin operations. See `docs/TRANSPORT.md`
before working on video latency.

The local LAN/USB server remains independent and enabled by default. Installing
a relay-enabled package does not itself disable or replace
`http://<ipad-ip>:8080` or `http://localhost:8080` over USB forwarding. Only the
explicit Relay-only admin action changes its bind address.

## Relay-Hosted Web Client

The relay can serve the same control client used by the local `.deb`:

```text
/control/devices/{device_id}
```

This route requires an authenticated admin browser session and an approved
device. It reads the built control client from `RCTL_RELAY_WEB_DIR/index.html`
normally `web/dist/index.html` in development or `/app/web/index.html` in the
Docker image, then injects:

```text
RCTL_PROXY_BASE=/proxy/devices/{device_id}
RCTL_STREAM_BASE=/stream/devices/{device_id}
RCTL_TERM_WS_BASE=/term/devices/{device_id}
RCTL_RELAY_DEVICE_ID={device_id}
RCTL_WEBRTC=0|1
```

The control client is a single-file Vite build, so `/vendor/*` is no longer part
of the runtime surface. The normal released LAN package stages the same
`web/dist/index.html` to `/var/mobile/rctl/index.html` without injected globals,
so all local paths keep going directly to `rctld`.

In Docker, `web/` is built in a Node stage and `web/dist/` is copied into the
runtime image as `/app/web`, so `RCTL_RELAY_WEB_DIR=/app/web`.
When running the Go binary directly, set `RCTL_RELAY_WEB_DIR` to the repository
`web/dist/` directory if the default `../web/dist` does not match your working
directory.

## Browser Sessions

Admin browser sessions are stored server-side in SQLite and authenticated with
`HttpOnly` cookies. The admin panel shows active sessions, marks the current
browser, and can revoke another session or every other session. The API also
supports revoking all sessions, which clears the current browser cookie too:

```text
GET  /api/admin/sessions
POST /api/admin/sessions/{session_id}/revoke
POST /api/admin/sessions/revoke-others
POST /api/admin/sessions/revoke-all
```

## Controllers, Tokens And History

Controllers (native iOS/Android clients), enrollment tokens, and browser sessions
share one state model: active, revoked, deleted. Revoke stops access; delete
removes the record from its list and is only accepted for revoked controllers
and for used, expired or revoked tokens. Sessions are deleted on revoke or
expiry and have no history. The activity feed keeps every event with a snapshot
of who acted (browser fingerprint of the admin session, or controller name), so
deleting an object never blanks its history.

```text
GET  /api/admin/controllers                     list with reported device profile
POST /api/admin/controllers/{id}/rename
POST /api/admin/controllers/{id}/revoke
POST /api/admin/controllers/{id}/delete         409 controller_active unless revoked
POST /api/admin/controllers/clear-history
POST /api/admin/enrollments/{id}/revoke
POST /api/admin/enrollments/{id}/delete         409 enrollment_active unless terminal
POST /api/admin/enrollments/clear-history
```

`RCTL_RELAY_HISTORY_RETENTION` (default `720h`) removes revoked controllers and
terminal tokens automatically once they are older than the window; `0` disables
the purge. Audit history is bounded by row count only. The admin history
retains request details. Process audit logs contain only the event and actor
kind so log forwarding does not copy session identifiers or request data.

A controller with the `relay.admin` scope reaches the same operations under
`/api/controller/admin/` with a signed request instead of a cookie. Login,
logout and revoke-others stay browser-only. See
[Relay Administration](CONTROLLER-AUTH.md#relay-administration).

## Users Without a Domain

Production remote control should use a domain with trusted TLS. Browser
WebSockets, cookies, and user trust are all cleaner with `https://` and `wss://`.

For users who only have a VPS IP:

- recommended: buy/use any cheap domain and point an `A` record to the VPS;
- acceptable advanced option: use a tunnel provider that gives a trusted HTTPS
  hostname;
- local/dev only: set `RCTL_RELAY_ALLOW_INSECURE=1` and use `http://IP:PORT`,
  but do not expose that mode to the public internet.

The project should not document plain public HTTP as a safe setup.

## Implementation Choice

The relay is written in Go. Rust would also be valid, but Go is the better fit
for this self-hosted relay right now: simple HTTP/WebSocket server code, one
portable binary, fast iteration, easy Docker builds, and a lower maintenance
burden for open source users. The latency-sensitive media path can still evolve
to WebRTC/datachannel later; the relay remains useful for auth, signaling, and
fallback forwarding. The detailed transport decision and migration plan live in
`docs/TRANSPORT.md`.

## Device Config

Personalized packages place this file on the device:

```text
/var/mobile/Library/Preferences/com.greatlove.rctl.relay.plist
```

Current multi-relay schema:

```text
Enabled       bool    true to enable internet relay mode
DeviceID      string  one stable id generated on-device and shared across relays
DeviceName    string  optional display name
LocalAccessEnabled bool  true/default for LAN + relay; false binds HTTP to loopback
Relays        array   independent relay entries (up to 16 from the packaging helper)
  Enabled     bool    false disables only this relay
  RelayURL    string  unique wss:// device endpoint
  EnrollToken string  one-time token issued by this relay, minimum 32 chars
  DeviceSecret string long-lived secret issued by this relay after approval
```

`DeviceID` must be URL-safe: ASCII letters, digits, `.`, `_`, or `-`, up to 80
characters. Empty IDs are generated by the device/relay.

`rctld` opens one independently supervised outbound WebSocket for every enabled
entry. Each relay has its own enrollment/device secret and reconnect backoff;
failure of one does not disconnect the others or change the configured local-access policy. WebRTC session
ids are namespaced inside the daemon so unrelated relay servers cannot collide.
When a relay sends `approved`, only that entry is updated and its enrollment token
is removed.

The old top-level `RelayURL`/`EnrollToken`/`DeviceSecret` schema remains accepted
for existing installations. New personalized packages emit `Relays`. Add another
server with `RELAY_2_URL` and `RELAY_2_ENROLL_TOKEN` in `relay.env` (numbered entries
through 16 are supported), then rebuild the private package.

Package installation merges relay entries by endpoint instead of replacing the
whole configuration. Installing a personalized package from a different relay
adds that connection; it does not move the device away from its existing relay.
For an already paired endpoint, the installed `DeviceSecret`, per-relay enabled
state, and display name win over a package's enrollment token. A pending entry
can receive a renewed token. Device-wide `DeviceID`, `Enabled`, and
`LocalAccessEnabled` remain unchanged. Endpoint comparison normalizes host case
and the default WSS port, while keeping different paths distinct.

The package scripts use the daemon's offline `--preserve-relay-config` and
`--merge-relay-config` operations. These parse XML and binary plists, bound the
input to 1 MiB and the merged list to 64 entries, write mode-0600 files atomically,
and consume the transaction backup after a successful merge. Invalid files,
duplicate endpoints, unsafe links, or a failed write stop the transaction;
they never silently replace established credentials. The temporary backup path
remains compatible with older package scripts during the first upgrade.
Public packages still contain no relay configuration and preserve existing
connections during upgrades.

### Local network policy

The security model, operator guidance, and SSH recovery for both package lanes
are in [SECURITY.md](SECURITY.md#local-network-policy). This section covers the
device configuration and API contract.

Relay packages preserve direct LAN control by default. For an approved online
device, the admin device menu can switch between `LAN + Relay` and `Relay only`.
The latter persists `LocalAccessEnabled=false` and restarts `rctld`; its HTTP
service then listens on `127.0.0.1:8080`, which remains reachable by the relay's
on-device tunnel but not by network peers. The device rejects this transition
unless at least one enabled relay entry already contains a long-lived
`DeviceSecret`.

The mutation uses `POST application/json` and a short-lived confirmation token
bound to `local_access:relay-only` or `local_access:lan`. The product UI exposes
it to authenticated relay administrators through the normal device proxy. A
daemon restart causes a brief expected offline/reconnect interval. The value is
device-wide and preserved by public upgrades and additional relay enrollment.

## Security Rules

- Use a domain and TLS. The device endpoint must be `wss://`.
- Never put secrets in committed files, release packages, screenshots, or logs.
- Audit logs should record security events, device/session ids, and remote IPs,
  but never admin secrets, enrollment tokens, device secrets, or cookies.
- Do not use URL query parameters for browser secrets.
- Enrollment tokens should be short-lived and single-use.
- Browser auth should use an admin login and `HttpOnly Secure SameSite` cookies.
- SameSite does not stop sibling-subdomain requests, so admin routes enforce a
  same-origin check. See [Admin origin policy](#admin-origin-policy).
- The relay must support revoking browser sessions and devices.
- Rate-limit login, enrollment, and device claim attempts.
- Leave `RCTL_RELAY_TRUST_PROXY_HEADERS=0` unless the relay is reachable only
  through a reverse proxy that sanitizes `X-Forwarded-For` and `X-Real-IP`.
- Current app-level rate limits:
  - `RCTL_RELAY_LOGIN_MAX` / `RCTL_RELAY_LOGIN_WINDOW`
  - `RCTL_RELAY_ADMIN_MAX` / `RCTL_RELAY_ADMIN_WINDOW`
  - `RCTL_RELAY_DEVICE_MAX` / `RCTL_RELAY_DEVICE_WINDOW`
  - `RCTL_RELAY_CONTROLLER_ADMIN_MAX` / `RCTL_RELAY_CONTROLLER_ADMIN_WINDOW`
    (pre-authentication budget for native relay administration, default 600/min)
- Keep reverse-proxy or firewall rate limits as an outer layer too.

### Admin origin policy

`RCTL_RELAY_PUBLIC_URL` is the only origin the admin UI and the admin-opened
control page work from. The relay canonicalizes it the way browsers serialize
`Origin`: lowercase scheme and host, compressed IPv6 in brackets, no trailing
slash, and no default port (`https://rctl.example.com:443/` becomes
`https://rctl.example.com`; `https://[::1]:8443` stays as is).

Every admin-authenticated `POST`, the admin login, the device tunnels
(`/proxy`, `/stream`, `/term`, `/signal`, `/client`), and `/control` reject a
browser request with `403 origin_rejected` when:

- its `Origin` differs from the canonical public origin. Opening the admin page
  through a LAN address, another hostname, or another port therefore fails at
  login: with `PublicURL=https://rctl.example.com`, a page loaded from
  `http://192.168.1.20:8080` or `http://localhost:8080` cannot sign in, and
  `127.0.0.1` and `localhost` are different origins;
- `Origin` is present but empty, or repeated;
- `Sec-Fetch-Site` is `cross-site`, including a link to `/control/devices/...`
  followed from another site;
- on tunnels and `/control` only, `Sec-Fetch-Site` is `same-site`. A page on a
  sibling subdomain such as `https://admin.example.com` cannot open, redirect
  to, or fetch `https://rctl.example.com/control/devices/...`, even though the
  session cookie would be sent.

Requests without `Origin` and Fetch Metadata (curl, the setup wizard, release
scripts) and address-bar or bookmark navigation (`Sec-Fetch-Site: none`) are
unaffected. Guest routes apply the same comparison but always require
`Origin`. Behind a reverse proxy or the Vite dev server, set `PublicURL` to the
address in the browser's address bar, not the backend's listen address.

## Git Hygiene

Ignored local files include:

```text
.env
.env.*
relay.env
*.secret
*.token
personalized/
relay-config.plist
```

Public release packages are built only by the tag-bound release workflow,
which audits them before assembling the draft; see [RELEASING.md](RELEASING.md).
For a locally built test artifact, `make release-check` (or
`scripts/release_check.sh PATH.deb`) confirms that it is a clean public package
rather than output of `make package-relay` or `scripts/personalize_deb.sh`.
Never upload such a local artifact to a release.

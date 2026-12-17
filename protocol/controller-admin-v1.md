# Native Relay Administration v1

These additive endpoints let a paired native controller administer the relay it
is paired with. They use the existing controller request proof (opaque access
bearer token plus fresh P-256 timestamp, nonce and signature headers; see
[CONTROLLER-AUTH.md](../docs/CONTROLLER-AUTH.md#tokens-and-request-proof)). They
never accept the relay admin secret, a browser session cookie, a guest cookie,
or credentials in a query string.

## Authority

Administration requires the controller scope `relay.admin`. It is separate from
every device scope and is never part of a preset: the browser administrator
selects it explicitly when creating a pairing or editing permissions.

- Only a password-authenticated browser admin session may add or remove
  `relay.admin`, at pairing creation or in the permissions editor. A controller
  caller that includes `relay.admin` in a new pairing, or whose permission edit
  would add or remove it on any controller (itself included), receives
  `403 relay_admin_requires_browser`. Its other scope changes are unaffected.
- A `relay.admin` controller may pair new controllers with device scopes, edit
  device scopes, rename, revoke and delete controllers, and revoke browser admin
  sessions. Revocation only removes access, so it is not restricted to the
  browser: an owner can revoke a lost admin phone from another phone. The
  password-authenticated browser remains the final authority: revoking every
  browser session never changes the admin secret.
- `relay.admin` is a relay authority, not a device authority. It is never
  forwarded to devices in the signaling open envelope and grants no WebRTC
  channel.
- There is no generic device tunnel. Device information and the two device
  mutations below are typed relay operations with fixed daemon paths; arbitrary
  `/proxy`, `/stream`, `/term` and `/client` routes stay browser-only.

Revoking the controller, removing `relay.admin` or deleting the profile ends
administrative access on the next request, because every request re-reads the
controller's current scopes.

## Negotiation

The relay advertises `controller.relay_admin_v1` in `/v1/capabilities`
`features`. The native app shows administration only when that feature is
present and `GET /api/controller/me` lists `relay.admin`. Clients ignore scope
strings they do not recognize instead of rejecting the profile, so a newer
relay can add scopes without breaking an older app. A UI flag is never
authorization: the relay checks the scope on every request.

## Endpoints

All paths are under `/api/controller/admin`. Responses and request bodies are
identical to the browser admin route with the same suffix under `/api/admin`
unless stated otherwise; that shared handler is the single implementation.
POST bodies are JSON with `Content-Type: application/json`; an empty body is
sent as `{}`.

| Method and path | Browser equivalent | Notes |
|---|---|---|
| `GET status` | `GET /api/admin/status` | |
| `GET updates` | `GET /api/admin/updates` | |
| `POST updates/{check,install,policy}` | same | |
| `GET sessions` | same | `current` is always `false` |
| `POST sessions/{id}/revoke` | same | never sets or clears a cookie; `current_revoked` is `false` |
| `POST sessions/revoke-all` | same | browser sessions only |
| `GET audit?limit=&before_id=` | `GET /api/admin/audit` | `limit` 1...500, default 100; `before_id` returns older rows |
| `GET devices` | `GET /api/admin/devices` | all statuses, unlike `/api/controller/devices` |
| `POST devices/{id}/{approve,revoke,delete,update}` | same | |
| `GET enrollments` | same | |
| `POST enrollments` | same | token returned once |
| `POST enrollments/{id}/{revoke,delete}`, `POST enrollments/clear-history` | same | |
| `POST device-package` | same | binary `.deb`, `Content-Disposition` filename |
| `GET controllers` | same | |
| `POST controller-pairings` | same | `relay.admin` rejected, see Authority |
| `POST controller-pairings/{id}/revoke` | same | |
| `POST controllers/{id}/{rename,permissions,revoke,delete}`, `POST controllers/clear-history` | same | permission edits keep `relay.admin` membership |
| `GET guest-grants` | same | |
| `POST guest-grants`, `POST guest-grants/{id}/{permissions,revoke,delete}`, `POST guest-grants/revoke-all` | same | invitation URL returned once |
| `GET devices/{id}/info` | `GET /proxy/devices/{id}/v1/deviceinfo` | typed, see below |
| `GET devices/{id}/diagnostics` | `GET /proxy/devices/{id}/v1/diagnostics` | typed |
| `GET devices/{id}/update-status` | `GET /proxy/devices/{id}/v1/update_status` | typed |
| `GET devices/{id}/local-access` | `GET /proxy/devices/{id}/v1/local_access` | typed |
| `POST devices/{id}/local-access` | confirmation + `POST /proxy/devices/{id}/v1/local_access` | body `{"enabled":bool}` |
| `POST devices/{id}/respring` | confirmation + `POST /proxy/devices/{id}/v1/respring` | body `{}` |

Login, logout and `sessions/revoke-others` have no controller equivalent:
a controller holds no browser session.

## Typed Device Operations

The relay resolves the device, requires it to be online and approved, and calls
one fixed daemon path through the authenticated device connection. Device
responses are bounded to 1 MiB of JSON. A 2xx device reply is returned
unchanged with the same status. A 4xx device reply returns the same status and
the device's `{"error": "..."}` code when it is a short snake_case string,
otherwise `device_rejected_request`. Transport failures return
`502 device_unreachable` and timeouts `504 device_timeout`; an offline device
returns `404 device_offline`, an unapproved one `403 device_not_approved`.

`POST local-access` requires the device feature `network.local_access_policy`
(`409 device_local_access_not_supported` otherwise). The relay obtains a
single-use daemon confirmation for `local_access` with target `lan` or
`relay-only` and immediately spends it on `POST /v1/local_access`. `POST
respring` does the same with action `respring` and target `SpringBoard`. The
confirmation token never leaves the relay. Each successful mutation writes an
audit event (`admin_device_local_access_changed` with `mode`,
`admin_device_respring_requested`) without tokens or request bodies.

## Audit Attribution

Actions taken through these endpoints are recorded with
`actor_kind: "controller"`, the controller id and its name at write time. The
actor comes only from the authenticated request principal; an unverified cookie
on a controller request is ignored and no admin `session_id` is recorded.

## Rate Limits

Administration has its own budgets so dashboard refreshes cannot starve token
refresh or signaling: a pre-authentication per-IP bucket
(`RCTL_RELAY_CONTROLLER_ADMIN`, default 600/min) and per-controller buckets
after authentication: 240 reads/min and the admin write budget
(`RCTL_RELAY_ADMIN`, default 60/min) for mutations. Device package builds keep
their existing single-build lock. Exhaustion returns `429 rate_limited` with
`Retry-After`.

## Client Obligations

The native app confirms destructive actions with the target named in full and
requires device-owner authentication (biometrics or passcode) at the point of
use before it creates a secret (pairing code, enrollment token or package,
guest invitation), grants or changes permissions, approves a device, changes
the local access policy, resprings, or starts a device or relay update.
Revocation and deletion use a confirmation without that prompt so an emergency
revoke is never slowed down. This is a local safeguard against casual use of an
unlocked phone, not a server-enforced factor.

Secrets returned once (pairing payloads, enrollment tokens, invitation URLs,
packages) are never logged, cached, written to analytics, or kept after the
screen that shows them closes. Clipboard copies are local-only and expire.
Packages stream to an app-private temporary file that is deleted after sharing.
A pairing code that is still unclaimed is revoked when its screen closes.

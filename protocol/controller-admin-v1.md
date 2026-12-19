# Native Relay Administration v1

These additive endpoints let a paired native controller administer the relay it
is paired with. They use the existing controller request proof (opaque access
bearer token plus fresh P-256 timestamp, nonce and signature headers; see
[CONTROLLER-AUTH.md](../docs/CONTROLLER-AUTH.md#tokens-and-request-proof)). They
never accept the relay admin secret, a browser session cookie, a guest cookie,
or credentials in a query string. A request that also carries the browser
session cookie is refused with `400 ambiguous_credentials` before the proof is
checked, so the relay never has to choose between two principals. A request
with an `Origin` other than the configured public origin, or with
`Sec-Fetch-Site: cross-site` or `same-site`, receives `403 origin_rejected`: a
browser page must never drive these routes. Every response carries
`Cache-Control: no-store`.

## Authority

Administration requires the controller scope `relay.admin`. It is separate from
every device scope and is never part of a preset: the browser administrator
selects it explicitly when creating a pairing or editing permissions.

- Only a password-authenticated browser admin session may add or remove
  `relay.admin`, at pairing creation or in the permissions editor. A controller
  caller that includes `relay.admin` in a new pairing, or whose permission edit
  would add or remove it on any controller (itself included), receives
  `403 relay_admin_requires_browser`. Its other scope changes are unaffected.
  A permission edit names the complete scope set, so a controller editing a
  `relay.admin` target includes `relay.admin` unchanged. The revision check runs
  first: a stale `expected_revision` returns `409 controller_permissions_changed`
  even when the edit would also touch `relay.admin`.
- A `relay.admin` controller may pair new controllers with device scopes, edit
  device scopes, rename, revoke and delete controllers, and revoke browser admin
  sessions. Revocation only removes access, so it is not restricted to the
  browser: an owner can revoke a lost admin phone from another phone. The
  password-authenticated browser remains the final authority: a controller
  cannot revoke a browser session signed in during the last ten minutes
  (`409 session_recently_authenticated`; `revoke-all` skips those sessions), so
  a stolen admin phone cannot evict a fresh password sign-in faster than that
  browser can revoke the phone. Revoking browser sessions never changes the
  admin secret.
- `relay.admin` is a relay authority, not a device authority. It is never
  forwarded to devices in the signaling open envelope and grants no WebRTC
  channel.
- There is no generic device tunnel. Device information and the two device
  mutations below are typed relay operations with fixed daemon paths; arbitrary
  `/proxy`, `/stream`, `/term` and `/client` routes stay browser-only.

Revoking the controller, removing `relay.admin` or deleting the profile ends
administrative access on the next request, because every request re-reads the
controller's current scopes.

Revoking a controller and a permission change that alters its scopes answer
`disconnect_confirmed`, like guest revocation: `true` once every device that
had a session of that controller acknowledged its retirement within the relay's
bound (or there was none), `false` when access is denied at the relay but a
device has not confirmed yet, in which case its lease ends the session within
about 20 seconds. Relays that predate the field omit it; clients show nothing
about the device for a missing field.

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
sent as `{}`. Routes whose browser equivalent requires that type keep the same
refusal: `415 json_required` for guest grants and `403 invalid_update_origin`
for relay updates.

| Method and path | Browser equivalent | Notes |
|---|---|---|
| `GET status` | `GET /api/admin/status` | |
| `GET updates` | `GET /api/admin/updates` | |
| `POST updates/{check,install,policy}` | same | |
| `GET sessions` | same | `current` is always `false` |
| `POST sessions/{id}/revoke` | same | never sets or clears a cookie; `current_revoked` is `false`; `409 session_recently_authenticated` for a session younger than ten minutes |
| `POST sessions/revoke-all` | same | revokes browser sessions older than ten minutes; never sets or clears a cookie; `current_revoked` is `false` |
| `GET audit?limit=&before_id=` | `GET /api/admin/audit` | `limit` 1...500 (larger values are clamped), default 100; `before_id` returns rows with a smaller `id`; a malformed `before_id` is `400 invalid_before_id` |
| `GET devices` | `GET /api/admin/devices` | all statuses, unlike `/api/controller/devices` |
| `POST devices/{id}/{approve,revoke,delete,update}` | same | |
| `GET enrollments` | same | |
| `POST enrollments` | same | token returned once |
| `POST enrollments/{id}/{revoke,delete}`, `POST enrollments/clear-history` | same | |
| `POST device-package` | same | binary `.deb`, `Content-Disposition` filename |
| `GET controllers` | same | |
| `POST controller-pairings` | same | `relay.admin` rejected, see Authority |
| `POST controller-pairings/{id}/revoke` | same | |
| `POST controllers/{id}/{rename,permissions,revoke,delete}`, `POST controllers/clear-history` | same | permission edits keep `relay.admin` membership; revoke and permissions report `disconnect_confirmed` |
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
one fixed daemon path through the authenticated device connection. An offline
device returns `404 device_offline`, an unapproved one `403 device_not_approved`.
Device replies map as follows; a device code is passed through only when it is
a short snake_case string (`[a-z][a-z0-9_]{0,63}`), never free-form text:

| Device reply | Relay response |
|---|---|
| 2xx with valid JSON up to 1 MiB | unchanged, same status |
| 2xx larger than 1 MiB | `502 device_response_too_large` |
| 2xx that is not JSON, or any 1xx/3xx | `502 invalid_device_response` |
| 401 | `502` with the device code, else `device_rejected_request` |
| other 4xx | same status with the device code, else `device_rejected_request` |
| 504 | `504 device_timeout` |
| other 5xx | `502` with the device code, else `device_failed` |
| no reply in time | `504 device_timeout` |
| reply exceeds the relay's tunnel buffer, at any status | `502 device_response_too_large` |
| tunnel body that cannot be decoded | `502 invalid_device_response` |
| other transport failure | `502 device_unreachable` |
| connection saturated | `503 device_busy` with `Retry-After` |

A device 401 is not forwarded as 401 because on this API it would be
indistinguishable from the controller's own credential being rejected.

`POST local-access` accepts exactly `{"enabled": true|false}`
(`400 invalid_local_access_request` otherwise) and requires the device feature
`network.local_access_policy` (`409 device_local_access_not_supported`
otherwise). The relay obtains a single-use daemon confirmation for
`local_access` with target `lan` or `relay-only` and immediately spends it on
`POST /v1/local_access`. `POST respring` accepts exactly `{}`
(`400 invalid_respring_request`) and does the same with action `respring` and
target `SpringBoard`. A refused confirmation is mapped like any device reply
and stops the operation; a confirmation reply without a token is
`502 device_confirmation_failed`. The daemon's own outcome is then mapped as
above, including `202` while the daemon restarts on its new local access
binding and `409 approved_relay_required`. The confirmation token never leaves
the relay. Each successful mutation writes an audit event
(`admin_device_local_access_changed` with `mode`,
`admin_device_respring_requested`) without tokens or request bodies.

## Audit Attribution

Actions taken through these endpoints are recorded with
`actor_kind: "controller"`, the controller id and its name at write time. The
actor comes only from the authenticated request principal. The audit
`session_id` column is filled only for a browser session the relay verified on
that request; a cookie never names an actor on any route.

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

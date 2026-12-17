# rctl Relay Admin UI

This is the relay admin SPA. It is separate from the device control client in
the repository root `web/`.

- Source: `relay/web-admin/`
- Build output: `relay/internal/relay/webdist/`
- Served by the Go relay under `/admin`
- Embedded into the Go binary with `go:embed`

The device control page served at `/control/devices/{id}` uses the root
`web/dist/index.html`, not this admin bundle.

## Development

`npm run dev` proxies `/api`, `/proxy` and `/control` to a relay on
`127.0.0.1:8081`.

`npm run dev:fixtures` runs the UI with no relay: a dev-server middleware
(`dev/fixture-api.ts`) answers the same endpoints from invented, in-memory
state (`dev/fixture-data.ts`). Any non-empty admin secret signs in; `wrong`
shows the rejected state. Mutations change the in-memory state and a restart
resets it. Set `ADMIN_DEV_PORT` (or pass `-- --port <n>`) to choose the port
and `-- --host` to reach it from another device. Fixture data is never part
of `vite build`; it is not evidence of relay or device behavior.

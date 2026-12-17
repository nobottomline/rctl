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

## UI structure

The console follows one design language: quiet neutral pages, solid cards
with hairlines, frosted glass for everything that floats (menus, popovers,
dialogs, sheets, toasts, the app bar), pill buttons and one ember signal
color. Tokens, glass materials and their fallbacks live in `src/index.css`;
themes (six built-in, plus custom ones kept in this browser) in
`src/lib/theme/` and `src/components/theme-provider.tsx`.

- `src/components/ui/` holds the primitives (Base UI). Use them as they are;
  restyling one changes every page.
- `src/components/app/` holds the app-level pieces: shell, page layout,
  lists, inspectors, dialogs, status marks.
- `src/lib/admin-data.tsx` loads and polls relay state; pages read it with
  `useAdminData()` and report failures with its `handleError`.
- `src/lib/router.tsx` maps `/admin/<page>` paths; use its `Link` and
  `navigate`.
- `src/pages/<page>.tsx` is one page; `src/features/<area>/` its parts.
- `src/components/legacy/` draws the older panels with the new primitives
  until they are rewritten. Do not use it in new code.

Which piece for what:

| Need | Use |
| --- | --- |
| Page title, subtitle, page actions | `PageHeader` (`app/page`) |
| A titled block, a ruled list, figures | `Section`, `RuledList`, `StatRow`/`Stat` (`app/page`) |
| Search, filters and views above a list | `ListToolbar`, `SearchField`, `FilterSelect`, `ListViews` (`app/list`) |
| A long list | `WindowList` (window-virtualized) with `ListRow` rows (`app/list`) |
| Row actions | one `MenuAction[]` passed to `ListRow` (context menu and "…" button from the same list) |
| Nothing to show / loading | `ListEmpty`, `ListSkeleton`, `ContentSkeleton` |
| Inspecting one record | `DetailSheet` with `DetailGroup`/`DetailRow` (`app/detail`): right sheet on desktop, bottom drawer on a phone |
| A short form | `ResponsiveDialog` (`app/responsive-dialog`) ending in `DialogFooter` |
| Anything destructive (revoke, delete, update, sign out elsewhere) | `ConfirmDialog` (`app/confirm-dialog`). No undo toasts. |
| A secret shown once (token, guest link, pairing secret) | `SecretOnce` in a `ResponsiveDialog dismissible={false}` |
| Copying | `CopyButton` (`app/copy-button`); it works over plain HTTP too |
| Status | `StatusDot`, `Presence`, `StatusPill`, `DeviceStatusPill` (`app/status`): pills only for states that need attention |
| Settings-like rows | `Rows`/`Row` (`app/settings-rows`) |
| Device approve/revoke/delete/update/local access | `useDeviceActions().run` (`features/devices/device-actions`) |
| Messages | `toast` from `lib/toast`, text from `errorText` (`lib/errors`), never the raw error code |
| A selection bar | `SelectionDock` (`app/selection-dock`) |
| Keyboard shortcuts on a page | check `modalOpen()` (`lib/dialogs`) first |

Check new UI in light and dark, at phone, tablet and desktop widths, with
long names, and in Safari.

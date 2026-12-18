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

Fixture scenarios: `ADMIN_FIXTURE_SCENARIO=empty` starts a relay with no
devices (the first run), and `curl 'http://localhost:<port>/__fixture/outage?on=1'`
makes every API call answer 503 until `?on=0` (the relay-unreachable state), and
`/__fixture/latency?ms=4000` (or `ADMIN_FIXTURE_LATENCY`) slows every answer,
to race a poll against a sign-out or an action. For the activity log:
`ADMIN_FIXTURE_AUDIT=12000` pads the history past what the console polls (so
"Load older" and links to older entries reach past it). The audit ignores
`before_id`, as the relay on `main` does, so the console falls back to one
request for everything the relay keeps; `ADMIN_FIXTURE_AUDIT_PAGING=1` or
`/__fixture/audit?paging=1` makes it page instead. `?fail=1` or `?clear=1`
make the audit answer 500 or come back empty.
For controllers: `/__fixture/claim` makes a phone scan the newest pairing
code, `/__fixture/drift?on=1` makes the next permission save lose a race
(409, as if someone else saved first), and
`/__fixture/fail-next?status=500` fails the next change of any kind.
`ADMIN_FIXTURE_RELAY_ADMIN=1` serves a relay that supports relay
administration from a phone (it advertises `controller.relay_admin_v1`, one
phone holds `relay.admin`, and the log shows what it did). It is off by
default because the relay on `main` rejects that scope; the console offers
it only when the relay advertises the feature.
`/__fixture/fail?match=update-vanish` makes the next device update's job
vanish mid-install: the device answers idle with no final status.
`/__fixture/fail?path=<api path>` is the same as `match=`; `/__fixture/unconfirmed?on=1` makes guest
revokes and permission changes report a disconnect the device did not confirm.
A new enrollment token or package is "installed" six seconds later: a device
checks in and waits for approval.

## UI structure

The console follows one design language: quiet neutral pages, solid cards
with hairlines, frosted glass for everything that floats (the tab pill,
menus, popovers, dialogs, the inspector, toasts), pill buttons, green for
online and one ember color for what needs attention. Tokens, glass
materials and their fallbacks live in `src/index.css`; themes (six
built-in, plus custom ones kept in this browser) in `src/lib/theme/` and
`src/components/theme-provider.tsx`.

There is no sidebar. `components/app/app-shell.tsx` draws a floating glass
pill with the five places (Overview, Devices, Controllers, Guests,
Activity), search, Add device and the avatar menu; phones get a top bar and
a bottom tab bar with the same five places. Keys: 1–5, N, ⌘K. Settings and
Add device are dialogs over any page (`openSettings(section)`,
`openAddDevice()` in `lib/router`), not pages.

### One definition of online

`lib/online.ts` is the only place that decides it, and `useAdminData().counts`
the only place counts come from:

- enrolled = not revoked; revoked devices are in no total;
- online = enrolled and connected to the relay now (`device.online`);
- attention = waiting for approval, incompatible, or an update ready. A
  connected device that needs attention is still online.

Lists sort with `lib/sort.ts` (attention rank, then name, then id), never by
`last_seen_at` or anything else a poll changes.

### Records open in the inspector

A row never opens a modal. It navigates to `{ page, id }`
(`/admin/devices/<id>`, `/controllers/<id>`, `/guests/<id>`,
`/activity/<id>`, or `/admin/?device=<id>` over the overview), and the
shell's single `InspectorHost` shows it: docked beside the list from
1400 px (the page narrows once), a right sheet below that, a bottom drawer on
a phone. It is not modal; Esc closes it, ↑/↓ moves the selection
(`useListStepping`), focus goes in on open and back to the row on close.

Each kind's content is one default-exported component registered in
`src/inspectors.ts`:

```ts
type InspectorContentProps = { id: string; onClose: () => void }
export default function DeviceInspector({ id }: InspectorContentProps) {
  const device = useAdminData().devices.find((d) => d.id === id)
  if (!device) return <InspectorMissing />           // "No longer enrolled"
  return <>
    <InspectorHeader title leading subtitle actions />  // close button and focus target included
    <InspectorBody>{/* DetailGroup / DetailRow … */}</InspectorBody>
  </>
}
```

Read the record from `useAdminData()` (so it follows the 10 s poll live);
fetch device-side extras once per opening, keyed by id.

### Lists

```tsx
<ListToolbar>
  <SearchField value={q} onChange={setQ} placeholder="Search devices" />
  <FilterChips label="Filter devices" value={f} onChange={setF}
    options={[{ value: "all", label: "All", count: counts.total }, …]} />
</ListToolbar>
<ItemList label="Devices" style={rowColumns({ status: "7.5rem", action: "5.25rem" })}>
  <ItemListEntry><ItemRow id glyph title badges meta status action menu selected onOpen /></ItemListEntry>
</ItemList>
useListStepping({ ids, selectedId: route.id, onSelect: (id) => navigate({ page, id }, { replace: true }) })
```

`ItemRow` has fixed columns: glyph, title over a one-line meta, a status, one
inline action, the `…` menu (also the context menu). Status and action widths
are set once per list with `rowColumns`, so nothing moves on a poll; on a
list narrower than 34rem, `statusCollapses` folds the status column away.
Long lists use `WindowList` with the same rows. Times use `Ago` (compact,
six characters, tabular), counts `Figure`.

Devices draw with `DeviceRow` (`components/app/device-row.tsx`): the
true-scale silhouette (`DeviceGlyph`, from `lib/device-shape.ts`) and exactly
one inline action from `lib/device-look.ts` (Open, Approve, Update), run by
`usePrimaryAction()` (`lib/primary-action.ts`).

### Where things are

- `src/components/ui/` holds the primitives (Base UI). Use them as they are;
  restyling one changes every page.
- `src/components/app/` holds the shared app pieces: shell, inspector,
  lists, rows, dialogs, status marks, times.
- `src/lib/admin-data.tsx` loads and polls relay state; pages read it with
  `useAdminData()` and report failures with its `handleError`. A poll that
  cannot reach the relay keeps the last data, greyed, with a retry banner
  (`connection: "unreachable"`).
- `src/lib/router.tsx` maps `/admin/<page>[/<id>]`; use its `Link`,
  `navigate`, `closeRecord`, `openSettings`, `openAddDevice`.
- `src/pages/<page>.tsx` is one page; `src/features/<area>/` its parts.
- `src/components/legacy/` and the `src/components/*Panel.tsx` /
  `*Modal.tsx` files are the older UI, kept only until their pages are
  rebuilt. Do not use them in new code.

### Ownership while the pages are rebuilt

| Area | Files | Builds |
| --- | --- | --- |
| Devices | `pages/devices.tsx`, `features/devices/**` | list, inspector: telemetry, diagnostics, local access, update, revoke/delete |
| Controllers | `pages/controllers.tsx`, `features/controllers/**` | list, + Pair (QR), inspector with the permission editor and revision-drift recovery, `relay.admin` |
| Guests + Add device | `pages/guests.tsx`, `features/guests/**`, `features/enroll/**` | guest list, create link (secret once), grant editor; Add device dialog with QR, one-time token, token list |
| Activity | `pages/activity.tsx`, `features/activity/**` | virtualized log, facet filters, payload inspector, Inspect device |
| Shell | everything else (`components/**`, `lib/**`, `App.tsx`, `index.css`, `inspectors.ts`, overview, settings) | shared; page work may add to it, not change what exists |

Which piece for what:

| Need | Use |
| --- | --- |
| Page title, subtitle, page actions | `PageHeader` (`app/page`) |
| Search and filters above a list | `ListToolbar`, `SearchField`, `FilterChips` (`app/list`) |
| A list | `ItemList` + `ItemRow`; long: `WindowList` + `ItemRow` |
| A device in a list | `DeviceRow` (`app/device-row`) |
| Row actions | one `MenuAction[]` as `ItemRow`'s `menu` |
| Opening a record | `navigate({ page, id })`; content registered in `src/inspectors.ts` |
| Facts in an inspector | `DetailGroup`/`DetailRow` (`app/detail`) |
| Nothing to show / loading | `ListEmpty`, `ListSkeleton`, `InspectorSkeleton` |
| A short form | `ResponsiveDialog` (`app/responsive-dialog`) ending in `DialogFooter` |
| Anything destructive | `ConfirmDialog` (`app/confirm-dialog`). No undo toasts. |
| A secret shown once | `SecretOnce` in a `ResponsiveDialog dismissible={false}` |
| Copying | `CopyButton` (`app/copy-button`); it works over plain HTTP too |
| Status | `StatusDot`, `Presence`, `StatusPill` (`app/status`): pills only for states that need attention |
| Relative time, counts | `Ago`, `Figure` (`app/time`) |
| Settings-like rows | `Rows`/`Row` (`app/settings-rows`) |
| Device approve/revoke/delete/update/local access | `useDeviceActions().run` (`lib/device-actions`) |
| Messages | `toast` from `lib/toast`, text from `errorText` (`lib/errors`), never the raw error code |
| Keyboard shortcuts on a page | check `modalOpen()` (`lib/dialogs`) first |

Motion is CSS only: one spring (`--spring`, `--spring-ms` in `index.css`)
for the tab pill, the inspector and the page narrowing beside it. No
animation library.

Check new UI in light and dark, at phone, tablet and desktop widths, with
long names, and in Safari.

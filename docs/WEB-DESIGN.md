# Web Interface Design

Both browser interfaces, the relay admin (`relay/web-admin/`) and the device
control client (`web/`), share one design language, "Glass Ledger": quiet
neutral pages, solid cards with hairlines, frosted glass for layers that float,
pill buttons, one ember signal color, Golos Text with IBM Plex Mono for figures,
and Base UI primitives. This page records the decisions behind their layouts
and the constraints that are not obvious from the code. Component usage lives
in each package's README.

## Themes

Six built-in themes (Frost, Smoke, Ink, Paper, Onyx, Chalk) plus imported
custom themes. A custom theme names a built-in base and overrides known color
roles with six-digit hex values only, capped at 16 KB, so a theme file can never
inject CSS. Frost is the default for a browser with nothing stored; "follow
system" pairs Frost with Smoke. Both interfaces read and write the same storage
keys, so on a relay origin one choice applies to both. The device client copies
the theme model from the admin; `web/tests/themeModel.test.mjs` fails if the
copies drift. The old device client wrote `dark` on every load, so that key is
ignored rather than migrated.

## Relay Admin

- **No sidebar.** The admin has five places (Overview, Devices, Controllers,
  Guests, Activity) and is opened now and then. A floating pill bar with
  labelled tabs gives the content the full width; phones get a bottom tab bar.
  Settings, theme and sign-out live in the account menu.
- **Non-modal inspector.** Selecting a record docks an inspector beside the
  list on wide screens (the list stays interactive and the arrow keys move the
  selection), overlays as a sheet on narrower ones, and becomes a bottom drawer
  on phones. Records have URLs (`/admin/devices/<id>` and so on).
- **One definition of online:** enrolled, not revoked, and connected to the
  relay (`src/lib/online.ts`). Pending and incompatible devices count as online
  and as needing attention; revoked devices are in no total. Every count reads
  from the same helper.
- **Stillness.** The live data polls every 10 seconds. Lists sort by attention
  rank, then name (never by last-seen time), times and counters use tabular
  figures at fixed widths, and column widths are set once per list, so a poll
  never moves a row.
- **Session boundaries.** Every request stream carries a sequence number and a
  session epoch that sign-out and any 401 advance; late answers from an earlier
  session are dropped, and cached records are forgotten.
- **Secrets are shown once.** Enrollment tokens, guest links and pairing codes
  appear in dialogs that an outside click does not close, are copied with a
  method that works over plain HTTP, and never reach toasts, URLs, logs or
  browser storage. An unused pairing code is revoked when its dialog closes,
  its page unmounts, or the tab goes away; a code counts as used only when the
  relay's `controller_paired` audit entry names it.
- **Capabilities gate features.** `relay.admin` is offered only when the relay
  advertises `controller.relay_admin_v1`. A UI flag is never authorization.
- **Signature visual.** The Overview's relay field (raw WebGL, theme colors,
  reduced resolution, about 30 fps, paused when hidden, a still frame for
  reduced motion, an SVG fallback) draws each device by state: online in
  green, needing attention in ember, offline dim.

## Device Control Client

- **Nothing sits over the video.** Controls live in a rail beside the stage:
  on the right in landscape, along the bottom in portrait. The stage shrinks to
  make room. Panels open as a resizable split beside the live screen on wide
  screens and as a detented bottom sheet (peek, half, full) in portrait; in
  phone landscape a panel is a full-height sheet. A panel never remounts when
  the layout changes, so a terminal session or an open folder survives
  rotation.
- **Input maps from the stage rectangle,** not the window
  (`src/lib/stageGeometry.ts`, covered by `web/tests/stageGeometry.test.mjs`
  for every layout, detent and rotation).
- **No `backdrop-filter` over the stage.** Blurring live video makes iPad
  Safari re-composite every frame, dropping frames and adding input latency.
  Chrome near the video uses near-opaque fills.
- **The stage guard.** While any popover or menu is open
  (`src/lib/overlays.ts`), a guard covers the stage: the first press closes
  every overlay and never reaches the device. It must always release itself.
- **Keys belong to the device.** There are no global shortcuts. Keys stay local
  only inside our own dialogs, menus and text fields, and focus moving into
  them releases any key still held on the device.
- **Guests see only what they may use.** A guest's identity, remaining time and
  actions sit at the top of the rail, never over the device's status bar.
- **Single-file budget.** The client is one HTML file served by the device.
  Fonts are inlined as Latin and Cyrillic WOFF2 subsets; no animation or
  command-palette libraries. Keep exactly one `<script` tag: the relay injects
  a CSP nonce into it.

## Fixture Mode

Each package has a development server with invented data and no relay or
device (`npm run dev:fixtures`; switches are listed in the package README). The
fixture plugins run only under `vite serve` in fixture mode and never reach a
production build. Use them for layout and flow work; they are not evidence of
device or relay behavior.

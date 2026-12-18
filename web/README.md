# Device Control Client

This Vite/React application is the current control UI for both local and relay
sessions. The production build is a self-contained `dist/index.html` embedded in
the device package.

Use `npm ci`, `npm run build`, and browser/device testing. Keep local and relay
capability negotiation aligned; `legacy/` is reference-only and must not receive
new product work.

## Working without a device

`npm run dev:fixtures` serves the client on port 5185 (all interfaces; set
`RCTL_WEB_DEV_PORT` to change it) with a stand-in device. The page draws an
invented home screen and offers it to the real `ControlEngine` over a loopback
WebRTC connection, so video, orientation, touch, keys, the files channel and
guest operations take the production code paths; a dev-server middleware
answers the device HTTP API from invented in-memory state. A page load resets
that state.

| Open | To get |
| --- | --- |
| `/` | owner on a direct LAN connection |
| `/control/devices/fixture-tablet` | owner through the relay |
| `/guest/control` | guest with every permission (`?perms=view`, `control` or `tools` for narrower grants) |

Add `?device=iphone`, `?orient=portrait|landscape`, `?fail=files,media,system,console`
(the panel's endpoints fail, to see error and Retry states) or `?compat` (the
version banner). WebKit hides ICE candidates until a page captures media, so
there the stand-in asks for the microphone once. Fixture code lives in `dev/`
and is loaded only in `--mode fixtures`; it is never part of `vite build` and
proves nothing about device behavior.

## UI structure

The client uses the relay admin's "Glass Ledger" design system: the same
tokens, the six built-in themes plus custom theme files (Frost is the default,
Smoke the default dark), Golos Text and IBM Plex Mono. `src/lib/theme/theme.ts`
is a copy of the admin's model and must stay identical (a test checks it);
`src/lib/theme/store.ts` applies the theme and shares its storage keys with the
admin, so on a relay a theme picked in either one applies to both.

The whole page is the live video, which stays black in every theme. Two rules
follow from that:

- **Nothing blurs.** A backdrop filter over a playing video makes iPad Safari
  re-composite every frame. The materials in `src/index.css` (`glass`,
  `glass-panel`, `glass-bar`, `glass-pin`, `card-surface`) keep the admin's
  tint, hairline and shadow at a higher opacity and never set
  `backdrop-filter`.
- **Chrome on the video wears `stage-pin`.** Status, the controls button, the
  recording pill and banners sit directly on the picture, so they use the
  stage material: a near-opaque dark fill that is the same in every theme.
  Everything that opens above the stage (control center, sheets, menus,
  popovers, confirmations, toasts) follows the chosen theme.

| Need | Use |
| --- | --- |
| A task panel | `Sheet` (`components/Sheet`); it owns focus, Escape and stacking |
| Anything destructive | `ConfirmDialog` (`components/Sheet`) |
| Buttons, icon buttons | `Button`, `IconButton` (`components/ui`) |
| One choice among a few | `Segmented`; true tabs: `Tabs` |
| A choice from a list | `OptionMenu` (Base UI menu) |
| A small floating form | `Popover` |
| Messages | `toast` from `lib/toast`; `Toaster` is mounted once per client |

No global shortcuts: every keystroke belongs to the device or the terminal
(`hooks/useControl` forwards keys unless focus is in local UI, and the toaster's
focus hotkey is off). Motion animates only opacity and transform, enters with
`animate-rise`/`animate-pop`, and stops under reduced motion.

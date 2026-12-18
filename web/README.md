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
| `/guest/control` | guest with every permission (`?perms=view`, `control` or `tools` for narrower grants; `?label=` names the invitation) |

Add `?device=iphone`, `?orient=portrait|landscape`, `?fail=files,media,system,console`
(the panel's endpoints fail, to see error and Retry states), `?net=degraded`
(the controller's WebRTC stats report a long round trip and periodic freezes,
for the connection indicator) or `?compat` (the version banner). WebKit hides ICE candidates until a page captures media, so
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

The stage is the live video, which stays black in every theme, and nothing
persistent sits on it. A slim control rail docks beside the stage: a guest's
identity at its head, then the device actions and the tools, an overflow menu,
and the connection status at its foot (dot, LAN/Direct/Relay coloured by
state, round trip; its card adds the numbers, the reason when the link is
degraded, and the stream quality). When the rail is too short, actions move
into the menu by priority (`lib/railFit`). Labels show on hover, or on a long
press with touch; flyouts open from the rail. While any flyout, menu or
popover is open, in the rail or in a panel, the stage is guarded: a press on
it, by mouse or touch, closes them all and no part of it reaches the device
(`lib/overlays`). The guard outlasts that press only while it can see the
press end (an uncaptured pointer is not waited for; a lost end, the next
press with nothing open, or the window losing focus drops it), so the stage
never stays blocked. The rail can collapse to a tab that keeps the
connection dot.

Panels open per window shape (`lib/panelLayout`, `components/StageLayout`):

- **Landscape** (desktop, iPad): rail on the right, panels as a split beside
  the live screen, 420 px by default, resizable, the width remembered.
- **Portrait** (iPad, phone): rail along the bottom, panels as a sheet in the
  split slot above it, opening at peek; the grabber moves it to half or full.
  Peek and half shrink the stage; full covers it (on a phone, the rail too).
- **Phone landscape**: rail on the right, panels as a full-height sheet over
  the stage and rail.

The stage changes size in one step, never animated, and `ControlEngine`
measures the stage's own rect (`lib/stageGeometry`), never the window, so
input maps exactly in every layout; the panel keeps one DOM parent, so
rotating an iPad never remounts it. Guests get the same rail with only what
their grant allows: a short rail for view-only grants, and a card of tool tabs
when no screen is shared. Two rules follow from the video:

- **Nothing blurs.** A backdrop filter over a playing video makes iPad Safari
  re-composite every frame. The materials in `src/index.css` (`glass`,
  `glass-panel`, `glass-bar`, `glass-pin`, `card-surface`) keep the admin's
  tint, hairline and shadow at a higher opacity and never set
  `backdrop-filter`.
- **Chrome on the video wears `stage-pin`.** The little that sits on the
  picture (the degraded-link notice, the compatibility banner) uses the stage
  material: a near-opaque dark fill that is the same in every theme. The rail
  and the panels follow the chosen theme, as do flyouts, menus, popovers,
  confirmations and toasts.

| Need | Use |
| --- | --- |
| A task panel | `Sheet` (`components/Sheet`): a labelled region that closes on Escape; in portrait it draws the detent grabber |
| A device action or tool | a `RailAction` (`components/rail/Rail`): a button, or a flyout |
| Anything destructive | `ConfirmDialog` (`components/Sheet`) |
| Buttons, icon buttons | `Button`, `IconButton` (`components/ui`) |
| One choice among a few | `Segmented`; true tabs: `Tabs` |
| A choice from a list | `OptionMenu` (Base UI menu) |
| A small floating form | `Popover` |
| Messages | `toast` from `lib/toast`; `Toaster` is mounted once per client |

No global shortcuts: every keystroke belongs to the device or the terminal
(`hooks/useControl` forwards keys unless focus is in local UI, marked by a
dialog, menu or `data-local-ui` ancestor such as an open panel; a tap on the
screen gives keys back to the device; the toaster's focus hotkey is off). Rail
buttons never take focus on a click, and closing a panel or flyout with the
pointer returns focus to the device screen; keyboard users get the control
they came from (`lib/modality`). Neither happens when focus has already moved
on, to a field clicked in a panel or to the sheet or picker the overlay's item
opened (`overlayFinalFocus` in `hooks/useOverlay`). On touch, the terminal has a row of the keys
a soft keyboard lacks, with a sticky ctrl (`components/TerminalKeys`). Motion
animates only opacity and transform, enters with `animate-rise`/`animate-pop`,
and stops under reduced motion.

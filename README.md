# HandyTerminal

A drop-down terminal for macOS. Hold `` ` `` and scroll down and a full-width
terminal slides down from the top of the screen, over whatever you are doing.
Hold `` ` `` and scroll up and it slides away again. The session never
restarts: pull it down a week later and the scrollback, the running build and
the agent session are exactly where you left them.

Out of the box it opens in Terminal.app, starts your login shell and launches
the [Hermes](https://github.com/NousResearch) CLI. Point it at any app/command
you like from the config.

```
hold ` + scroll down     slide the terminal in
hold ` + scroll up       slide it away
tap `                    types a normal backtick (the gesture never eats it)
cmd + alt + `            same as the scroll gesture (trackpad-free fallback)
```

## Requirements

- macOS
- [Hammerspoon](https://www.hammerspoon.org) — the free, open-source local
  automation host this is built on. `install.sh` downloads it if missing.
- Accessibility permission for Hammerspoon (macOS prompts on first use; the
  gesture engine needs it).

## Install

```
git clone https://github.com/Tsohnle95/HandyTerminal.git
cd HandyTerminal
sh install.sh
```

Then three one-time things:

1. **Accessibility** — System Settings → Privacy & Security → Accessibility →
   enable Hammerspoon. Without it, gestures do nothing.
2. **Automation** — the first time the drop opens, macOS asks *"Hammerspoon"
   wants to control "Terminal"*. Click **Allow** (spawning/closing the panel
   window is AppleScript). You can also pre-grant it under Privacy & Security →
   Automation.
3. Hold `` ` `` and scroll down.

## Configuration

Copy `hammerspoon/handy_terminal_config.example.lua` to
`~/.hammerspoon/handy_terminal_config.lua` and edit. Everything is optional.
Reload Hammerspoon from its menu bar icon after editing — the drop re-adopts
the existing window, so your session survives the reload.

The interesting knobs:

| key | default | what it does |
| --- | --- | --- |
| `app` | `"Terminal"` | which app the panel lives in; the module hides that whole app while parked and only ever manipulates the panel's own window |
| `command` | `"hermes"` | what runs inside the panel (`""` = plain shell) |
| `slide` | `0.5` | seconds for the slide in / out |
| `heightFraction` | `0.45` | open height as a fraction of the usable screen |
| `screen` | `"focused"` | `"focused"` \| `"mouse"` \| `"primary"` — which display it opens on |
| `flip` | `false` | swap the scroll direction |
| `autoHideOnBlur` | `false` | slide away when you click into another app |
| `frameTrace` / `logDebug` | `false` | diagnostics (per-frame write+readback log) |

## Smoothness — how this is engineered

The v1 implementation looked right on paper and stuttered in practice: laggy
frames, slides that seemed to teleport, an uneven staircase, an open height
that never quite matched, and — worst — a diagonal swoop from one monitor to
another when opening while focused elsewhere. Each of those turned out to be a
specific, measurable defect. v4 is the fix, and every claim below is a
measured number, not an impression.

**1. There is no such thing as a translation slide here.**
macOS never *displays* a visible window above the usable-area top (the window
server silently clamps it), so a window cannot be translated down from off
screen. The motion is a **height reveal** with the top edge pinned just below
the menu bar: the window grows downward and shrinks back up.

**2. Every frame write is instant — this was the lag/jitter/teleport.**
Hammerspoon's `setFrame` with no explicit duration runs its *own* 0.2 s ease
animation (`hs.window.animationDuration`). At a 60 fps glide the next frame
cancels and restarts that animation about 30 times per slide: overlapping
animations fight the glide, so the window smears, lags, "teleports", and the
final position is whatever the last cancelled animation landed on. v4 passes
`duration = 0` on **every** write and sets `hs.window.animationDuration = 0`
as a second line of defence. Measured before the fix: an intended 0.5 s slide
took 0.83 s at ~32 fps.

**3. Animation steps follow the app's real height grid (the row lattice).**
Terminal quantizes window height to whole character rows — writing an
arbitrary height gets rounded by the app, which makes naive animation an
uneven staircase. So the module *measures* the lattice (floor height + row
step, per display, since scale changes row pixels) once while the window is
hidden, and animates in exact lattice values only. Every write is a clean row
step and the motion lands **exactly** on the open height and **exactly** on
the parked sliver.

**4. Screen changes are snapped while hidden, never animated (kills the
diagonal).**
When you open the panel on a different display, the window is moved to the
target geometry in **one instant write while the app is still hidden**, and
the visible glide then changes height only. A visible frame never moves in x
or y — so a diagonal transition across monitors is structurally impossible.
Verified per-frame: x/y identical from first to last logged frame during a
cross-screen open.

**5. The animation engine cannot be starved.**
- Every timer the module creates is retained (an unreferenced `hs.timer` can
  be garbage-collected and go silent — measured: a 5 s watchdog died after
  ~45 s).
- All window lookups are **scoped to the panel's own app** (a cached object)
  instead of the system-wide window sweep, so lookups are sub-millisecond on
  a busy machine.
- Writes that would not change the height are skipped, so the real write
  cadence is ~one per row step.
- Frame advance is time-based with a cap: a loaded machine *stretches* the
  slide slightly instead of collapsing it into a jump.

**6. It cannot touch your other windows.**
The panel window is identified by window id / its custom title. The module
only hides the panel's whole application when **every visible window in it is
the panel's** — open another Terminal window yourself and the drop parks
without hiding anything, so a window you opened is never swept away.

## Measured results

Open and close, 0.5 s nominal (`hs -c 'require("handy_terminal").measure(3)'`):

```
idle:              0.51 s, 19 writes / 19 distinct height values,
                   max inter-write gap 17 ms, 0 backward frames
4x CPU load + two 0.51 s invariant, 19/19, one 31 ms blip, 0 backward
agent sessions:    frames
text flood in the  0.51 s, 19/19, max gap 17 ms, 0 backward frames
panel:
cross-screen open: x=1920 / y=128 identical on every write, first -> last
                   frame; lands exactly on the target display's floor
```

Gesture latency: gesture → first frame 2–17 ms. Visual smoothness is bounded
by the app's own row quantization (motion is one clean row step at a time) —
pixel-continuous height animation is not something the app offers.

## Troubleshooting

- **Gestures do nothing** — Accessibility permission for Hammerspoon, then
  reload from the menu bar.
- **The panel will not hide when parked** — another Terminal window is open;
  by design the module will not hide the app then. Close it or expect a
  parked-but-visible sliver.
- **The parked sliver is ~15 px tall** — that is the terminal's own minimum
  window height (measured 160 px at the default font; zooming the font is
  detected and re-measured automatically).
- **Reset everything** — `hs -c 'require("handy_terminal").kill()'` removes
  the window; the watchdog brings up a fresh one.
- **Inspect** — `hs -c 'print(require("handy_terminal").debug())'`.

## Uninstall

Remove the `require("handy_terminal")` line from `~/.hammerspoon/init.lua`,
delete `~/.hammerspoon/handy_terminal.lua` (and config), reload Hammerspoon.

## Layout

```
install.sh                              installer (Hammerspoon + module + init)
hammerspoon/handy_terminal.lua          the module
hammerspoon/handy_terminal_config.example.lua   config template
hammerspoon/init.lua                    minimal init.lua for a fresh setup
```

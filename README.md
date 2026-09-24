# HandyTerminal

A drop-down terminal for macOS. Hold `` ` `` and scroll down and a full-width
terminal drops down from the top of the screen, over whatever you are doing.
Hold `` ` `` and scroll up and it drops away again. The session never
restarts: pull it down a week later and the scrollback, the running build and
the agent session are exactly where you left them. (The reveal is a height
unroll: the top edge stays under the menu bar and the bottom edge sweeps down
to open, back up to close — a drop-down comes DOWN. See *The look* for how
the kitty driver makes that work and *Smoothness* for the measurements.)

Out of the box the drop runs in **its own kitty**: `install.sh` clones your
kitty bundle to `/Applications/HandyKitty.app` under a separate app identity, so
the drop is frameless, wears your own `~/.config/kitty/kitty.conf` (theme,
opacity, blur, font) — and hiding it while parked can never touch a kitty
window you opened yourself. Your daily kitty is a different app; a New Window
opened from inside the drop lands in the clone, not in your kitty.

Prefer Terminal.app? Set `driver = "terminal"` and `app = "Terminal"` in the
config. Terminal cannot be made frameless, so there the module covers its title
bar with a strip in the bar's own colour (`HandyTerminal.terminal` in the repo
supplies the frosted profile that pairs with it; `install.sh` imports it).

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

`install.sh` copies the module into `~/.hammerspoon`, hooks it into `init.lua`,
clones your kitty bundle to `/Applications/HandyKitty.app` (the app the drop
owns — see *The look*, below) and imports the frosted `HandyTerminal`
Terminal.app profile used by the `driver = "terminal"` alternative.

Then three one-time things:

1. **Accessibility** — System Settings → Privacy & Security → Accessibility →
   enable Hammerspoon. Without it, gestures do nothing.
2. **Automation** — only needed for `driver = "terminal"`: the first time the
   drop opens with it, macOS asks *"Hammerspoon" wants to control "Terminal"*.
   Click **Allow** (spawning/closing the panel window is AppleScript there).
   The default kitty driver launches the drop as a plain process and asks for
   nothing.
3. Hold `` ` `` and scroll down.

## Configuration

Copy `hammerspoon/handy_terminal_config.example.lua` to
`~/.hammerspoon/handy_terminal_config.lua` and edit. Everything is optional.
Reload Hammerspoon from its menu bar icon after editing — the drop re-adopts
the existing window, so your session survives the reload.

The interesting knobs:

| key | default | what it does |
| --- | --- | --- |
| `driver` | `"kitty"` | `"kitty"` — a clone of your kitty bundle the drop owns: frameless, wearing your kitty config. `"terminal"` — Terminal.app + the title-bar cover |
| `app` | `"HandyKitty"` | which app the drop owns; the module hides that whole app while parked and only ever manipulates the panel's own window |
| `kittyBin` | `/Applications/HandyKitty.app/Contents/MacOS/kitty` | the clone's binary (kitty driver); `install.sh` makes the clone and re-makes it after a kitty upgrade |
| `kittyOpts` | frameless + no close prompt | `-o` overrides on top of your `kitty.conf` (kitty driver) |
| `ownApp` | `true` | every window in that app is the drop's (kitty driver). Set `false` when pointing at a terminal you also use yourself |
| `shellOnExit` | `true` | kitty driver: when `command` exits, leave an interactive login shell in the window — quitting the TUI puts you back at a prompt where you can run it again, instead of the window closing |
| `command` | `"hermes --tui"` | what runs inside the panel (`""` = plain shell). The kitty driver needs the full-screen Ink front-end (`hermes --tui`) for the resize-based reveal; the two-part form the example config uses — see *Hermes CLI in the drop* |
| `profile` | `"HandyTerminal"` | Terminal.app profile for the panel window (**terminal driver only**); `""` keeps Terminal's default. The repo ships the frosted one (imported by `install.sh`) |
| `coverTitlebar` | `true` | cover Terminal's own title bar (traffic lights + title) with a same-coloured strip; dark mode only, terminal driver only |
| `slide` | `0.5` | seconds for the motion — a height unroll with the top edge pinned (both drivers): open = the bottom edge sweeps down, close = back up |
| `heightFraction` | `0.45` | open height as a fraction of the usable screen |
| `screen` | `"focused"` | `"focused"` \| `"mouse"` \| `"primary"` — which display it opens on |
| `flip` | `false` | swap the scroll direction |
| `autoHideOnBlur` | `false` | slide away when you click into another app |
| `freezeSlide` | `true` | freeze the classic CLI for the visible glide (see #7 below; **terminal driver only**); skips itself when the resume cannot be proven safe |
| `frameTrace` / `logDebug` | `false` | diagnostics (per-frame write+readback log) |

## The look — your kitty, or frost in Terminal

### kitty (default)

`install.sh` clones `/Applications/kitty.app` to `/Applications/HandyKitty.app`,
gives it its own bundle id and re-signs it ad-hoc. That single change is what
makes the drop safe: it is a **different app** from your kitty, so

- hiding it while parked (`hs.application:hide()`) hides the drop and nothing
  else — your kitty windows are never swept up;
- a New Window opened from inside the drop lands in the clone, not in yours;
- but the clone still reads your `~/.config/kitty/kitty.conf`, so the drop
  **is** your kitty look: theme, `background_opacity`, `background_blur`, font,
  padding, tab bar.

The module adds only three overrides (`kittyOpts`): frameless
(`hide_window_decorations=yes`), no confirmation on close, and quit when the
last window closes. Re-run `install.sh` after a kitty upgrade — it notices the
version change and re-clones.

The kitty driver **unrolls**: the top edge stays pinned under the menu bar and
the height animates between the parked sliver and the open height — the bottom
edge sweeps down to open, back up to close. That animates by RESIZING, which
is exactly why the drop runs **`hermes --tui`** (the full-screen Ink
front-end): it re-lays-out for every size, composer pinned at the bottom
throughout. Measured: a full 28-step shrink/regrow storm leaves it
pixel-perfect, and Ctrl+C twice drops you to a prompt in the same window.

The classic inline CLI **cannot** do this — it reads the terminal grid once
near startup and never re-lays-out for a larger one, and one shrink/regrow
cycle leaves the panel blank with its composer stranded at the top (measured
in an isolated clone; Ctrl+L and `/redraw` do not recover it). The module
spawns the window already at its open size (`remember_window_size=no` plus
`initial_window_width/height` in pixels, so kitty cannot reopen it at the
parked sliver), parks it to a sliver while hidden, and glides the height in
exact 1-px steps — kitty lands every requested height exactly, so there is no
row lattice to probe here at all. It never freezes: the Ink app re-rendering
per step is the correct look. (The classic-CLI constraint — and the
settle-glide that worked around it — is history; see *Smoothness* #8.)

### terminal driver

Set `driver = "terminal"`, `app = "Terminal"`. `hammerspoon/HandyTerminal.terminal`
is a Terminal.app **settings profile**, not a window tweak: Catppuccin-Mocha
colours, background opacity `0.60` and background blur `0.7` — as frosted as
Terminal gets. It is imported once (`install.sh` does that); importing by hand
is just opening the file:

```
open hammerspoon/HandyTerminal.terminal     # imports it; close the window it opens
```

Check `Terminal.app → Settings → Profiles → HandyTerminal`. The module
switches the drop's tab to the profile in the same AppleScript pass that
creates the window, so the panel is frosted from its first frame. A profile
that was never imported is ignored — the drop simply keeps the default look.

#### The title bar (terminal driver)

A Terminal window always carries the system title bar — traffic lights and a
centred title on an opaque strip — and Terminal offers no way to hide it: no
preference, no profile key, no scripting property, no menu item. It also
cannot be parked out of sight, because macOS clamps any window to the top of
the usable area (write `y = top - 28` and it reads back as `y = top`).

So the module covers it instead (`coverTitlebar`, dark mode only): a strip
exactly as tall as the bar, filled with the bar's own colour (`#1C1B22`),
sits over it whenever the drop is on screen and focused. Same colour as what
it hides, so the cover itself is invisible — the traffic lights and the title
are simply gone, and the panel reads as one clean frosted surface. It tracks
focus: click into another app and the cover bows out rather than floating
over that app's window. It also absorbs clicks in its strip, so the invisible
close button underneath can never be hit by accident.

## Hermes CLI in the drop — session hygiene

An app launched from a Hermes desktop session exports that session's
`HERMES_*` identity variables into every child (Hammerspoon → Terminal.app →
the drop's shell). A CLI started with them leaking is not a normal CLI:

- it registers as `source=desktop`, so `/sessions`, bare `/resume` and
  `hermes -c` — all scoped to `source=cli` — cannot see it;
- if it resumes a chat the desktop still has open, it takes that chat's
  session lease; the desktop then refuses its own chat with *"This chat is
  open somewhere else"*, and the chat has to be restarted.

The example config's `command` prologue unsets every `HERMES_*` / `_HERMES_*`
/ `AI_AGENT` variable (`HERMES_HOME` / `HERMES_REAL_HOME` are paths, not
identity, and stay) **in the login shell itself** — it is builtins only, so it
runs in the shell rather than in a child, and the window is clean for
everything typed there afterwards, not just for the command it starts.

**Run `hermes --tui` — the kitty driver especially.** The panel animates by
resizing (see *The look*), and the full-screen Ink front-end is the front-end
that re-lays-out for every size; the classic inline CLI cannot, and comes back
blank if the panel is ever resized (see *Smoothness* #8). Ctrl+C twice leaves
the Ink TUI and drops you at a prompt in the same window — `hermes --tui`
starts a fresh one. The scrub above applies verbatim.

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
the menu bar: the window grows downward and shrinks back up. (The kitty driver
used to work around this with a bounded settle-glide — `travel` px down from
the top edge; v5.2 replaced it with the real height unroll, because a
translated top-pinned panel can only ever rise into place, which reads
backwards — see #8.)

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
the parked sliver. The kitty driver needs none of this: kitty lands every
height exactly, so its lattice is `{floor = collapsedHeight, step = 1}` and
every write is a 1-px step.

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

**7. The classic CLI is frozen for the visible glide — and the freeze cannot
stall the session (v4.3, hardened in v4.4; terminal driver only).**
A stepped height glide is ~20 resizes; the tty sends the app one `SIGWINCH`
per row change and a full-screen TUI repaints on every one — twenty repaints
in half a second is exactly *"the input flashes, glitchy"*. So the drop's
foreground process is `SIGSTOP`ped for the glide and `SIGCONT`ed after it: the
motion shows one static picture. v4.4 closed the trap this walked into:
stopping the login shell's **own child** makes the shell treat it as a
suspended job, take the tty back and re-prompt — and the resumed process, now
in a background process group, is stopped again (`SIGTTOU`) on its first write
and never comes back, leaving the drop on a shell prompt with the agent stuck
in `T`, looking exactly as if it had quit. Two things prevent that now: the
config runs the command under a one-line wrapper (`/bin/zsh -c 'hermes; :'`),
so the shell's direct child never stops; and the module only freezes a target
whose parent chain — session leader + parents, read in one `ps` call — proves
it sits below that child. An unwrapped command loses the freeze, never the
session. The kitty driver never freezes at all: the Ink front-end re-renders
per step cleanly (see #8).

**8. The kitty driver unrolls — and that is why the drop runs `hermes --tui`
(v5.2).**
A top drop-down must move DOWN to open and UP to close, and for a panel whose
top edge is pinned under the menu bar the only motion that can do that is a
**height** animation — a translated panel can only ever rise into place (the
backwards feel of v5.1's settle-glide). A height animation is a resize per
frame, and the two Hermes front-ends part ways there. **The classic inline CLI
cannot take it**: it reads the terminal grid once near startup and never
re-lays-out for a larger one. Measured in an isolated clone at the drop's
exact geometry (271×31 cells): a healthy panel has the composer at the bottom
of 31 rows; one park/show cycle (shrink to the sliver and back) leaves ~5 rows
of chrome with the composer stranded at the top and the rest blank,
permanently — `Ctrl+L`, `/redraw` and a fresh agent turn all fail to bring it
back. (A bare `SIGSTOP`/`SIGCONT` cycle corrupts it too, with no resize
involved — which is why the terminal driver refuses to resize mid-session.)
**The full-screen Ink TUI can**: `hermes --tui` fills the whole grid and
re-renders for whatever size it is given. The same clone test — 28 height
writes down to the sliver, then 28 back up — leaves it perfect: full 32 rows,
footer and composer at the bottom, live clock ticking (verified via `kitten
get-text`). So the kitty driver now spawns the window at its open size
(`remember_window_size=no` + `initial_window_width/height` in pixels — kitty
rejects float values like `1920.0` with a config-error screen), parks it to
the sliver while hidden (the shrink is safe; the app is hidden, so none of it
is visible), and reveals/retracts with the module's full height glide — every
write a clean 1-px step, kitty lands heights exactly, so there is no lattice
to probe. No freeze on this driver: the Ink app re-rendering per step is the
correct look. kitty's `remember_window_size=yes` (the default) would reopen
the clone at the last parked geometry, which is why the spawn flags pin the
initial size. Ctrl+C twice in the Ink TUI leaves the TUI and `shellOnExit`
leaves you at a prompt in the same window (verified).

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
freeze safety:     one open cycle leaves the foreground process stopped for
                   the glide (T, 14 of 110 samples at 30 Hz) and running
                   right after (S); the tty's foreground process group never
                   moves.  Pre-v4.4 it stayed T forever -- the stall.
kitty driver:      a full shrink/regrow works with the Ink TUI (`hermes
(v5.2)             --tui`): 32/32 rows and the composer at the bottom after
                   a 28-step storm (kitten get-text); the classic inline CLI
                   fails the same test (panel blank); the height glide
                   writes one 1-px step per frame and the pty reflows every
                   step by design
```

Gesture latency: gesture → first frame 2–17 ms. Visual smoothness is bounded
by the app's own row quantization on the terminal driver (motion is one clean
row step at a time); the kitty driver animates 1-px-exact.

## Troubleshooting

- **Gestures do nothing** — Accessibility permission for Hammerspoon, then
  reload from the menu bar.
- **The panel will not hide when parked** — with the terminal driver, another
  Terminal window is open; by design the module will not hide the app then.
  Close it or expect a parked-but-visible sliver. (The kitty driver's app is
  the drop's clone, so this cannot happen there.)
- **A parked-but-visible sliver** — with the terminal driver that is the
  terminal's own minimum window height (measured 124-160 px depending on
  font; zooming the font is detected and re-measured). On the kitty driver
  the park is the sliver plus the app hide, so nothing is visible.
- **The panel shows a shell prompt and the agent looks quit** — that is the
  freeze trap described in #7, from a build older than v4.4 or from an
  unwrapped `command`. The session is not lost: type `fg` in the window to
  bring the process back. With v4.4+ the module skips an unsafe freeze
  instead, so it cannot happen.
- **The panel is not frosted** — kitty driver: your `~/.config/kitty/kitty.conf`
  is what decides (the clone reads it); terminal driver: the profile was never
  imported (`open hammerspoon/HandyTerminal.terminal`), or `profile` is `""`.
- **kitty driver: the drop will not start** — `/Applications/HandyKitty.app` is
  missing or stale; re-run `install.sh` (it re-clones when kitty's version
  changed). If kitty itself was just upgraded, this is the usual cause.
- **kitty driver: the panel is blank / the composer sits at the top** — the
  panel's command is the classic `hermes`, which cannot survive the resize
  animation (see #8). Run `hermes --tui` instead (the example config's
  default). A window from an older build keeps the broken layout until it is
  respawned: `hs -c 'require("handy_terminal").kill()'` and let the watchdog
  bring up a new one.
- **Ctrl+C in the panel and the whole panel disappears** — the kitty window's
  shell exited with the command and took the window (and the app) with it.
  Fixed by `shellOnExit` (default on): the window ends in an interactive login
  shell, so quitting the TUI drops you at a prompt and you can run the command
  again. An old window keeps the old behaviour until it is respawned: `hs -c
  'require("handy_terminal").kill()'` and let the watchdog bring up a new one.
- **Reset everything** — `hs -c 'require("handy_terminal").kill()'`. The kitty
  driver quits the clone (the drop's session ends with it); the terminal
  driver hangs up on the window's processes and closes the window (AppleScript
  alone cannot close a terminal window whose tab still has running
  processes — the close would silently do nothing — hence the HUP first). The
  watchdog brings up a fresh one either way.
- **Inspect** — `hs -c 'print(require("handy_terminal").debug())'`.

## Uninstall

Remove the `require("handy_terminal")` line from `~/.hammerspoon/init.lua`,
delete `~/.hammerspoon/handy_terminal.lua` (and config), reload Hammerspoon.
With the kitty driver, also `rm -rf /Applications/HandyKitty.app` (it is only
the drop's clone; your kitty is untouched).

## Layout

```
install.sh                              installer (Hammerspoon + kitty clone + module + init)
hammerspoon/handy_terminal.lua          the module (kitty + terminal drivers)
hammerspoon/handy_terminal_config.example.lua   config template
hammerspoon/HandyTerminal.terminal      frosted Terminal.app profile (terminal driver)
hammerspoon/init.lua                    minimal init.lua for a fresh setup
```

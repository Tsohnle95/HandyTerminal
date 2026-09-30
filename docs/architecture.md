# HandyTerminal architecture

This document owns the durable architecture of the repository: the Hammerspoon runtime, its two terminal drivers, their state and safety boundaries, and the cross-boundary flows. The Lua module, installer, config example, and Terminal profile remain authoritative for their literal behavior and settings.

## System boundaries

HandyTerminal is one macOS Hammerspoon module installed into `~/.hammerspoon`. It is not a standalone GUI app or a terminal emulator. Hammerspoon owns global input capture, macOS window control, timers, screen selection, and the lifecycle of a separate terminal window that owns the shell and interactive session.

| Boundary | Owns | Does not own |
|---|---|---|
| Hammerspoon runtime — [`handy_terminal.lua`](../hammerspoon/handy_terminal.lua) | Config merge, gestures, app-scoped window selection, show/hide states, geometry, animation, adapters, timers, diagnostics, recovery | Shell session contents, scrollback, terminal rendering, user kitty settings |
| Hammerspoon entry point — [`init.lua`](../hammerspoon/init.lua) | Load `hs.ipc` and require the module with a load-error alert | Runtime policy or terminal launching |
| Kitty driver | A separate HandyKitty app identity, terminal window and shell session; reads the user's kitty config | The user's normal kitty app identity or windows |
| Terminal driver | A Terminal.app window and shell session identified by custom title/TTY | Other Terminal windows or their contents |
| Installer — [`install.sh`](../install.sh) | Install Hammerspoon when absent, clone kitty, copy the module, import the profile, connect init.lua | Runtime gesture/window behavior |
| User config — [`handy_terminal_config.example.lua`](../hammerspoon/handy_terminal_config.example.lua) | Example overrides and recommended command setup | The module's built-in defaults |
| Terminal profile — [`HandyTerminal.terminal`](../hammerspoon/HandyTerminal.terminal) | Optional Terminal.app appearance settings | Runtime correctness; the module runs without it |

There is no inter-process RPC protocol between Hammerspoon and the panel for ordinary operation. Hammerspoon controls window geometry and application visibility; the terminal application's PTY owns the process session. The Terminal driver additionally uses AppleScript for window creation, title, TTY and optional profile selection.

## Configuration and ownership

The module's `M.cfg` table is the built-in default configuration. On load it executes `~/.hammerspoon/handy_terminal_config.lua`; when that returns a table, each supplied key replaces the corresponding default. The repository example is therefore an override file, not a second definition of built-in defaults. Consult those two Lua tables for literal values and accepted option names.

Both drivers launch the shell in `workingDirectory`, which defaults to `HOME` rather than inheriting Hammerspoon's own working directory. Kitty receives the directory as a launch option; Terminal runs a safely quoted `cd` in its existing shell before the configured command. A configured path must exist; otherwise the module falls back to `HOME` (or `/` if home is unavailable).

The built-in `command` is `hermes`. The example config chooses a different, wrapped `hermes --tui` command. The example also strips inherited Hermes session-identity variables while retaining `HERMES_HOME` and `HERMES_REAL_HOME`, then uses a shell wrapper so Terminal's safe foreground-process freeze cannot stop the login shell's direct child. These are example-config choices, not module-wide behavior.

The terminal process owns the running command, shell, PTY, and scrollback. Module memory owns transient states (`hidden`, `showing`, `shown`, `hiding`), selected screen, focus restoration, open height, held-key scroll direction, transition generation, and timers. `hs.settings` carries selected recovery/cache values across reloads: spawn throttle timestamp, per-screen Terminal row lattice, resolved TTY, and a possibly frozen PID/timestamp. Freeze records are cleared or continued during load/watchdog recovery. Glide and measurement summaries are also retained for diagnostics. The key names and exact representation live in the module.

## Driver contracts

### Kitty

`install.sh` copies `/Applications/kitty.app` to `/Applications/HandyKitty.app`, changes the bundle identity, and attempts an ad-hoc signature. This gives the drop an application identity that can be hidden without hiding windows in the user's normal kitty. The clone reads the user's kitty configuration and runs the configured shell command in its own window. The module launches the clone binary directly with `hs.task`; this path does not use Apple Events or require Hammerspoon-to-Terminal Automation consent.

The live window is created at the intended open dimensions and remains full size while hidden, so the command can run normally between gestures. Kitty accepts exact pixel heights. To open, the module shrinks the hidden window to its collapsed height, reveals it, then grows it with the top edge pinned. The command stays live so Kitty redraws the TUI as its grid changes. `M.spawn` pins the tab bar to the top, keeps it visible with one tab, and supplies numbered final working-directory names (for example `1 /orbit`) after configured `kittyOpts`, while preserving the renderer chosen by the user's Kitty config. This lets a custom `tab_bar.py` renderer and its surrounding header panels remain active. The template derives the final component from `tab.active_wd` to avoid model names and long paths; `tab_title_max_length` caps long directory names, and `active_tab_title_template=none` makes the active tab use the same template. Keeping labels short helps the selected renderer's layout; Kitty's built-in bar uses center alignment. The module sets `tab_bar_background=none` and label colors for built-in styles, while a custom renderer owns its own cells and surrounding modules. HandyTerminal enforces top placement and a one-tab minimum without replacing that renderer. The Kitty-only Command–1 through Command–9 mappings select numbered tabs when its window has focus. Kitty's default resize redraw debounce is as long as the panel glide, so `M.spawn` also appends `resize_debounce_time=0.0 0.0` after configured options. On close, the window shrinks, the app hides, and its full open height is restored while hidden. An interrupted visible slide reverses from the live frame height. Screen changes are snapped while hidden. The driver does not use the Terminal row-lattice probe or foreground-process freeze. The window has no title bar; no chrome cover is needed. `shellOnExit` controls whether an interactive login shell remains after the configured command exits.

### Terminal.app

This driver creates a window through a backgrounded AppleScript invocation, assigns the configured title, and optionally selects the imported profile. Since Terminal is shared with the user, configuration must set `ownApp = false` as well as `driver = "terminal"` and `app = "Terminal"`. The built-in `ownApp = true` value would treat every window in Terminal as panel-owned and defeat the foreign-window safety check. With the shared-app setting, the module identifies the panel by its title (with a conservative unreadable-title fallback) and only hides the app when no visible foreign window would be hidden with it. If another Terminal window is visible, the panel can remain as a parked sliver rather than hiding the user's window.

Terminal quantizes height by character rows. The module measures the floor and row step while the app is visible, validates the result, caches it per screen, and animates only to those heights. Hidden Accessibility frame reads are not trustworthy and must not poison the cache or glide endpoints. The title bar cannot be removed, so a Hammerspoon canvas in the dark chrome tone (`#1C1B22`) covers it only in dark appearance while the panel is focused. The overlay does not activate the app, but it absorbs clicks so hidden traffic lights cannot be hit. The optional profile supplies a Catppuccin palette and translucent/blurred background only.

This driver uses AppleScript and therefore needs the user's one-time Automation approval for Hammerspoon to control Terminal. For glide smoothness it may SIGSTOP the foreground command during the visible resize, then SIGCONT it after the transition. It only freezes a process when the parent chain proves resuming it is safe; an uncertain chain skips the freeze. TTY resolution and process inspection run asynchronously away from the input callback.

## Cross-boundary flows

### Gesture to panel

1. The event tap in the module captures a physical backtick. If the key is released without scrolling, it posts a marked synthetic backtick so ordinary typing still works.
2. Scroll deltas accumulate by direction while held until they cross the configured threshold. Scrolling down requests show and scrolling up requests hide, so the user can change direction repeatedly without releasing backtick. Trackpad momentum events are swallowed without issuing commands; an explicit opposite direction reverses an in-progress glide. Command–Option–backtick calls the same toggle as a fallback. For a shown Kitty panel, Command–digits pass through when it is focused; otherwise the event tap consumes one only if an AX z-order hit-test identifies the panel under the pointer, then defers focus and a tagged, app-targeted shortcut. Other apps and the Terminal driver keep their own shortcuts.
3. The event callback schedules show/hide and hover-tab focus/forwarding through retained timers. The exceptional digit-key hit-test uses an app-scoped panel lookup and a topmost AX element query to avoid stealing a shortcut from an occluding app; failed hit-tests pass through. No focus or frame writes occur inside the tap callback.
4. `screenFor` selects the focused window's display, pointer display, or primary display according to config. A fresh screen hint is prepared before the gesture where possible.
5. The Kitty driver settles at its full size while hidden, then `glide` changes only height with explicit zero-duration frame writes while the live TUI redraws. Its launch override sets resize redraw debounce to zero after custom Kitty options so the TUI can keep pace with the glide. The Terminal driver prepares the panel, then `glide` changes only height using its validated row lattice; it may freeze a safe foreground command for the visible resize. Screen changes are snapped while hidden.

### Spawn, hide, and recovery

At load, the module first looks up the existing panel by app/window identity, so reloading Hammerspoon re-adopts its still-running terminal process; it schedules a spawn only when the panel is absent. A five-second watchdog checks for missing windows while hidden. Kitty spawn is a direct binary launch; Terminal spawn writes a temporary AppleScript file and starts `osascript` in the background so a first-time consent dialog cannot block Hammerspoon's main loop. A 50 ms window poll adopts the new window by ID for up to 60 seconds, applies initial geometry, measures Terminal chrome/lattice where needed, and parks it. A persisted 15-second guard limits repeat attempts after a launch is attempted; a missing kitty binary fails its preflight before a launch timestamp is written.

Show records the prior focused window. By default, losing focus while the panel is opening or open requests a retract; `autoHideOnBlur = false` opts out. A blur-triggered retract leaves the newly focused window in front; a manual retract restores the window that preceded the panel. Kitty keeps its full-size window grid while hidden and reverses an interrupted height glide from its current height; after close it restores full size while hidden while its command remains live. Terminal reverses its height glide, then hides the owned app only when that is safe. While hidden, the watchdog refreshes screen hints, releases stale Terminal freezes, restores Kitty's full-size geometry, and respawns a missing panel subject to a throttle; Terminal geometry is parked at its validated floor. `M.kill()` intentionally ends the panel session: Kitty quits the cloned app; Terminal sends CONT/HUP to processes on the panel's cached TTY before closing its titled window, after which the watchdog can create a fresh panel.

## Invariants and trust boundaries

- Every visible Kitty frame is an immediate height write with fixed x/y (`duration = 0`) while its TUI remains live; the Terminal glide also uses immediate height writes snapped to its row lattice. Kitty's full-size grid is restored while hidden after close.
- Terminal visible motion changes height only. Cross-display x/y changes happen while hidden.
- Terminal's hidden geometry reads are untrusted. Only validated, visible measurements may update its per-screen row lattice; heights below the validated floor are not valid glide endpoints.
- While backtick is held, each deliberate scroll direction requests its matching state; trackpad momentum is swallowed and cannot reverse the command.
- Command–digit tab routing never consumes a key in another app unless the visible Kitty panel is topmost under the pointer; deferred forwarding checks the same panel still exists and is focused, and synthetic events are tagged to avoid recapture.
- Deferred show/hide callbacks only affect the current transition, so a newer direction cannot be overwritten by an older timer.
- Timers and objects that must receive callbacks are retained. The module avoids system-wide window sweeps and scopes lookups to the configured app.
- Hiding a shared app is conditional on checking for visible foreign windows with `ownApp = false`. If inspection fails, the safe result is to leave the app visible.
- Process signals target processes resolved from the panel's TTY. Terminal's persisted freeze is time-bounded and thawed on recovery; unsafe process ancestry means skip freeze. Kitty does not freeze its command during height motion.
- The user config is executable Lua and its `command` is passed to the user's login shell. Treat config and command values as trusted local code. The installer also downloads Hammerspoon's latest release when needed and may replace the HandyKitty clone when the installed kitty version differs.
- Accessibility approval grants Hammerspoon global input/window access. The Terminal driver adds the separate Apple Events trust boundary. The kitty driver avoids that boundary by launching its binary directly.

## Validation evidence and limits

There are no checked-in automated tests or CI workflows. `M.debug()`, `M.selftest()`, `M.measure()` and `frameTrace` are runtime diagnostics; selftest/measure open and close the live panel, so use them only in a session where that interaction is safe. Static repository checks are listed in [operations](operations.md).

The former README reported nominal 0.5-second slides around 19 distinct writes with a maximum 17 ms interval, 2–17 ms gesture-to-first-frame latency, stable x/y during a cross-screen open, a safe process-freeze sample, and a Kitty Ink-TUI shrink/regrow check. Those measurements were not reproduced during this documentation bootstrap. They are historical observations, not a CI guarantee or a claim about every macOS, Hammerspoon, Terminal, kitty, display, or Hermes version.

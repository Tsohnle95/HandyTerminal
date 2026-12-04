# Native Rust panel app (replace Kitty + Hammerspoon)

Status: ACTIVE (M2 core working)
Mode: PROJECT

Resume protocol: read this file top-to-bottom, then `git status --short`, then
`PATH="$HOME/.cargo/bin:$PATH" cargo build --manifest-path app/Cargo.toml`.
Read "Current state" last; it names the next action.

## Goal and acceptance

- One self-contained `HandyTerminal.app`: its own terminal renderer, own window,
  no Kitty, no clone, no Hammerspoon, no AppleScript, no AX window automation.
- ⌘⌥` toggles a full-width, transparent/blurred panel that slides down from the
  top edge of the active screen and back up. Current Lua fallback hotkey.
- Backtick gesture parity (M4): hold ` + scroll down = show, scroll up = hide,
  bare ` tap still types a backtick, ⌘/⌃/⌥/⇧+` untouched.
- Session persists across hides: same shell PID, scrollback, cwd, running jobs.
- Non-goals v1: tabs, splits, image protocols, ligatures, search, themes,
  multiple windows, SSH config, shell integration, starting Hermes.

## Acceptance metrics

| Metric | Target | How |
|---|---|---|
| Steady footprint, panel open, idle | ≤ 50 MB; p50 recorded | `footprint <pid>` = phys_footprint, child shell excluded |
| Footprint hidden 30 min later | no growth > 2 MB | same, after `orderOut` |
| Hotkey → first presented frame | p50 ≤ 8 ms, p95 ≤ 16 ms, 50 toggles | signpost around activate → orderFront → first `present()` |
| Glide pacing | p95 ≤ 1 hitch per show | Instruments Animation Hitches; client-side missed-deadline count |
| Idle CPU | 0.0 % over 60 s at a prompt | `top -pid`, blink policy stated |
| Keystroke → glyph | ≤ 2 frames | signpost |
| Cold start (main → hotkey ready) | ≤ 150 ms, 10 runs, warm dyld cache | `time … --selftest` minus sleeps |
| Binary size | ≤ 8 MB stripped | `ls -lh target/release/handy-terminal` |
| Hide/show ×20 | same shell PID, scrollback intact | `--selftest --cycles 20` (M2) |

Budget arithmetic: drawable = `w × h × 4` per frame; 1512×391@2x ≈ 9.5 MB,
×2 = 19 MB (6K would be ~68 MB, so the target is screen-dependent). Scrollback
is a byte budget (2000×300×24–32 B ≈ 14–19 MB), not a line count. Atlas: 4096²
R8 = 16 MB CPU + 16 MB GPU; budget it or cap the atlas.

## Verified environment (2026-11-20)

- macOS 27.0.1 (26A434), arm64. CLT only, no full Xcode → Metal shaders must
  compile at runtime (`newLibraryWithSource`).
- Rust 1.98.1 via rustup at `~/.cargo/bin`; **not on PATH** in DSH shells.
- Displays: 1920×1080 @ (0,0) 100 Hz; 1512×982 @ (-1512,0); 1920×1080 @ (1920,-98)
  144 Hz. Panel currently follows the pointer's display.
- Baseline: HandyKitty 155 MB (peak 333), Hammerspoon 260 MB, kitten 16 MB.
- M0 measured: release binary 346 KB; panel footprint **11 MB**; `--selftest`
  1.34 s wall including 1.2 s of scripted sleeps → cold start ≈ 140 ms.
- M2 core works: PTY + `alacritty_terminal` grid + CoreText rendering + key
  input, driven end-to-end (synthesized ⌃⌥` then `echo typed-ok; pwd; uname -sm`
  produced real shell output in the panel). Footprint with a live shell:
  **18 MB** (peak 43 MB). Binary still ~0.4 MB.
- **A .app bundle is required for focus.** A bare `target/release/handy-terminal`
  opens the panel but never activates (`key=false active=false`); the same binary
  inside `HandyTerminal.app` reaches `key=true active=true` after a hotkey press.
  Build with `sh app/scripts/bundle.sh`; Info.plist carries `LSUIElement=true`.
- Hotkey collision was confirmed with a synthesized ⌘⌥` (it opened the
  **HandyKitty** panel). **Cutover is done (2026-11-21):** Hammerspoon was quit,
  its login item removed, `Hammerspoon.app` moved to
  `~/.Trash/Hammerspoon.app-2026-11-21`, and `~/.hammerspoon` + prefs/caches
  parked in `~/.hammerspoon.disabled-2026-11-21`. `HandyTerminal.app` is
  installed in `/Applications`, added as a login item, and running (24 MB, live
  zsh child). The native app is now the only registrant of ⌘⌥`.
- Temporary test hook: `HT_HOTKEY=ctrl-alt-grave` registers ⌃⌥` instead, which
  Hammerspoon does not own, so the native path can be exercised safely.
- The Lua module's default screen is **focused window's screen** (`screenFor`),
  not the pointer's; native parity needs AX or a documented fallback.

## Architecture decisions

- **Window move, not mask.** The window keeps its open size for its whole life;
  show/hide animate the window's `origin.y` from above the screen edge. No
  resize → no SIGWINCH → no grid reflow → no per-frame AX IPC. Verified: the
  `NSAnimationContext` + `animator()` proxy **does not move a borderless
  window** (no-op), so the glide is a main-queue time-based loop at 120 Hz with
  ease-out cubic, re-reading the live origin on reversal.
- Hidden = fully above the display, then `orderOut` after the glide so App Nap
  can engage and the invisible window cannot hold focus or intercept clicks.
  `constrainFrameRect:toScreen:` is overridden to allow the off-screen park.
- Show = capture frontmost app PID, `NSApp.activate()`, `makeKeyAndOrderFront`,
  `ignoresMouseEvents = false`, glide down. Hide (manual) = glide up, `orderOut`,
  `yieldActivationToApplication(previous)`. Blur-hide must **not** restore focus
  and needs a suppress flag to avoid re-entrancy.
- Window: borderless `NSWindow` subclass (`canBecomeKeyWindow`/`canBecomeMainWindow`
  true), `level = 3` (floating, below the menu bar so the glide emerges from
  under it), `isOpaque = false`, clear background, no shadow.
  `collectionBehavior = canJoinAllSpaces | canJoinAllApplications |
  fullScreenAuxiliary | ignoresCycle` (bits 1 | 1<<18 | 1<<8 | 1<<6).
- Transparency: `NSVisualEffectView` material `HUDWindow`, blending
  `behindWindow`, state `active`. Tune material/opacity in M1; text must be
  drawn opaque over it (window alpha would fade glyphs).
- Terminal core: `portable-pty` 0.8 (cached crate; `openpty` is blocked inside
  the DSH sandbox, so the app must be launched via `open`/LaunchServices for
  tests) + `alacritty_terminal` 0.26. Grid lives behind a mutex; the reader
  thread parses and pings the main thread via libdispatch; the view snapshots
  runs + backgrounds + cursor, then draws with CoreText so drawing never holds
  the grid lock. CPU renderer first; Metal is a later swap at the same seam.
- Hotkeys: Carbon `RegisterEventHotKey` for ⌘⌥` (no TCC permission). Gesture in
  M4 needs a consuming `CGEventTap` (Accessibility). Activation is cooperative
  on macOS 14+: the hotkey press grants it, a programmatic toggle may not, so
  `--selftest`/`--demo` focus state is not representative.
- Config: TOML at `~/.config/handy-terminal/config.toml`, compiled defaults.
- Bundle: `com.tssohnle.handyterminal`, `LSUIElement = true`, ad-hoc signed.
  Stable identity matters: TCC grants key off cdhash for ad-hoc signatures, so
  sign the bundle (not `target/release/…`) before M4 gesture testing.

## Crate stack (verified on crates.io)

| Crate | Version | Use |
|---|---|---|
| `objc2` | 0.6.5 | runtime, `define_class!`, `msg_send!` |
| `objc2-foundation` | 0.3.2 | NSRect/NSPoint/NSSize, arrays |
| `objc2-app-kit` | 0.3.2 | app, window, screen, visual effect, workspace, running apps |
| `objc2-quartz-core` | 0.3 | CALayer/CATransaction (M2) |
| `dispatch2` | 0.3.1 | main-queue scheduling (links libdispatch correctly) |
| `alacritty_terminal` | 0.26 | VT grid/modes/tty/EventLoop (M2) |
| `objc2-core-text`, `objc2-core-graphics` | 0.3 | shaping + atlas (M2) |
| `toml` + `serde` | latest | config (M1) |

Do **not** add `winit`: it cannot express the panel behavior and adds an event
loop we would fight. `alacritty_terminal` has no key encoder; M2 must write one.

## Layout

```
app/Cargo.toml
app/src/main.rs      bootstrap, --selftest/--demo/--exec, startup options
app/src/panel.rs     HTPanel subclass, geometry, glide, blur, focus
app/src/hotkey.rs    Carbon hotkey FFI
app/src/term.rs      PTY spawn, grid, snapshot, palette, resize
app/src/view.rs      HTermView: CoreText drawing, key encoding
app/scripts/bundle.sh  .app bundle + Info.plist + ad-hoc sign (needed from M0)
```

## Hotkey contract (keep current logic)

| Input | Result | Mechanism | Permission |
|---|---|---|---|
| ⌘⌥` | toggle panel | Carbon hotkey | none |
| ` tap | types a backtick | tap consumes, replays on release | Accessibility |
| hold ` + scroll down/up | show/hide | consuming CGEventTap | Accessibility |
| ⌘/⌃/⌥/⇧ + ` | untouched | tap ignores combos | Accessibility |
| momentum ticks | swallowed only when `momentumPhase != 0` and `phase == 0` | tap | Accessibility |

Gesture details to preserve from Lua: signed accumulation (direction change
resets), `scrollThreshold`, `flip`, debounce the replay (~15–20 ms) so
`hold `, type `a`, release yields `` a` `` not `` `a ``, tag synthetic events
(`kCGEventSourceUserData`) so the tap cannot recapture them, handle
`tapDisabledByTimeout`/`ByUserInput`, and resync `held` when secure input turns
on mid-gesture (scrolls in password fields must not be swallowed).

## Phases and checkpoints

| Phase | Status | Validation | Next action |
|---|---|---|---|
| M0 panel: crate, window, glide, vibrancy, hotkey registration, bundled focus, `--selftest` | **done** | bundled + synthetic hotkey → `key=true active=true`; screenshot shows full-width blur at top of the pointer screen; 11 MB; 346 KB | manual ⌘⌥` after quitting Hammerspoon |
| M1 panel polish: opacity/material config, Esc hide, hide-on-blur, screen selection parity, screen hotplug, login item | pending | manual + `--selftest` | after M0 sign-off |
| M2 terminal: PTY + grid + CoreText render + key encoder + session persistence | **core done** | synthesized typing produced real output; hide/show keeps the shell (orderOut only) | Esc/hide-on-blur, resize, scroll |
| M3 fidelity: selection, copy/paste, mouse, IME, cursor shapes, OSC 8, bracketed paste | pending | manual checklist | after M2 |
| M4 gesture parity: CGEventTap tap/scroll/replay + TCC onboarding | **done** | synthesized hold-` + scroll showed/hid the panel; `[gesture] show/hide` in log | user feel check for direction |
| M5 packaging: bundle, LSUIElement, login item, uninstall, docs, retire kitty/Hammerspoon | **partly done** (bundle + /Applications + login item) | relaunch at login | quit path, uninstall script |

## Config schema (defaults)

| Key | Default | Notes |
|---|---|---|
| `hotkey` | `cmd+alt+grave` | Carbon only |
| `screen` | `focused` | `focused \| mouse \| primary`; `focused` needs AX |
| `width` | `full` | usable width |
| `height` | `0.42 * visible` | open height |
| `duration_ms` | `260` | glide |
| `easing` | `ease-out-cubic` | |
| `opacity` | `0.85` | background only |
| `blur` | `true` | visual effect view |
| `font_family` / `font_size` | `Menlo` / `13` | M2 |
| `scrollback_bytes` | `~16 MB` | memory tunable |
| `shell` | `$SHELL` | login shell |
| `cwd` | `$HOME` | |
| `auto_hide_on_blur` | `true` | |

## Risks and open questions

- **Carbon hotkey collision (confirmed).** Hammerspoon owns ⌘⌥`; the native
  app registers successfully but receives nothing, and the chord opens the
  HandyKitty panel. Cutover must unload the Lua hotkey/gesture first. The app
  now prints a warning when Hammerspoon is running.
- **Focus requires the bundle and a user-intent activation.** Direct
  `target/release/handy-terminal` cannot become active; `HT_POLICY=regular` does
  not help. Always test the bundle. Programmatic show may stay inactive by
  design (cooperative activation).
- TCC identity: ad-hoc rebuilds change cdhash; re-grant Accessibility after each
  build that changes the signature (or use a stable self-signed cert).
- Screen parity: Lua uses the focused window's screen; without AX the native
  fallback is pointer/primary. Decide and document; next show across screens
  must move the fixed-size window, and a different open size must be applied
  while hidden (so "no reflow on show" is conditional).
- M2 contracts not yet designed: `Term` ownership/sharing with the event loop
  (`FairMutex`, `Msg::Input/Resize/Shutdown`, wakeups on `Event::Wakeup`),
  initial `TIOCSWINSZ` before exec, `TERM=xterm-256color`, `COLORTERM=truecolor`,
  UTF-8 locale, login shell, child reaping/SIGHUP, single-instance guard.
- M2 renderer: `contentsScale`/`drawableSize` from `viewDidChangeBackingProperties`,
  integer pixel cell metrics, CoreText fallback (`CTFontCreateForString`) for
  CJK/emoji, color atlas separate from R8, `CAMetalLayer.isOpaque = false`,
  `maximumDrawableCount = 2`, alpha only on the background.
- M2 input: key encoder (app-cursor/keypad, F-keys, Home/End, modifyOtherKeys),
  `NSTextInputClient` from the first keyDown, minimal Edit menu for ⌘C/⌘V.
- Metrics: `CAMetalDisplayLink` cannot report compositor drops; count missed
  deadlines client-side. `addPresentedHandler` is async; measure p50/p95 over
  50 toggles with pipeline prewarmed.
- Hidden state must be `orderOut` (done) or App Nap/occlusion keep drawables
  and backdrop work alive; measure hotkey→first-present p95 after 30 min idle.
- Uninstall must remove login item, config, TCC entry, Lua `require`, and the
  HandyKitty clone.

## Current state

- 2026-12-03: **frozen-screen class fixed.** The 1 Hz repaint net and the
  wheel-over-panel scroll path never ran: both read `panel::is_shown()` /
  `contains_point()` / `main_screen_height()`, which went through the
  main-thread `PANEL` thread-local. From the refresh thread and the gesture tap
  that always answered "no panel", so a dropped repaint left the panel showing
  an old frame indefinitely while the shell was healthy. Panel state is now
  published in `SHOWN`/`FRAME`/`MAIN_HEIGHT` (atomics + mutex), and `show()`
  trusts the window rather than its own `shown` flag (an ordered-out window is
  re-shown instead of no-opping forever). Verified: `[draw] repaint after 1.0s
  idle` now appears once a second while the panel is open, and
  `panel::tests::panel_state_is_readable_off_the_main_thread` pins it.
- 2026-12-03: **shells no longer inherit the launcher.** A dump of the running
  app's environment showed it had been started from a dev-tool shell, so every
  shell saw `TERM=dumb`, `ELECTRON_RUN_AS_NODE=1`, `NO_COLOR`, `PAGER=cat`,
  `__CFBundleIdentifier=com.deepseek.dsh` and `DSH_*`. `spawn_session` now
  scrubs those (and normalises `LANG` off `C`/`C.UTF-8`); the captured shell
  environment confirms it.
- 2026-12-03: **diagnostics + tests.** `HT_TRACE=<path>` records every PTY
  write/read and the painted grid (idle-gap logs cannot separate "shell printed
  nothing" from "app never painted"). New unit tests replay a captured zsh
  session (`app/tests/fixtures/vela-session.bin`) through the same
  `snapshot_of` the view uses and pin "pasted command output reaches the screen,
  the paste highlight is repainted, the cursor sits at the prompt". Test bundles
  get a distinct bundle id (`HT_BUNDLE_ID`) and `HT_TEST_SECOND_INSTANCE=1`, and
  `type=<text>@<s>` drives the PTY without a keyboard — 14 tests pass.
- 2026-11-21: M2 core done. `--exec`/`test.conf` drove a scripted shell; a
  synthesized hotkey plus typed text executed commands and rendered output
  (colours, prompt, cursor). Footprint 18 MB, peak 43 MB.
- Test seam: `app/target/HandyTerminal.app/Contents/Resources/test.conf`
  (`demo=1`, `log=/tmp/ht.log`, `exec=...`, `hotkey=ctrl-alt-grave`) exists
  because `open -n` does not forward argv and `launchctl setenv` is denied.
  Remove it (or gate it) before shipping: it can execute arbitrary commands.
- 2026-11-20: M0 done. Bundled app + synthetic hotkey gives
  `key=true active=true`; `--selftest` reports `visible=true` → `visible=false`
  with the glide sampled between endpoints. Screenshot confirmed a full-width
  blurred panel pinned under the menu bar.
- Latest files: `app/src/main.rs`, `app/src/panel.rs`, `app/src/hotkey.rs`,
  `app/scripts/bundle.sh`. `app/target/HandyTerminal.app` is the runnable build.
- Startup prints the hotkey chord, a Hammerspoon-conflict warning, and a
  missing-bundle warning; the hotkey logs state immediately and 0.6 s later.
- 2026-11-21: cutover complete. `/Applications/HandyTerminal.app` runs with a
  live shell; `open -n` plus launchd login item. The event tap reported
  `installed` when the binary was run from a terminal; a LaunchServices launch
  may trigger a one-time Accessibility request (the app retries every 2 s for
  2 min, so no relaunch is needed after granting).
- 2026-11-21 (later): gesture verified end-to-end. There is **no hotkey** by
  default (`[hotkey] disabled (gesture only)`); hold ` or ~ + scroll down shows,
  scroll up hides. Two TCC services are required: `kTCCServicePostEvent`
  (Accessibility) and `kTCCServiceListenEvent` (Input Monitoring). A stale
  PostEvent record from an earlier ad-hoc build caused
  "Failed to match existing code requirement"; `tccutil reset PostEvent
  com.tssohnle.handyterminal` + relaunch fixed it, after which the app logged
  `[gesture] tap installed after permission grant`.
- **Stable signing identity:** the app is now signed with the existing local
  certificate `SnapNote Local Signing` (`HT_SIGN_ID` overrides it in
  `app/scripts/bundle.sh`; ad-hoc is the fallback). Certificate-based designated
  requirements survive rebuilds, so TCC grants should no longer need re-approval
  per build. One grant round was still needed when switching from ad-hoc.
- Tabs: each tab is an independent `Session` (PTY + grid + reader thread) in a
  registry; `⌘T` opens one, `⌘1…9` selects, and the 28 px tab strip is always
  reserved so the grid never jumps when the tab count changes.
- Tab chrome is **text only**: `1 2 3 …` at the top-left, active tab bright and
  inactive dim. No strip fill, no buttons, no highlight block — the panel keeps
  one continuous vibrancy background. (User feedback: nested rectangles and
  blocky tabs looked wrong.)
- One command per hold: a ` + scroll hold fires at most one show/hide, so phase
  and momentum ticks cannot flip the panel repeatedly; momentum events are
  swallowed entirely.
- Layout: the window is always flush with the true screen top. The menu-bar
  strip that `visibleFrame` reserves is applied **inside** the panel as a
  content offset (`view::set_content_top`), so the tab strip and grid start
  below it. A single `CGWindowList` check decides the offset: if an app window
  (any layer except 24/menu bar and <0/desktop, not our pid) covers the screen's
  top edge, the offset is 0 (game fullscreen: no bar to clear, tab at the very
  top); otherwise the offset is the reserved strip (menu bar present: the bar
  covers it exactly). This removed the excess top band over games while keeping
  the tab below the bar on normal desktops.
- The reveal mask is refreshed (anchor, position, width, zero height) on every
  show before animating: it used to keep the geometry from the display the app
  was created on, so moving/resizing to another screen left the revealed region
  offset by the size delta and clipped the tab/prompt.
- Glide is compositor-driven: the window is placed at its final rect and the
  content lives in a sliding layer animated with `NSAnimationContext` +
  `animator().setFrameOrigin`. No per-frame window moves or dispatch timers, so
  pacing comes from Core Animation at display refresh and is much steadier while
  a game owns the GPU. Verified with `layer.animationKeys()` non-empty.
- Close tab: `⌘W` hangs up that tab's shell group (`SIGHUP` to `-pid` then
  `pid`), removes only that session, and lands the active index on the nearest
  live tab. Closing the last tab hides the panel; the next open spawns a fresh
  shell. Verified: 3 tabs -> close active -> 2 tabs, `active=1`, bar shows `1 2`.
- Dead tabs: the PTY reader's EOF calls `retire_session`, which removes that
  session (same path as close) and hides the panel when none remain. Verified:
  spawn a tab running `exit` -> tabs 2 -> 1, `active=0`.
- Tab labels include the shell's working directory: `1  ~`, `2  /private/tmp`,
  `3  /usr/local`. cwd comes from `proc_pidinfo(PROC_PIDVNODEPATHINFO)` on the
  tab's shell pid (offset 152, 1024-byte path), cached 300 ms per tab and drawn
  as text with `~` shortening and a tail ellipsis past 18 chars.
- Reveal: the window stays at its final rect and a top-anchored CALayer mask
  (opaque white, anchor (0.5,1.0), position at the window top) grows its
  `bounds.size.height` from 0 to the panel height. The content never moves, so
  the top of the terminal (tab strip, prompt) appears first and no grid resize
  or reflow happens during motion. Timing is **linear**
  (`kCAMediaTimingFunctionLinear`), duration 260 ms.
- Determinism: implicit AppKit animation could be skipped when the window was
  not yet on screen (the "flash") and a translated layer revealed its bottom
  edge first (the "drops in a bit, then accelerates" feel). The reveal is an
  explicit `CABasicAnimation` on the mask height, linear, 260 ms. The earlier
  `beginTime = now + 20 ms` + `fillMode = backwards` gating was removed: if the
  animation is ever skipped, the model height is already full, so the panel can
  never be left invisible. Motion test: revealed 84/61/71/60 px at +70 ms and
  316/329/337/326 px at +220 ms — linear and consistent.
- Single instance is enforced at launch
  (`runningApplicationsWithBundleIdentifier` + pid check, exit otherwise).
  Two copies each owned an event tap and a panel, so one gesture could show in
  one process while hiding the other — the intermittent "flashes / nothing
  appears" behaviour. Verified: second `open -n` logs
  `[app] another HandyTerminal instance is running; exiting` and the process
  count stays 1; one synthetic gesture logs exactly one `[gesture] show`.
- Operational note for agents: never `pkill -f HandyTerminal.app/...` broadly;
  it kills the installed app the user is using. Target only
  `target/HandyTerminal.app` in tests and relaunch /Applications afterwards.
- Shell spawn is `-l -i` (interactive login) with explicit HOME/SHELL: a
  login-only shell skips `~/.zshrc`, so PATH additions (cargo/node/opencode/bun)
  were missing and scripts ran without the user's build environment. Verified
  that `/tmp/shellenv.txt` from inside the panel lists cargo, node and opencode.
- Remaining: nothing blocking; optional Metal renderer and backdrop-blur
  lightening during motion if frame drops appear under extreme GPU load.
- **Next action:** user feel check (direction/flip, momentum). Then: fix the
  misleading "no Accessibility" log line, Esc/hide-on-blur, wheel scrollback,
  selection/paste, IME, resize, Metal; and strip the retired Lua path from the
  repo/docs (history + `~/.hammerspoon.disabled-2026-11-21` keep it).

## Validation commands

```
PATH="$HOME/.cargo/bin:$PATH"
cargo build --manifest-path app/Cargo.toml
cargo build --release --manifest-path app/Cargo.toml
sh app/scripts/bundle.sh
app/target/HandyTerminal.app/Contents/MacOS/handy-terminal --selftest
app/target/HandyTerminal.app/Contents/MacOS/handy-terminal --demo   # 6 s panel
HT_HOTKEY=ctrl-alt-grave app/target/HandyTerminal.app/Contents/MacOS/handy-terminal
footprint $(pgrep -n -f 'handy-terminal --demo') | grep phys_footprint
```

## Completion

- [ ] Acceptance metrics measured and recorded above.
- [ ] Hotkey focus, glide, session persistence verified on the real machine.
- [ ] Lua module/Kitty clone/Hammerspoon path retired with rollback documented.
- [ ] Docs updated; unrelated diffs (soundbar) untouched.

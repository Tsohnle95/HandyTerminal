# HandyTerminal agent entry point

HandyTerminal is a native macOS drop-down terminal written in Rust on AppKit
(`objc2`). One process owns a frameless vibrancy panel, a global scroll gesture,
and one PTY per tab. There is no Hammerspoon, no kitty clone, and no Lua runtime;
the old implementation is archived under `legacy/` and must not be extended.

## Read this first

1. This file.
2. [`docs/app.md`](docs/app.md) for architecture, permissions, and diagnostics.
3. The active task in [`.agent/tasks/`](.agent/tasks/README.md) if one exists.
4. Only then the specific source symbols you need.

## Commands

```sh
PATH="$HOME/.cargo/bin:$PATH"          # rustup is not on PATH in DSH shells
cargo build --release --offline --manifest-path app/Cargo.toml
sh app/scripts/bundle.sh                # -> app/target/HandyTerminal.app
sh app/scripts/bundle.sh --install      # -> /Applications/HandyTerminal.app
python3 scripts/verify.py               # static repository gate
cargo test --release --manifest-path app/Cargo.toml   # unit tests (config etc.)
```

Runtime checks (live panel; controlled environment):

```sh
/Applications/HandyTerminal.app/Contents/MacOS/handy-terminal --selftest
tail -f ~/Library/Logs/HandyTerminal.log
```

There is no automated test suite. `app/src/view.rs` and `panel.rs` have test hooks
driven by `Contents/Resources/test.conf` in a test bundle (`panel_test`,
`tabs_test`, `close_test`, `dead_test`, `cwd_test`, `motion_test`, `search_test`,
`scroll_test`, `duration_ms`).
`scripts/verify.py` checks Markdown links, shell syntax, and plist syntax only.
`cargo test` covers config parsing, the search matcher and key encoding; it does
not compile the app end to end.

## Module map

| Area | Implementation | Responsibility |
|---|---|---|
| Panel/window | `app/src/panel.rs` | borderless `NSPanel`, geometry, mask reveal, non-activating focus, menu-bar strip |
| Gesture | `app/src/gesture.rs` | consuming CGEventTap: hold `` ` ``/`~` + scroll, replay, momentum |
| Terminal/sessions | `app/src/term.rs` | PTY spawn (interactive login shell), `alacritty_terminal` grid, cwd, tab registry, close/retire |
| View/input | `app/src/view.rs` | tab strip + grid drawing (CoreText), key encoding, IME (`NSTextInputClient`), selection/⌘C/⌘A, mouse reporting, ⌘T/⌘W/⌘V/⌘1-9 |
| Hotkey | `app/src/hotkey.rs` | optional Carbon chord (disabled by default) |
| Installer | `app/scripts/bundle.sh` | build, sign, bundle, optional `/Applications` install |
| Static gate | `scripts/verify.py` | docs links, shell syntax, plist syntax |

## Invariants and trust boundaries

- **Single instance.** A second launch exits (`[app] another HandyTerminal
  instance is running`). Two copies would each own a tap and a panel, so one
  gesture could show in one and hide the other.
- **A `.app` bundle is required** for macOS to activate the process and give the
  panel keyboard focus. A bare `target/release/handy-terminal` opens a panel that
  can never become key.
- **Signing identity matters.** TCC grants (Accessibility, Input Monitoring) are
  tied to the code identity. `bundle.sh` signs with `SnapNote Local Signing`
  (override `HT_SIGN_ID`) so rebuilds keep their grants; ad-hoc signing changes
  the cdhash every build and forces re-approval.
- **The gesture tap is optional at runtime.** Without permissions the app still
  runs; the tap is retried every 2 s until granted. It fails closed (no tap, no
  gesture) rather than swallowing input.
- **The window is always flush with the true screen top.** The menu-bar strip is
  a content offset (`view::set_content_top`) = `max(visibleFrame reservation,
  layer-24 bar height)`; the reservation is the reliable floor (the bar-window
  probe can miss), so a probe failure can never put the tab strip under the
  bar. It is re-checked at 0.3/0.8/1.5 s after show for an auto-hide bar that
  slides in late. Zero only in a fullscreen Space with no reservation and no
  bar. Never move the window per frame.
- **Focus without activation.** The panel is an `NSPanel` with
  `.nonactivatingPanel`: it becomes key while the previous app stays active, so
  keystrokes go to the terminal immediately and nothing is restored on close. Do
  not reintroduce `NSApp.activate()` here; it would steal the menu bar and make
  focus restoration fragile.
- **The reveal is a top-anchored mask** animated with an explicit
  `CABasicAnimation` (linear, 260 ms). Its **position and width are re-anchored
  on every show** to the current panel size: a stale install-time height leaves
  the bottom rows masked out when the panel opens shorter (the grid has them,
  they are just invisible). The model height is full before the animation, so a
  skipped animation shows the panel instead of hiding it.
- **One gesture, reversible.** Hold `` ` ``/`~` and scroll: down shows, up
  hides, and reversing direction works inside the same hold. Only a direction
  change issues a command (24 px accumulated); same-direction repeats and
  momentum must never toggle the panel.
- **Grapheme-aware grid.** The snapshot tracks `end_col` per run so wide glyphs
  advance two columns and combining marks (cell zero-width chars) are appended to
  the run text; drawing per run lets CoreText shape them. Selection text keeps
  zero-width chars too.
- **Terminal typography, not text-view typography.** Cell height is the font box
  (`ascender - descender + leading`) rounded up to a whole pixel — no extra
  leading — and cell width is the `M` advance. Column/row origins, run starts,
  cursor and selection edges are snapped to whole device pixels, and the context
  draws with plain antialiasing: font smoothing (stem darkening) and subpixel
  glyph origins are **off**. Changing these knobs is what makes the grid look
  soft, airy and unlike Terminal.app; do not "improve" the line height.
- **Answer terminal queries.** `alacritty_terminal` emits `Event::PtyWrite`,
  `TextAreaSizeRequest` and `ColorRequest`; the `Proxy` listener writes the replies
  to the PTY writer. Silently dropping them makes programs that probe the
  terminal hang or misrender. Text attributes (bold/italic/underline/strike/
  dim/inverse/hidden) are part of the snapshot, not the raw cell.
- **Shells are disposable and self-healing.** A long-lived zsh can wedge across
  sleep/wake (commands return instantly with no output; the PTY is healthy and
  the shell state is opaque). ⌘R restarts the active tab's shell in place and a
  system-wake observer replaces every idle shell (no child processes), keeping
  cwd. Do not try to "repair" a wedged shell; replace it.
- **Tabs are independent sessions.** Closing/retiring one sends `SIGHUP` to its
  shell group and only that session; the active index moves to a live tab. The
  last tab closing hides the panel; the next show spawns a shell.
- **Never write a raw control byte as text.** Keypad Enter is
  `NSEnterCharacter` (0x03) and 0x03 is the tty's `VINTR`: sending it raw makes
  the shell *interrupt* the typed command (a prompt returns, nothing runs, and
  the line stays highlighted — "the terminal ignored me"). `view::encode_key_parts`
  maps keypad Enter (76) and any `NSEnterCharacter`/`NSNewlineCharacter` to CR,
  sends real sequences for F1-F12/Insert/forward-delete, and drops unmapped
  AppKit private-use keys instead of writing them. Unit tested.
- **IME only when the input source composes.** Plain printable keys use the
  terminal encoder unless the current input source is an IME
  (`TISCopyCurrentKeyboardInputSource` + `IsASCIICapable`), in which case they go
  through `interpretKeyEvents`; a composition owns the keyboard until it commits.
  Routing every key through the input context is not acceptable: the panel is
  non-activating and ordinary typing must stay native-terminal predictable. A
  composition that ends on Return/Tab reports it as `doCommandBySelector:`
  (`insertNewline:`, `insertTab:`), which must forward CR/TAB to the shell.
- **Panel state other threads read must be published, not thread-local.** The
  panel lives in a main-thread `thread_local`. `is_shown`, `contains_point` and
  `main_screen_height` are called from the 1 Hz refresh thread and the gesture
  tap, so they read published atomics/a mutex (`SHOWN`, `FRAME`,
  `MAIN_HEIGHT`) updated by `show`/`hide`. Reading the thread-local from those
  threads always said "no panel", which silently disabled the refresh net and
  wheel-over-panel scrolling — a dropped repaint then left the terminal showing
  an old frame forever, indistinguishable from a dead shell.
- **Shells inherit the session, not the launcher.** `term::spawn_session` scrubs
  the variables that describe how the app itself was started (`TERM` is forced,
  `LANG` is normalised off `C`/`C.UTF-8`, and `DSH_*`, `ELECTRON_RUN_AS_NODE`,
  `COMMAND_MODE`, `NO_COLOR`, `PAGER`, `GIT_PAGER`, `__CFBundleIdentifier`, `_`,
  `MallocNanoZone` are removed). A shell started by a dev-tool session must not
  build differently from the same shell in Terminal.app.
- **Never let the app nap.** The panel never activates the app, so macOS can App
  Nap/throttle it; a `NSProcessInfo` user-initiated activity is held for the app
  lifetime. Removing it makes the terminal appear frozen while the shell
  continues. While the panel is open the grid is refreshed at 1 Hz as a
  self-healing net, and `[pty] output after … (N bytes, head=…)` / `[draw]
  repaint after …` log lines distinguish missing output from missing repaints.
- **Trusted local input.** The configured shell and any `test.conf` command are
  executable code. Treat them as trusted local input; do not log environment
  values or secrets.

## Testing rules

- Do **not** `pkill -f 'HandyTerminal.app/...'` broadly: it matches the installed
  `/Applications` copy and kills the app the user is running. Kill the pid you
  started, or match `app/target/HandyTerminal.app`, never both.
- Launch test bundles directly (`app/target/HandyTerminal.app/Contents/MacOS/…`)
  or with `open -n`; a sandboxed shell can block `openpty`, so launch with file
  access or the panel will have no shell while still testing panel behaviour.
- Build a test bundle with `HT_BUNDLE_ID=com.tssohnle.handyterminal.test sh
  app/scripts/bundle.sh` and launch it with `HT_TEST_SECOND_INSTANCE=1`; that is
  the supported way to exercise the app while the user's installed copy keeps
  running. `type=<text>@<seconds>` in `test.conf` types through the same PTY path
  as ⌘V + Return, so the whole shell → grid → screen chain can be driven without
  a human. Never install a bundle that contains `test.conf`.
- `HT_TRACE=<path>` records every byte written to and read from the PTY plus the
  painted grid; use it before guessing whether the shell or the screen failed.
- Verify visual changes with a screenshot of the *display the panel landed on*
  (geometry uses the screen under the pointer).

## Documentation ownership

`README.md` is for users. `docs/app.md` owns the architecture, permissions, and
diagnostics. `legacy/` is an archive: do not edit it for new work. Update only
the canonical document whose durable truth changes.

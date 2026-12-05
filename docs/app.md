# HandyTerminal: architecture and operations

HandyTerminal is a single macOS application (Rust, AppKit through `objc2`) that
owns its panel window, global gesture, and terminal sessions. It has no external
terminal, no Hammerspoon, and no AppleScript/Accessibility window automation.

## Process and modules

| Piece | File | Notes |
|---|---|---|
| Bootstrap, CLI, test hooks | `app/src/main.rs` | single-instance guard, activation policy, `--selftest`/`--demo`, log redirect |
| Window, geometry, reveal, focus | `app/src/panel.rs` | borderless `HTPanel`, top-anchored mask, focus capture/restore |
| Gesture | `app/src/gesture.rs` | consuming `CGEventTap`, hold `` ` ``/`~` + scroll, replay, momentum |
| Sessions | `app/src/term.rs` | PTY per tab, `alacritty_terminal` grid, cwd, tab registry |
| Drawing and input | `app/src/view.rs` | CoreText runs, tab strip, key encoding, ⌘T/⌘W/⌘V/⌘1-9 |
| Optional hotkey | `app/src/hotkey.rs` | Carbon chord, **off by default** |
| Bundle/install | `app/scripts/bundle.sh` | build, sign, `.app`, optional `/Applications` install |

The reader thread parses PTY output into that tab's `Term` behind a mutex and
pings the main thread with `setNeedsDisplay`. Drawing snapshots runs,
backgrounds, and the cursor, then draws without holding the grid lock.

## Window and geometry

- Borderless `NSPanel` subclass with `.nonactivatingPanel`, `canBecomeKeyWindow`
  true, floating level,
  `canJoinAllSpaces | canJoinAllApplications | fullScreenAuxiliary | ignoresCycle`.
- The panel takes keyboard focus without activating the app: a non-activating
  panel becomes key while the previous app stays active, so the first keystroke
  lands in the terminal and closing the panel returns keys to the still-active
  app. The app is never activated, so there is no activation to restore.
- The window is **always flush with the true screen top**. The content offset
  (`view::set_content_top`) is the larger of `visibleFrame`'s menu-bar
  reservation and the layer-24 bar window's height. The reservation is a
  reliable floor: the bar-window probe can miss (auto-hide, timing, display
  quirks) and previously put the tab strip on the menu-bar line. The inset is
  re-checked 0.3/0.8/1.5 s after show so a late auto-hide reveal still pushes
  the content down. It is zero only when there is neither a reservation nor a
  bar (fullscreen Space).
- Slide geometry is fixed at open time (42% of the visible height, full width).
  The panel is placed on the screen under the pointer.
- Hidden means the mask is closed and the window is ordered out after the
  animation; the shell keeps running.

## Reveal

The content never moves and the window never resizes during the animation. A
top-anchored `CALayer` mask (opaque, anchor `(0.5, 1.0)`, positioned at the top
edge) grows `bounds.size.height` from 0 to the panel height with an explicit
`CABasicAnimation`, linear, 260 ms. The mask geometry (position and width) is
re-anchored on every show: a stale install-time height otherwise masked off the
bottom rows when the panel opened on a shorter screen (the grid had them; they
were simply invisible). The
model height is set to full before the animation, so a skipped animation shows
the panel rather than leaving it invisible.

## Gesture

A consuming session-level event tap watches `` ` `` key downs/ups and scroll
wheels. Holding `` ` `` (or `~`, shift is preserved) and scrolling is a gesture:
down = show, up = hide, and the direction can be reversed **within the same
hold** — you can drop the panel and send it back up without releasing the key.
Direction is deliberate at 24 px of accumulated scroll; same-direction repeats
and trackpad jitter are ignored, so one gesture cannot chatter the panel. Any
scroll marks the key as used, so a tap still types. Momentum ticks are swallowed;
synthetic replay events are tagged so the tap ignores them. The tap needs
Accessibility and Input Monitoring; without them the app still runs and retries
every 2 s.

## Fonts and configuration

Configuration is parsed once at launch by `app/src/config.rs` from
`~/.config/handy-terminal/config` (key = value; out-of-range values are clamped;
environment variables `HT_FONT`, `HT_FONT_SIZE`, `HT_PADDING`, `HT_HEIGHT`,
`HT_OPACITY`, `HT_SCROLLBACK` override the file). Keys: `font`, `font_size`,
`padding`, `height` (fraction), `opacity`, `scrollback`.

Text is drawn with CoreText from the system monospaced font (SF Mono) at 12 pt,
and the ANSI palette follows Apple Terminal's default (muted), which keeps
red/colored output from looking bold. Grid metrics are *terminal* metrics, not
text-view metrics: cell height is the font's own ascender-to-descender box
(plus its leading) rounded up to a whole pixel — no extra leading, so dense
output keeps the row rhythm of Terminal.app instead of drifting apart like a
text editor — and cell width is the font's `M` advance, so any monospaced face
keeps the grid aligned. Glyphs are centered in the cell, every column edge,
row origin, run origin, cursor and selection edge is snapped to a whole device
pixel, and the drawing context uses plain antialiasing with font smoothing
(stem darkening) and subpixel glyph origins off. Those rasterization settings
are what keep 12 pt text crisp and uniformly weighted; enabling smoothing or
subpixel origins makes every stem slightly fatter and softer than the same
font in Terminal.app. The face and size can be set in
`~/.config/handy-terminal/config`:

```ini
font = Menlo
font_size = 13
```

The file is a simple `key = value` list (`#` comments); unknown keys are ignored.
`HT_FONT` / `HT_FONT_SIZE` environment variables take precedence. Values are
read once at launch, so restart the app after editing.

## Terminal protocol responses

`alacritty_terminal` hands query responses back through its `EventListener`; the
app answers them (`PtyWrite`, `TextAreaSizeRequest`, `ColorRequest`) by writing
to the same PTY writer. Device attributes (DA1/DA2), cursor-position reports
(DSR `ESC[6n`) and colour queries therefore get real replies — dropping them
would leave querying programs waiting for a terminal that never answers.

SGR text attributes are rendered: bold, italic (via `NSFontManager`), underline,
strikethrough, dim, inverse, hidden and the 256/true colour palettes.

## Input methods (IME)

The view implements `NSTextInputClient`, so composed input works: when the
current keyboard input source is an IME (not an ASCII-capable layout), plain
printable keys go through `interpretKeyEvents` and the IME can start a
composition. Marked text is stored and drawn at the terminal cursor with an
underline; the committed text is written to the PTY in `insertText`, and the
shell never sees the preedit. While a composition is active the IME owns the
keyboard (Enter/Tab/arrows are consumed by it, not sent to the shell).

With a plain layout the terminal's own encoder stays in charge — the input
context is not relied on for ordinary typing, which keeps arrow/ctrl/option
sequences and Cmd shortcuts predictable. When a composition ends on Return or
Tab the input method reports it as `doCommandBySelector:`
(`insertNewline:`, `insertTab:`); the view forwards CR/TAB to the shell, so a
composition can never swallow the keystroke that submits the line.

The encoder (`encode_key_parts`) owns the key table: Return and the
numeric-keypad Enter both send CR — the keypad key reports itself as
`NSEnterCharacter` (0x03), and writing that byte raw would be `VINTR`, so the
shell would interrupt the line instead of running it. F1-F12, Insert and forward
delete send their xterm sequences, and any key that maps to an AppKit private-use
code or a control character (rather than to a real terminal sequence) sends
nothing, because the shell would receive garbage or run a control action.

## Layout padding

The grid is inset horizontally by 14 pt on both sides (`PAD_X` in the view), the
same inset the tab strip uses, so text never touches the panel edge and the tab
labels line up with the first column. Column count, mouse hit-testing, selection
and the IME candidate rect all use the same inset.

## Search

⌘F opens an inline search bar (right side of the tab strip). Typing filters the
scrollback and screen case-insensitively; matches are highlighted (the current
one brighter), the viewport scrolls to the nearest match at or below the current
top line, and Enter/Shift+Enter walk forward/backward. Esc or ⌘F closes it. The
matcher walks every grid line including history (`search_in` in `term.rs`), so it
is covered by unit tests without a window.

## Selection, copy, mouse

Dragging in the grid selects text (anchored at the press, updated on drag); the
selection is highlighted with the system selection color and ⌘C writes it to the
pasteboard (trailing spaces trimmed, lines joined with newlines). Double-click
selects a word; ⌘A selects the visible viewport; typing clears the selection.
Selection works in viewport coordinates and is translated through the current
scrollback offset when the text is read from the grid.

When the running application enables mouse reporting (`TermMode::MOUSE_MODE`),
presses, drags, releases and wheel events are sent as SGR (`ESC[<b;x;yM`) or
legacy X10 sequences instead of selecting, so tmux/vim/htop mouse support works.
Scrolling then goes to the application rather than the scrollback.

## Scrollback

Wheel/trackpad scrolling over the open panel moves through the 2000-line history
(`Term::scroll_display`); typing or pasting snaps back to the live bottom and the
cursor is hidden while scrolled back. Because the panel is non-activating, AppKit
may not deliver wheel events to it, so the global event tap also handles them: if
the pointer is inside the open panel's frame it scrolls the terminal and swallows
the event, which also stops the app underneath from scrolling instead.

## Paste

⌘V reads `NSPasteboardTypeString` and writes it to the active tab. When the
terminal is in bracketed-paste mode (shells and TUIs enable it) the text is
wrapped in `ESC[200~ … ESC[201~`; otherwise newlines are normalized to carriage
returns so a multi-line paste submits. Copy (⌘C) is not implemented yet because
there is no mouse selection.

## Shell recovery

A long-lived interactive shell can wedge across sleep/wake: commands are accepted
but no longer produce output (job control or shell options lost). The terminal
therefore treats shells as disposable:

- **⌘R** replaces the active tab's shell in place, keeping the working directory.
- On **system wake** (`NSWorkspaceDidWakeNotification`) every *idle* shell (one
  with no child processes) is replaced; tabs running jobs are left alone.
- Shells are also replaced by ⌘T/⌘W as usual.

## Sessions and tabs

Each tab is an independent PTY + `Term` + reader thread in a registry with an
active index. ⌘T spawns an **interactive login shell** (`-l -i`) in `$HOME`, so
the user's rc file is sourced: PATH additions from `~/.zshrc` (cargo, node,
opencode, bun, …) are present exactly as in Terminal/iTerm. A login-only shell
(`-l`) skips `~/.zshrc` and leaves scripts without the user's build environment;
`HOME`/`SHELL` are passed explicitly because launchd's environment is minimal. ⌘W sends `SIGHUP` to that tab's
shell group, removes only that session, and moves the active index; a shell that
exits on its own is retired the same way. Closing the last tab hides the panel
and the next open spawns a fresh shell.

The shell inherits the *session*, not the launcher. HandyTerminal is often
started from another tool's shell (a login item is clean, `open -a` from a shell
is not), so `spawn_session` forces `TERM`/`COLORTERM`/`TERM_PROGRAM`, normalises
`LANG` off `C`/`C.UTF-8` to `en_US.UTF-8`, and removes the variables that
describe the launching context (`DSH_*`, `ELECTRON_RUN_AS_NODE`,
`COMMAND_MODE`, `NO_COLOR`, `PAGER`, `GIT_PAGER`, `__CFBundleIdentifier`, `_`,
`MallocNanoZone`). Identity (`HOME`, `USER`, `LOGNAME`, `SHELL`), `PATH`,
`TMPDIR`, `SSH_AUTH_SOCK` and a real locale still pass through, which is what a
terminal hands its shell. Without the scrub, a build started in the panel could
see `TERM=dumb`, `NO_COLOR`, `ELECTRON_RUN_AS_NODE=1` or another app's bundle id
and behave differently from the same build in Terminal.app — which looks exactly
like a broken terminal. Tab labels show the number and the
shell's working directory (`~` shortened, long paths tail-ellipsized), read with
`proc_pidinfo` and cached for 300 ms.

## Permissions and signing

- **Accessibility** (`kTCCServicePostEvent`) is needed for the tap and synthetic
  replay; **Input Monitoring** (`kTCCServiceListenEvent`) for reading events.
- TCC grants are tied to the code identity. `bundle.sh` signs with the local
  `SnapNote Local Signing` identity when present (`HT_SIGN_ID` overrides) so
  rebuilds keep their grants; ad-hoc signing changes the cdhash every build and
  forces re-approval, and can leave a stale PostEvent record
  (`Failed to match existing code requirement`). If that happens:
  `tccutil reset PostEvent com.tssohnle.handyterminal` (then re-grant).
- A `.app` bundle is mandatory for activation and keyboard focus.
- The app is a login item; `open -a HandyTerminal` restarts it.

## Build, install, remove

```sh
PATH="$HOME/.cargo/bin:$PATH"
sh app/scripts/bundle.sh              # app/target/HandyTerminal.app
sh app/scripts/bundle.sh --install    # /Applications/HandyTerminal.app
open -a HandyTerminal
```

Remove: quit the app, delete `/Applications/HandyTerminal.app`, remove the login
item, `tccutil reset Accessibility com.tssohnle.handyterminal` and
`tccutil reset ListenEvent com.tssohnle.handyterminal`, and delete
`~/Library/Logs/HandyTerminal.log`.

## App Nap and repainting

The panel is a non-activating panel, so the app is never the active application.
macOS may therefore treat it as an idle background app and App Nap it: PTY output
still arrives, but the main queue (repaints) can be throttled, which looks like a
frozen terminal. The app holds a `NSProcessInfo` user-initiated activity for its
lifetime to prevent that.

While the panel is open the visible grid is also refreshed once per second, so a
lost repaint request (for example around a system wake) can leave the screen
stale for at most a moment rather than indefinitely.

That net only works if the tick can *see* the panel. The panel itself lives in a
main-thread `thread_local`, so the tick (and the gesture tap, which also asks
whether the pointer is over the open panel) used to read "no panel" every second
and do nothing: a dropped repaint left the screen frozen at its last frame until
the user hid and re-showed the panel or switched to another terminal. Panel state
those threads need (`is_shown`, `contains_point`, `main_screen_height`) is
therefore published through `SHOWN`/`FRAME`/`MAIN_HEIGHT`.

The log records two things that separate "the shell printed nothing" from "the
screen was not repainting": `[pty] output after … (N bytes, head=…)` when a read
resumes after an idle gap (the head identifies the text, e.g. the script's
`Building …` line), and `[draw] repaint after …` when the view paints after an
idle gap. Set `HT_TRACE=<path>` for the byte-level version (see Diagnostics)
before suspecting the shell.

## Diagnostics

- Log: `~/Library/Logs/HandyTerminal.log` (stderr redirected at startup;
  `[app]`, `[gesture]`, `[term]`, `[tabs]` lines).
- `HT_TRACE=<path>`: appends one line per PTY write (`in`), per PTY read (`out`,
  escaped, truncated) and per painted grid (`grid`, the active screen row by
  row, once a second while the panel is open). The idle-gap log line above
  cannot tell "the shell printed nothing" from "the app read it and never
  painted it"; this can, in order. Off unless the variable is set.
- `--selftest`: opens and closes the panel, prints `debug_state` (shown/visible/
  key/active/front pid/frame) and exits.
- `--demo`: shows the panel for six seconds.
- Test hooks: a `Contents/Resources/test.conf` in a **test bundle** can set
  `panel_test`, `tabs_test`, `close_test`, `dead_test`, `cwd_test`, `motion_test`,
  `gesture_test`, `duration_ms`, `log`, and `exec`. `type=<text>@<seconds>`
  writes `<text>` through the same PTY path as ⌘V followed by Return, so the
  shell → grid → screen chain can be exercised without a keyboard. These are
  diagnostics only; do not ship a bundle containing `test.conf`.
- Test bundle identity: `HT_BUNDLE_ID=com.tssohnle.handyterminal.test sh
  app/scripts/bundle.sh` builds a bundle LaunchServices can tell apart from the
  installed copy, and `HT_TEST_SECOND_INSTANCE=1` lets it run alongside it (its
  `no_gesture=1` means it owns no event tap, so the two cannot fight). This is
  the supported way to test without killing the user's terminal.

## Troubleshooting

| Symptom | Check |
|---|---|
| Panel never appears | Is the app running (`pgrep -f /Applications/HandyTerminal.app`)? Was it launched from the `.app` (focus)? Log for `[app] … exiting` (duplicate instance). |
| Gesture does nothing | Log `[gesture] tap installed`; if absent, grant Accessibility **and** Input Monitoring (Settings → Privacy & Security). Retry is automatic. |
| Text clipped at the top | The mask is refreshed on show; if it persists, confirm the panel is on the expected display (geometry follows the pointer). |
| No shell in the panel | `openpty` failed (e.g. launching from a sandboxed shell). Launch from Finder/`open`; check `[term] failed to start shell`. |
| Permissions keep resetting | Rebuilds must keep the same signing identity; check `codesign -dv /Applications/HandyTerminal.app`. |

## Known limits

No Esc-to-hide or hide-on-blur yet, no images; the renderer is CoreText rather than Metal. The tab strip is always
reserved (28 px) plus the menu-bar strip. Selection while an application is in
mouse-reporting mode is not available (Shift-to-override is not implemented).

## Legacy

`legacy/` contains the previous Hammerspoon module, its kitty clone installer,
and its docs. It is archived for reference and is not built or supported.

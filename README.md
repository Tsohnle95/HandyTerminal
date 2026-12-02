# HandyTerminal

A native macOS drop-down terminal. Hold **`** (or **~**) and scroll, and a
translucent panel slides down from the top edge of the active screen with a live
shell inside. No Hammerspoon, no kitty, no wrapper app: one Rust application with
its own PTY, terminal grid, and CoreText renderer.

## Features

- **Gesture:** hold `` ` `` / `~` and scroll down to open, scroll up to close.
  Tapping `` ` `` still types a backtick; ⌘/⌃/⌥/⇧+`` ` `` pass through.
- **Tabs:** ⌘T opens a tab, ⌘W closes only that tab (its shell group gets
  `SIGHUP`), ⌘1…⌘9 select one. The strip shows `1 ~/code` style labels.
- **Sessions persist** across hides: shell, working directory, scrollback, and
  running jobs stay alive while the panel is parked.
- **Takes keyboard focus on open, without a click.** It is a non-activating
  panel: it becomes key while the previous app stays active, so typing goes
  straight to the terminal and nothing needs to be restored on close.
- **Native look:** frameless vibrancy panel, flush with the true screen top,
  linear top-down reveal driven by Core Animation.
- **Self-cleaning:** a tab disappears when its shell exits; closing the last tab
  hides the panel and the next open starts a fresh shell.

## Requirements

- macOS 14 or newer (developed on macOS 27 arm64), Command Line Tools.
- Rust stable (`cargo`).
- A one-time grant of **Accessibility** and **Input Monitoring** to
  `HandyTerminal` so the global scroll gesture can be captured. The app prompts
  for both on first launch and retries until granted.

Build instructions: [BUILD.md](BUILD.md).

## Build and install

```sh
PATH="$HOME/.cargo/bin:$PATH"
sh app/scripts/bundle.sh             # builds app/target/HandyTerminal.app
sh app/scripts/bundle.sh --install   # installs /Applications/HandyTerminal.app
open -a HandyTerminal
```

A `.app` bundle is required: macOS will not activate a bare binary, so the panel
could never take keyboard focus. The script signs with the local
`SnapNote Local Signing` identity when available (stable TCC identity across
rebuilds) and falls back to ad-hoc signing. Override with `HT_SIGN_ID`.

The app is a login item; `open -a HandyTerminal` restarts it if it is ever not
running.

## Usage

| Input | Result |
|---|---|
| hold `` ` `` or `~`, scroll down | open the panel |
| hold `` ` `` or `~`, scroll up | close the panel (reverse direction without releasing) |
| tap `` ` `` / `~` | type the character |
| ⌘T | new tab |
| ⌘W | close the active tab (only that shell) |
| ⌘1 … ⌘9 | select tab |
| ⌘V | paste (bracketed paste when the shell enables it) |
| drag in the grid | select text; ⌘C copies it |
| double-click | select a word |
| ⌘A | select all visible text |
| ⌘F | search scrollback (Enter/Shift+Enter next/previous, Esc closes) |
| ⌘R | restart the active tab's shell (recovery from a wedged shell) |

A menu-bar item (terminal icon) offers Show / Hide Panel, New Tab, Restart Shell
and Quit, so the background app never needs a terminal of its own to control it.
| scroll over the panel | scroll through scrollback (typing returns to the live prompt) |

## Configuration

The app reads `~/.config/handy-terminal/config` once at launch (`key = value`,
`#` comments, unknown keys ignored):

```ini
font = Menlo        # any installed font family or PostScript name
font_size = 12
padding = 14        # horizontal grid inset, points
height = 0.42       # panel height as a fraction of the screen
opacity = 0.55      # background fill over the vibrancy
scrollback = 2000   # history lines
```

Every key has an environment override for quick experiments: `HT_FONT`,
`HT_FONT_SIZE`, `HT_PADDING`, `HT_HEIGHT`, `HT_OPACITY`, `HT_SCROLLBACK`.
Restart the app after changing anything.

## Project layout

| Path | Purpose |
|---|---|
| [`app/src/panel.rs`](app/src/panel.rs) | window, geometry, reveal animation, focus |
| [`app/src/gesture.rs`](app/src/gesture.rs) | global event tap: hold-`` ` `` + scroll, replay |
| [`app/src/term.rs`](app/src/term.rs) | PTY sessions, grids, cwd lookup, tab registry |
| [`app/src/view.rs`](app/src/view.rs) | tab strip and grid drawing, key encoding |
| [`app/src/hotkey.rs`](app/src/hotkey.rs) | optional Carbon hotkey (disabled by default) |
| [`app/scripts/bundle.sh`](app/scripts/bundle.sh) | build, sign, install the `.app` |
| [`docs/app.md`](docs/app.md) | architecture, permissions, diagnostics |
| [`legacy/`](legacy/README.md) | archived Hammerspoon + kitty implementation |

## Diagnostics

Runtime logs go to `~/Library/Logs/HandyTerminal.log`. `--selftest` exercises the
panel open/close, and test hooks (`panel_test`, `tabs_test`, `close_test`,
`dead_test`, `cwd_test`, `motion_test`, `duration_ms`) can be enabled through
`Contents/Resources/test.conf` in a test bundle. See
[`docs/app.md`](docs/app.md).

## Legacy

The previous implementation (a Hammerspoon module driving a kitty clone) is
archived under [`legacy/`](legacy/README.md) for reference. It is not built,
installed, or supported; the native app in [`app/`](app/Cargo.toml) is the
current version.

## License

MIT. See [LICENSE](LICENSE).

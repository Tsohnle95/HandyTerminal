# Archived: Hammerspoon + kitty implementation

This directory is the previous version of HandyTerminal, kept for reference. It
is **not** built, installed, or supported.

It was a Hammerspoon module (`hammerspoon/handy_terminal.lua`) that drove an
external terminal: by default a separately identified clone of kitty
(`/Applications/HandyKitty.app`), optionally Terminal.app. Hammerspoon captured
the `` ` `` + scroll gesture and animated the terminal window with repeated
Accessibility calls. `install.sh` cloned kitty, changed its bundle identity, and
copied the module into `~/.hammerspoon`.

The native app under [`../app/`](../app/Cargo.toml) replaces it: one process owns
the panel, the gesture, the PTYs, and the renderer, so there is no kitty clone,
no Hammerspoon, no Accessibility window automation, and no AppleScript.

## Contents

| Path | What it was |
|---|---|
| `hammerspoon/handy_terminal.lua` | the runtime module (gesture, spawn, geometry, glide, drivers) |
| `hammerspoon/init.lua` | `hs.ipc` + module load |
| `hammerspoon/handy_terminal_config.example.lua` | example overrides |
| `hammerspoon/HandyTerminal.terminal` | optional Terminal.app profile |
| `install.sh` | Hammerspoon install, kitty clone, profile import |
| `docs/architecture.md`, `docs/operations.md`, `docs/agent-execution.md` | the old canonical docs |
| `docs/kitty-panel-redraw.md` | the old unresolved kitty resize-redraw task |
| `design/handyterminal-top-panel-mockup.html` | the original panel mockup |

These files remain readable as history. Do not extend them; new work belongs in
[`../app/`](../app/Cargo.toml) and [`../docs/app.md`](../docs/app.md).

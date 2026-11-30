# Build HandyTerminal

Short version: build the app, drag it into `/Applications`, open it.

## One-time setup

- macOS with the Xcode Command Line Tools: `xcode-select --install`
- Rust from rustup: https://rustup.rs

## Build

```sh
cd ~/code-repositories/monorepo/handy-terminal
sh app/scripts/bundle.sh
```

That produces the production app at:

```
app/target/HandyTerminal.app
```

## Install by dragging

1. Quit the running copy first. HandyTerminal is a background app with no Dock
   icon, so use:

   ```sh
   pkill -f '/Applications/HandyTerminal.app/Contents/MacOS/handy-terminal'
   ```

2. Drag `app/target/HandyTerminal.app` into `/Applications`, replacing the old
   copy.
3. Open HandyTerminal from Applications. On first launch, allow **Accessibility**
   and **Input Monitoring** when macOS asks (needed for the hold-`` ` `` + scroll
   gesture).

## Or install with one command

```sh
sh app/scripts/bundle.sh --install
open -a HandyTerminal
```

This builds, quits the old installed copy, and copies the app to
`/Applications`.

## Notes

- Always build with `sh app/scripts/bundle.sh`. It creates the `.app` bundle and
  signs it; a bare `cargo build` is not usable as an app.
- The signing identity `SnapNote Local Signing` keeps your Accessibility/Input
  Monitoring grants valid across rebuilds. Switching to ad-hoc signing makes
  macOS ask for permissions again.
- Logs: `~/Library/Logs/HandyTerminal.log`
- Font/size: `~/.config/handy-terminal/config` (`font`, `font_size`); restart
  the app after editing.

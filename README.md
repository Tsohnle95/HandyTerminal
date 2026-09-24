# HandyTerminal

A drop-down terminal for macOS that slides down from the top edge of the screen.

- hold `` ` `` and scroll **down** → the terminal slides into view, focused and ready
- hold `` ` `` and scroll **up** → it slides back up out of view
- tap `` ` `` alone → types a normal backtick (the gesture never steals your tilde)
- `cmd+alt+`` ` `` → same thing without a trackpad

It is a plain [kitty](https://sw.kovidgoyal.net/kitty/) window running a normal
login shell, so whatever you load in it (an agent, an editor, a long build)
stays alive while the terminal is parked off-screen. Pull it down, use it, send
it back up — it will be waiting exactly as you left it. On a fresh boot you get
a blank shell.

## Install

```sh
git clone https://github.com/Tsohnle95/HandyTerminal.git
cd HandyTerminal
./install.sh
```

Needs macOS, [Hammerspoon](https://www.hammerspoon.org/) (the installer fetches
it if it is missing) and [kitty](https://sw.kovidgoyal.net/kitty/) in
`/Applications` (`brew install --cask kitty`, or the release dmg).

The installer copies `hammerspoon/handy_terminal.lua` into `~/.hammerspoon/`,
adds the `require` line to an existing `init.lua` (keeping a backup), and
launches Hammerspoon. Grant Hammerspoon **Accessibility** permission when macOS
asks — without it, it cannot watch the scroll wheel or move the window.

## Configuration

Create `~/.hammerspoon/handy_terminal_config.lua`:

```lua
return {
  command = "hermes",      -- what to run at startup; default is a blank login shell
  slide = 0.32,            -- slide duration in seconds
  heightFraction = 0.45,   -- open height, fraction of the usable screen height
  screen = "focused",      -- "focused" | "mouse" | "primary"
  flip = false,            -- swap the scroll direction if it feels wrong
  autoHideOnBlur = false,  -- slide away when you click into another app
}
```

Every key is optional. The full list, with comments, is the `M.cfg` table at the
top of `hammerspoon/handy_terminal.lua`. Reload Hammerspoon after editing
(menu-bar icon → *Reload Config*).

## How the slide works

macOS actively resists a window being parked above the top of the screen: a
*settled* window gets its top edge snapped back down to the menu bar within
about half a second — and it does that to every app, Finder windows included.
Two things make the slide possible anyway:

1. **AXFrame, not AXPosition.** Off-screen coordinates written through
   `hs.window:setFrame()` (a single AXFrame set) are honoured. The same
   coordinates written through `setTopLeft()` (AXPosition alone) are silently
   dropped — the window simply does not move.
2. **Keep writing.** The snap-back only fires once a window settles. The slide
   streams a new `setFrame()` every 8 ms (~125 fps, ≈0.1 ms per call), so the
   window never settles mid-slide and nothing fights it. On the way up, the app
   is hidden the instant the last sliver leaves the screen, so macOS never gets
   a settled off-screen frame to drag back into view.

Because the height never changes during a slide, kitty never re-lays-out or
re-paints its grid: the window is moved by the window server and nothing else.
That is what makes it smooth — animating window *size* instead forces a full
terminal reflow and repaint on every frame, which is where the tearing and the
half-painted frames come from.

The session is a normal login shell (`/bin/zsh -lic`), so `PATH` entries from
`~/.zshrc` — like the `hermes` CLI — resolve inside the drop.

## Files

    hammerspoon/handy_terminal.lua   the whole thing (config + gesture + slide)
    hammerspoon/init.lua             the init.lua used when you have none
    install.sh                       installer

## Troubleshooting

- **Nothing happens on `` ` `` + scroll.** Hammerspoon needs Accessibility
  permission: System Settings → Privacy & Security → Accessibility. The module
  re-arms its event tap every 5 s, but a permission prompt that was never
  answered can leave it dead — reload Hammerspoon and answer the prompt.
- **Live state:**

  ```sh
  /Applications/Hammerspoon.app/Contents/Frameworks/hs/hs \
    -c 'return require("handy_terminal").debug()'
  ```

  gives you `state=hidden|showing|shown|hiding`, the window frame and whether
  the event tap is alive.
- **Scroll direction feels backwards** → set `flip = true`.

MIT licensed.

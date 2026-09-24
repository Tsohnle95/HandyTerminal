# HandyTerminal

A drop-down terminal for macOS that slides down from the top edge of the screen.

- hold `` ` `` and scroll **down** → the terminal slides into view, focused and ready
- hold `` ` `` and scroll **up** → it slides back up out of view
- tap `` ` `` alone → types a normal backtick (the gesture never steals your tilde)
- `cmd+alt+`` ` `` → same thing without a trackpad

It is a plain [kitty](https://sw.kovidgoyal.net/kitty/) window running an
interactive shell, so whatever you load in it (an agent, an editor, a long
build) stays alive while the terminal is parked off-screen. Pull it down, use
it, send it back up — it will be waiting exactly as you left it. On a fresh boot
you get a blank shell.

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
  command = "",            -- "" = plain interactive shell (default)
  -- command = "hermes",   -- or start something on top of the shell
  slide = 0.35,            -- slide duration in seconds
  heightFraction = 0.45,   -- open height, fraction of the usable screen height
  screen = "focused",      -- "focused" | "mouse" | "primary"
  flip = false,            -- swap the scroll direction if it feels wrong
  autoHideOnBlur = false,  -- slide away when you click into another app
}
```

`command` is a shell fragment run by `/bin/zsh -ic` (so your `~/.zshrc` `PATH`
applies) and is followed by `exec /bin/zsh -i`, so when the agent exits you land
back in the same shell. Every key is optional; the full list with comments is
the `M.cfg` table at the top of `hammerspoon/handy_terminal.lua`. Reload
Hammerspoon after editing (menu-bar icon → *Reload Config* — the terminal
session survives the reload).

## How the slide works

macOS actively resists a window being parked above the top of the screen: a
*settled* window gets its top edge snapped back down to the menu bar within
about half a second — and it does that to every app, Finder windows included.
Four things make a real slide possible anyway:

1. **AXFrame, not AXPosition.** Off-screen coordinates written through
   `hs.window:setFrame()` (a single AXFrame set) are honoured. The same
   coordinates written through `setTopLeft()` (AXPosition alone) are silently
   dropped — the window simply does not move. (This is the one that makes naive
   attempts look like "the animation does nothing".)
2. **Keep writing, on wall-clock time.** The snap-back only fires once a window
   settles, so the slide writes a new `setFrame()` every frame (60 fps), with
   each position computed from the wall clock: a late frame skips ahead instead
   of stretching the slide, so it degrades gracefully on a busy machine, and
   macOS never gets a chance to fight it mid-slide. Measured on an idle one:
   **200 ticks in 1.60 s at 8 ms**, the window reporting exactly the y we wrote
   every time (**0 px deviation**).
3. **Translate, never resize.** The height is constant for the whole slide, so
   kitty never re-lays-out or repaints its grid (measured: ~9 % of one core for
   a full slide). Animating window *size* instead forces a terminal reflow and
   repaint on every frame — that is where tearing and half-painted frames come
   from, and it is why the "animate the height" version felt janky.
4. **Be in front, and vanish at the right moment.** The window is raised and
   focused *before* it travels (otherwise it slides in behind whatever you are
   looking at and looks chopped up), and on the way up the app is hidden only
   once the bottom edge has passed the top of the *physical* screen (`y + h <= 0`)
   — hiding earlier makes the terminal disappear halfway up.

Two related details: the window is parked with a gap big enough to clear the
menu bar (`parkGap = 40`), because a parked window that ends 8 px inside the
screen shows through the translucent menu bar as a dark band; and the app is
spawned detached, so a Hammerspoon config reload (or quitting Hammerspoon) does
not kill your session.

The shell inside is started as `/bin/zsh -i`. Run your shell rc exactly once:
wrapping it as `zsh -lic 'exec zsh -il'` sources `~/.zshrc` twice and prints
duplicate startup output (fastfetch twice, and so on).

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
- **Duplicate terminal / startup output twice** → your `command` sources the
  shell rc twice; see the note above.
- **The slide stutters.** Check the machine before blaming the code:

  ```sh
  ps -A -o %cpu,comm | sort -nr | head
  ```

  When the WindowServer (the compositor) is saturated, *every* window
  animation on the system stutters. Measured here while it sat at ~80%: a
  0.5 s Hammerspoon timer fired after 1.65 s. Screen-recording and
  UI-automation helpers are the usual culprits; close them and the slide is
  smooth again. (Sampling the animation over the `hs` CLI has the same effect —
  each `hs -c` call blocks Hammerspoon's main thread, so measure from a timer
  inside Hammerspoon instead.)
- **Scroll direction feels backwards** → set `flip = true`.

MIT licensed.

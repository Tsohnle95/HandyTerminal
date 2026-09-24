# HandyTerminal

A drop-down terminal for macOS that slides down from the top edge of the screen.

- hold `` ` `` and scroll **down** → the terminal slides into view, focused and ready
- hold `` ` `` and scroll **up** → it slides back up out of view
- tap `` ` `` alone → types a normal backtick (the gesture never steals your tilde)
- `cmd+alt+`` ` `` → same thing without a trackpad

It is a plain [kitty](https://sw.kovidgoyal.net/kitty/) window running an
interactive shell, so whatever you load in it (an agent, an editor, a long
build) stays alive while the terminal is collapsed to a sliver at the top. Pull it down, use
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
  slide = 0.5,             -- slide duration in seconds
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

macOS does not *display* a window above the top of the usable area. It does not
have to refuse the write, either: a window whose top edge sits above the usable
area reports that position perfectly — `hs.window:frame()` reads back exactly
what was written, frame after frame — while **the screen shows nothing**,
because the window server pins a visible window's top edge to the usable area.
Measured with a 2-second slide: **124 accessibility frames of movement, 0 px
deviation in the frame readback, and the screen went from "hidden" straight to
"fully open" with zero intermediate frames.** That is what "it doesn't slide,
it just appears" looks like from the inside.

(An earlier version of this file documented the opposite with the same
measurements — AXFrame honoured, a write every 8 ms, no snap-back. Every one of
those measurements was true. They were measuring the accessibility frame, not
the screen. Screen captures taken during the slide are what settled it.)

So all motion happens in geometry macOS is happy to display:

1. **The top edge never moves.** The window's top is pinned just below the menu
   bar for its whole life. Nothing about that geometry can be constrained, so
   nothing fights the animation.
2. **The height animates.** Collapsed, the window is a 24 px sliver at the top
   (kitty's smallest window); a slide is a reveal down to `heightFraction` of
   the usable height. A terminal anchors its content to the bottom of the grid,
   so the shell output travels down with the window's bottom edge while newer
   scrollback is revealed above it — it reads as a slide, not a resize.
3. **Frames on wall-clock time, capped.** One frame per `stepInterval` (16 ms),
   each advancing by the time that actually elapsed but never more than
   `maxStep` (8 %) of the slide. On a loaded machine the timer callbacks land
   late — measured at 3.3x late here — and that cap is what turns "late" into a
   slower slide instead of a single jump.
4. **The app is hidden only once it is a sliver.** During a retract the window
   stays visible (the compositor is the thing animating it) and goes away at the
   end, where a 24 px state is invisible anyway; on the way back in it is
   already legal before anything is shown, so the unhide has nothing to
   constrain. The window is also raised and focused *before* the reveal, or it
   comes down behind whatever you are looking at.

Two related details: `hs.window.animationDuration` does **not** animate
`setFrame()` (a single set is instant — the frames have to be written by hand);
and the app is spawned detached, so a Hammerspoon config reload (or quitting
Hammerspoon) does not kill your session.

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

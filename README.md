# HandyTerminal

A drop-down terminal for macOS that slides down from the top edge of the screen.

- hold `` ` `` and scroll **down** → the terminal slides into view, focused and ready
- hold `` ` `` and scroll **up** → it slides back up out of view
- tap `` ` `` alone → types a normal backtick (the gesture never steals your tilde)
- `cmd+alt+`` ` `` → same thing without a trackpad

The panel is a plain Terminal.app window running your command — a shell, or
something on top of it (the config here starts the Hermes agent). Whatever you
load stays alive while the panel is collapsed to a sliver at the top: pull it
down, use it, send it back up, and it is waiting exactly as you left it.

## Install

```sh
git clone https://github.com/Tsohnle95/HandyTerminal.git
cd HandyTerminal
./install.sh
```

Needs macOS and [Hammerspoon](https://www.hammerspoon.org/) (the installer
fetches it if it is missing). No other terminal emulator is required —
Terminal.app ships with macOS.

On first run macOS asks two things, and the panel will not appear until both
are allowed:

1. **Accessibility** (System Settings → Privacy & Security → Accessibility) —
   without it Hammerspoon cannot watch the scroll wheel or move the window.
2. **Automation**: *"Hammerspoon" wants to control "Terminal"* — this is what
   lets the module open and drive the drop's window. Click **Allow**; it can
   also be granted ahead of time under Privacy & Security → Automation.

## Why the drop owns its own terminal app

Making the panel "gone" works by hiding its whole application, so the drop has
to own the app it lives in. Sharing the terminal you actually work in is what
breaks: a New Window opened from inside the drop lands in the drop's instance,
parking the panel sweeps it away too, and closing it leaves the panel showing a
blank surface. Point `app` at a terminal you do not otherwise use — Terminal.app
is the natural pick on a machine whose daily terminal is kitty — and the feature
can never touch the windows you work in.

## Configuration

Create `~/.hammerspoon/handy_terminal_config.lua`:

```lua
return {
  app     = "Terminal",    -- the app the drop lives in
  command = "hermes",      -- what to run inside ("" = plain interactive shell)
  slide   = 0.5,           -- slide duration in seconds
  heightFraction = 0.45,   -- open height, fraction of the usable screen height
  screen  = "focused",     -- "focused" | "mouse" | "primary"
  flip    = false,         -- swap the scroll direction if it feels wrong
  autoHideOnBlur = false,  -- slide away when you click into another app
}
```

`command` runs in the window's own shell (Terminal opens your login shell, so
your `~/.zshrc` PATH applies); when the command exits you are left at a shell
prompt in the same window. (Don't wrap it as `zsh -lic '…'` — that sources your
rc twice and prints duplicate startup output.) Every key is optional; the full
list with comments is the `M.cfg` table at the top of
`hammerspoon/handy_terminal.lua`. Reload Hammerspoon after editing (menu-bar
icon → *Reload Config* — the terminal session survives the reload; the module
re-adopts the existing window).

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
2. **The height animates.** Collapsed, the window is a thin sliver at the top; a
   slide is a reveal down to `heightFraction` of the usable height. Every app
   clamps its own smallest window — kitty refuses to go below 24 px, Terminal
   bottoms out around 124 px — so after the first park the module measures what
   the app actually accepted and uses that as the collapsed height from then on.
3. **Frames on wall-clock time, capped.** One frame per `stepInterval` (16 ms),
   each advancing by the time that actually elapsed but never more than
   `maxStep` (8 %) of the slide. On a loaded machine the timer callbacks land
   late — measured at 3.3x late here — and that cap is what turns "late" into a
   slower slide instead of a single jump.
4. **The app is hidden only once it is a sliver.** During a retract the window
   stays visible (the compositor is the thing animating it) and goes away at the
   end, where a sliver is invisible anyway; on the way back in it is already
   legal before anything is shown, so the unhide has nothing to constrain. The
   window is also raised and focused *before* the reveal, or it comes down behind
   whatever you are looking at.

The drop is **born at full height and hidden immediately**, and the command gets
a few seconds to settle before the window is parked to its sliver. Spawned as a
one-row sliver instead, a TUI's cold start scrolls away and the first reveal
shows an empty panel — and a TUI that starts mid-shrink can die outright. The
ready-made window is also how the module survives its own reloads: the session
is not spawned by the config, so restarting Hammerspoon does not kill it, and
the module just re-adopts the window it finds.

Two related details: `hs.window.animationDuration` does **not** animate
`setFrame()` (a single set is instant — the frames have to be written by hand);
and the spawn runs backgrounded, so a first-run consent prompt can never freeze
Hammerspoon's main thread while it waits for an answer.

## Files

    hammerspoon/handy_terminal.lua   the whole thing (config + gesture + slide)
    hammerspoon/init.lua             the init.lua used when you have none
    install.sh                       installer

## Troubleshooting

- **Nothing happens on `` ` `` + scroll.** Hammerspoon needs Accessibility
  permission: System Settings → Privacy & Security → Accessibility. The module
  re-arms its event tap every 5 s, but a permission prompt that was never
  answered can leave it dead — reload Hammerspoon and answer the prompt.
- **The panel never appears, and nothing reports an error.** A Terminal
  instance that is *running but has no windows* can silently swallow new-window
  requests. Quit Terminal (⌘Q) and reload Hammerspoon — the module launches it
  again.
- **The command never shows up in the panel.** An unanswered *Automation*
  prompt ("Hammerspoon wants to control Terminal") holds Apple Event replies
  while the request itself may already have executed — `do script` can create
  the window without ever returning, so the title never gets set. Answer the
  prompt if one is on screen; the module identifies its window even without a
  title, and its spawn never blocks Hammerspoon while a prompt is up.
- **Live state:**

  ```sh
  /Applications/Hammerspoon.app/Contents/Frameworks/hs/hs \
    -c 'return require("handy_terminal").debug()'
  ```

  gives you `state=hidden|showing|shown|hiding`, the window frame and whether
  the event tap is alive.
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

-- Copy to ~/.hammerspoon/handy_terminal_config.lua and edit.
-- Every key is optional; anything you leave out uses the default in
-- handy_terminal.lua.  Reload Hammerspoon after editing
-- (menu bar icon -> Reload Config; the terminal session survives the reload,
-- the module re-adopts the existing window).
return {
  -- The drop window's title (used to find it again with the terminal driver,
  -- and set as the kitty window title with the kitty driver).
  title = "HandyTerminal",

  -- -------------------------------------------------------------------------
  -- driver: what the drop runs in.
  --   "kitty"    -- a kitty the drop OWNS: a clone of the kitty bundle under
  --                 its own app identity (/Applications/HandyKitty.app, made
  --                 by install.sh), frameless and wearing your own
  --                 ~/.config/kitty/kitty.conf (theme, opacity, blur, font).
  --                 Hiding it while parked can never touch a kitty window you
  --                 opened yourself -- your kitty is a different app -- and a
  --                 New Window from inside the drop lands in the clone.
  --   "terminal" -- Terminal.app, which cannot be made frameless: the module
  --                 covers its title bar instead (coverTitlebar below).
  driver = "kitty",
  app    = "HandyKitty",

  -- driver "kitty": the clone's binary (NOT your daily kitty).
  kittyBin = "/Applications/HandyKitty.app/Contents/MacOS/kitty",

  -- driver "kitty": options for the drop window, on top of your kitty.conf.
  -- Frameless, no close confirmation, quit when the last window closes.
  -- (The module adds remember_window_size=no + initial_window_width/height
  -- for this driver by itself: the drop window is spawned at its open size so
  -- the command's startup output lands in a full-height grid -- see the
  -- `command` note below.)
  kittyOpts = { "hide_window_decorations=yes", "confirm_os_window_close=0",
                "update_check_interval=0", "macos_quit_when_last_window_closed=yes" },

  -- driver "kitty": when `command` exits (Ctrl+C in the TUI, or a crash),
  -- hand the window back to an interactive login shell instead of closing it:
  -- you land at a prompt in the same window and can run the command again.
  -- (In the Ink TUI -- `hermes --tui` -- Ctrl+C twice leaves the TUI.)  This
  -- is what Terminal.app's `do script` always did -- and without it, Ctrl+C
  -- looks like the panel crashed.  false = window closes with the command.
  shellOnExit = true,

  -- every window in the app belongs to the drop (true for the clone; false
  -- for Terminal.app, which is shared with windows you open yourself)
  ownApp = true,

  -- Terminal.app profile the drop window is switched to -- TERMINAL DRIVER
  -- ONLY.  "HandyTerminal" is the frosted panel shipped in this repo
  -- (hammerspoon/HandyTerminal.terminal): kitty's Catppuccin palette,
  -- background opacity 0.6 and a blur.  It is a Terminal *settings profile*,
  -- so it must be imported once -- install.sh does that, or `open
  -- hammerspoon/HandyTerminal.terminal` by hand; the module only switches the
  -- window to it.  A profile that was never imported is ignored and the drop
  -- keeps Terminal's default look.  "" leaves the default alone on purpose.
  profile = "HandyTerminal",

  -- Terminal draws its own title bar (traffic lights + window title) at the
  -- top of the window, and there is no way to remove it -- no preference, no
  -- profile key, no scripting property, and macOS refuses to place a window
  -- above the usable-area top so the bar cannot be tucked behind the menu bar
  -- either.  So the module COVERS it: a strip exactly as tall as the bar,
  -- filled with the bar's own colour (#1C1B22 in dark mode), sits over it
  -- whenever the drop is on screen and focused.  Same colour as what it hides
  -- => the cover is invisible and the chrome is gone.  It bows out when you
  -- click into another app, and it absorbs clicks, so the invisible close
  -- button can never be hit by accident.  false leaves the real bar alone.
  -- Only ever active in dark mode (the cover matches the dark chrome tone).
  coverTitlebar = true,

  -- What to run inside the drop terminal.  It runs in the window's own shell
  -- (Terminal opens your login shell, so your ~/.zshrc PATH applies), and when
  -- the command exits you are left at a shell prompt in the same window.
  --
  -- USE `hermes --tui` -- the full-screen Ink front-end.  The panel animates
  -- by RESIZING (the bottom edge unrolls down to open, back up to close), and
  -- only the Ink TUI survives a resize: it re-lays-out for every size.  The
  -- classic inline CLI reads the terminal grid once and never re-lays-out for
  -- a larger one -- after a single shrink/regrow cycle the panel is left
  -- blank with the composer stranded at the top (measured; Ctrl+L and /redraw
  -- do not recover it).  In the Ink TUI, Ctrl+C (twice) drops you back at a
  -- prompt in the same window, and `hermes --tui` starts a fresh one.
  --
  -- The line below is the recommended form; the two parts are explained under
  -- it.  Simpler alternates:
  --   command = "hermes --tui"             -- the module-agnostic minimum
  --   command = "hermes --tui --continue"  -- resume the last conversation
  --   command = ""                         -- a plain interactive shell: a
  --                                        -- blank terminal you load anything
  --                                        -- into; it stays alive while parked
  -- Don't wrap the fragment as `zsh -lic '...'` -- that sources your shell rc
  -- twice and shows duplicate startup output.
  command = "for __v in ${(k)parameters}; do case $__v in HERMES_HOME|HERMES_REAL_HOME) ;; HERMES_*|_HERMES_*|AI_AGENT) unset $__v ;; esac; done; /bin/zsh -c 'hermes --tui; :'",
  --
  -- 1. The prologue scrubs every HERMES_* identity variable this window
  --    inherited (an app launched from a Hermes desktop session exports its
  --    own session identity into every child: Hammerspoon, Terminal.app, this
  --    shell).  A CLI started with those leaking is not a normal CLI: it
  --    registers as source=desktop, so /sessions, bare /resume and `hermes -c`
  --    (all scoped to source=cli) cannot see it; and if it resumes a chat the
  --    desktop still has open it takes that chat's session lease -- the
  --    desktop then refuses its own chat with "This chat is open somewhere
  --    else" and the chat has to be restarted.  The scrub is builtins only,
  --    so it runs IN the login shell: every command typed in this window
  --    later is clean too.  HERMES_HOME / HERMES_REAL_HOME are paths, not
  --    identity, and are kept.
  --
  -- 2. The `/bin/zsh -c 'hermes --tui; :'` tail is what makes the freeze (see
  --    freezeSlide) safe.  The module SIGSTOPs the drop's foreground process
  --    for the visible glide (the terminal driver; the kitty driver animates
  --    by resize and never freezes); if that process were the login shell's
  --    own child, the shell would treat the stop as a suspended job, take the
  --    tty back, and the resumed process would be stopped again (SIGTTOU) on
  --    its first write -- the drop left on a shell prompt, looking as if the
  --    agent had quit.  The wrapper gives the shell a child that never stops
  --    (keep the `; :`: a lone command would let the shell replace the wrapper
  --    instead of forking it, bringing the trap back).  Without a wrapper the
  --    module notices and skips the freeze -- no stall, but the glide
  --    repaints while it slides.

  slide = 0.5,             -- seconds for the motion: the height slide in /
                           -- out.  The panel's top edge stays under the menu
                           -- bar and its bottom edge sweeps down to open and
                           -- back up to close (both drivers).
  stepInterval = 0.016,    -- glide tick (16 ms = 60 fps; the kitty driver
                           -- writes one 1-px step per change, Terminal steps
                           -- its row grid)
  maxStep = 0.08,          -- per-frame cap as a fraction of the slide: a
                           -- loaded machine stretches the slide instead of
                           -- collapsing it into a jump
  heightFraction = 0.45,   -- open height as a fraction of the usable screen
  minHeight = 280,         -- px floor for the open height
  maxHeight = 560,         -- px ceiling (0 = no ceiling)
  collapsedHeight = 24,    -- px height when away.  The kitty driver uses this
                           -- exactly (kitty lands every height); the terminal
                           -- driver treats it as a first-run guess -- the real
                           -- minimum is the app's own: a terminal snaps to
                           -- whole character rows, so the parked sliver is its
                           -- true floor (measured once per display while
                           -- hidden, then exact from there on; ~124-160 px at
                           -- the default Terminal font, re-measured
                           -- automatically if you zoom the font).
  screen = "focused",      -- "focused" | "mouse" | "primary"
  flip = false,            -- swap scroll direction
  autoHideOnBlur = false,  -- slide away when you click into another app
  -- autoHideOnBlur = true,
  freezeSlide = true,      -- (terminal driver only) SIGSTOP the foreground
                           -- process for the glide, so the content is a static
                           -- picture while the window moves (kills the
                           -- per-row repaint flicker).  Only fires when it can
                           -- prove the resume is safe; see the wrapper note
                           -- on `command` above.  The kitty driver never
                           -- freezes: the Ink front-end re-renders per step
                           -- cleanly.
  -- freezeSlide = false,   -- let it repaint while sliding instead

  -- diagnostics (leave off for daily use)
  frameTrace = false,      -- per-frame write+readback log during glides
  logDebug = false,        -- also write trace lines to the system log
  -- frameTrace = true,
}

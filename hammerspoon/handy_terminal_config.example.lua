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
  -- Frameless, no close confirmation, quit when the last window closes. The
  -- module supplies numbered path labels and Cmd+1-9 shortcuts, keeps the bar
  -- at the top and visible for one tab, and disables resize debounce. The bar
  -- renderer is inherited from kitty.conf, so custom tab_bar.py panels survive.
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
  -- USE `hermes --tui` -- the full-screen Ink front-end. Both drivers animate
  -- window height. Kitty accepts exact pixel heights and keeps its command
  -- live so text redraws as the panel changes height. Terminal.app moves by
  -- character rows and can freeze a safely wrapped foreground command during
  -- the visible resize. The Ink TUI re-lays-out after a resize, while the
  -- classic inline CLI reads the grid once and can be left blank after a
  -- shrink/regrow cycle.
  -- In the Ink TUI, Ctrl+C (twice) drops you back at a prompt in the same
  -- window, and `hermes --tui` starts a fresh one.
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

  -- Start in your home directory, never the directory Hammerspoon launched from.
  -- Change this to another existing directory if you want a different start path.
  workingDirectory = os.getenv("HOME") or "/",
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
  -- 2. The `/bin/zsh -c 'hermes --tui; :'` tail makes Terminal's freeze (see
  --    freezeSlide) safe. Kitty keeps the TUI live during its resize so the
  --    text redraws with the changing grid. The Terminal module SIGSTOPs the
  --    foreground process during visible resizing when the process ancestry
  --    proves that resuming it is safe. If it were the login shell's own
  --    child, the shell would treat the stop as a suspended job, take the tty
  --    back, and the resumed process would be stopped again (SIGTTOU) on its
  --    first write. The wrapper gives the shell a child that never stops
  --    (keep the `; :`: a lone command would let the shell replace the
  --    wrapper instead of forking it).

  slide = 0.3,             -- seconds for the panel slide
  stepInterval = 0.016,    -- glide tick (16 ms = 60 fps)
  maxStep = 0.08,          -- per-frame cap as a fraction of the slide: a
                           -- loaded machine stretches the slide instead of
                           -- collapsing it into a jump
  heightFraction = 0.45,   -- open height as a fraction of the usable screen
  minHeight = 280,         -- px floor for the open height
  maxHeight = 560,         -- px ceiling (0 = no ceiling)
  collapsedHeight = 24,    -- px collapse height for Kitty; fallback floor
                           -- guess for the Terminal driver's lattice probe.
                           -- Terminal treats this as a first-run
                           -- guess; its actual minimum comes from the app,
                           -- which snaps to whole character rows, so the parked
                           -- sliver is its true floor (measured once per display
                           -- while hidden, then exact from there on; ~124-160 px at
                           -- the default Terminal font, re-measured
                           -- automatically if you zoom the font).
  screen = "focused",      -- "focused" | "mouse" | "primary"
  flip = false,            -- swap scroll direction
  autoHideOnBlur = true,   -- retract when the panel loses focus
  freezeSlide = true,      -- Terminal.app only: SIGSTOP the foreground process
                           -- during visible resizing when safe resume is
                           -- proven; see the wrapper note on `command` above.
  -- freezeSlide = false,   -- let Terminal's UI repaint during the glide

  -- diagnostics (leave off for daily use)
  frameTrace = false,      -- per-frame write+readback log during glides
  logDebug = false,        -- also write trace lines to the system log
  -- frameTrace = true,
}

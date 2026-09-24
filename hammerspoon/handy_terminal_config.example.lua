-- Copy to ~/.hammerspoon/handy_terminal_config.lua and edit.
-- Every key is optional; anything you leave out uses the default in
-- handy_terminal.lua.  Reload Hammerspoon after editing
-- (menu bar icon -> Reload Config; the terminal session survives the reload,
-- the module re-adopts the existing window).
return {
  -- The app the drop lives in.  Point this at a terminal you do not otherwise
  -- use: the module hides this whole application while the drop is parked and
  -- only ever manipulates the drop's window -- and it will not hide the app
  -- at all while another visible window of yours is open in it.
  -- Terminal.app ships with macOS.
  app = "Terminal",
  title = "HandyTerminal", -- the drop window's title (used to find it again)

  -- What to run inside the drop terminal.  It runs in the window's own shell
  -- (Terminal opens your login shell, so your ~/.zshrc PATH applies), and when
  -- the command exits you are left at a shell prompt in the same window.
  --   "hermes"  -> start the agent (the default here)
  --   ""        -> a plain interactive shell: a blank terminal you load
  --                anything into; it stays alive while collapsed.
  -- Don't wrap the fragment as `zsh -lic '...'` -- that sources your shell rc
  -- twice and shows duplicate startup output.
  command = "hermes",
  -- command = "hermes --continue",
  -- command = "",

  slide = 0.5,             -- seconds for the slide in / out
  stepInterval = 0.016,    -- glide tick (16 ms = 60 fps, as far as the app's
                           -- row grid allows)
  maxStep = 0.08,          -- per-frame cap as a fraction of the slide: a
                           -- loaded machine stretches the slide instead of
                           -- collapsing it into a jump
  heightFraction = 0.45,   -- open height as a fraction of the usable screen
  minHeight = 280,         -- px floor for the open height
  maxHeight = 560,         -- px ceiling (0 = no ceiling)
  collapsedHeight = 24,    -- px height when away: a first-run guess only.
                           -- The real minimum is the app's own: a terminal
                           -- snaps to whole character rows, so the parked
                           -- sliver is its true floor (measured once per
                           -- display while hidden, then exact from there on;
                           -- ~160 px at the default Terminal font, and it is
                           -- re-measured automatically if you zoom the font).
  screen = "focused",      -- "focused" | "mouse" | "primary"
  flip = false,            -- swap scroll direction
  autoHideOnBlur = false,  -- slide away when you click into another app
  -- autoHideOnBlur = true,

  -- diagnostics (leave off for daily use)
  frameTrace = false,      -- per-frame write+readback log during glides
  logDebug = false,        -- also write trace lines to the system log
  -- frameTrace = true,
}

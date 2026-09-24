-- Copy to ~/.hammerspoon/handy_terminal_config.lua and edit.
-- Every key is optional; anything you leave out uses the default in
-- handy_terminal.lua.  Reload Hammerspoon after editing
-- (menu bar icon -> Reload Config; the terminal session survives the reload,
-- the module re-adopts the existing window).
return {
  -- The app the drop lives in.  Point this at a terminal you do not otherwise
  -- use: the module hides this whole application while the drop is parked and
  -- only ever manipulates the drop's window.  Terminal.app ships with macOS.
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
  heightFraction = 0.45,   -- open height as a fraction of the usable screen
  minHeight = 280,         -- px floor for the open height
  maxHeight = 560,         -- px ceiling (0 = no ceiling)
  collapsedHeight = 24,    -- px height when away: a starting guess.  The real
                           -- floor is measured after the first park -- every
                           -- app clamps its own smallest window (kitty stops at
                           -- 24 px, Terminal at about 124 px) -- and used from
                           -- then on.  The window is only ever a thin sliver at
                           -- the top; it is never parked above the screen,
                           -- which macOS would not display.
  screen = "focused",      -- "focused" | "mouse" | "primary"
  flip = false,            -- swap scroll direction
  autoHideOnBlur = false,  -- slide away when you click into another app
  -- autoHideOnBlur = true,
}

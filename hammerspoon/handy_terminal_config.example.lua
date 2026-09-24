-- Copy to ~/.hammerspoon/handy_terminal_config.lua and edit.
-- Every key is optional; anything you leave out uses the default in
-- handy_terminal.lua.  Reload Hammerspoon after editing
-- (menu bar icon -> Reload Config; the terminal session survives the reload).
return {
  -- What to run inside the drop terminal.
  --   ""         -> a plain interactive shell (default): a blank terminal you
  --                 load anything into; it stays alive while collapsed.
  --   "hermes"   -> start your agent on top of the shell; when the agent exits
  --                 you are dropped back into the same shell.
  -- The fragment runs via `/bin/zsh -ic`, so your ~/.zshrc PATH applies.
  -- Careful: don't wrap it as `zsh -lic 'exec zsh -il'` -- that sources your
  -- shell rc twice and shows duplicate startup output (fastfetch twice, etc).
  command = "",
  -- command = "hermes",
  -- command = "hermes --continue",

  slide = 0.5,             -- seconds for the slide in / out
  heightFraction = 0.45,   -- open height as a fraction of the usable screen
  minHeight = 280,         -- px floor for the open height
  maxHeight = 560,         -- px ceiling (0 = no ceiling)
  collapsedHeight = 24,    -- px height when away.  kitty will not go below
                           -- 24 px (its smallest window), and the window is only
                           -- ever a sliver at the top -- it is never parked above
                           -- the screen, which macOS would not display.
  screen = "focused",      -- "focused" | "mouse" | "primary"
  flip = false,            -- swap scroll direction
  autoHideOnBlur = false,  -- slide away when you click into another app
  -- autoHideOnBlur = true,

  -- Background opacity of the drop terminal (1 = solid).  The drop inherits
  -- kitty.conf, so a very glassy theme can leave the panel almost invisible
  -- over a dark wallpaper; 0.9 keeps it clearly readable while staying glassy.
  opacity = 0.90,
  -- opacity = 0.6,        -- if you want it exactly as glassy as the theme
}

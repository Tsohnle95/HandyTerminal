-- Copy to ~/.hammerspoon/handy_terminal_config.lua and edit.
-- Every key is optional; anything you leave out uses the default in
-- handy_terminal.lua.  Reload Hammerspoon after editing.
return {
  -- What to run when the terminal starts.  A shell fragment, run through
  -- /bin/zsh -lic so your ~/.zshrc PATH is in effect.
  command = "exec /bin/zsh -il",   -- blank login shell (default)
  -- command = "hermes",           -- start your agent, ready to chat
  -- command = "hermes --continue",-- ...and pick up the last session

  slide = 0.32,            -- seconds for the slide in / out
  heightFraction = 0.45,   -- open height as a fraction of the usable screen
  minHeight = 280,         -- px floor for the open height
  maxHeight = 560,         -- px ceiling (0 = no ceiling)
  screen = "focused",      -- "focused" | "mouse" | "primary"
  flip = false,            -- swap scroll direction
  autoHideOnBlur = false,  -- slide away when you click into another app
  -- autoHideOnBlur = true,
}

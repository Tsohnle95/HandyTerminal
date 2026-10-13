-- ~/.hammerspoon/init.lua
--
-- HandyTerminal -- a drop-down kitty terminal for macOS.
--   hold ` + scroll down  -> slide the terminal down from the top edge
--   hold ` + scroll up    -> slide it back up and out of view
--   tap `                 -> types a normal backtick
--   cmd+alt+`             -> fallback toggle
--
-- The implementation lives in ~/.hammerspoon/handy_terminal.lua
-- (https://github.com/Tsohnle95/monorepo/tree/main/handy-terminal)

require("hs.ipc") -- lets the `hs` command line tool talk to Hammerspoon

local ok, err = pcall(require, "handy_terminal")
if not ok then
  hs.alert.show("handy_terminal failed to load:\n" .. tostring(err))
end

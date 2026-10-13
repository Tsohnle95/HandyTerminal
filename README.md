# HandyTerminal

HandyTerminal is a drop-down terminal for macOS, controlled by Hammerspoon. Hold the backtick key and scroll down to reveal the panel; scroll up to park it. Tapping backtick still types a backtick, and Command–Option–backtick is a keyboard toggle. In HandyKitty, Command–1 through Command–9 select tabs when the panel is focused or under the pointer. The terminal process stays alive while the panel is parked, so its shell and scrollback remain available when reopened.

The default driver uses a separate clone of kitty, which can be hidden without hiding your normal kitty windows. Terminal.app is available as an alternative; it is shared with your other Terminal windows and needs Automation permission for Hammerspoon.

## Requirements

- macOS and [Hammerspoon](https://www.hammerspoon.org) with Accessibility permission.
- Kitty installed at `/Applications/kitty.app` for the default driver, or use the built-in Terminal.app alternative.

## Install

```sh
git clone https://github.com/Tsohnle95/monorepo.git
cd monorepo/handy-terminal
sh install.sh
```

The installer downloads Hammerspoon if it is missing, prepares the HandyKitty clone when kitty is installed, copies the module to `~/.hammerspoon`, connects it to `init.lua`, imports the optional Terminal profile, and launches Hammerspoon. Grant Hammerspoon Accessibility permission in System Settings → Privacy & Security → Accessibility. If you choose the Terminal driver, approve the first Hammerspoon-to-Terminal Automation prompt.

## Configuration

Copy `hammerspoon/handy_terminal_config.example.lua` to `~/.hammerspoon/handy_terminal_config.lua`, edit it, and reload Hammerspoon from its menu bar menu. Reload re-adopts the existing terminal window, so the running shell session survives. The example recommends the wrapped `hermes --tui` command; edit `command` if you use a different terminal program. Kitty redraws the live TUI on each height change during the panel slide. Terminal.app can freeze a safely wrapped foreground command during its visible resize. To choose Terminal.app, set `driver = "terminal"`, `app = "Terminal"`, and `ownApp = false` in your config. The last setting is required because Terminal is shared with your other windows.

For setup details and recovery, see [operations](docs/operations.md). For driver behavior and design constraints, see [architecture](docs/architecture.md).

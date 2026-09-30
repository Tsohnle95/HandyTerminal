# Setup, validation, and recovery

This document owns user setup and operational procedures: install/update effects, permissions, configuration, available checks, troubleshooting, reset, and uninstall. The [architecture guide](architecture.md) owns runtime contracts and invariants; [`install.sh`](../install.sh), the Lua config tables, and the Terminal profile remain the exact implementation/configuration.

## Requirements and setup

- macOS and Hammerspoon. If `/Applications/Hammerspoon.app` is absent, the installer downloads the latest GitHub release; the repository does not pin a Hammerspoon release.
- Kitty at `/Applications/kitty.app` for the default kitty driver. The installer makes `/Applications/HandyKitty.app` from the installed kitty. To use Terminal.app instead, set `driver = "terminal"`, `app = "Terminal"`, and `ownApp = false` in your user config. The `ownApp` override is required so the module identifies its titled panel instead of treating every Terminal window as its own.
- Hammerspoon Accessibility permission for global input and window control.
- Terminal-driver users also need to approve Hammerspoon's Automation request to control Terminal on first use.

From a checkout, install with:

```sh
sh install.sh
```

The installer copies the module to `~/.hammerspoon/handy_terminal.lua`, creates or updates `init.lua` (backing up an existing file before appending the require), imports the Terminal profile, and launches Hammerspoon. When importing the profile, it closes only a newly created window using that profile. If the installed kitty version differs, it removes/replaces the existing HandyKitty clone and attempts an ad-hoc signature under a separate app identity. Rerun the installer after upgrading kitty so the clone follows the installed version. Review [`install.sh`](../install.sh) for the exact filesystem and download effects before changing the installer or running it in another environment.

Grant Accessibility in System Settings → Privacy & Security → Accessibility. With the Terminal driver, allow the first Hammerspoon → Terminal Automation prompt. The default kitty path launches the clone directly and does not request that Automation access.

## Configuration and reload

Copy `hammerspoon/handy_terminal_config.example.lua` to `~/.hammerspoon/handy_terminal_config.lua`, edit the returned table, then reload Hammerspoon from its menu bar menu. Reload re-adopts the existing terminal window, so its running shell session survives. Kitty launch options, including numbered tab labels and shortcuts, take effect on a fresh HandyKitty launch, not merely a Hammerspoon reload that re-adopts an existing window. Both drivers start in `workingDirectory` (default: `$HOME`, with fallback to `/`), not Hammerspoon's launch directory; set that option to another existing path to change it. HandyTerminal also forces the centered built-in `fade` tab bar for its HandyKitty process, regardless of the custom renderer in `kitty.conf`; this does not alter the user's regular Kitty app. The example contains the recommended kitty driver setup and comments for each override. The module's built-in defaults are in `M.cfg` in [`handy_terminal.lua`](../hammerspoon/handy_terminal.lua); the example overrides those values. The panel retracts when it loses focus by default and leaves the clicked app focused; set `autoHideOnBlur = false` only if you want it to remain open while you work elsewhere. In particular, the built-in command is `hermes`, while the example recommends its wrapped `hermes --tui` command. A custom command is run in the panel's login shell.

While HandyKitty is open, Command–1 through Command–9 select existing numbered tabs; they do not create tabs. Kitty chooses the last tab if the requested index is larger than the tab count. When the pointer is over the panel but another app is focused, the shortcut brings HandyKitty forward first. Other apps retain their own Command–digit shortcuts; Terminal.app's shared driver does not install these mappings. New Kitty mappings apply on a fresh HandyKitty launch, not merely a Hammerspoon reload that re-adopts an existing window.

The Hermes-specific example removes inherited `HERMES_*`, `_HERMES_*`, and `AI_AGENT` identity variables while keeping `HERMES_HOME` and `HERMES_REAL_HOME`. It then runs `hermes --tui` under a wrapper used by Terminal's safe-freeze check. If you replace this with another command, review the comments next to `command` and `freezeSlide` in the example and the process-safety section of the [architecture guide](architecture.md).

The Terminal profile is optional. `install.sh` imports `hammerspoon/HandyTerminal.terminal`; to import manually, open that file and close the new profile window it opens. A missing profile leaves Terminal's current appearance in place.

## Repository checks and runtime diagnostics

There is no build system, dependency lockfile, Lua parser, checked-in test suite, or CI gate. The installer targets macOS and the profile is a macOS property list. Run the bounded static repository gate with Python 3's standard library plus the macOS `sh` and `plutil` commands:

```sh
python3 scripts/verify.py
```

The gate checks local Markdown links and heading anchors, routed symbols in `AGENTS.md`, installer shell syntax, and profile plist syntax. It does not parse the Lua module or exercise Hammerspoon, either driver, OS permissions, animation, shell behavior, restart, or hardware/display behavior. No supported Hammerspoon/Lua/kitty versions are pinned in the repository.

`init.lua` loads `hs.ipc`, which enables the Hammerspoon `hs` command-line client when installed. To inspect a running module:

```sh
hs -c 'print(require("handy_terminal").debug())'
```

With a panel session available for live interaction, the module also exposes:

```sh
hs -c 'require("handy_terminal").selftest()'
hs -c 'require("handy_terminal").measure(3)'
```

These diagnostics trigger real show/hide operations. `selftest()` posts synthetic gestures; `measure()` opens and closes the configured panel several times and enables per-frame tracing temporarily. Do not run them while an important interactive session cannot tolerate a panel transition. Retrieve the measurement result from Hammerspoon with `hs -c 'print(require("handy_terminal").measureResult)'` after it completes.

## Troubleshooting

| Symptom | Check | Source and evidence |
|---|---|---|
| Gestures do nothing | Confirm Hammerspoon has Accessibility permission, reload it, and inspect the `tap` status in `debug()`. Hold backtick and scroll down to show or up to hide; you can change direction without releasing it. | `tap` and `M.show`/`M.hide` in the module; controlled `selftest()` if live interaction is safe. |
| Panel stays open after clicking away | Check that the user config has not set `autoHideOnBlur = false`; the default retracts the panel and leaves the newly focused app in front. | `autoHideOnBlur` and the app-scoped window-unfocused watcher in the module. |
| Panel opens on the wrong display, or Terminal motion is irregular | Check `screen`, `heightFraction`, Terminal row-lattice state, and `frameTrace`. | `screenFor`, `geom`, `probeLattice`, `glide`; `measure()` is a live diagnostic. |
| Kitty panel does not appear | Confirm the configured `kittyBin` exists and HandyKitty matches the installed kitty version; rerun installer after a kitty upgrade. | `M.spawn`, `watchForNewWindow`, and the five-second watchdog; `debug()` and Hammerspoon logs. |
| Terminal panel does not appear | Confirm `driver`/`app`, allow Automation access, and check the Hammerspoon console for the spawn timeout/profile message. | Terminal adapter in `M.spawn`; `watchForNewWindow`; `debug()`. |
| Parked Terminal remains visible | Another visible Terminal window prevents hiding the shared app; close it or accept the parked sliver. | `foreignVisible` and `hideAppIfOurs`; this is the protection for unrelated Terminal windows. |
| Other Terminal windows are treated as part of the panel | Set `ownApp = false` whenever `app = "Terminal"`; `ownApp` defaults to `true`. | `isOurs` and `foreignVisible`; do not hide the shared app under the wrong ownership setting. |
| Terminal profile does not change appearance | Import `HandyTerminal.terminal`, check `profile`, or leave the Terminal default profile selected. | `M.spawn` applies a profile only when present; appearance is optional. |
| Panel does not use the expected colors/opacity | Kitty reads `~/.config/kitty/kitty.conf`; Terminal uses the imported `HandyTerminal` profile when `profile` names it. | The clone inherits kitty settings; Terminal profile selection is optional. |
| Terminal title bar appears | Check dark appearance and `coverTitlebar`; the cover is a focus-aware canvas overlay, not removal of the system title bar. | `ensureShield`, `measureTitlebarH`, `syncShield`. |
| Terminal panel freezes or shows an unexpected prompt | Terminal skips freezing when ancestry cannot be proven safe. A legacy freeze record is thawed on module load/watchdog. Check the example command wrapper and `freezeSlide`; for an older/custom setup that left the process stopped as a shell job, `fg` in that same shell may resume it. | `resolveFg`, `freezeNow`, `thawNow`, `thawStale`; inspect `debug()` and Hammerspoon logs. |
| Hermes transcript disappears or only the input remains after panel resize | The Kitty driver requests redraws during every panel frame. The classic inline CLI may not recover its layout after a shrink/regrow cycle; use the Hermes TUI command from the example or restart Hermes in the panel. | Kitty option assembly in `M.spawn`; see the [architecture](architecture.md#driver-contracts). |
| Kitty text redraws only after the height slide | Confirm the launch option `resize_debounce_time=0.0 0.0` is appended after custom `kittyOpts`, then restart HandyKitty. | Kitty option assembly in `M.spawn`; see the [architecture](architecture.md#driver-contracts). |
| Kitty window closes when the command exits | Keep `shellOnExit` enabled to hand the window to an interactive login shell; if changed, respawn the panel for the new config to take effect. | Kitty launch tail in `M.spawn`. |
| Need a fresh panel | `hs -c 'require("handy_terminal").kill()'` ends the panel session; the watchdog then attempts to spawn a fresh one. | `M.kill` and `watchdog`. Kitty quits HandyKitty; Terminal sends CONT/HUP to processes on the panel TTY and closes its titled window. |

For detailed state, run `debug()` before changing configuration. When `logDebug` is enabled, module trace lines go to Hammerspoon's log; `frameTrace` adds per-frame geometry readbacks during a glide.

## Uninstall

Remove the `require("handy_terminal")` line from `~/.hammerspoon/init.lua`, delete `~/.hammerspoon/handy_terminal.lua` and your optional config, then reload Hammerspoon. If you want to remove the drop app too, remove `/Applications/HandyKitty.app`; it is the clone created for HandyTerminal. Removing the Terminal profile or Hammerspoon itself is separate and not required to disable this module.

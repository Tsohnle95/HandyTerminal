# Kitty panel tab labels and resize redraw

Status: DRAFT
Mode: PROJECT

## Goal and acceptance

- Numbered Kitty tabs show only the final working-directory name (for example `1 /orbit`), without model text; the selected renderer controls their layout and can include custom header panels.
- Terminal content and the tab strip stay visible during the panel glide; show/hide, focus restoration, session persistence, screen selection, and Terminal.app behavior remain intact.

## Canonical context

- Docs: [architecture](../../docs/architecture.md#driver-contracts), [operations](../../docs/operations.md#repository-checks-and-runtime-diagnostics).
- Source: `hammerspoon/handy_terminal.lua` (`M.spawn`, `glide`, `M.show`, `M.hide`); installed copy at `~/.hammerspoon/handy_terminal.lua` (same bytes at last check).
- Validation: `python3 scripts/verify.py`, `git diff --check`, controlled live Hammerspoon/Kitty checks; no automated runtime tests. Static gate does not parse Lua.

## Invariants and affected surfaces

- Hammerspoon reload re-adopts a live Kitty window; changed spawn arguments do not update that window. Avoid ending the user's shell/TUI session or changing their shared `~/.config/kitty` files.
- Kitty driver spawns at full height and shrinks/grows the visible window with the top pinned. `resize_debounce_time=0.0 0.0` is appended after custom `kittyOpts`; Terminal.app has a separate geometry/freeze contract.
- The user's shared Kitty config uses a custom tab-bar renderer; HandyTerminal preserves its `tab_bar_style`, keeps `tab_bar_min_tabs=1`, and sets `tab_bar_align=center`. Don't edit the shared renderer for a panel-only fix.

## Phases and checkpoints

| Phase | Status | Validation | Checkpoint / next action |
|---|---|---|---|
| Short, centered path labels | committed | Local Kitty-template evaluation; live tab-only capture centered three labels; static gate passed | `602a1fa`; installed module updated; live HandyKitty received targeted `kitten @ load-config` overrides without restarting. |
| Preserve custom top-bar renderer | implemented; live application pending | Repo and installed module preserve `tab_bar_style`, set `tab_bar_min_tabs=1`, and retain Cmd+1–9 mappings | Reload Hammerspoon, then recreate HandyKitty when ending the current shell/TUI is safe. |
| Diagnose resize-time blanking | active | Captured only top 20px of live window: labels appeared while opening and at rest, but vanished intermittently during resizing; user also reports terminal content vanishing | Investigate Kitty rendering/geometry without guessing at unrelated user config. Controlled experiments with 48px collapsed height and slower frame writes did not establish a fix; all runtime tuning was restored. |
| Durable, safe repair | pending | Controlled direct check of both content and tab strip during motion; regression checks for both drivers | Challenge geometry/repaint alternatives for redraw, re-adoption, interruption, and session safety before implementation. |

## Resolved decisions

- Use the final component of Kitty's `tab.active_wd`, not the app-controlled title or full path. Full paths filled the bar so `tab_bar_align=center` had no remaining space to shift; live crop with short labels showed centered tabs.
- Do not change Kitty's shared config or kill/restart the running session for validation.
- Do not ship a taller collapsed height or slower glide based on the inconclusive controlled trials.

## Current risks or blockers

- Kitty's own framebuffer/screenshot was intermittently blank during the live resize; the static repository gate cannot prove an animation fix. A more substantial geometry/rendering change must be reviewed against the Kitty and Terminal contracts before coding.
- A Hammerspoon reload is needed before future HandyTerminal-spawned Kitty instances use the new on-disk title template; the running Kitty instance already received equivalent remote overrides. Avoid asking the user to restart Kitty again just to test labels.

## Completion

- [ ] Acceptance and preserved behavior verified.
- [ ] Cumulative validation and full diff/commit review complete.
- [ ] Canonical docs updated; real remaining work transferred to backlog.
- [ ] Task file deleted after completion.

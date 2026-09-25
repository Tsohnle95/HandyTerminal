# HandyTerminal agent entry point

HandyTerminal is a macOS Hammerspoon automation module written in Lua. Hammerspoon captures the backtick-plus-scroll gesture and controls a persistent terminal window. The two drivers are a separately identified HandyKitty clone (default) and shared Terminal.app (AppleScript, optional profile).

## Load context progressively

Read this file first, then only applicable scoped instructions, task-relevant canonical docs, and the specific source symbols/tests needed. Expand only when evidence requires it. Current source is a single `hammerspoon/handy_terminal.lua` module, so there are no justified scoped instructions today. For any target path, check for `AGENTS.md` between the root and that path before editing; scoped files should contain local deltas and route to this policy.

Detailed workflow modes, planning, validation, recovery, delegation, and documentation ownership live in [docs/agent-execution.md](docs/agent-execution.md). Durable runtime truth is in [docs/architecture.md](docs/architecture.md); setup, verification and recovery procedures are in [docs/operations.md](docs/operations.md). [Task-memory rules and active work](.agent/tasks/README.md) explain interruption recovery. README is for users; do not make it a second agent manual.

## Module map and ownership

| Area | Implementation | Responsibility |
|---|---|---|
| Runtime and both terminal drivers | [`hammerspoon/handy_terminal.lua`](hammerspoon/handy_terminal.lua) | Config/default merge, event tap, terminal lifecycle, geometry/glide, app/window safety, process freeze/thaw, watchdog, diagnostics |
| Hammerspoon load | [`hammerspoon/init.lua`](hammerspoon/init.lua) | Load `hs.ipc` and require the module with an error alert |
| Install/update | [`install.sh`](install.sh) | Hammerspoon presence, HandyKitty clone, module copy, profile import, init wiring, app launch |
| User settings and recommended command | [`hammerspoon/handy_terminal_config.example.lua`](hammerspoon/handy_terminal_config.example.lua) | Example overrides; not the built-in defaults |
| Terminal appearance | [`hammerspoon/HandyTerminal.terminal`](hammerspoon/HandyTerminal.terminal) | Optional Terminal.app profile, not runtime state |
| Product overview | [README.md](README.md) | Public usage entry point, routed to operations and architecture |
| Agent workflow | [docs/agent-execution.md](docs/agent-execution.md) | Canonical execution policy |
| Runtime intent/contracts | [docs/architecture.md](docs/architecture.md) | Canonical architecture, state, invariants, driver boundaries, cross-boundary flows |
| User/setup procedures | [docs/operations.md](docs/operations.md) | Canonical setup, permissions, validation, troubleshooting, recovery, uninstall |
| Static repository verification | [scripts/verify.py](scripts/verify.py) | Local documentation links, routed symbols, installer shell syntax, profile plist syntax |

The Lua module's `M.cfg` is the built-in default owner. The example config overrides it. In particular, the built-in command is `hermes`; the example config recommends a wrapped `hermes --tui` command. Do not duplicate a full option inventory in docs.

## Commands and actual validation coverage

Install for a user with `sh install.sh`; it can download current Hammerspoon and writes under `/Applications` and `~/.hammerspoon`. It is not a build or validation command. There is no build system, dependency lock, automated test suite, CI workflow, or pinned Hammerspoon/Lua/kitty toolchain.

Run the bounded static repository gate (Python 3 standard library, `sh`, and macOS `plutil`):

```sh
python3 scripts/verify.py
```

The gate checks local Markdown links/anchors, symbols routed by the root guide, installer shell syntax, and profile plist syntax. It does not parse Lua or prove runtime behavior. `hs -c 'print(require("handy_terminal").debug())'` inspects a running module; `selftest()` and `measure()` operate on the live panel and belong to controlled manual acceptance, not an unattended gate. See operations for effects and recovery.

## Symptom and change router

| Symptom/change | Canonical reading | Likely implementation | Behavior evidence |
|---|---|---|---|
| Backtick/scroll gesture ignored | [Operations: troubleshooting](docs/operations.md#troubleshooting); [architecture: gesture flow](docs/architecture.md#gesture-to-panel) | `tap`, `M.show`, `M.hide`, `M.toggle` | No automated tests; permission check, `debug()`, controlled `selftest()` |
| Panel stays open after focus changes | [Operations: troubleshooting](docs/operations.md#troubleshooting); [architecture: spawn, hide, and recovery](docs/architecture.md#spawn-hide-and-recovery) | `M.hide`, `M.state`, app-scoped window-unfocused watcher | No automated tests; controlled click-away and `debug()` |
| Wrong screen, jump, or uneven glide | [Architecture: driver contracts/invariants](docs/architecture.md#driver-contracts) | `screenFor`, `geom`, `probeLattice`, `glide`, `M.show`, `M.hide` | No automated tests; `measure()`/`frameTrace` in a safe live session |
| Kitty or Terminal spawn/config behavior | [Architecture: driver contracts](docs/architecture.md#driver-contracts); [Operations: setup/configuration](docs/operations.md#configuration-and-reload) | `M.cfg`, `M.spawn`, `watchForNewWindow`, `findWindow` | Static shell/plist checks only; controlled runtime inspection if required |
| Other Terminal window might be hidden | [Architecture: invariants](docs/architecture.md#invariants-and-trust-boundaries); [Operations: troubleshooting](docs/operations.md#troubleshooting) | `isOurs`, `foreignVisible`, `hideAppIfOurs` | No automated tests; inspect code and verify against a controlled second window if required |
| Terminal freezes or session recovery changes | [Architecture: state/invariants](docs/architecture.md#configuration-and-ownership); [Operations: diagnostics](docs/operations.md#repository-checks-and-runtime-diagnostics) | `resolveFg`, `freezeNow`, `thawNow`, `thawStale`, `M.kill`, `watchdog` | No automated tests; process/TTY behavior requires controlled direct validation |
| Installer, permissions, reset, or uninstall | [Operations](docs/operations.md) | `install.sh`, `init.lua`, `M.spawn`, `M.kill` | `sh -n install.sh`; never run installer as a test |

There are currently no test files; do not invent test coverage. `M.selftest()` and `M.measure()` are source-provided live diagnostics, not an automated suite. Important flow changes must account for both adapters and their distinct permission, geometry, process, and recovery behavior.

## Execution and safety summary

Use PATCH for localized low-coupling changes, FEATURE for coordinated known work, PROJECT for architectural/shared-contract/state/security/recovery work, and BATCH to orchestrate independent outcomes. Persistent planning is required only where the execution protocol says it reduces recovery or rework; PROJECT uses [.agent/tasks/](.agent/tasks/README.md) and receives an adversarial plan review before coding.

Inspect Git status before editing. Preserve pre-existing work; never reset, clean, stash, overwrite, discard, or commit unrelated changes. Avoid installer/app mutations during validation. Do not inspect secret values to understand configuration. Treat the user config as executable Lua and the configured shell command as trusted code. Update only canonical docs whose durable truth changes. Finish with targeted evidence, diff review, valid references, and accurate reporting of unverified macOS behavior.

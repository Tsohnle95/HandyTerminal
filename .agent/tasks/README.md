# Temporary task memory

Use a task file when durable recovery materially reduces the cost of a multi-phase change, handoff, coordination, or interruption. PATCH work stays in context; FEATURE work normally stays in context; PROJECT work uses a reviewed task file; BATCH uses one only when recovery or overlap warrants it.

Lifecycle: `DRAFT → REVIEWED → ACTIVE → COMPLETE → DELETE`.

- Start from [`_TEMPLATE.md`](_TEMPLATE.md); use one focused file per active outcome or justified batch.
- Before implementation, record verified behavior and acceptance, then challenge the plan for missing contracts, tests, compatibility, state, security, races, recovery, duplication, sequencing, and scope. Mark it `REVIEWED` only after resolving or recording those risks.
- Keep status, useful checkpoints, next action, and blockers current. Link canonical docs/source/tests instead of copying them.
- A completed file is temporary: move genuine remaining work to the backlog and delete the completed task file after final review. Git preserves completed implementation history.
- A fresh agent should recover from root/scoped instructions, this index, the active task, relevant canonical docs, current source/tests, and meaningful Git checkpoints without conversation history.

Active: [Native Rust HandyTerminal app](native-panel-app.md) (ACTIVE; panel, gesture, tabs, and session lifecycle working; remaining polish in the task file). The old kitty task moved to [`legacy/docs/kitty-panel-redraw.md`](../../legacy/docs/kitty-panel-redraw.md).

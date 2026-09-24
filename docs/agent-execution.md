# Agent execution protocol

This is the canonical owner of coding-agent execution behavior in HandyTerminal. Root and any future scoped `AGENTS.md` files route here and retain only essential local rules.

> **Use the minimum process that keeps expected repair cost acceptably low. Planning is valuable when it reduces uncertainty, coordination cost, or likely rework—not as ceremony.**

## Core loop

Understand → route context → classify → plan as needed → implement → targeted validation → review → canonical validation → update durable truth → checkpoint.

Progressively load context: root `AGENTS.md` → applicable scoped instructions → task-relevant canonical docs → specific implementation symbols/tests → expand only when evidence requires it. Do not preload every guide, reopen settled facts repeatedly, ingest whole large files for localized changes, or crawl generated/dependency/build content. Prefer self-explanatory code. Comments preserve non-obvious invariants, protocol quirks, security assumptions, race defenses, compatibility needs, and rationale.

## Execution modes

### PATCH

Use for localized, low-coupling, well-understood work with clear acceptance and straightforward verification.

Inspect relevant source/docs/tests → make the smallest coherent change → targeted validation → diff review → canonical validation → update durable docs only if truth changed → logical commit when appropriate. PATCH never needs a persistent plan file.

### FEATURE

Use for coordinated work across multiple files/components or dependent steps while architecture remains understood. Keep a concise in-context plan covering acceptance, affected components/contracts, sequence, validation, and significant uncertainty. Implement in small testable slices and reassess after meaningful progress. Persist task memory only when session boundaries, handoff, coordination, or recovery justify it.

### PROJECT

Use for architecture, shared contracts, migrations, persistence, security/trust, concurrency, recovery, major integrations, substantial uncertainty, or tightly coupled phases.

Before coding:

1. Create a temporary task file from `.agent/tasks/_TEMPLATE.md`.
2. Inspect current behavior and record verified facts, with links to canonical docs, source, and tests.
3. Define acceptance, preserved behavior, invariants, constraints, affected surfaces, phases, and validation.
4. Challenge the plan for unsupported assumptions, missing contracts/tests, compatibility, security, state, races, recovery, duplication, sequencing, excessive scope, and unverifiable goals.
5. Resolve the review findings or record real blockers, then mark the task `REVIEWED` before implementation.

Implement one phase at a time. Validate and review each phase; checkpoint independently sound commits when appropriate. Keep useful continuation state and checkpoint IDs current. At completion, run cumulative/integration validation, review the full diff and commit series, update canonical docs, move genuine remaining work to the backlog, and delete the completed temporary task file. Git preserves completed implementation history.

### BATCH

Use BATCH for multiple independently completable outcomes in one request; it is orchestration, not a complexity level. Triage the whole batch once for shared causes, dependencies, conflicts, and overlapping ownership. Cluster/order outcomes, classify each as PATCH, FEATURE, or PROJECT, then execute logical units separately. Use durable batch memory only when recovery/handoff warrants it.

## Classification, validation, and replanning

Classify using ambiguity, blast radius, coupling, architectural novelty, failure cost, and testability. Start lighter only when a mistaken assumption can be detected and corrected safely. Validation should match risk and acceptance: logic/state needs focused behavior evidence; shared contracts need producer and consumer coverage; persistence/security/concurrency/recovery needs failure-path evidence; UI/OS/external integration needs direct interaction where required. A repository gate proves only the behavior it exercises. Report unsupported runtime and unverified surfaces plainly.

Replan when assumptions/contracts prove false, scope grows materially, unexpected dependencies appear, two repairs fail for the same cause, unrelated refactoring becomes prerequisite, a durable contract/migration emerges, the invariant is unclear, or context is dominated by obsolete investigation. Preserve verified work, summarize new evidence, adjust the plan/mode, and continue from a known-good state.

## Delegation

Delegation is optional. Parallelize independent discovery, investigation, and review when it lowers total correctness cost; parallelize implementation conservatively. Do not concurrently change coupled contracts or shared state without agreed boundaries. The coordinating agent owns integrated architecture, sequencing, synthesis, and final validation. Treat delegated output as evidence to review, not accepted truth.

## Temporary task memory and recovery

`.agent/tasks/README.md` owns task-memory use and lifecycle; `_TEMPLATE.md` owns the compact format. PATCH never requires a task file. FEATURE normally stays in context. PROJECT uses temporary durable memory. BATCH uses it only when warranted. Task files contain current acceptance, affected surfaces, invariants, phases/status, validation, useful checkpoints, resolved decisions, risks, and completion criteria—not copied architecture or discussion transcripts.

A fresh agent resumes from root/scoped instructions, the active task file, relevant canonical docs, current source/tests, and meaningful Git checkpoints without conversation history. Keep permanent docs about the current system, active task memory about current work, and Git about completed history.

## Git and documentation ownership

Inspect Git status before editing and preserve all pre-existing work. Never reset, clean, stash, overwrite, discard, or commit unrelated changes. Commit only agent-owned, independently sound changes using logical checkpoints when appropriate. Never commit secrets or experimental debris.

Each durable fact has one canonical owner. Source/config/schema own machine-represented values; tests own executable behavior; architecture docs own intent, responsibilities, contracts, invariants, and navigation; operations docs own setup, verification, deployment, debugging, and recovery; `AGENTS.md` owns concise routing and essential repository rules. Update only the owner whose truth changed. A pure refactor with unchanged durable truth needs no documentation churn.

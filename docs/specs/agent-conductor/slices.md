# Agent Conductor: Vertical Slice Plan

Derived from [spec.md](./spec.md). Each slice delivers runnable, tested value independently and keeps existing `decknix` / `deckmacs` workflows intact.

---

## Slice 0: `*PR Review*` Quick-Wins (`deckmacs`) ✓

- **Status:** **Completed** (bot/Dependabot/ops auto-draft plan synthesis, stale-review banner + `R` incremental `compare/OLD...NEW` diff / `C-u R` agent re-review, and one-key `S` bot-PR ship action in `*PR Review*` and `*Review Board*`; 15/15 ERT tests passing in `decknix-pr-review-view-test.el`).
**Goal:** Close the three immediate review-workflow gaps without waiting for the Conductor bus.
- **Changes:**
  1. Enable `v` (`*PR Review*`) for Dependabot and ops/bot-authored PRs (synthesise a clean default review plan from `ctx.json` / GitHub diff metadata when no full review plan file exists yet, or trigger a fast bot-PR analysis).
  2. Support **re-review** of stale reviews directly inside `v` (detect `my_review_sha != head_sha`, show incremental diff since `my_review_sha`, and allow submitting a fresh review via `C-c C-c`).
  3. Add a one-key `S` (`ship`) action in `*PR Review*` / `*Review Board*` for approved bot-authored PRs (runs `/ship` or safe auto-merge dispatch after explicit confirmation).
- **Acceptance:** ERT tests cover Dependabot plan fallback, stale-SHA re-review diff range, and bot-PR ship action confirmation; byte-compile clean.

---

## Slice 1: Kafka-Shaped `EventBus` over SQLite WAL (`decknix`) ✓

- **Status:** **Completed** (`cli/src/bus.rs` implementing `EventBus` trait + `SqliteEventBus` over `~/.local/state/decknix/conductor/bus.db` with WAL, `busy_timeout = 5000`, idempotent `UNIQUE(topic, correlation_id)`, `packets`/`consumer_offsets`/`decisions`/`channels`/`pipelines` tables, `decknix bus publish|poll|history|channels|decisions|answer|defer|export-summary`, atomic `~/.config/decknix/hub/conductor-summary.json` export, Rust unit tests, and `docs/src/cli/conductor-bus.md`).
**Goal:** Durable local topic/packet bus with Kafka semantics and zero extra daemons.
- **Changes:**
  - `cli/src/bus.rs`: `EventBus` Rust trait + `SqliteEventBus` (`~/.local/state/decknix/conductor/bus.db`, WAL, `busy_timeout = 5000`, `BEGIN IMMEDIATE`).
  - Tables: `packets`, `consumer_offsets`, `decisions`, `channels`, `pipelines`.
  - Idempotent publishing on `UNIQUE(topic, correlation_id)`.
  - CLI subcommands: `decknix bus publish`, `decknix bus poll`, `decknix bus history <partition_key>`, `decknix bus channels [create|list|delete]`, `decknix bus decisions`, `decknix bus answer <card_id> ...`, `decknix bus export-summary` (atomically writes `~/.config/decknix/hub/conductor-summary.json`).
- **Acceptance:** Rust unit tests cover publish/poll/offset commit, idempotent duplicate rejection, `parent_id` threading, `DecisionCard` lifecycle (`open -> answered | deferred`), and atomic summary JSON export.

---

## Slice 2: Unified `DecisionCard` Inbox & Immediate Per-Card Dispatch (`decknix` + `deckmacs`) ✓

- **Status:** **Completed** (`resolve_on_answer_action` + `execute_answer_dispatch` immediate dispatch in `cli/src/bus.rs`; `sync_decisions_to_bus` + `parse_asking_options` + `expire_stale_decisions` in `cli/src/router.rs` publishing human-gated router events and live `CHOOSE ONE` prompts into `bus.db` + `conductor-summary.json`; `deckmacs-decisions.el` sidebar `⚑ Decisions` badge & `*Decisions*` immediate-dispatch inbox with ERT tests).
**Goal:** Retire `/tmp/.../decisions-*.org` on day 1; answer any single decision immediately while deferring others.
- **Changes:**
  - Wire existing decision producers into `decknix bus publish --kind decision`:
    - `decknix router`: `kargo.prd_ready`, `pr.approved_with_comments`, `kargo.stage_failed`, `lane.blocked_turn`.
    - `decknix session`: `CHOOSE ONE` turn-signal extraction -> automatic `DecisionCard` packet with `on_answer` dispatching the chosen reply straight to the owning session.
    - Optional org connectors (e.g. PAM grant approvals, Slack/PR reply drafts with editable `draft_payload`).
  - `decknix bus answer <card_id> --choice <key> [--edit <text>]` executes `on_answer` immediately and marks only that card `answered`.
  - Sidebar `Decisions` counter badge (`⚑ N decisions (P0/P1)`) reading `conductor-summary.json` (zero subprocesses).
- **Acceptance:** Answering card #2 dispatches only card #2 within `<1s` while cards #1 and #3 remain open/deferred; duplicate router ticks never duplicate open cards.

---

## Slice 3: 3-Pane `*Conductor*` Emacs Workbench, Priority Engine & P0/P1 Notifications (`deckmacs` + `decknix`) ✓

- **Status:** **Completed** (`deckmacs-conductor.el` 3-pane `*Conductor*` workbench toggled via `C-c A d` + `deckmacs-conductor-test.el` including 50-card render benchmark; `compute_decision_score`, `decknix bus pin`, `ConductorConfig` (`conductor.toml`), and `P0`/`P1`-only `notify_high_priority_decisions` with 15m per-mission cooldown in `cli/src/bus.rs` & `cli/src/router.rs`).
**Goal:** Discord-like keyboard-first Emacs command centre replacing direct agent-shell babysitting.
- **Changes:**
  - `deckmacs-conductor.el` (`C-c A C` global toggle):
    - Left pane: Channels/Topics + unread & `P0`/`P1` badges (`+` create channel, `t` tag filter).
    - Middle pane: Priority-ranked Queue (`P0`..`P3` + age boost + `!` pin + `z` snooze).
    - Right pane: Selected Thread / `DecisionCard` / `Artifact` preview (`1`–`9` decide immediately, `e` edit draft, `d` defer, `v` open rich viewer, `l` tail log, `a` attach agent-shell).
  - Deterministic prioritiser in `decknix` (`conductor.toml` overrides for channel/tag/author boost).
  - Out-of-Emacs macOS Notification Centre / Hammerspoon HUD for `P0` + `P1` only (15m per-mission dedupe, click focuses card in `*Conductor*`).
- **Acceptance:** ERT tests cover 3-pane rendering, key actions, priority sorting, snooze/pin; `decknix-perf-hitch` measures `<20ms` paint under 500 cached packets / 50 open threads.

---

## Slice 4: Declarative Phased Pipeline DAG Engine (`decknix` + `deckmacs`) ✓

- **Status:** **Completed** (`cli/src/pipeline.rs` implementing TOML/JSON + 4 built-in templates [`pr-delivery`, `bot-pr-ship`, `multi-model-review`, `multi-repo-rollout`], sequential stages, parallel fan-out, barrier/quorum fan-in, cross-mission `wait_for` barriers, bounded `on_fail_goto` retry loops with automatic `DecisionCard` escalation, zero-token `human_gate` phases, mid-flight `amend` rewind, clean `abort`, sub-conductors `parent_mission_id`, inline ASCII phase bars, and `pipeline_to_mermaid`/`portfolio_to_mermaid`; `deckmacs-conductor-overview.el` implementing `M` Portfolio Overview & `m` Mission DAG 2x PNG Mermaid views + `V` HTML canvas + inline phase bars in `*Conductor: Detail*`).
**Goal:** Complex multi-phase work orchestrated deterministically outside any LLM context window.
- **Changes:**
  - `cli/src/pipeline.rs`: TOML/JSON pipeline loader and Tier 0 event-driven DAG engine consuming `EventBus` packets.
  - Supports sequential stages, **parallel fan-out**, **barrier fan-in / quorum join**, **cross-mission barriers**, **bounded retry/fix loops** with automatic `DecisionCard` escalation, **zero-token `human_gate` phases**, **mid-flight `amend` / `abort`** directives, and **hierarchical sub-conductors** (`parent_mission_id`).
  - Built-in reference templates: `pr-delivery.toml`, `bot-pr-ship.toml`, `multi-model-review.toml`, `multi-repo-rollout.toml`.
  - Live phase-bar visualisation in `*Conductor*` right pane (`✓ impl → ✓ lint → ◐ bot-loop (r1) → ⚑ prd-gate → ○ verify`).
- **Acceptance:** Rust state-machine tests verify fan-out/fan-in joins, bounded loop escalation at `max_rounds`, crash/replay reconstruction from `bus.db`, mid-flight `amend` rewind, and `abort` compensation.

---

## Slice 5: Topic Composer & 3-Tier Hybrid Worker Pool (`decknix` + `deckmacs`) ✓

- **Status:** **Completed** (`cli/src/conductor.rs` implementing `decknix conductor compose|tick|status|daemon`, 3-tier execution router [`cli:*` Tier 0, confidence-gated `local-llm:*` Tier 1 with safe shadow fallback, minimal-context `agent:ephemeral` Tier 2a, and `max_builders_per_repo = 1` `agent:warm-repo` Tier 2b], `Progress` packet logging with `session_id` + `log_path`, and Rust unit tests; `deckmacs-conductor.el` adding `c` `*Conductor Compose*` [`C-c C-c` immediate publish], `l` live `auto-revert-tail-mode` worker log tail, and `A`/`J` interactive `agent-shell` escape hatch + ERT tests).
**Goal:** Fire directives into `#channels` anytime with zero waiting; route work to the cheapest capable tier.
- **Changes:**
  - `c` in `*Conductor*` opens a lightweight directive composer (`C-c C-c` publishes `Directive` packet immediately and returns).
  - `decknix conductor daemon` routes packets across the 3-tier execution ladder:
    - Tier 0: deterministic CLIs (`0` tokens).
    - Tier 1: `decknix-llm` local MLX (`0` cloud tokens, confidence-gated >= 95% / N >= 30).
    - Tier 2a: ephemeral per-packet ACP workers (minimal assembled context from thread summary + upstream artifacts, exiting on completion).
    - Tier 2b: warm per-repo builder lanes (max 1 builder/repo) for multi-round coding.
  - Built-in `l` (live log tail) and `a` (interactive `agent-shell` attach) escape hatches on every Tier 2 packet.
- **Acceptance:** Publishing a directive while workers are busy succeeds in `<50ms`; ephemeral workers receive only phase-scoped context and emit typed `Progress`/`DecisionCard`/`Artifact` packets.

---

## Slice 6: Compaction, Performance Audits & Cloud Bus Adapter Readiness (`decknix`) ✓

- **Status:** **Completed** (`decknix bus compact` archiving closed packets >30d to `.jsonl.zst` + `VACUUM`/`wal_checkpoint(TRUNCATE)` while preserving open decisions & active pipelines, wired weekly into `org.nixos.decknix-session-gc`; 500-packet CLI poll latency & 50-card 3-pane Emacs render benchmarks passing; `cli/eventbus-packet.schema.json` + `docs/specs/agent-conductor/eventbus-contract.md` schema-validated in `cargo test`).
**Goal:** Keep local footprint tiny and validate cloud-adapter portability.
- **Changes:**
  - Weekly SQLite compaction & gzipped JSONL archival of closed missions older than 30 days.
  - `decknix perf` / `decknix-perf-hitch` benchmark suite asserting `<20ms` Emacs paint and `<10ms` CLI poll latency.
  - Documented `EventBus` adapter contract (JSON Schema + topic naming) ready for an optional cloud Kafka / Redpanda / PubSub bridge when cloud-deployed agents are introduced.

---

## Slice 7: Persistent Channels, Shared Topic Context & Throwaway Ephemeral Workers (`decknix` + `deckmacs`) ✓

- **Status:** **Completed** (built-in system channels `#decisions`, `#pr-reviews`, `#ships` permanently seeded in `SqliteEventBus::open`; `recent_answers` exported to `conductor-summary.json` and rendered under `RECENT Q&A` in `*Conductor*`; `decknix conductor context <channel> [--add-note|--set-note]` + `T`/`C-u T` in Emacs assemble <=6 KB topic-scoped context from notes, recent Q&A, active pipelines, and worker receipts; `ExecutionTier::EphemeralAgent` now spawns stateless headless throwaway workers `claude -p` / `pi --print` with zero Emacs buffer bloat and parses follow-up `{"decision": ...}` JSON blocks into decoupled `spawn_ephemeral` `DecisionCards`).

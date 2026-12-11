# Agent Conductor Specification

**Status:** Approved for phased implementation  
**Repos:** `decknix` (CLI, EventBus, Pipeline Engine, Worker Runner), `deckmacs` (3-pane `*Conductor*` Emacs workbench, `*PR Review*` quick-wins, notifications)  
**Origin:** Refined from `/Users/ldeck/Code/ldeck/agent-conductor.md`

---

## 1. Problem & Paradigm Shift

Interactive `agent-shell` sessions conflate two orthogonal concerns inside one linear scrolling transcript:

1. **Execution logs:** streaming tool calls, shell output, retries, and thinking traces.
2. **Human decision objects:** structured questions needing context, options, recommendation, consequences, and an action when answered.

Consequences observed in daily multi-lane operation:
- Questions get buried under later tool output, forcing manual scroll-back or ad-hoc decision files (`/tmp/.../decisions-*.org`).
- Answering decisions in a batch file delays execution of fast items while slower items wait for research.
- Long-lived interactive agent consoles burn growing context-window tokens on standardised procedures that deterministic tools or a local LLM should run for zero cloud tokens.

**Core Shift:** Move the human's primary interface from *chatting with agents* to a **keyboard-first, topic-based `*Conductor*` workbench** backed by a durable, Kafka-shaped local **EventBus** and a **Phased Pipeline DAG Engine**. Agents become an implementation detail (Tier 2 workers) that users inspect (`l` tail logs) or attach to (`a`) only when needed.

---

## 2. Architecture Overview

```
External Sources (GitHub, Jira, Kargo, CI, Slack, Hub, Cron)
        │
        ▼ (Source Connectors)
┌─────────────────────────────────────────────────────────────┐
│  decknix EventBus (Rust trait; local SQLite WAL backend;    │
│  cloud Kafka / Redpanda / PubSub adapter-ready)             │
│  topics · partition_keys · offsets · parent_id · schemas    │
└───────┬──────────────────────────┬──────────────────────────┘
        │                          │
        ▼                          ▼
┌───────────────────┐    ┌────────────────────────────────────┐
│ Pipeline Engine   │    │ 3-Tier Execution Workers           │
│ (Typed Phase DAG: │───▶│  Tier 0: Deterministic CLIs (0 tok)│
│  seq, fan-out/in, │    │  Tier 1: Local MLX LLM (0 cloud)   │
│  bounded loops,   │    │  Tier 2: Ephemeral + Repo-Warm     │
│  human-gates,     │    │          Frontier Agents (ACP)     │
│  amend/abort)     │    └──────────────────┬─────────────────┘
└───────┬───────────┘                       │ (typed output packets)
        └──────────────┬────────────────────┘
                       ▼
        ┌──────────────────────────────────────┐
        │ Emacs *Conductor* 3-Pane Workbench   │
        │  Left:   Channels / Topics + badges  │
        │  Middle: Priority-ranked Threads &   │
        │          open Decision Cards         │
        │  Right:  Thread / Decision Card /    │
        │          Artifact viewer (*PR Rev*)  │
        │  + macOS/Hammerspoon P0/P1 alerts    │
        └──────────────────────────────────────┘
```

---

## 3. Core Domain Model (4 Primitives)

1. **Channel / Topic:** Discord-like logical stream or saved tag filter (e.g. `#incidents`, `#pr-reviews`, `#ships`, `#pilot`, `#decknix`, `#ideas`). Users CRUD channels and tags freely.
2. **Mission / Thread:** One workstream keyed by a `partition_key` (e.g. `ORG-123`, `acme/widgets#42`). Owns an ordered, immutable chain of Packets and optionally an active Pipeline DAG instance.
3. **Packet (Immutable Event):** Typed, schema-versioned record on the `EventBus`:
   - `Directive`: human -> system (`start`, `amend`, `note`, `reprioritise`, `abort`).
   - `Progress`: worker/pipeline -> system (phase transition, CI state, deploy stage, summary).
   - `DecisionCard`: worker/pipeline -> human. First-class interactive object:
     - `id`, `mission_id`, `phase_id`, `title`, `context_md`, `options[]` (`key`, `label`, `consequence`, `recommended`, `destructive`), `draft_payload` (optional editable Slack/PR/Jira text), `priority` (`P0`..`P3`), `status` (`open | answered | deferred | expired | superseded`), `on_answer` (typed packet/action emitted immediately on answer).
   - `DecisionAnswer`: human -> system (`card_id`, `choice`, `edited_text`, `note`). Dispatched **immediately per card**, never batched.
   - `Artifact`: typed rich payload (`pr_review_plan`, `code_plan`, `diff`, `mermaid`, `draft_message`, `standup_snapshot`) opened in specialised Emacs viewers (`*PR Review*`, `*Plan Review*`, etc.).
4. **Worker / Consumer:** Independent consumer group reading from one or more topics, tracking its own committed offset, executing idempotently via `correlation_id`, and emitting output packets (or dead-lettering to `dlq.<topic>` on poison errors).

---

## 4. EventBus Design (Kafka Semantics, Zero Local Broker Ops)

### 4.1 Rust Trait Contract (`decknix::bus::EventBus`)

```rust
pub trait EventBus: Send + Sync {
    fn publish(&self, packet: NewPacket) -> Result<PacketRecord>;
    fn poll(&self, consumer_group: &str, topics: &[&str], limit: usize) -> Result<Vec<PacketRecord>>;
    fn commit_offset(&self, consumer_group: &str, topic: &str, offset: i64) -> Result<()>;
    fn thread_history(&self, partition_key: &str, limit: usize) -> Result<Vec<PacketRecord>>;
    fn open_decisions(&self, filter: DecisionFilter) -> Result<Vec<DecisionCardRecord>>;
}
```

### 4.2 Local Default Backend: SQLite WAL

Stored at `~/.local/state/decknix/conductor/bus.db` (`journal_mode = WAL`, `busy_timeout = 5000`, `BEGIN IMMEDIATE` writers):
- `packets(offset INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE, topic TEXT, partition_key TEXT, parent_id TEXT, correlation_id TEXT, kind TEXT, schema_version INT, priority INT, tags_json TEXT, payload_json TEXT, created_at INT)`
- `consumer_offsets(consumer_group TEXT, topic TEXT, last_offset INT, updated_at INT, PRIMARY KEY(consumer_group, topic))`
- `decisions(card_id TEXT PRIMARY KEY, packet_offset INT, mission_id TEXT, channel TEXT, priority INT, status TEXT, snoozed_until INT, created_at INT, answered_at INT)`
- `channels(name TEXT PRIMARY KEY, description TEXT, filter_tags_json TEXT, pinned INT, created_at INT)`
- `pipelines(mission_id TEXT PRIMARY KEY, template TEXT, state TEXT, dag_json TEXT, current_phases_json TEXT, updated_at INT)`

**Idempotency:** `UNIQUE(topic, correlation_id)` (when non-null) guarantees duplicate polls from `decknix-hub` or `decknix router` never create duplicate packets or duplicate `DecisionCard`s.

**Cloud Portability:** Because every consumer talks only to `EventBus` and serialises versioned JSON packets, adding a Kafka / Redpanda / GCP PubSub adapter later for remote cloud agents requires zero changes to pipelines, workers, or Emacs.

**Zero-Subprocess Emacs Paint:** On every write affecting UI state, the CLI atomically writes a compact projection `~/.config/decknix/hub/conductor-summary.json` (channel unread/priority counts + top open decisions + active pipeline phase bars) so Emacs sidebar and `*Conductor*` refresh via `file-notify` + 60s `mtime` fallback with zero subprocesses on paint.

---

## 5. Complex Phased Pipelining of Work (Workflow DAG Engine)

Standard multi-step workflows are declared as **typed Phase DAGs** (TOML/JSON templates in `~/.config/decknix/pipelines/*.toml` or Nix-generated under `/etc/decknix/pipelines/`) and driven by a **Tier 0 deterministic state machine** in `decknix conductor`:

### 5.1 Supported Graph Constructs
1. **Sequential stages:** `implement -> lint -> local-review -> open-draft-pr -> bot-settle -> human-review -> merge -> deploy-dev -> prd-gate -> verify-prd -> cleanup`.
2. **Parallel fan-out:** One phase spawns multiple concurrent child phases (e.g. parallel multi-model review `[opus-review, gemini-review, local-llm-triage]`, or parallel per-repo onboarding sub-missions).
3. **Barrier fan-in / join:** A downstream phase waits until all (or `quorum: K`) upstream phases succeed, receiving their combined typed `artifacts_out` (e.g. `synthesise-reviews` combining 2 model outputs, or `merge-pr-2` waiting on cross-mission barrier `mission("acme/repo-a#12").phase("merged")`).
4. **Bounded retry & fix loops:** Explicit loop edges with hard caps (e.g. `bot-settle -> [on_comments, max_rounds=2] -> bot-fix -> push -> bot-settle`, escalating automatically to a `DecisionCard` when `max_rounds` is hit).
5. **Zero-token Human Gates:** A `kind = "human_gate"` phase emits a `DecisionCard`, parks the phase in `waiting_human` (consuming **0 tokens** and **0 warm lanes**), and resumes the exact outgoing edge (`on_choice.<key>`) the instant the user answers that single card.
6. **Mid-flight Amendments & Compensation (`Directive` packets):**
   - `amend(phase_id, note)`: pauses downstream phases, attaches the amendment packet to the thread, and re-enters `phase_id` with updated artifacts without discarding completed earlier phases.
   - `abort(reason)`: cancels running workers for that `mission_id`, runs optional `on_abort` compensation (e.g. close draft PR, release lock), and marks the mission `aborted`.
7. **Sub-conductors (Hierarchical Missions):** A parent mission (e.g. a multi-repo tenant rollout or sprint epic) spawns child pipelines as independent missions linked via `parent_mission_id`, tracking aggregate progress (`3/5 child missions shipped · 1 waiting_human`).

### 5.2 Example Pipeline Template (`pr-delivery.toml`)

```toml
name = "pr-delivery"
version = 1

[[phases]]
id = "implement"
executor = "agent:warm-repo"
role = "builder"
artifacts_out = ["branch", "commit_sha", "diff_summary"]
next = ["lint", "local-review"]           # parallel fan-out

[[phases]]
id = "lint"
executor = "cli:repo-lint"                # Tier 0 (0 tokens)
depends_on = ["implement"]

[[phases]]
id = "local-review"
executor = "cli:local-review"             # Tier 0/1/2 review tool
depends_on = ["implement"]
artifacts_out = ["findings"]

[[phases]]
id = "open-draft"
executor = "cli:open-draft-pr"            # fan-in barrier
depends_on = ["lint", "local-review"]
artifacts_out = ["pr_url", "head_sha"]
next = ["bot-settle"]

[[phases]]
id = "bot-settle"
executor = "cli:poll-reviews"             # Tier 0 bounded poll
depends_on = ["open-draft"]
on_comments = { goto = "bot-fix", max_rounds = 2, on_exhausted = "escalate-human" }
on_clean = "ready-flip"

[[phases]]
id = "bot-fix"
executor = "agent:ephemeral"              # fresh minimal context
role = "shepherd"
next = ["bot-settle"]

[[phases]]
id = "prd-gate"
kind = "human_gate"                       # emits DecisionCard, 0 tokens waiting
priority = "P1"
options = ["promote", "hold", "rollback"]
on_choice.promote = "deploy-prd"
on_choice.hold = "parked"
```

---

## 6. 3-Tier Hybrid Worker Model

| Tier | Executor | Token Cost | Lifecycle | Typical Phases |
|---|---|---|---|---|
| **Tier 0** | Rust / Shell / `gh` / `kargo` / `detekt` / `decknix router` | `0` | Instant subprocess | Lint, CI/bot polling, merge health, git ops, PR merge, Kargo status, pipeline transitions |
| **Tier 1** | Local Apple Silicon MLX LoRA (`decknix-llm` on `:11480`) | `0` cloud | Persistent local server | Turn classification, Dependabot/ops risk scoring, routing hints, summary compression (active once confidence >= 95%, N >= 30; shadow otherwise) |
| **Tier 2a** | Ephemeral Frontier Agent (ACP) | Scoped low | Spawned per packet, exits on output | Single-shot PR reviews, shepherd comment fixes, log investigations, draft composition, plan synthesis |
| **Tier 2b** | Warm Repo Agent (ACP) | Shared cache | Warm per-repo lane (max 1 builder/repo) | Multi-round feature implementation where repo/LSP warm state matters |

**Escape hatch:** Every active or completed Tier 2 packet stores its `session_id` and log path. From `*Conductor*`, pressing `l` tails the live log buffer and `a` attaches an interactive `agent-shell` session directly on that worker.

---

## 7. Prioritisation & Notifications

### 7.1 Deterministic Priority Ranking (Tunable in Config)
Items in the `*Conductor*` Decision Queue sort by `(effective_tier, -score)`:
- **`P0` (Urgent, base 1000):** Production alerts/incidents, live break-glass PAM approvals, failing production deploys.
- **`P1` (Human Blockers, base 700):** PR reviews requested of you, unanswered human review comments, `DecisionCard` blocking an active mission or human colleague.
- **`P2` (Active Sprint / Pilot, base 400):** Decisions on current sprint-goal or pilot missions, non-prod Kargo stage failures.
- **`P3` (Maintenance & Ideas, base 100):** Dependabot/ops PRs, flake input updates, backlog chores, exploratory topics.

Modifiers:
- **Age boost:** `+10` per hour waiting (capped per tier so stale P3 never jumps an active P0).
- **Manual pin (`!`):** pins item to top of queue until resolved.
- **Snooze (`z`):** hides until duration (`1h`, `4h`, `tomorrow 09:00`) or next state token change.
- **Config overrides:** per-channel, per-tag, or per-author priority boost in `~/.config/decknix/conductor.toml`.

### 7.2 Out-of-Emacs Notifications
- When Emacs does not have OS focus, **`P0` and `P1` only** emit a grouped macOS Notification Centre alert (via `terminal-notifier` / `osascript` or Hammerspoon HUD), deduplicated per `mission_id` (cooldown 15m unless a new `P0` arrives).
- Clicking the notification focuses Emacs directly on that `DecisionCard` in `*Conductor*`.
- `P2` and `P3` stay silent inside Emacs (`*Conductor*` + `*Agent Sidebar*` badge).

---

## 8. Emacs `*Conductor*` 3-Pane Workbench UX

Single global toggle key (e.g. `C-c A C`) switches cleanly between `*Conductor*` and your coding layout; `*Agent Sidebar*` stays available as a compact glance rail showing `Decisions: N (P0/P1)` and `Pipeline`.

```
┌─────────────────┬───────────────────────────────┬──────────────────────────────────────────┐
│ CHANNELS        │ PRIORITY QUEUE (#all / #ch)   │ [P1] Approve prd promote: widgets#42     │
│                 │                               │ Pipeline: ✓impl ✓ci ✓dev ✓stg → ⚑prd     │
│ ⚑ Decisions (4) │ [P0] PAM break-glass grant    │ ──────────────────────────────────────── │
│ #incidents   1  │      2m ago · 1-key approve   │ Context:                                 │
│ #pr-reviews  2  │ [P1] widgets#42 promote prd   │  Freight f81a2c verified in stg (12m).   │
│ #ships       1  │      14m ago · ✓dev ✓stg      │  Diff: 3 files, migration tested.        │
│ #pilot       3  │ [P1] Reply to @alice on #88   │                                          │
│ #decknix     0  │      28m ago · draft ready    │ Options:                                 │
│ #ideas       2  │ [P3] dependabot bump #91      │  [1] promote  (recommended)              │
│                 │      3h ago · low risk (v0)   │  [2] hold     (keep in stg)              │
│ + [N] new ch    │                               │  [3] rollback (revert stg freight)       │
│                 │                               │                                          │
│                 │                               │ Keys: 1-3 decide · e edit · d defer      │
│                 │                               │       l tail log · a attach · v artifact │
└─────────────────┴───────────────────────────────┴──────────────────────────────────────────┘
```

### Core Keyboard Grammar (Self-Documenting Footer & `?` Transient)
- `j` / `k` or `n` / `p`: move across channels, queue items, or packets.
- `TAB` / `S-TAB`: cycle between Channels, Queue, and Detail panes.
- `1`..`9`: answer the open `DecisionCard` immediately (inline confirmation only if option is marked `destructive = true`).
- `e`: edit draft text (Slack/PR reply/Jira comment) in a focused compose buffer, `C-c C-c` dispatches immediately.
- `d` / `z`: defer / snooze this single card without blocking any other card.
- `c`: compose and push a new `Directive` packet into the current channel immediately (zero waiting for any agent to finish).
- `m`: amend an active mission's pipeline mid-flight; `X`: abort mission cleanly.
- `v`: open the attached `Artifact` in its rich viewer (`*PR Review*`, `*Plan Review*`, `*Task Journey*`).
- `l` / `a`: tail worker logs / attach interactive `agent-shell` escape hatch.
- `!`: pin/unpin priority; `t`: edit tags; `/`: filter by tag/text/priority.

---

## 9. Performance Guardrails

- **Zero subprocesses on Emacs paint:** all `*Conductor*` and sidebar renders read atomic JSON projections cached by `mtime`.
- **Async CLI writes:** every user action (`1`..`9`, `c`, `e`, `m`, `X`) invokes `decknix bus ...` via async `make-process`, never blocking the Emacs main thread.
- **Measured with `decknix-perf-hitch`:** every new UI slice must keep paint latency `< 20ms` and produce zero `perf-hitch` warnings (`> 100ms` stalls) under 500 cached packets and 50 open threads.
- **SQLite hygiene:** periodic compaction/archival of resolved packets older than 30 days into gzipped JSONL archives so `bus.db` stays small and fast.

# Agent Conductor v2 — Thread Conversations, Full Decision Context & Live Channel Status

**Status:** Proposed (next evolution after Slices 0–7)  
**Repos:** `ldeck/decknix` (CLI / EventBus / Worker Pool / Hub feeds) + `ldeck/deckmacs` (`*Conductor*` 3-pane Emacs UI)

---

## 1. Motivation (Feedback from Live v1 Usage)

Live usage of Conductor v1 (Slices 0–7) exposed six concrete UX and architectural gaps:

1. **DecisionCards lack decision context:** session-originated `CHOOSE ONE` cards read only `session.tail` (~250 chars), cutting off the problem statement, tradeoffs, and recommendation needed to make a decision without jumping into the session buffer.
2. **Flat card inbox instead of conversation threads:** composing a directive (`c`) with an optional grouping key dispatches a worker, but its output lands in a log file rather than appearing in a chronological conversation thread alongside clarification DecisionCards and follow-up outcomes.
3. **Opaque routing to a single coordinator:** warm directives with empty roles defaulted to `coordinator` instead of explicitly distinguishing stateless throwaway workers (seeded from Shared Topic Context) from repo-matched warm builders (`max 1/repo`) and cross-repo coordinators.
4. **Missing Review Board parity on `#pr-reviews`:** PR review cards in Conductor lacked the full Review Board action set (`*PR Review*`, `*PR Diff*` with line numbers & inline comment editing, bot-PR ship, stale re-review, agent dispatch, browser open).
5. **Topic + Directive + Optional Grouping Key lifecycle:** creating a topic/channel, issuing directives with an optional grouping key (auto-minted when omitted, reused when supplied), and tracking a thread cleanly to `✓ Completed` was fragmented across `compose`, `pipeline`, and `decisions`.
6. **Under-used Left & Middle pane real estate:** beneath the Channels rail and Queue list, users wanted glanceable, sidebar-inspired status indicators scoped to the active channel (active fleet/lanes, active pipelines, PRs/worktrees/ship stages in flight, worker pool & local LLM status).

---

## 2. Core v2 Domain Upgrades

### 2.1 Full Decision Context (`v2-1`)
- Extend `decknix-agent-session-export` (Emacs) to include `last_turn` (up to `3,000` chars of the final assistant message prior to `CHOOSE ONE`, stripped of tool noise) plus `linked_prs` and `observed_worktrees` in `~/.local/state/decknix/sessions/<id>.json`.
- Update `sync_decisions_to_bus` (`cli/src/router.rs`) to populate DecisionCard `payload.context` with `last_turn` (fallback to `tail`), linked PR/Jira/worktree metadata, and structured option labels/recommendations.
- Render structured markdown context cleanly in `*Conductor: Detail*` (wrapping nicely, highlighting recommendation & risk lines).

### 2.2 First-Class Threads & Optional Grouping Keys (`v2-2`)
- Every directive or standalone DecisionCard belongs to a **Thread** (`partition_key = thread_key`):
  - **Key is optional** in `*Conductor Compose*` (`c`):
    - Supplied (e.g. `PROJ-457` or `auth-cleanup`): appends to that existing thread, grouping all directives, worker receipts, clarification DecisionCards, and answers under one timeline.
    - Omitted: auto-mints a readable key (e.g. `<channel>-<YYYYMMDD-HHMM>`).
  - Thread states: `running` (`◐`), `needs_input` (`⚑`), `blocked` (`✗`), `completed` (`✓`), `archived`.
- **Right Pane (`*Conductor: Detail*`) becomes a Thread Timeline:**
  - Renders chronologically:
    1. `[Directive]` user prompt & execution mode (`ephemeral` | `warm-repo` | `pipeline:<tpl>`)
    2. `[Worker Receipt]` tier (`cli` / `local-llm` / `ephemeral` / `warm`), concise result summary, artifacts, expandable full output (`L` / `l` log tail)
    3. `[DecisionCard]` inline clarification or gate with `1`–`9` instant action buttons
    4. `[Answer]` recorded human decision & dispatch confirmation
  - One-key **`r`** replies/appends a follow-up directive to the current thread; **`C`** marks the thread `completed`.

### 2.3 Explicit Smart Routing (`v2-3`)
Replace the implicit fallback-to-`coordinator` with deterministic, visible routing rules:
1. **Tier 0 (`cli:*`):** deterministic local tool (0 tokens).
2. **Tier 1 (`local-llm:<task>`):** Apple Silicon MLX LoRA on `:11480` when calibrated (`>= 95%`, `N >= 30`).
3. **Tier 2a (`ephemeral`, default for topic Q&A, research, triage, verification):** spawns a stateless headless worker (`claude -p` / `pi --print`) seeded with the channel's Shared Topic Context (`<= 6 KB`: pinned `notes.md`, recent Q&A, active thread turns, active missions). Emits a receipt packet onto the thread and/or a clarification `DecisionCard` with `on_answer.kind = "spawn_ephemeral"`, then exits cleanly with zero long-lived session bloat.
4. **Tier 2b (`warm-repo`, for multi-round coding/worktree edits):** resolves target session by matching **repo slug** or **channel `filter_tags`** against live sessions (`decknix session list --live`), enforcing `max_builders_per_repo = 1`; only routes to `coordinator` when explicitly requested or when a directive spans multiple repositories.

### 2.4 `#pr-reviews` Review Board Action Parity (`v2-4`)
When a selected card/thread in `*Conductor*` is a PR review (`channel == "pr-reviews"` or carries `repo` + `pr_number`), expose the full Review Board action set directly from `*Conductor*`:
- `v` — open `*PR Review*` workbench (`decknix-pr-review-view`)
- `D` (or `d` on review card) — open `*PR Diff*` (old/new line-number gutters + inline comments overlaid & editable via `c`/`a`/`e`/`d`)
- `S` — one-key bot/ops PR ship (`approve` + `merge` / `/ship`)
- `R` / `C-u R` — incremental stale re-review diff / agent re-review dispatch
- `b` — dispatch auto-review agent session
- `o` — open PR in browser
- `x` — dismiss / ack card

### 2.5 Sidebar-Inspired Status Panels in Left & Middle Panes (`v2-5`)
- **Left Pane (`*Conductor: Channels*`):**
  1. **Channels** (`⚑ All`, permanent `#decisions`, `#pr-reviews`, `#ships`, custom pinned topics like `★ #us-squad`) with `P0`/`P1` + running-thread badges.
  2. **Fleet & Workers** (beneath Channels):
     - Active coordinators & lane pools (`👑 <scope> · N lanes (working / asking)`)
     - Active Pipelines (`◐ <mission> · <current-phase>`)
     - Worker Pool & Local LLM (`MLX ONLINE · ephemeral: 0 · warm: 1`)
     - Compact `System` + `Disk` footer (`decknix` / `deckmacs` short SHAs + free GiB)
- **Middle Pane (`*Conductor: Queue*`, scoped to the selected Channel):**
  1. **Needs Decision** — open `DecisionCards` ranked `P0`–`P3`
  2. **Active Threads** — running / in-flight directive threads grouped by key (`◐` working, `⚑` waiting on you)
  3. **Channel Work in Flight** — live PRs, unmerged worktrees, and Kargo/TeamCity ship stages whose repo or tags match the selected channel's `filter_tags` / repos (sourced from `github-wip.json`, `worktrees.el`, `kargo-stages.json`, `teamcity-deploys.json`)
  4. **Recent Completed / Q&A** — collapsible `✓` trail (`TAB` toggles)

---

## 3. Delivery Slices

| Slice | Scope | Primary Repos | Acceptance |
|---|---|---|---|
| **v2.1** | Full DecisionCard context (`last_turn` up to 3 KB + PR/worktree links) | `deckmacs` + `decknix` | Answering any `CHOOSE ONE` card in `*Conductor*` requires zero buffer-switching to read the question/tradeoffs |
| **v2.2** | First-class Threads, optional grouping key in Compose, chronological Right-pane timeline, `r` follow-up & `C` complete | `decknix` + `deckmacs` | Composing a directive with or without a key shows Directive -> Worker Receipt -> Clarification Card -> Outcome in one thread |
| **v2.3** | Smart repo/tag/ephemeral routing (stop defaulting everything to `coordinator`) | `decknix` | Routing test proves stateless directives spawn throwaway workers, repo-scoped coding directives hit the matching repo lane, and `coordinator` is only used for cross-repo orchestration |
| **v2.4** | `#pr-reviews` Review Board action parity (`v`, `D`, `S`, `R`, `b`, `o`) | `deckmacs` | Every Review Board action executes cleanly on `#pr-reviews` cards directly from `*Conductor*` |
| **v2.5** | Left-pane Fleet/Workers strip & Middle-pane Channel Work-in-Flight section | `decknix` + `deckmacs` | Selecting any channel shows scoped open decisions, active threads, live PRs/worktrees/ship stages, and fleet health under `<40ms` render budget |

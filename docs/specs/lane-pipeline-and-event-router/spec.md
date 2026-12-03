# Specification: Specialised Lane Pipeline & Model-Free Event Router

## 1. Problem & Evidence

Multi-agent delivery using a single coordinator and homogeneous numbered lanes (`lane-01..lane-08`) exhibits four bottlenecks:

1. **Idle lanes do not self-wake on external transitions:** Approved PRs, red CI checks, new review comments, and Kargo stage failures sit until the human prompts the coordinator to poll. Measured approval-to-merge lag exceeded 4 hours on multiple PRs when no session polled the feed.
2. **Long foreground waits block `--when idle` messages:** `decknix session send` defaults to `--when idle`. When a lane runs a foreground build or CI sleep loop for 30–120 minutes, every message queued for that lane blocks behind the turn.
3. **Lumpy load and uniform engine cost:** Two lanes carry most implementation work while others sit idle, and every lane runs the same model tier regardless of whether the task is a mechanical merge/ship check or deep code authoring.
4. **Overflow reaping of specialised roles:** The idle-overflow reaper (`decknix-agent-dispatch--maybe-reap-overflow-lanes`) retires idle lanes above `decknix-agent-dispatch-warm-lanes` unless their role tags are protected.

## 2. Goal

Replace manual coordinator polling with:
1. **Five tag-addressed, role-specialised lanes** (`shipper`, `builder`, `shepherd`, `verifier`, `coordinator`), each matched to the appropriate engine tier and turn discipline.
2. **A model-free event router (`decknix router`)** that watches the local hub feeds (`~/.config/decknix/hub/*.json`) and live session exports (`~/.local/state/decknix/sessions/*.json`), detects state transitions with deduplication, and wakes the right role lane via `decknix session send <tag> --notify` while writing a receipt to the agent inbox.

## 3. Specialised Lane Roles

| Role Tag | Engine Tier | Worktree Policy | Responsibilities & Constraints |
|---|---|---|---|
| `shipper` | Fast / Workhorse | Primary checkout / ephemeral remove only | Takes merge-ready PRs authored by the user. Re-checks live GitHub state (approval on current `head_sha`, not draft, required checks green, merge-health clean, all threads resolved, no unanswered human comments), checks for incidents/freezes, merges by the repo's method, watches dev/stg Kargo promotion, verifies, comments on the tracker card, removes the merged worktree, and posts an inbox receipt. **Never** writes code, **never** merges other people's PRs, drafts, `--admin`, or out-of-order stacks, and **never** promotes production stages reserved for human approval. |
| `builder` | Workhorse (`v8` / `vtx`) | One worktree per ticket/slice | Writes code, runs tests, drives local review rounds, and opens/readies draft PRs. **Turn hygiene:** never runs foreground `sleep`/poll loops >30s; long builds or CI waits must run in the background (`run_in_background`) so the lane stays idle and receptive to messages. |
| `shepherd` | Workhorse (`v8`) | PR worktree | Handles review comments and CI failures on open PRs (classifies blocking vs non-blocking nits, replies, resolves threads, squashes fixes, pushes), freeing builders to keep building. |
| `verifier` / `researcher` | Workhorse / Flagship (`v12`) | None (read-only) | Read-only log/code investigation, alert triage, and post-deploy verification. |
| `coordinator` | Workhorse / Flagship | None | High-level routing, human confirmation gates, tracker hygiene, and standups. Zero manual polling. |

### Overflow Reaper Protection
`decknix-agent-dispatch-retire-protected-tags` includes `"coordinator"`, `"shipper"`, `"shepherd"`, `"verifier"`, and `"researcher"` so role-specialised lanes are never reaped as generic overflow lanes.

## 4. Model-Free Event Router (`decknix router`)

### 4.1 Inputs (Local Files Only)
- `~/.config/decknix/hub/github-wip.json`: authored open and recently merged PRs (`state`, `draft`, `head_sha`, `ci.status`, `ci.checks[]`, `review_decision`, `review_stale`, `approvers`, `mergeable`, `merge_state`, `unresolved_total`, `human_unresolved`, `human_said_something`, `merge_ready`).
- `~/.config/decknix/hub/kargo-stages.json`: per-PR Kargo stage progression (`stages`, `reached`, `promoting`, `verifying`, `failed`, `manual`).
- `~/.config/decknix/hub/teamcity-builds.json`: branch and PR build statuses.
- `~/.config/decknix/agent-sessions.json` & `~/.local/state/decknix/sessions/*.json`: PR-to-session ownership and live session states (`working`, `asking`, `idle`, `killed`, `netfail`), `last_activity`, and queued message counts.

### 4.2 Transition Detection & Routing Rules

State is persisted at `~/.local/state/decknix/router/state.json`. Each transition is keyed by `(rule_id, subject_key, transition_token)` (for example `("pr.merge_ready", "acme/widgets#42", "sha:cb0d540")` or `("kargo.stage_failed", "acme/widgets#42", "stage:us-dev:sha:cb0d540")`) and suppressed within `cooldown_secs` (default `1800`).

| Rule ID | Trigger Condition | Target Role | Safety / Escalation |
|---|---|---|---|
| `pr.merge_ready` | Open, non-draft, authored by viewer, `review_decision == "APPROVED"`, `review_stale == false`, `ci.status == "pass"`, `mergeable == "MERGEABLE"`, `merge_state == "CLEAN" \| "HAS_HOOKS"`, `unresolved_total == 0`, `human_said_something == false` | `shipper` | Shipper re-verifies live state before merging. |
| `pr.approved_with_comments` | Open, non-draft, authored by viewer, approved (`review_decision == "APPROVED"` or `approvers` non-empty), `ci.status == "pass"`, and `unresolved_total > 0` or `human_said_something == true` | `shepherd` (fallback: owning `builder`, then `coordinator`) | Shepherd classifies blocking vs follow-up per policy. |
| `pr.ci_red` | Open, non-draft, authored by viewer, `ci.status == "fail"` | `shepherd` (fallback: owning `builder`, then `coordinator`) | Names failing check(s) and `head_sha`. |
| `pr.changes_requested` | Open, non-draft, authored by viewer, `review_decision == "CHANGES_REQUESTED"` | `shepherd` (fallback: owning `builder`, then `coordinator`) | Routes review feedback to fix/reply. |
| `pr.approval_dismissed` | Open, non-draft, authored by viewer, `review_stale == true` | `shepherd` (fallback: `coordinator`) | Signals that a push invalidated prior approval. |
| `kargo.stage_failed` | Merged PR has non-empty `failed` array in `kargo-stages.json` | `verifier` (fallback: `coordinator`) | Names failed Kargo stage(s) and merge commit. |
| `kargo.prd_ready` | Merged PR has reached all pre-prd stages and its next stage in `manual` is a `*prd*` stage | `coordinator` **ONLY** | **Never** routed to `shipper`; production promotion requires explicit human approval. |
| `lane.blocked_turn` | Live lane is in `"working"` state for `> blocked_turn_secs` (default `1800`s) while `queued > 0` | `coordinator` **ONLY** | Reports blocked lane instead of stacking more messages. |
| `lane.dead_with_work` | Open non-draft PR's owning session is not live or in `"killed"` / `"netfail"` state | `coordinator` **ONLY** | Alerts coordinator to resume or reassign the lane. |

### 4.3 Operating Modes & Kill Switches

Configured via `~/.config/decknix/router.json` (or CLI flags):
- `enabled`: global kill switch (`true` / `false`).
- `mode`:
  - `"shadow"` (default for initial rollout): evaluates all rules, records every transition to `~/.local/state/decknix/router/daily-summary.jsonl`, and sends a single `[SHADOW ROUTER -> <target>]` digest to `coordinator` only (never waking `shipper`/`shepherd`/`builder` directly).
  - `"assist"`: routes `shepherd`, `builder`, and `verifier` events to their target lanes, while routing `pr.merge_ready` (`shipper`) events to `coordinator` for human confirmation.
  - `"active"`: routes all enabled rules to their target role lanes via `decknix session send <target> --notify` and appends a receipt to `~/.local/state/decknix/agent-inbox.jsonl`.
- `disabled_rules`: list of rule IDs individually switched off.

### 4.4 CLI Surface
- `decknix router tick [--mode shadow|assist|active] [--dry-run] [--json]`: run one poll cycle over the hub feeds and session state.
- `decknix router summary [--since 24h] [--json]`: print the daily summary of routed/shadowed events by rule and target role.
- `decknix router status [--json]`: show router configuration, mode, kill switches, and state statistics.
- `decknix router daemon [--interval <secs>]`: run continuous poll loop (for LaunchAgent or background use).

## 5. Turn Hygiene Rules
1. **No foreground poll/sleep loops >30s:** Builders and shepherds must never run foreground `while true; do ... sleep ...; done` loops waiting on CI or Gradle. Use background execution (`run_in_background`) so the session prompt returns to idle and can receive `decknix session send` messages immediately.
2. **Blocked-turn escalation:** When `decknix router` detects a lane in `"working"` state for more than `blocked_turn_secs` with pending messages, it alerts `coordinator` rather than queuing additional work onto the blocked lane.

## 6. Sidebar `Pipeline` Section & `pipeline.json` Schema

### 6.1 Feed File (`~/.config/decknix/hub/pipeline.json`)
`decknix router tick` writes `~/.config/decknix/hub/pipeline.json` atomically (`pipeline.json.tmp` -> `pipeline.json`):

```json
{
  "version": 1,
  "mode": "shadow",
  "interval_secs": 60,
  "updated": "2026-12-03T05:00:00Z",
  "counts": {
    "detected": 0,
    "queued": 1,
    "claimed": 0,
    "processing": 2,
    "waiting-human": 1,
    "shipping": 1,
    "done": 1,
    "blocked": 0
  },
  "items": [
    {
      "id": "pr:acme/widgets#42",
      "kind": "pr",
      "repo": "acme/widgets",
      "number": 42,
      "key": "WID-101",
      "title": "WID-101: Add widget validation",
      "stage": "shipping",
      "role": "shipper",
      "lane": "lane-01",
      "since": "2026-12-03T04:45:00Z",
      "entered_stage_at": "2026-12-03T04:55:00Z",
      "history": [
        {"stage": "processing", "at": "2026-12-03T04:45:00Z", "by": "builder"},
        {"stage": "shipping", "at": "2026-12-03T04:55:00Z", "by": "router"}
      ],
      "last_event": "pr.merge_ready",
      "next_action": "merge & watch dev/stg",
      "blocked_reason": null,
      "stuck_reason": null,
      "links": {"url": "https://github.com/acme/widgets/pull/42"}
    }
  ],
  "lanes": [
    {
      "tag": "lane-01",
      "buffer": "*Claude: us/lane-01*",
      "role": "shipper",
      "engine": "v8",
      "state": "working",
      "since": "2026-12-03T04:50:00Z",
      "queued": 0
    }
  ],
  "rules": [
    {"name": "pr.merge_ready", "enabled": true}
  ]
}
```

### 6.2 Stage Vocabulary, Glyphs & Faces

| Stage | Glyph | Face / Colour | Meaning |
|---|---|---|---|
| `detected` | `◌` | `#7aa2f7` (dim blue) | Transition noticed by router, not yet dispatched |
| `queued` | `⏳` | `warning` (amber) | Routed to role/lane; waiting for lane to become idle |
| `claimed` | `◈` | `#7dcfff` (cyan) | Lane acknowledged message |
| `processing` | `◐` | `#7aa2f7` (sky-blue) | Builder, shepherd, or verifier actively working |
| `waiting-human` | `⚑` | `decknix-attention-face` (bold amber) | Waiting on human approval, decision, PAM, or prd promotion |
| `shipping` | `⇢` | `#73daca` (teal) | Merging, Kargo dev/stg promotion, or verification in flight |
| `done` | `✓` | `success` / `font-lock-comment-face` | Completed within retention window (default 24h) |
| `blocked` | `✗` | `error` (bold red) | Blocked on CI failure, failed Kargo stage, conflict, or stuck lane |

### 6.3 Sidebar Rendering & Row Actions (`deckmacs-sidebar-pipeline.el`)
- **Pure cache read:** Reads `~/.config/decknix/hub/pipeline.json` only when file mtime changes; never spawns subprocesses or blocks Emacs. Corrupt or unreadable JSON renders an inline notice (`⚠ Pipeline feed unreadable`) while the rest of `*Agent Sidebar*` renders normally.
- **Staleness warning:** When `now - updated > 2 * interval_secs`, the section header renders `Pipeline · stale <age>` in `warning` face.
- **Collapsed summary:** Header always includes non-zero stage counts (`Pipeline (5 · q:1 proc:2 ⚑:1 ship:1)`), visible even when the section is folded with `TAB`.
- **Transition trail & flash:** Items whose `history` has >= 2 stages show `prev → stage` and a `✦` marker for 60 seconds after `entered_stage_at` without stealing window focus.
- **Row actions:** `RET` jumps to the lane buffer (or opens URL), `o` opens PR/card URL, `i` opens `*Pipeline Item: <id>*` event history, `n` nudges the lane (human-confirmed), and `p` toggles a router rule.


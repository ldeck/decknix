# Agent Conductor EventBus (`decknix bus`)

`decknix bus` implements Slice 1 of the [Agent Conductor](../introduction.md) architecture: a Kafka-shaped local event bus backed by **SQLite WAL** (`~/.local/state/decknix/conductor/bus.db`), requiring zero local broker daemons while remaining adapter-ready for cloud Kafka, Redpanda, or Pub/Sub.

## Data Model

Every event is an immutable, offset-ordered, schema-versioned **Packet**:
- **`topic`**: logical stream (`directives`, `progress`, `decisions`, `decisions.answers`, `artifacts`).
- **`partition_key`**: mission or thread identity (e.g. `ORG-123`, `acme/widgets#42`).
- **`parent_id`**: optional thread link to a prior packet (corrections, amendments, or answers).
- **`correlation_id`**: optional idempotency key (`UNIQUE(topic, correlation_id)`) so duplicate polls never create duplicate packets or duplicate `DecisionCard`s.
- **`kind`**: `directive`, `progress`, `decision`, `answer`, or `artifact`.
- **`priority`**: `0` (`P0` urgent) through `3` (`P3` maintenance).

On every write, `decknix bus` atomically refreshes `~/.config/decknix/hub/conductor-summary.json` (channel unread/priority counts and priority-sorted open `DecisionCard`s) so Emacs `*Conductor*` and `*Agent Sidebar*` paint with zero subprocesses.

## Automatic Decision Producers & Immediate Dispatch (Slice 2)

- Every `decknix router tick` automatically publishes idempotent `DecisionCard` packets for:
  - Human-gated router events (`kargo.prd_ready`, `kargo.stage_failed`, `kargo.build_failed`, `pr.approved_with_comments`, `lane.blocked_turn`).
  - Live `asking` (`CHOOSE ONE`) sessions in `~/.local/state/decknix/sessions/*.json`, parsing numbered options (`1. ... [recommended]`) and auto-expiring cards once the session leaves `asking`.
- Answering any card via `decknix bus answer <card_id> --choice <key>` (or pressing `1`–`9` in Emacs `*Decisions*`) executes that card's `on_answer` action immediately (`session_send` or `router_ack`) with zero batching. Pass `--no-dispatch` to record the `DecisionAnswer` packet without triggering side effects.

## Commands

```bash
# Manage channels
decknix bus channels create incidents --description "Production alerts" --pinned
decknix bus channels create ships     --description "Release promotions" --tag kargo
decknix bus channels list

# Publish packets (idempotent when --correlation-id is provided)
decknix bus publish --topic decisions --key acme/widgets#42 --kind decision \
  --channel ships --priority 1 --correlation-id "prd:widgets#42:sha1" \
  --payload '{"title":"Promote widgets#42 to prd","options":["promote","hold"]}'

# Inspect open decisions (sorted P0 -> P3)
decknix bus decisions
decknix bus decisions --channel ships --json

# Answer one DecisionCard immediately (emits DecisionAnswer on decisions.answers)
decknix bus answer pkt_0123456789abcdef --choice promote --note "staging verified"

# Defer / snooze one card without blocking other cards
decknix bus defer pkt_0123456789abcdef --until 2h

# Pin / unpin a card to the top of the priority queue (`!` in *Conductor*)
decknix bus pin pkt_0123456789abcdef
decknix bus pin pkt_0123456789abcdef --unpin

# Poll packets with independent consumer-group offsets
decknix bus poll --group shepherd-worker --topic decisions.answers --commit --json

# Inspect full packet history for a mission / thread
decknix bus history acme/widgets#42

# Force-export the atomic Emacs summary projection
decknix bus export-summary
```

## Priority Engine & macOS Notifications (Slice 3)

Open decisions sort deterministically by `priority_score`: `P0=1000`, `P1=700`, `P2=400`, `P3=100`, plus `+10/hr` age boost (capped at `+200`), `+5000` when manually pinned (`decknix bus pin`), and optional per-channel/per-tag boosts in `~/.config/decknix/conductor.toml`. When Emacs is not frontmost, `P0` and `P1` decisions emit grouped macOS Notification Centre alerts (15-minute cooldown per mission; `P0` escalations break cooldown; `P2`/`P3` stay quiet inside Emacs).

## Declarative Phased Pipeline DAG Engine (`decknix pipeline`, Slice 4)

Multi-phase workflows run deterministically outside any LLM context window from built-in or user TOML/JSON templates (`~/.config/decknix/pipelines/*.toml`, `/etc/decknix/pipelines/*.toml`). Built-in templates: `pr-delivery`, `bot-pr-ship`, `multi-model-review`, `multi-repo-rollout`.

```bash
# List available templates
decknix pipeline templates

# Start a mission DAG (sequential, parallel fan-out, quorum fan-in, bounded loops, human gates)
decknix pipeline start acme/widgets#42 --template pr-delivery --title "Add feature" --channel ships

# Inspect status, phase bar, and emit Mermaid flowchart source
decknix pipeline list
decknix pipeline status acme/widgets#42
decknix pipeline mermaid                  # full portfolio overview flowchart
decknix pipeline mermaid acme/widgets#42  # single-mission Phase DAG flowchart

# Advance, retry/escalate, amend mid-flight, or abort
decknix pipeline advance acme/widgets#42 --phase implement --artifacts '{"sha":"abc1234"}'
decknix pipeline fail    acme/widgets#42 --phase bot-settle --reason "2 review comments"
decknix pipeline amend   acme/widgets#42 --phase lint --note "apply updated rules"
decknix pipeline abort   acme/widgets#42 --reason "superseded"
```

## Topic Composer & 3-Tier Hybrid Worker Pool (`decknix conductor`, Slice 5)

Fire directives into any `#channel` at any time without waiting for an agent (`c` in `*Conductor*`), and route work automatically to the cheapest capable execution tier:
- **Tier 0 (`cli:*`):** deterministic CLIs (`0` tokens).
- **Tier 1 (`local-llm:<task>`):** local Apple Silicon MLX LoRA (`0` cloud tokens, gated on `server_online == true` and `mode == "ready"` [`>=95%`, `N>=30`] in `llm-confidence.json`; automatically falls back to Tier 2a while in `shadow`).
- **Tier 2a (`agent:ephemeral`):** per-packet ACP worker given only minimal phase-scoped context (directive + upstream artifacts).
- **Tier 2b (`agent:warm-repo`):** warm per-repo builder lane enforcing `max_builders_per_repo = 1`.

```bash
# Publish a directive immediately (optionally starting a pipeline template)
decknix conductor compose --channel pilot --key ORG-88 --template pr-delivery --priority 1 --text "Add phone validation"

# Inspect worker pool readiness & local LLM offload tiers
decknix conductor status

# Inspect or update Shared Topic Context (assembled for throwaway workers)
decknix conductor context us-squad
decknix conductor context us-squad --add-note "US prod deploys stay human-gated"

# Preview or run a worker dispatch pass (or run continuously)
decknix conductor tick --dry-run
decknix conductor tick
decknix conductor daemon --interval 15
```

Enable the declarative Darwin LaunchAgent (`org.nixos.decknix-conductor`) in your system configuration so composed directives and ready Pipeline DAG phases execute automatically in the background:

```nix
decknix.services.conductor = {
  enable = true;
  intervalSecs = 15;
};
```

## Compaction, Archival & Cloud Portability (Slice 6)

Closed packets older than 30 days are archived to Zstandard-compressed JSONL (`~/.local/state/decknix/conductor/archives/bus-archive-*.jsonl.zst`) and vacuumed automatically every Sunday by `org.nixos.decknix-session-gc` (or manually via `decknix bus compact [--older-than-days 30] [--dry-run]`). Packets belonging to `open`/`deferred` DecisionCards or active pipelines are never pruned.

The wire format is versioned in `cli/eventbus-packet.schema.json` (and `docs/specs/agent-conductor/eventbus-contract.md`), keeping `SqliteEventBus` drop-in interchangeable with future Kafka, Redpanda, or Pub/Sub adapters.

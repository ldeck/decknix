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

# Poll packets with independent consumer-group offsets
decknix bus poll --group shepherd-worker --topic decisions.answers --commit --json

# Inspect full packet history for a mission / thread
decknix bus history acme/widgets#42

# Force-export the atomic Emacs summary projection
decknix bus export-summary
```

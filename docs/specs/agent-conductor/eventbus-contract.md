# Agent Conductor EventBus Adapter Contract (v1)

This document defines the portable wire contract implemented by `decknix::bus::EventBus` (`cli/src/bus.rs`) so local SQLite WAL (`SqliteEventBus`) and future cloud transports (Apache Kafka, Redpanda, NATS JetStream, or GCP Pub/Sub) remain 100% interchangeable without modifying pipelines, workers, or Emacs UI code.

## 1. Packet Schema

Canonical JSON Schema (Draft 2020-12): [`cli/eventbus-packet.schema.json`](../../../cli/eventbus-packet.schema.json) (enforced in `cargo test` by `bus_poll_500_packets_under_latency_budget_and_matches_cloud_schema`).

## 2. Canonical Topics

| Topic | Producers | Consumers | Ordering Key (`partition_key`) |
|---|---|---|---|
| `directives` | Human (`decknix conductor compose`, `*Conductor*` `c`), sub-conductors | `conductor-worker` | `mission_id` |
| `progress` | Tier 0/1/2 workers, `decknix router` | UI summary projection, audit log | `mission_id` |
| `decisions` | `decknix router`, `decknix pipeline` (`human_gate`, loop escalation), live `CHOOSE ONE` extractor | Human (`*Conductor*`, `*Decisions*`, macOS P0/P1 notifier) | `mission_id` |
| `decisions.answers` | Human (`decknix bus answer`, `*Conductor*` `1`–`9`) | `pipeline` engine, `conductor-worker` | `mission_id` |
| `pipelines.events` | `decknix pipeline` (`started`, `entered`, `completed`, `waiting_human`, `retried`, `amended`, `aborted`) | Replay/recovery, visual Mermaid overview | `mission_id` |
| `artifacts` | Review & planning workers (`pr_review_plan`, `code_plan`, `diff`, `mermaid`) | Emacs viewers (`*PR Review*`, `*Plan Review*`, `*Conductor*`) | `mission_id` |
| `dlq.<topic>` | Any consumer failing deserialisation or retries | Operator inspection | `mission_id` |

## 3. Mapping `EventBus` Trait to Cloud Brokers

| `EventBus` Concept | Local `SqliteEventBus` | Kafka / Redpanda | GCP Pub/Sub |
|---|---|---|---|
| `topic` | `packets.topic` | Kafka topic | Pub/Sub topic |
| `partition_key` | `packets.partition_key` | Record key (hash partition) | `ordering_key` |
| `offset` | `INTEGER PRIMARY KEY AUTOINCREMENT` | `(partition, offset)` | `message_id` / sequence |
| `correlation_id` | `UNIQUE(topic, correlation_id)` | Header `x-correlation-id` + idempotent producer/consumer dedupe store | Attribute `correlation_id` + dedupe store |
| `consumer_group` | `consumer_offsets(consumer_group, topic)` | Consumer group committed offsets | Subscription per consumer group |
| Emacs projection | Atomic `~/.config/decknix/hub/conductor-summary.json` | Local materialiser daemon writing the same atomic JSON file | Local materialiser daemon writing the same atomic JSON file |

## 4. Local Compaction & Archival

`decknix bus compact --older-than-days 30` (run automatically every Sunday by `org.nixos.decknix-session-gc`) streams closed packets older than 30 days into Zstandard-compressed JSONL archives under `~/.local/state/decknix/conductor/archives/`, deletes archived rows, and runs `PRAGMA wal_checkpoint(TRUNCATE); VACUUM;`. Packets belonging to `open` or `deferred` `DecisionCard`s or active pipelines are never pruned.

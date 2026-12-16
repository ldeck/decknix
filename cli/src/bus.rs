//! Agent Conductor Slice 1: Kafka-shaped local EventBus backed by SQLite WAL.
//!
//! Stores immutable, offset-ordered, typed packets (`Directive`, `Progress`,
//! `DecisionCard`, `DecisionAnswer`, `Artifact`) in
//! `~/.local/state/decknix/conductor/bus.db` and writes an atomic projection
//! `~/.config/decknix/hub/conductor-summary.json` so Emacs `*Conductor*` and
//! `*Agent Sidebar*` paint with zero subprocesses.

use anyhow::{anyhow, Context, Result};
use clap::{Args, Subcommand};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

// ── CLI Definition ──────────────────────────────────────────────────────────

#[derive(Subcommand, Debug, Clone)]
pub enum BusAction {
    /// Publish a typed packet onto a topic (idempotent when --correlation-id is set)
    Publish(PublishArgs),
    /// Poll packets for a consumer group across one or more topics
    Poll(PollArgs),
    /// Show ordered packet history for a mission / thread partition key
    History(HistoryArgs),
    /// Manage Discord-style channels / topics
    Channels {
        #[command(subcommand)]
        action: Option<ChannelAction>,
    },
    /// List open DecisionCards sorted by priority (P0 -> P3)
    Decisions(DecisionsArgs),
    /// Answer a single DecisionCard immediately (emits a DecisionAnswer packet)
    Answer(AnswerArgs),
    /// Defer / snooze a single DecisionCard without blocking other cards
    Defer(DeferArgs),
    /// Pin or unpin a DecisionCard to the top of the priority queue
    Pin(PinArgs),
    /// Archive closed packets older than N days to .jsonl.zst and VACUUM bus.db
    Compact(CompactArgs),
    /// Export atomic ~/.config/decknix/hub/conductor-summary.json projection
    ExportSummary(ExportSummaryArgs),
}

#[derive(Subcommand, Debug, Clone)]
pub enum ChannelAction {
    /// List configured channels
    List {
        #[arg(long)]
        json: bool,
    },
    /// Create or update a channel
    Create(ChannelCreateArgs),
    /// Delete a channel
    Delete {
        name: String,
    },
}

#[derive(Args, Debug, Clone)]
pub struct ChannelCreateArgs {
    /// Channel name (e.g. incidents, pr-reviews, ships, pilot)
    pub name: String,

    /// Human-readable description
    #[arg(long, default_value = "")]
    pub description: String,

    /// Tag filter attached to this channel (repeatable)
    #[arg(long = "tag")]
    pub tags: Vec<String>,

    /// Pin channel near the top of the rail
    #[arg(long)]
    pub pinned: bool,
}

#[derive(Args, Debug, Clone)]
pub struct PublishArgs {
    /// Topic name (e.g. decisions, directives, progress, artifacts)
    #[arg(long)]
    pub topic: String,

    /// Partition key identifying the mission / thread (e.g. ORG-123, acme/widgets#42)
    #[arg(long)]
    pub key: String,

    /// Packet kind: directive | progress | decision | answer | artifact
    #[arg(long, default_value = "directive")]
    pub kind: String,

    /// Optional parent packet ID (for threading corrections, updates, or answers)
    #[arg(long)]
    pub parent: Option<String>,

    /// Optional idempotency correlation key (unique per topic)
    #[arg(long)]
    pub correlation_id: Option<String>,

    /// Priority tier: 0 (P0 Urgent) .. 3 (P3 Maintenance)
    #[arg(long, default_value_t = 2)]
    pub priority: i32,

    /// Optional channel name for DecisionCard / UI grouping
    #[arg(long)]
    pub channel: Option<String>,

    /// Tags for cross-cutting classification (repeatable)
    #[arg(long = "tag")]
    pub tags: Vec<String>,

    /// JSON payload object (default: {})
    #[arg(long, default_value = "{}")]
    pub payload: String,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct PollArgs {
    /// Consumer group name (tracks committed offsets per topic)
    #[arg(long)]
    pub group: String,

    /// Topic(s) to poll (repeatable)
    #[arg(long = "topic", required = true)]
    pub topics: Vec<String>,

    /// Maximum number of packets to return
    #[arg(long, default_value_t = 50)]
    pub limit: usize,

    /// Commit the highest returned offset per topic immediately
    #[arg(long)]
    pub commit: bool,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct HistoryArgs {
    /// Mission / thread partition key
    pub partition_key: String,

    /// Maximum packets to return
    #[arg(long, default_value_t = 100)]
    pub limit: usize,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct DecisionsArgs {
    /// Filter to a single channel
    #[arg(long)]
    pub channel: Option<String>,

    /// Include snoozed / deferred cards
    #[arg(long)]
    pub include_deferred: bool,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct AnswerArgs {
    /// DecisionCard ID to answer
    pub card_id: String,

    /// Chosen option key (e.g. promote, approve, hold, 1)
    #[arg(long)]
    pub choice: String,

    /// Optional edited draft text (for Slack/PR/Jira replies)
    #[arg(long)]
    pub edit: Option<String>,

    /// Optional operator note
    #[arg(long)]
    pub note: Option<String>,

    /// Record the answer packet without executing the card's `on_answer` dispatch
    #[arg(long)]
    pub no_dispatch: bool,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct DeferArgs {
    /// DecisionCard ID to snooze
    pub card_id: String,

    /// Duration (e.g. 30m, 2h, 1d)
    #[arg(long, default_value = "2h")]
    pub until: String,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct PinArgs {
    /// DecisionCard ID to pin or unpin
    pub card_id: String,

    /// Remove pin instead of setting it
    #[arg(long)]
    pub unpin: bool,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct ExportSummaryArgs {
    /// Output JSON to stdout as well
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct CompactArgs {
    /// Archive closed packets older than this many days (default: 30)
    #[arg(long, default_value_t = 30)]
    pub older_than_days: u64,

    /// Preview how many packets would be archived without modifying bus.db
    #[arg(long)]
    pub dry_run: bool,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CompactReport {
    pub older_than_days: u64,
    pub dry_run: bool,
    pub archived_packets: usize,
    pub pruned_decisions: usize,
    pub pruned_pipelines: usize,
    pub archive_path: Option<String>,
}

// ── Domain Types & EventBus Trait ───────────────────────────────────────────

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NewPacket {
    pub topic: String,
    pub partition_key: String,
    pub parent_id: Option<String>,
    pub correlation_id: Option<String>,
    pub kind: String,
    pub schema_version: i32,
    pub priority: i32,
    pub channel: Option<String>,
    pub tags: Vec<String>,
    pub payload: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PacketRecord {
    pub offset: i64,
    pub id: String,
    pub topic: String,
    pub partition_key: String,
    pub parent_id: Option<String>,
    pub correlation_id: Option<String>,
    pub kind: String,
    pub schema_version: i32,
    pub priority: i32,
    pub tags: Vec<String>,
    pub payload: Value,
    pub created_at: i64,
    #[serde(default)]
    pub deduplicated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DecisionRecord {
    pub card_id: String,
    pub packet_offset: i64,
    pub mission_id: String,
    pub channel: String,
    pub priority: i32,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub priority_score: i64,
    pub status: String,
    pub snoozed_until: Option<i64>,
    pub created_at: i64,
    pub answered_at: Option<i64>,
    pub title: String,
    pub payload: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConductorConfig {
    #[serde(default = "default_notify_min_priority")]
    pub notify_min_priority: i32,
    #[serde(default = "default_notify_cooldown_secs")]
    pub notify_cooldown_secs: i64,
    #[serde(default)]
    pub channel_boosts: BTreeMap<String, i64>,
    #[serde(default)]
    pub tag_boosts: BTreeMap<String, i64>,
}

fn default_notify_min_priority() -> i32 {
    1 // P0 + P1 only
}

fn default_notify_cooldown_secs() -> i64 {
    900 // 15m per mission
}

impl Default for ConductorConfig {
    fn default() -> Self {
        Self {
            notify_min_priority: default_notify_min_priority(),
            notify_cooldown_secs: default_notify_cooldown_secs(),
            channel_boosts: BTreeMap::new(),
            tag_boosts: BTreeMap::new(),
        }
    }
}

impl ConductorConfig {
    pub fn load(config_dir: &Path) -> Self {
        let path = config_dir.join("conductor.toml");
        fs::read_to_string(&path)
            .ok()
            .and_then(|raw| toml::from_str(&raw).ok())
            .unwrap_or_default()
    }
}

/// Deterministic priority score: P0=1000, P1=700, P2=400, P3=100,
/// plus +10/hr age boost (capped at +200 so P3 never jumps P1/P0),
/// plus +5000 when manually pinned (`!`), plus optional `conductor.toml` boosts.
pub fn compute_decision_score(
    priority: i32,
    created_at: i64,
    pinned: bool,
    channel: &str,
    tags: &[String],
    cfg: &ConductorConfig,
    now: i64,
) -> i64 {
    let base = match priority {
        0 => 1000,
        1 => 700,
        2 => 400,
        _ => 100,
    };
    let age_hours = ((now - created_at).max(0)) / 3600;
    let age_boost = (age_hours * 10).min(200);
    let pin_boost = if pinned { 5000 } else { 0 };
    let ch_boost = cfg.channel_boosts.get(channel).copied().unwrap_or(0);
    let tag_boost: i64 = tags
        .iter()
        .filter_map(|t| cfg.tag_boosts.get(t))
        .copied()
        .sum();
    base + age_boost + pin_boost + ch_boost + tag_boost
}

/// Pure filter deciding which open decisions should fire an out-of-Emacs OS alert
/// (`P0` and `P1` only, deduplicated per `mission_id` by cooldown unless a new `P0` arrives).
pub fn select_notifiable_decisions<'a>(
    decisions: &'a [DecisionRecord],
    last_notified: &BTreeMap<String, (i64, i32)>,
    cfg: &ConductorConfig,
    now: i64,
) -> Vec<&'a DecisionRecord> {
    let mut out = Vec::new();
    for d in decisions {
        if d.priority > cfg.notify_min_priority {
            continue;
        }
        let suppressed = match last_notified.get(&d.mission_id) {
            Some((ts, prev_prio)) => {
                // Escalation to P0 always breaks cooldown; otherwise honour cooldown
                let escalated_to_p0 = d.priority == 0 && *prev_prio > 0;
                !escalated_to_p0 && (now - *ts) < cfg.notify_cooldown_secs
            }
            None => false,
        };
        if !suppressed {
            out.push(d);
        }
    }
    out
}

/// Fire grouped macOS notifications for `P0`/`P1` decisions when Emacs is not frontmost.
pub fn notify_high_priority_decisions(
    decisions: &[DecisionRecord],
    state_dir: &Path,
    cfg: &ConductorConfig,
    now: i64,
) -> usize {
    let state_file = state_dir.join("notify-state.json");
    let mut last_notified: BTreeMap<String, (i64, i32)> = fs::read_to_string(&state_file)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();

    let to_notify = select_notifiable_decisions(decisions, &last_notified, cfg, now);
    if to_notify.is_empty() {
        return 0;
    }

    // Never interrupt when Emacs is already the focused frontmost macOS app.
    let emacs_focused = std::process::Command::new("osascript")
        .args([
            "-e",
            "tell application \"System Events\" to get name of first application process whose frontmost is true",
        ])
        .output()
        .ok()
        .map(|o| {
            String::from_utf8_lossy(&o.stdout)
                .trim()
                .to_ascii_lowercase()
                .contains("emacs")
        })
        .unwrap_or(false);
    if emacs_focused {
        return 0;
    }

    let mut sent = 0usize;
    for d in to_notify.iter().take(3) {
        let subtitle = format!("[P{}] #{} · {}", d.priority, d.channel, d.mission_id);
        let title = d.title.replace('"', "'");
        let sub_esc = subtitle.replace('"', "'");
        let script = format!(
            "display notification \"{}\" with title \"Agent Conductor\" subtitle \"{}\"",
            title, sub_esc
        );
        let ok = std::process::Command::new("osascript")
            .args(["-e", &script])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if ok {
            last_notified.insert(d.mission_id.clone(), (now, d.priority));
            sent += 1;
        }
    }
    if sent > 0 {
        let _ = fs::create_dir_all(state_dir);
        let _ = fs::write(
            &state_file,
            serde_json::to_string_pretty(&last_notified).unwrap_or_default(),
        );
    }
    sent
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChannelRecord {
    pub name: String,
    pub description: String,
    pub filter_tags: Vec<String>,
    pub pinned: bool,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChannelSummary {
    pub name: String,
    pub description: String,
    pub pinned: bool,
    pub open_decisions: usize,
    pub p0_count: usize,
    pub p1_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecentAnswer {
    pub card_id: String,
    pub mission_id: String,
    pub channel: String,
    pub title: String,
    pub choice: String,
    pub note: Option<String>,
    pub answered_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConductorSummary {
    pub version: u32,
    pub updated: String,
    pub open_decisions: usize,
    pub p0_count: usize,
    pub p1_count: usize,
    pub channels: Vec<ChannelSummary>,
    pub decisions: Vec<DecisionRecord>,
    #[serde(default)]
    pub recent_answers: Vec<RecentAnswer>,
    #[serde(default)]
    pub pipelines: Vec<crate::pipeline::PipelineSummary>,
    #[serde(default)]
    pub portfolio_mermaid: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AnswerDispatch {
    SessionSend {
        session_id: String,
        message: String,
        reason: String,
    },
    RouterAck {
        subject: String,
        stage: Option<String>,
        rule: Option<String>,
        reason: String,
    },
    SpawnEphemeral {
        channel: String,
        mission_id: String,
        role: String,
        brief: String,
    },
}

/// Resolve the immediate per-card dispatch action from a DecisionCard's payload
/// (`payload.on_answer`) and the user's chosen option / edited text / note.
pub fn resolve_on_answer_action(
    payload: &Value,
    choice: &str,
    edited_text: Option<&str>,
    note: Option<&str>,
) -> Option<AnswerDispatch> {
    let oa = payload.get("on_answer")?;
    let spec = oa
        .get("choices")
        .and_then(|c| c.get(choice))
        .unwrap_or(oa);
    let kind = spec.get("kind").and_then(Value::as_str)?;
    match kind {
        "session_send" => {
            let session_id = spec
                .get("session_id")
                .or_else(|| oa.get("session_id"))
                .and_then(Value::as_str)?
                .to_string();
            let base = edited_text
                .map(str::to_string)
                .or_else(|| spec.get("message").and_then(Value::as_str).map(str::to_string))
                .unwrap_or_else(|| choice.to_string());
            let message = match note.map(str::trim).filter(|s| !s.is_empty()) {
                Some(n) => format!("{}\n\nNote: {}", base, n),
                None => base,
            };
            let reason = spec
                .get("reason")
                .and_then(Value::as_str)
                .unwrap_or("conductor-decision")
                .to_string();
            Some(AnswerDispatch::SessionSend {
                session_id,
                message,
                reason,
            })
        }
        "router_ack" => {
            let subject = spec
                .get("subject")
                .or_else(|| oa.get("subject"))
                .and_then(Value::as_str)?
                .to_string();
            let stage = spec
                .get("stage")
                .or_else(|| oa.get("stage"))
                .and_then(Value::as_str)
                .map(str::to_string);
            let rule = spec
                .get("rule")
                .or_else(|| oa.get("rule"))
                .and_then(Value::as_str)
                .map(str::to_string);
            let reason = note
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| spec.get("reason").and_then(Value::as_str))
                .unwrap_or("acknowledged from Conductor DecisionCard")
                .to_string();
            Some(AnswerDispatch::RouterAck {
                subject,
                stage,
                rule,
                reason,
            })
        }
        "spawn_ephemeral" => {
            let channel = spec
                .get("channel")
                .or_else(|| oa.get("channel"))
                .or_else(|| payload.get("channel"))
                .and_then(Value::as_str)
                .unwrap_or("decisions")
                .trim_start_matches('#')
                .to_string();
            let mission_id = spec
                .get("mission_id")
                .or_else(|| oa.get("mission_id"))
                .or_else(|| payload.get("mission_id"))
                .and_then(Value::as_str)
                .unwrap_or("ephemeral")
                .to_string();
            let role = spec
                .get("role")
                .or_else(|| oa.get("role"))
                .and_then(Value::as_str)
                .unwrap_or("verifier")
                .to_string();
            let title = payload
                .get("title")
                .and_then(Value::as_str)
                .unwrap_or("(decision)");
            let template = spec
                .get("prompt_template")
                .or_else(|| oa.get("prompt_template"))
                .and_then(Value::as_str)
                .unwrap_or("Human answered '{choice}' on '{title}'. Execute the follow-up concisely and report the outcome.");
            let mut brief = template
                .replace("{choice}", edited_text.unwrap_or(choice))
                .replace("{title}", title);
            if let Some(n) = note.map(str::trim).filter(|s| !s.is_empty()) {
                brief.push_str(&format!("\n\nHuman note: {}", n));
            }
            Some(AnswerDispatch::SpawnEphemeral {
                channel,
                mission_id,
                role,
                brief,
            })
        }
        _ => None,
    }
}

pub fn session_send_args<'a>(
    session_id: &'a str,
    reason: &'a str,
    message: &'a str,
) -> [&'a str; 9] {
    [
        "session",
        "send",
        session_id,
        "--when",
        "now",
        "--reason",
        reason,
        "-m",
        message,
    ]
}

pub fn execute_answer_dispatch(action: &AnswerDispatch) -> Result<String> {
    let exe = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("decknix"));
    match action {
        AnswerDispatch::SessionSend {
            session_id,
            message,
            reason,
        } => {
            let st = std::process::Command::new(&exe)
                .args(session_send_args(session_id, reason, message))
                .status()
                .with_context(|| format!("dispatching reply to session {}", session_id))?;
            if !st.success() {
                anyhow::bail!("decknix session send {} exited with {}", session_id, st);
            }
            Ok(format!("dispatched to session {}", session_id))
        }
        AnswerDispatch::RouterAck {
            subject,
            stage,
            rule,
            reason,
        } => {
            let mut cmd = std::process::Command::new(&exe);
            cmd.args(["router", "ack", subject]);
            if let Some(st) = stage {
                cmd.args(["--stage", st]);
            }
            if let Some(r) = rule {
                cmd.args(["--rule", r]);
            }
            cmd.args(["--reason", reason]);
            let st = cmd.status()?;
            if !st.success() {
                anyhow::bail!("decknix router ack {} exited with {}", subject, st);
            }
            Ok(format!("acknowledged {} in router", subject))
        }
        AnswerDispatch::SpawnEphemeral {
            channel,
            mission_id,
            role,
            brief,
        } => {
            let (db_path, _) = default_bus_paths();
            let bus = SqliteEventBus::open(&db_path)?;
            let pkt = bus.publish(NewPacket {
                topic: "directives".into(),
                partition_key: mission_id.clone(),
                parent_id: None,
                correlation_id: None,
                kind: "ephemeral-followup".into(),
                schema_version: 1,
                priority: 1,
                channel: Some(channel.clone()),
                tags: vec![channel.clone(), role.clone(), "ephemeral".into()],
                payload: json!({
                    "channel": channel,
                    "mission_id": mission_id,
                    "role": role,
                    "execution": "ephemeral",
                    "prompt": brief,
                }),
            })?;
            Ok(format!(
                "queued throwaway {} worker on #{} ({})",
                role, channel, pkt.id
            ))
        }
    }
}

/// Kafka-shaped EventBus contract. Backed locally by `SqliteEventBus`;
/// cloud Kafka / Redpanda / PubSub adapters implement this same trait.
pub trait EventBus: Send + Sync {
    fn publish(&self, packet: NewPacket) -> Result<PacketRecord>;
    fn poll(&self, consumer_group: &str, topics: &[String], limit: usize) -> Result<Vec<PacketRecord>>;
    fn commit_offset(&self, consumer_group: &str, topic: &str, offset: i64) -> Result<()>;
    fn thread_history(&self, partition_key: &str, limit: usize) -> Result<Vec<PacketRecord>>;
    fn open_decisions(&self, channel: Option<&str>, include_deferred: bool, now: i64) -> Result<Vec<DecisionRecord>>;
    fn answer_decision(&self, card_id: &str, choice: &str, edited_text: Option<&str>, note: Option<&str>) -> Result<(DecisionRecord, PacketRecord)>;
    fn defer_decision(&self, card_id: &str, until_epoch: i64) -> Result<DecisionRecord>;
    fn pin_decision(&self, card_id: &str, pinned: bool) -> Result<DecisionRecord>;
    fn list_channels(&self) -> Result<Vec<ChannelRecord>>;
    fn upsert_channel(&self, name: &str, description: &str, filter_tags: &[String], pinned: bool) -> Result<ChannelRecord>;
    fn delete_channel(&self, name: &str) -> Result<bool>;
}

// ── SQLite WAL Implementation ───────────────────────────────────────────────

pub struct SqliteEventBus {
    conn: Mutex<Connection>,
}

impl SqliteEventBus {
    pub fn decision_payload(&self, card_id: &str) -> Result<Value> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let raw: Option<String> = conn
            .query_row(
                "SELECT p.payload_json
                 FROM decisions d
                 JOIN packets p ON p.offset = d.packet_offset
                 WHERE d.card_id = ?1",
                params![card_id],
                |r| r.get(0),
            )
            .optional()?;
        let raw = raw.ok_or_else(|| anyhow!("decision card '{}' not found", card_id))?;
        Ok(serde_json::from_str(&raw).unwrap_or(Value::Null))
    }

    pub fn open(db_path: &Path) -> Result<Self> {
        if let Some(parent) = db_path.parent() {
            fs::create_dir_all(parent)
                .with_context(|| format!("creating conductor db dir {}", parent.display()))?;
        }
        let conn = Connection::open(db_path)
            .with_context(|| format!("opening SQLite bus at {}", db_path.display()))?;
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA busy_timeout = 5000;
            PRAGMA synchronous = NORMAL;
            PRAGMA foreign_keys = ON;

            CREATE TABLE IF NOT EXISTS packets (
                offset         INTEGER PRIMARY KEY AUTOINCREMENT,
                id             TEXT NOT NULL UNIQUE,
                topic          TEXT NOT NULL,
                partition_key  TEXT NOT NULL,
                parent_id      TEXT,
                correlation_id TEXT,
                kind           TEXT NOT NULL,
                schema_version INTEGER NOT NULL DEFAULT 1,
                priority       INTEGER NOT NULL DEFAULT 2,
                tags_json      TEXT NOT NULL DEFAULT '[]',
                payload_json   TEXT NOT NULL DEFAULT '{}',
                created_at     INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_packets_topic_offset ON packets(topic, offset);
            CREATE INDEX IF NOT EXISTS idx_packets_partition ON packets(partition_key, offset);
            CREATE UNIQUE INDEX IF NOT EXISTS idx_packets_topic_corr
                ON packets(topic, correlation_id) WHERE correlation_id IS NOT NULL;

            CREATE TABLE IF NOT EXISTS consumer_offsets (
                consumer_group TEXT NOT NULL,
                topic          TEXT NOT NULL,
                last_offset    INTEGER NOT NULL,
                updated_at     INTEGER NOT NULL,
                PRIMARY KEY (consumer_group, topic)
            );

            CREATE TABLE IF NOT EXISTS decisions (
                card_id        TEXT PRIMARY KEY,
                packet_offset  INTEGER NOT NULL,
                mission_id     TEXT NOT NULL,
                channel        TEXT NOT NULL,
                priority       INTEGER NOT NULL DEFAULT 2,
                pinned         INTEGER NOT NULL DEFAULT 0,
                status         TEXT NOT NULL DEFAULT 'open',
                snoozed_until  INTEGER,
                created_at     INTEGER NOT NULL,
                answered_at    INTEGER
            );
            CREATE INDEX IF NOT EXISTS idx_decisions_status_prio
                ON decisions(status, priority, created_at);

            CREATE TABLE IF NOT EXISTS channels (
                name             TEXT PRIMARY KEY,
                description      TEXT NOT NULL DEFAULT '',
                filter_tags_json TEXT NOT NULL DEFAULT '[]',
                pinned           INTEGER NOT NULL DEFAULT 0,
                created_at       INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS pipelines (
                mission_id          TEXT PRIMARY KEY,
                template            TEXT NOT NULL,
                state               TEXT NOT NULL,
                dag_json            TEXT NOT NULL DEFAULT '{}',
                current_phases_json TEXT NOT NULL DEFAULT '[]',
                updated_at          INTEGER NOT NULL
            );
            ",
        )?;
        // Forward-compatible migration for existing bus.db files created before `pinned`.
        let _ = conn.execute(
            "ALTER TABLE decisions ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0",
            [],
        );
        // Seed built-in system channels so #decisions, #pr-reviews and #ships stay
        // visible in the Conductor channel rail even at inbox zero.
        let now = now_epoch();
        for (name, desc, tags_json) in [
            ("decisions", "Active session & pipeline Q&A decisions", r#"["decisions"]"#),
            ("pr-reviews", "PR review findings, approvals & bot-PR triage", r#"["pr-reviews","reviews"]"#),
            ("ships", "Deploys, promotions & ship-gate decisions", r#"["ships","deploy"]"#),
        ] {
            let _ = conn.execute(
                "INSERT OR IGNORE INTO channels (name, description, filter_tags_json, pinned, created_at)
                 VALUES (?1, ?2, ?3, 0, ?4)",
                params![name, desc, tags_json, now],
            );
        }
        Ok(Self {
            conn: Mutex::new(conn),
        })
    }

    pub fn recent_answers(&self, limit: usize) -> Result<Vec<RecentAnswer>> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let mut stmt = conn.prepare(
            "SELECT d.card_id, d.mission_id, d.channel, COALESCE(d.answered_at, d.created_at),
                    p.payload_json,
                    (SELECT ap.payload_json FROM packets ap
                     WHERE ap.topic = 'decisions.answers'
                       AND ap.parent_id = d.card_id
                     ORDER BY ap.offset DESC LIMIT 1)
             FROM decisions d
             JOIN packets p ON p.offset = d.packet_offset
             WHERE d.status = 'answered'
             ORDER BY COALESCE(d.answered_at, d.created_at) DESC
             LIMIT ?1",
        )?;
        let rows = stmt.query_map(params![limit as i64], |r| {
            let pj: String = r.get(4)?;
            let aj: Option<String> = r.get(5)?;
            let payload: Value = serde_json::from_str(&pj).unwrap_or(Value::Null);
            let ans_val: Value = aj
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or(Value::Null);
            let title = payload
                .get("title")
                .and_then(Value::as_str)
                .unwrap_or("(untitled decision)")
                .to_string();
            let choice = ans_val
                .get("choice")
                .and_then(Value::as_str)
                .unwrap_or("answered")
                .to_string();
            let note = ans_val
                .get("note")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            Ok(RecentAnswer {
                card_id: r.get(0)?,
                mission_id: r.get(1)?,
                channel: r.get(2)?,
                title,
                choice,
                note,
                answered_at: r.get(3)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn with_conn<F, T>(&self, f: F) -> Result<T>
    where
        F: FnOnce(&Connection) -> Result<T>,
    {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        f(&conn)
    }

    pub fn build_summary_with_hub(&self, hub_dir: Option<&Path>, now: i64) -> Result<ConductorSummary> {
        let channels = self.list_channels()?;
        let decisions = self.open_decisions(None, false, now)?;
        let instances = crate::pipeline::list_instances(self, false).unwrap_or_default();
        let pipelines: Vec<crate::pipeline::PipelineSummary> = instances
            .iter()
            .map(crate::pipeline::summarize_instance)
            .collect();
        let router_json: Option<Value> = hub_dir
            .and_then(|d| fs::read_to_string(d.join("pipeline.json")).ok())
            .and_then(|s| serde_json::from_str(&s).ok());
        let portfolio_mermaid = crate::pipeline::portfolio_to_mermaid(&instances, router_json.as_ref());
        let mut p0 = 0usize;
        let mut p1 = 0usize;
        let mut by_ch: BTreeMap<String, (usize, usize, usize)> = BTreeMap::new();
        for d in &decisions {
            if d.priority == 0 {
                p0 += 1;
            } else if d.priority == 1 {
                p1 += 1;
            }
            let entry = by_ch.entry(d.channel.clone()).or_insert((0, 0, 0));
            entry.0 += 1;
            if d.priority == 0 {
                entry.1 += 1;
            } else if d.priority == 1 {
                entry.2 += 1;
            }
        }
        let mut ch_summaries = Vec::new();
        let mut seen_ch = std::collections::HashSet::new();
        for ch in channels {
            let (open_n, c_p0, c_p1) = by_ch.get(&ch.name).copied().unwrap_or((0, 0, 0));
            seen_ch.insert(ch.name.clone());
            ch_summaries.push(ChannelSummary {
                name: ch.name,
                description: ch.description,
                pinned: ch.pinned,
                open_decisions: open_n,
                p0_count: c_p0,
                p1_count: c_p1,
            });
        }
        for (name, (open_n, c_p0, c_p1)) in by_ch {
            if !seen_ch.contains(&name) {
                ch_summaries.push(ChannelSummary {
                    name,
                    description: String::new(),
                    pinned: false,
                    open_decisions: open_n,
                    p0_count: c_p0,
                    p1_count: c_p1,
                });
            }
        }
        let recent_answers = self.recent_answers(20).unwrap_or_default();
        Ok(ConductorSummary {
            version: 1,
            updated: chrono::Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string(),
            open_decisions: decisions.len(),
            p0_count: p0,
            p1_count: p1,
            channels: ch_summaries,
            decisions,
            recent_answers,
            pipelines,
            portfolio_mermaid,
        })
    }

    pub fn export_summary(&self, hub_dir: &Path, now: i64) -> Result<(PathBuf, ConductorSummary)> {
        fs::create_dir_all(hub_dir)?;
        let summary = self.build_summary_with_hub(Some(hub_dir), now)?;
        let dest = hub_dir.join("conductor-summary.json");
        let tmp = hub_dir.join(format!(".conductor-summary.json.tmp.{}", std::process::id()));
        fs::write(&tmp, serde_json::to_string_pretty(&summary)?)?;
        fs::rename(&tmp, &dest)?;
        Ok((dest, summary))
    }

    /// Expire open/deferred decisions whose packet `correlation_id` starts with
    /// `prefix` and is no longer present in `active_correlation_ids`.
    pub fn expire_stale_decisions(
        &self,
        prefix: &str,
        active_correlation_ids: &std::collections::HashSet<String>,
    ) -> Result<usize> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let mut stmt = conn.prepare(
            "SELECT d.card_id, p.correlation_id
             FROM decisions d
             JOIN packets p ON p.offset = d.packet_offset
             WHERE d.status IN ('open', 'deferred') AND p.correlation_id LIKE ?1",
        )?;
        let pattern = format!("{}%", prefix);
        let rows = stmt.query_map(params![pattern], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?))
        })?;
        let mut stale_ids = Vec::new();
        for r in rows {
            let (card_id, cid) = r?;
            if let Some(c) = cid {
                if !active_correlation_ids.contains(&c) {
                    stale_ids.push(card_id);
                }
            }
        }
        drop(stmt);
        let mut expired = 0usize;
        for cid in stale_ids {
            expired += conn.execute(
                "UPDATE decisions SET status = 'expired' WHERE card_id = ?1",
                params![cid],
            )?;
        }
        Ok(expired)
    }

    /// Archive packets older than `older_than_days` that are NOT tied to any
    /// open/deferred DecisionCard or active Pipeline DAG into a `.jsonl.zst`
    /// archive under `archive_dir`, then delete them and VACUUM + WAL-truncate.
    pub fn compact(
        &self,
        archive_dir: &Path,
        older_than_days: u64,
        dry_run: bool,
        now: i64,
    ) -> Result<CompactReport> {
        let cutoff = now - (older_than_days as i64) * 86400;
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;

        let mut stmt = conn.prepare(
            "SELECT p.offset, p.id, p.topic, p.partition_key, p.parent_id, p.correlation_id,
                    p.kind, p.schema_version, p.priority, p.tags_json, p.payload_json, p.created_at
             FROM packets p
             WHERE p.created_at < ?1
               AND p.offset NOT IN (
                   SELECT packet_offset FROM decisions WHERE status IN ('open', 'deferred')
               )
               AND p.partition_key NOT IN (
                   SELECT mission_id FROM pipelines WHERE state NOT IN ('completed', 'aborted')
               )
             ORDER BY p.offset ASC",
        )?;
        let rows = stmt.query_map(params![cutoff], row_to_packet)?;
        let mut to_archive = Vec::new();
        for r in rows {
            to_archive.push(r?);
        }
        drop(stmt);

        if to_archive.is_empty() || dry_run {
            return Ok(CompactReport {
                older_than_days,
                dry_run,
                archived_packets: to_archive.len(),
                pruned_decisions: 0,
                pruned_pipelines: 0,
                archive_path: None,
            });
        }

        fs::create_dir_all(archive_dir)?;
        let ts_label = chrono::Utc::now().format("%Y%m%d-%H%M%S").to_string();
        let arch_path = archive_dir.join(format!("bus-archive-{}.jsonl.zst", ts_label));
        let arch_file = fs::File::create(&arch_path)?;
        let mut enc = zstd::stream::write::Encoder::new(arch_file, 3)?;
        for pkt in &to_archive {
            let line = serde_json::to_string(pkt)?;
            std::io::Write::write_all(&mut enc, line.as_bytes())?;
            std::io::Write::write_all(&mut enc, b"\n")?;
        }
        enc.finish()?;

        let mut pruned_decisions = 0usize;
        for pkt in &to_archive {
            pruned_decisions += conn.execute(
                "DELETE FROM decisions WHERE packet_offset = ?1 AND status NOT IN ('open', 'deferred')",
                params![pkt.offset],
            )?;
            conn.execute("DELETE FROM packets WHERE offset = ?1", params![pkt.offset])?;
        }
        let pruned_pipelines = conn.execute(
            "DELETE FROM pipelines WHERE state IN ('completed', 'aborted') AND updated_at < ?1",
            params![cutoff],
        )?;
        let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE); VACUUM;");

        Ok(CompactReport {
            older_than_days,
            dry_run: false,
            archived_packets: to_archive.len(),
            pruned_decisions,
            pruned_pipelines,
            archive_path: Some(arch_path.display().to_string()),
        })
    }
}

fn row_to_packet(row: &rusqlite::Row<'_>) -> rusqlite::Result<PacketRecord> {
    let tags_raw: String = row.get(9)?;
    let payload_raw: String = row.get(10)?;
    Ok(PacketRecord {
        offset: row.get(0)?,
        id: row.get(1)?,
        topic: row.get(2)?,
        partition_key: row.get(3)?,
        parent_id: row.get(4)?,
        correlation_id: row.get(5)?,
        kind: row.get(6)?,
        schema_version: row.get(7)?,
        priority: row.get(8)?,
        tags: serde_json::from_str(&tags_raw).unwrap_or_default(),
        payload: serde_json::from_str(&payload_raw).unwrap_or(Value::Null),
        created_at: row.get(11)?,
        deduplicated: false,
    })
}

fn now_epoch() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn generate_packet_id(topic: &str, key: &str, now_ns: u128) -> String {
    let mut h = Sha256::new();
    h.update(topic.as_bytes());
    h.update(b":");
    h.update(key.as_bytes());
    h.update(b":");
    h.update(now_ns.to_le_bytes());
    h.update(std::process::id().to_le_bytes());
    let digest = h.finalize();
    format!(
        "pkt_{}",
        digest[..8]
            .iter()
            .map(|b| format!("{:02x}", b))
            .collect::<String>()
    )
}

impl EventBus for SqliteEventBus {
    fn publish(&self, packet: NewPacket) -> Result<PacketRecord> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let now = now_epoch();
        let now_ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);

        if let Some(ref cid) = packet.correlation_id {
            let existing: Option<PacketRecord> = conn
                .query_row(
                    "SELECT offset, id, topic, partition_key, parent_id, correlation_id, kind,
                            schema_version, priority, tags_json, payload_json, created_at
                     FROM packets WHERE topic = ?1 AND correlation_id = ?2",
                    params![packet.topic, cid],
                    row_to_packet,
                )
                .optional()?;
            if let Some(mut rec) = existing {
                rec.deduplicated = true;
                return Ok(rec);
            }
        }

        let id = generate_packet_id(&packet.topic, &packet.partition_key, now_ns);
        let tags_json = serde_json::to_string(&packet.tags)?;
        let payload_json = serde_json::to_string(&packet.payload)?;
        let prio = packet.priority.clamp(0, 3);

        conn.execute(
            "INSERT INTO packets (id, topic, partition_key, parent_id, correlation_id, kind,
                                  schema_version, priority, tags_json, payload_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            params![
                id,
                packet.topic,
                packet.partition_key,
                packet.parent_id,
                packet.correlation_id,
                packet.kind,
                packet.schema_version,
                prio,
                tags_json,
                payload_json,
                now
            ],
        )?;
        let offset = conn.last_insert_rowid();

        if packet.kind.eq_ignore_ascii_case("decision") {
            let ch = packet
                .channel
                .clone()
                .or_else(|| {
                    packet
                        .payload
                        .get("channel")
                        .and_then(Value::as_str)
                        .map(str::to_string)
                })
                .unwrap_or_else(|| packet.topic.clone());
            conn.execute(
                "INSERT INTO decisions (card_id, packet_offset, mission_id, channel, priority, status, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, 'open', ?6)",
                params![id, offset, packet.partition_key, ch, prio, now],
            )?;
        }

        Ok(PacketRecord {
            offset,
            id,
            topic: packet.topic,
            partition_key: packet.partition_key,
            parent_id: packet.parent_id,
            correlation_id: packet.correlation_id,
            kind: packet.kind,
            schema_version: packet.schema_version,
            priority: prio,
            tags: packet.tags,
            payload: packet.payload,
            created_at: now,
            deduplicated: false,
        })
    }

    fn poll(&self, consumer_group: &str, topics: &[String], limit: usize) -> Result<Vec<PacketRecord>> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let mut results = Vec::new();
        for topic in topics {
            let last_offset: i64 = conn
                .query_row(
                    "SELECT last_offset FROM consumer_offsets WHERE consumer_group = ?1 AND topic = ?2",
                    params![consumer_group, topic],
                    |r| r.get(0),
                )
                .optional()?
                .unwrap_or(0);
            let mut stmt = conn.prepare(
                "SELECT offset, id, topic, partition_key, parent_id, correlation_id, kind,
                        schema_version, priority, tags_json, payload_json, created_at
                 FROM packets
                 WHERE topic = ?1 AND offset > ?2
                 ORDER BY offset ASC
                 LIMIT ?3",
            )?;
            let rows = stmt.query_map(params![topic, last_offset, limit as i64], row_to_packet)?;
            for r in rows {
                results.push(r?);
            }
        }
        results.sort_by_key(|p| p.offset);
        results.truncate(limit);
        Ok(results)
    }

    fn commit_offset(&self, consumer_group: &str, topic: &str, offset: i64) -> Result<()> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let now = now_epoch();
        conn.execute(
            "INSERT INTO consumer_offsets (consumer_group, topic, last_offset, updated_at)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(consumer_group, topic) DO UPDATE SET
               last_offset = MAX(consumer_offsets.last_offset, excluded.last_offset),
               updated_at = excluded.updated_at",
            params![consumer_group, topic, offset, now],
        )?;
        Ok(())
    }

    fn thread_history(&self, partition_key: &str, limit: usize) -> Result<Vec<PacketRecord>> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let mut stmt = conn.prepare(
            "SELECT offset, id, topic, partition_key, parent_id, correlation_id, kind,
                    schema_version, priority, tags_json, payload_json, created_at
             FROM packets
             WHERE partition_key = ?1
             ORDER BY offset ASC
             LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![partition_key, limit as i64], row_to_packet)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    fn open_decisions(
        &self,
        channel: Option<&str>,
        include_deferred: bool,
        now: i64,
    ) -> Result<Vec<DecisionRecord>> {
        let cfg = ConductorConfig::load(
            &dirs::home_dir()
                .unwrap_or_else(|| PathBuf::from("."))
                .join(".config/decknix"),
        );
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let mut stmt = conn.prepare(
            "SELECT d.card_id, d.packet_offset, d.mission_id, d.channel, d.priority,
                    COALESCE(d.pinned, 0), d.status, d.snoozed_until, d.created_at,
                    d.answered_at, p.payload_json, p.tags_json
             FROM decisions d
             JOIN packets p ON p.offset = d.packet_offset
             WHERE (d.status = 'open' OR (?1 = 1 AND d.status = 'deferred') OR (d.status = 'deferred' AND d.snoozed_until IS NOT NULL AND d.snoozed_until <= ?2))
               AND (?3 IS NULL OR d.channel = ?3)",
        )?;
        let inc = if include_deferred { 1i32 } else { 0i32 };
        let rows = stmt.query_map(params![inc, now, channel], |r| {
            let payload_raw: String = r.get(10)?;
            let tags_raw: String = r.get(11)?;
            let payload: Value = serde_json::from_str(&payload_raw).unwrap_or(Value::Null);
            let tags: Vec<String> = serde_json::from_str(&tags_raw).unwrap_or_default();
            let title = payload
                .get("title")
                .and_then(Value::as_str)
                .unwrap_or("(untitled decision)")
                .to_string();
            let prio: i32 = r.get(4)?;
            let pinned: bool = r.get::<_, i32>(5)? != 0;
            let ch: String = r.get(3)?;
            let created_at: i64 = r.get(8)?;
            let score = compute_decision_score(prio, created_at, pinned, &ch, &tags, &cfg, now);
            Ok(DecisionRecord {
                card_id: r.get(0)?,
                packet_offset: r.get(1)?,
                mission_id: r.get(2)?,
                channel: ch,
                priority: prio,
                pinned,
                priority_score: score,
                status: r.get(6)?,
                snoozed_until: r.get(7)?,
                created_at,
                answered_at: r.get(9)?,
                title,
                payload,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        out.sort_by(|a, b| {
            b.priority_score
                .cmp(&a.priority_score)
                .then_with(|| a.created_at.cmp(&b.created_at))
        });
        Ok(out)
    }

    fn answer_decision(
        &self,
        card_id: &str,
        choice: &str,
        edited_text: Option<&str>,
        note: Option<&str>,
    ) -> Result<(DecisionRecord, PacketRecord)> {
        let now = now_epoch();
        let (mission_id, channel, priority, packet_offset, created_at, payload) = {
            let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
            let row: Option<(String, String, i32, i64, i64, String)> = conn
                .query_row(
                    "SELECT d.mission_id, d.channel, d.priority, d.packet_offset, d.created_at, p.payload_json
                     FROM decisions d
                     JOIN packets p ON p.offset = d.packet_offset
                     WHERE d.card_id = ?1",
                    params![card_id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)),
                )
                .optional()?;
            let Some((m, ch, pr, po, ca, pj)) = row else {
                anyhow::bail!("decision card '{}' not found", card_id);
            };
            conn.execute(
                "UPDATE decisions SET status = 'answered', answered_at = ?1, snoozed_until = NULL WHERE card_id = ?2",
                params![now, card_id],
            )?;
            let payload: Value = serde_json::from_str(&pj).unwrap_or(Value::Null);
            (m, ch, pr, po, ca, payload)
        };

        let answer_packet = self.publish(NewPacket {
            topic: "decisions.answers".to_string(),
            partition_key: mission_id.clone(),
            parent_id: Some(card_id.to_string()),
            correlation_id: Some(format!("answer:{}:{}", card_id, now)),
            kind: "answer".to_string(),
            schema_version: 1,
            priority,
            channel: Some(channel.clone()),
            tags: vec!["decision-answer".to_string()],
            payload: json!({
                "card_id": card_id,
                "choice": choice,
                "edited_text": edited_text,
                "note": note,
            }),
        })?;

        let title = payload
            .get("title")
            .and_then(Value::as_str)
            .unwrap_or("(untitled decision)")
            .to_string();
        let decision = DecisionRecord {
            card_id: card_id.to_string(),
            packet_offset,
            mission_id,
            channel,
            priority,
            pinned: false,
            priority_score: 0,
            status: "answered".to_string(),
            snoozed_until: None,
            created_at,
            answered_at: Some(now),
            title,
            payload,
        };
        Ok((decision, answer_packet))
    }

    fn defer_decision(&self, card_id: &str, until_epoch: i64) -> Result<DecisionRecord> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let updated = conn.execute(
            "UPDATE decisions SET status = 'deferred', snoozed_until = ?1 WHERE card_id = ?2",
            params![until_epoch, card_id],
        )?;
        if updated == 0 {
            anyhow::bail!("decision card '{}' not found", card_id);
        }
        let rec = conn.query_row(
            "SELECT d.card_id, d.packet_offset, d.mission_id, d.channel, d.priority,
                    COALESCE(d.pinned, 0), d.status, d.snoozed_until, d.created_at,
                    d.answered_at, p.payload_json
             FROM decisions d
             JOIN packets p ON p.offset = d.packet_offset
             WHERE d.card_id = ?1",
            params![card_id],
            |r| {
                let pj: String = r.get(10)?;
                let payload: Value = serde_json::from_str(&pj).unwrap_or(Value::Null);
                let title = payload
                    .get("title")
                    .and_then(Value::as_str)
                    .unwrap_or("(untitled decision)")
                    .to_string();
                Ok(DecisionRecord {
                    card_id: r.get(0)?,
                    packet_offset: r.get(1)?,
                    mission_id: r.get(2)?,
                    channel: r.get(3)?,
                    priority: r.get(4)?,
                    pinned: r.get::<_, i32>(5)? != 0,
                    priority_score: 0,
                    status: r.get(6)?,
                    snoozed_until: r.get(7)?,
                    created_at: r.get(8)?,
                    answered_at: r.get(9)?,
                    title,
                    payload,
                })
            },
        )?;
        Ok(rec)
    }

    fn pin_decision(&self, card_id: &str, pinned: bool) -> Result<DecisionRecord> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let val = if pinned { 1i32 } else { 0i32 };
        let updated = conn.execute(
            "UPDATE decisions SET pinned = ?1 WHERE card_id = ?2",
            params![val, card_id],
        )?;
        if updated == 0 {
            anyhow::bail!("decision card '{}' not found", card_id);
        }
        let rec = conn.query_row(
            "SELECT d.card_id, d.packet_offset, d.mission_id, d.channel, d.priority,
                    COALESCE(d.pinned, 0), d.status, d.snoozed_until, d.created_at,
                    d.answered_at, p.payload_json
             FROM decisions d
             JOIN packets p ON p.offset = d.packet_offset
             WHERE d.card_id = ?1",
            params![card_id],
            |r| {
                let pj: String = r.get(10)?;
                let payload: Value = serde_json::from_str(&pj).unwrap_or(Value::Null);
                let title = payload
                    .get("title")
                    .and_then(Value::as_str)
                    .unwrap_or("(untitled decision)")
                    .to_string();
                Ok(DecisionRecord {
                    card_id: r.get(0)?,
                    packet_offset: r.get(1)?,
                    mission_id: r.get(2)?,
                    channel: r.get(3)?,
                    priority: r.get(4)?,
                    pinned: r.get::<_, i32>(5)? != 0,
                    priority_score: 0,
                    status: r.get(6)?,
                    snoozed_until: r.get(7)?,
                    created_at: r.get(8)?,
                    answered_at: r.get(9)?,
                    title,
                    payload,
                })
            },
        )?;
        Ok(rec)
    }

    fn list_channels(&self) -> Result<Vec<ChannelRecord>> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let mut stmt = conn.prepare(
            "SELECT name, description, filter_tags_json, pinned, created_at
             FROM channels
             ORDER BY pinned DESC, name ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            let tags_raw: String = r.get(2)?;
            let pinned_int: i32 = r.get(3)?;
            Ok(ChannelRecord {
                name: r.get(0)?,
                description: r.get(1)?,
                filter_tags: serde_json::from_str(&tags_raw).unwrap_or_default(),
                pinned: pinned_int != 0,
                created_at: r.get(4)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    fn upsert_channel(
        &self,
        name: &str,
        description: &str,
        filter_tags: &[String],
        pinned: bool,
    ) -> Result<ChannelRecord> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let now = now_epoch();
        let clean_name = name.trim().trim_start_matches('#').to_string();
        if clean_name.is_empty() {
            anyhow::bail!("channel name cannot be empty");
        }
        let tags_json = serde_json::to_string(filter_tags)?;
        let pinned_i = if pinned { 1 } else { 0 };
        conn.execute(
            "INSERT INTO channels (name, description, filter_tags_json, pinned, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(name) DO UPDATE SET
               description = excluded.description,
               filter_tags_json = excluded.filter_tags_json,
               pinned = excluded.pinned",
            params![clean_name, description, tags_json, pinned_i, now],
        )?;
        Ok(ChannelRecord {
            name: clean_name,
            description: description.to_string(),
            filter_tags: filter_tags.to_vec(),
            pinned,
            created_at: now,
        })
    }

    fn delete_channel(&self, name: &str) -> Result<bool> {
        let conn = self.conn.lock().map_err(|_| anyhow!("bus mutex poisoned"))?;
        let clean = name.trim().trim_start_matches('#');
        let n = conn.execute("DELETE FROM channels WHERE name = ?1", params![clean])?;
        Ok(n > 0)
    }
}

// ── CLI Runner ──────────────────────────────────────────────────────────────

pub fn default_bus_paths() -> (PathBuf, PathBuf) {
    let home = dirs::home_dir().unwrap_or_else(|| PathBuf::from("."));
    let db_path = std::env::var("DECKNIX_BUS_DB")
        .map(PathBuf::from)
        .unwrap_or_else(|_| home.join(".local/state/decknix/conductor/bus.db"));
    let hub_dir = home.join(".config/decknix/hub");
    (db_path, hub_dir)
}

fn parse_duration_secs(spec: &str) -> Result<i64> {
    let s = spec.trim().to_ascii_lowercase();
    if let Some(m) = s.strip_suffix('m') {
        return Ok(m.parse::<i64>()? * 60);
    }
    if let Some(h) = s.strip_suffix('h') {
        return Ok(h.parse::<i64>()? * 3600);
    }
    if let Some(d) = s.strip_suffix('d') {
        return Ok(d.parse::<i64>()? * 86400);
    }
    Ok(s.parse::<i64>()?)
}

pub fn run(action: BusAction) -> Result<i32> {
    let (db_path, hub_dir) = default_bus_paths();
    let bus = SqliteEventBus::open(&db_path)?;
    let now = now_epoch();

    match action {
        BusAction::Publish(args) => {
            let payload: Value = serde_json::from_str(&args.payload)
                .with_context(|| format!("invalid JSON payload: {}", args.payload))?;
            let rec = bus.publish(NewPacket {
                topic: args.topic,
                partition_key: args.key,
                parent_id: args.parent,
                correlation_id: args.correlation_id,
                kind: args.kind,
                schema_version: 1,
                priority: args.priority,
                channel: args.channel,
                tags: args.tags,
                payload,
            })?;
            let _ = bus.export_summary(&hub_dir, now);
            if args.json {
                println!("{}", serde_json::to_string_pretty(&rec)?);
            } else if rec.deduplicated {
                println!(
                    "Deduplicated packet {} (offset {}, topic={}, key={})",
                    rec.id, rec.offset, rec.topic, rec.partition_key
                );
            } else {
                println!(
                    "Published {} (offset {}, topic={}, key={}, kind={}, P{})",
                    rec.id, rec.offset, rec.topic, rec.partition_key, rec.kind, rec.priority
                );
            }
            Ok(0)
        }
        BusAction::Poll(args) => {
            let packets = bus.poll(&args.group, &args.topics, args.limit)?;
            if args.commit {
                let mut max_by_topic: BTreeMap<&str, i64> = BTreeMap::new();
                for p in &packets {
                    let e = max_by_topic.entry(p.topic.as_str()).or_insert(0);
                    if p.offset > *e {
                        *e = p.offset;
                    }
                }
                for (topic, off) in max_by_topic {
                    bus.commit_offset(&args.group, topic, off)?;
                }
            }
            if args.json {
                println!("{}", serde_json::to_string_pretty(&packets)?);
            } else if packets.is_empty() {
                println!("No new packets for group '{}'.", args.group);
            } else {
                for p in &packets {
                    println!(
                        "  [{}] {}  topic={}  key={}  kind={}  P{}",
                        p.offset, p.id, p.topic, p.partition_key, p.kind, p.priority
                    );
                }
            }
            Ok(0)
        }
        BusAction::History(args) => {
            let packets = bus.thread_history(&args.partition_key, args.limit)?;
            if args.json {
                println!("{}", serde_json::to_string_pretty(&packets)?);
            } else if packets.is_empty() {
                println!("No packets found for '{}'.", args.partition_key);
            } else {
                println!("Thread history: {} ({} packet(s))", args.partition_key, packets.len());
                for p in &packets {
                    println!(
                        "  [{}] {}  kind={:<9} topic={:<18} parent={}",
                        p.offset,
                        p.id,
                        p.kind,
                        p.topic,
                        p.parent_id.as_deref().unwrap_or("-")
                    );
                }
            }
            Ok(0)
        }
        BusAction::Channels { action } => match action.unwrap_or(ChannelAction::List { json: false }) {
            ChannelAction::List { json } => {
                let chs = bus.list_channels()?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&chs)?);
                } else if chs.is_empty() {
                    println!("No channels configured yet (create with: decknix bus channels create <name>).");
                } else {
                    for c in &chs {
                        let pin = if c.pinned { "★ " } else { "  " };
                        println!("{}#{:<16} {}", pin, c.name, c.description);
                    }
                }
                Ok(0)
            }
            ChannelAction::Create(args) => {
                let rec = bus.upsert_channel(&args.name, &args.description, &args.tags, args.pinned)?;
                let _ = bus.export_summary(&hub_dir, now);
                println!("Saved channel #{}", rec.name);
                Ok(0)
            }
            ChannelAction::Delete { name } => {
                if bus.delete_channel(&name)? {
                    let _ = bus.export_summary(&hub_dir, now);
                    println!("Deleted channel #{}", name.trim_start_matches('#'));
                } else {
                    println!("Channel #{} not found.", name.trim_start_matches('#'));
                }
                Ok(0)
            }
        },
        BusAction::Decisions(args) => {
            let decisions = bus.open_decisions(args.channel.as_deref(), args.include_deferred, now)?;
            if args.json {
                println!("{}", serde_json::to_string_pretty(&decisions)?);
            } else if decisions.is_empty() {
                println!("No open decisions.");
            } else {
                for d in &decisions {
                    println!(
                        "  [P{}] {:<14} #{:<12} {:<18} {}",
                        d.priority, d.card_id, d.channel, d.mission_id, d.title
                    );
                }
            }
            Ok(0)
        }
        BusAction::Answer(args) => {
            let mut dispatch_note: Option<String> = None;
            if !args.no_dispatch {
                let payload = bus.decision_payload(&args.card_id)?;
                if let Some(action) = resolve_on_answer_action(
                    &payload,
                    &args.choice,
                    args.edit.as_deref(),
                    args.note.as_deref(),
                ) {
                    dispatch_note = Some(execute_answer_dispatch(&action)?);
                }
            }
            let (dec, ans) = bus.answer_decision(
                &args.card_id,
                &args.choice,
                args.edit.as_deref(),
                args.note.as_deref(),
            )?;
            let _ = bus.export_summary(&hub_dir, now);
            if args.json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&json!({
                        "decision": dec,
                        "answer_packet": ans,
                        "dispatched": dispatch_note
                    }))?
                );
            } else {
                println!(
                    "Answered {} -> choice='{}' (emitted {} on decisions.answers{})",
                    dec.card_id,
                    args.choice,
                    ans.id,
                    dispatch_note
                        .as_deref()
                        .map(|d| format!("; {}", d))
                        .unwrap_or_default()
                );
            }
            Ok(0)
        }
        BusAction::Defer(args) => {
            let secs = parse_duration_secs(&args.until)?;
            let dec = bus.defer_decision(&args.card_id, now + secs)?;
            let _ = bus.export_summary(&hub_dir, now);
            if args.json {
                println!("{}", serde_json::to_string_pretty(&dec)?);
            } else {
                println!("Deferred {} for {} (status={}).", dec.card_id, args.until, dec.status);
            }
            Ok(0)
        }
        BusAction::Pin(args) => {
            let dec = bus.pin_decision(&args.card_id, !args.unpin)?;
            let _ = bus.export_summary(&hub_dir, now);
            if args.json {
                println!("{}", serde_json::to_string_pretty(&dec)?);
            } else {
                println!(
                    "{} {} (mission={}).",
                    if dec.pinned { "Pinned" } else { "Unpinned" },
                    dec.card_id,
                    dec.mission_id
                );
            }
            Ok(0)
        }
        BusAction::Compact(args) => {
            let archive_dir = db_path
                .parent()
                .unwrap_or_else(|| Path::new("."))
                .join("archives");
            let report = bus.compact(&archive_dir, args.older_than_days, args.dry_run, now)?;
            if args.json {
                println!("{}", serde_json::to_string_pretty(&report)?);
            } else if report.archived_packets == 0 {
                println!(
                    "Bus compact: 0 closed packets older than {}d.",
                    report.older_than_days
                );
            } else if report.dry_run {
                println!(
                    "Bus compact (dry-run): would archive {} packet(s) older than {}d.",
                    report.archived_packets, report.older_than_days
                );
            } else {
                println!(
                    "Bus compact: archived {} packet(s) (pruned {} decisions, {} pipelines) -> {}",
                    report.archived_packets,
                    report.pruned_decisions,
                    report.pruned_pipelines,
                    report.archive_path.as_deref().unwrap_or("-")
                );
            }
            Ok(0)
        }
        BusAction::ExportSummary(args) => {
            let (path, summary) = bus.export_summary(&hub_dir, now)?;
            if args.json {
                println!("{}", serde_json::to_string_pretty(&summary)?);
            } else {
                println!(
                    "Wrote {} ({} open decisions: P0={}, P1={})",
                    path.display(),
                    summary.open_decisions,
                    summary.p0_count,
                    summary.p1_count
                );
            }
            Ok(0)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn bus_publish_poll_commit_and_idempotency() {
        let tmp = tempdir().unwrap();
        let bus = SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();

        let p1 = bus
            .publish(NewPacket {
                topic: "directives".into(),
                partition_key: "ORG-101".into(),
                parent_id: None,
                correlation_id: Some("corr-1".into()),
                kind: "directive".into(),
                schema_version: 1,
                priority: 1,
                channel: Some("pilot".into()),
                tags: vec!["pilot".into()],
                payload: json!({"text": "run checks"}),
            })
            .unwrap();
        assert!(!p1.deduplicated);

        // Duplicate correlation_id on same topic returns existing packet cleanly
        let dup = bus
            .publish(NewPacket {
                topic: "directives".into(),
                partition_key: "ORG-101".into(),
                parent_id: None,
                correlation_id: Some("corr-1".into()),
                kind: "directive".into(),
                schema_version: 1,
                priority: 1,
                channel: Some("pilot".into()),
                tags: vec![],
                payload: json!({"text": "duplicate"}),
            })
            .unwrap();
        assert!(dup.deduplicated);
        assert_eq!(dup.id, p1.id);
        assert_eq!(dup.offset, p1.offset);

        // Second packet threaded to p1
        let p2 = bus
            .publish(NewPacket {
                topic: "directives".into(),
                partition_key: "ORG-101".into(),
                parent_id: Some(p1.id.clone()),
                correlation_id: None,
                kind: "progress".into(),
                schema_version: 1,
                priority: 2,
                channel: None,
                tags: vec![],
                payload: json!({"step": "ci-green"}),
            })
            .unwrap();
        assert_eq!(p2.parent_id.as_deref(), Some(p1.id.as_str()));

        // Independent consumer groups track independent offsets
        let g1 = bus.poll("worker-a", &["directives".into()], 10).unwrap();
        assert_eq!(g1.len(), 2);
        bus.commit_offset("worker-a", "directives", g1[0].offset).unwrap();
        let g1_next = bus.poll("worker-a", &["directives".into()], 10).unwrap();
        assert_eq!(g1_next.len(), 1);
        assert_eq!(g1_next[0].id, p2.id);

        let g2 = bus.poll("worker-b", &["directives".into()], 10).unwrap();
        assert_eq!(g2.len(), 2);

        let hist = bus.thread_history("ORG-101", 20).unwrap();
        assert_eq!(hist.len(), 2);
    }

    #[test]
    fn decision_card_lifecycle_and_atomic_summary_export() {
        let tmp = tempdir().unwrap();
        let bus = SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();
        bus.upsert_channel("ships", "Release promotions", &["kargo".into()], true)
            .unwrap();
        bus.upsert_channel("incidents", "Production alerts", &["p0".into()], true)
            .unwrap();

        let p3 = bus
            .publish(NewPacket {
                topic: "decisions".into(),
                partition_key: "acme/widgets#99".into(),
                parent_id: None,
                correlation_id: Some("dep-99".into()),
                kind: "decision".into(),
                schema_version: 1,
                priority: 3,
                channel: Some("ships".into()),
                tags: vec![],
                payload: json!({"title": "Dependabot bump #99"}),
            })
            .unwrap();
        let p0 = bus
            .publish(NewPacket {
                topic: "decisions".into(),
                partition_key: "INC-7".into(),
                parent_id: None,
                correlation_id: Some("inc-7".into()),
                kind: "decision".into(),
                schema_version: 1,
                priority: 0,
                channel: Some("incidents".into()),
                tags: vec![],
                payload: json!({"title": "Approve PAM break-glass"}),
            })
            .unwrap();

        let now = now_epoch();
        let open = bus.open_decisions(None, false, now).unwrap();
        assert_eq!(open.len(), 2);
        assert_eq!(open[0].card_id, p0.id); // P0 sorts ahead of P3
        assert_eq!(open[1].card_id, p3.id);

        // Deferring P3 hides it without affecting P0
        bus.defer_decision(&p3.id, now + 3600).unwrap();
        let visible = bus.open_decisions(None, false, now).unwrap();
        assert_eq!(visible.len(), 1);
        assert_eq!(visible[0].card_id, p0.id);

        // Answering P0 marks it answered and emits DecisionAnswer packet immediately
        let (dec, ans) = bus
            .answer_decision(&p0.id, "approve", None, Some("verified"))
            .unwrap();
        assert_eq!(dec.status, "answered");
        assert_eq!(ans.topic, "decisions.answers");
        assert_eq!(ans.parent_id.as_deref(), Some(p0.id.as_str()));

        // Summary exports atomically
        let (summary_path, summary) = bus.export_summary(&tmp.path().join("hub"), now).unwrap();
        assert!(summary_path.exists());
        assert_eq!(summary.open_decisions, 0);
        // 3 seeded built-in system channels (decisions, pr-reviews, ships) + pilot
        assert_eq!(summary.channels.len(), 4);
        assert_eq!(summary.recent_answers.len(), 1);
    }

    #[test]
    fn on_answer_resolution_and_stale_expiration() {
        let payload = json!({
            "title": "Choose next step",
            "on_answer": {
                "kind": "session_send",
                "session_id": "a1e1c861",
                "choices": {
                    "ack": { "kind": "router_ack", "subject": "acme/widgets#42", "stage": "uk-prd" }
                }
            }
        });
        assert_eq!(
            resolve_on_answer_action(&payload, "1", None, Some("go ahead")),
            Some(AnswerDispatch::SessionSend {
                session_id: "a1e1c861".into(),
                message: "1\n\nNote: go ahead".into(),
                reason: "conductor-decision".into(),
            })
        );
        assert_eq!(
            resolve_on_answer_action(&payload, "ack", None, Some("stale")),
            Some(AnswerDispatch::RouterAck {
                subject: "acme/widgets#42".into(),
                stage: Some("uk-prd".into()),
                rule: None,
                reason: "stale".into(),
            })
        );

        let tmp = tempdir().unwrap();
        let bus = SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();
        bus.publish(NewPacket {
            topic: "decisions".into(),
            partition_key: "sess-1".into(),
            parent_id: None,
            correlation_id: Some("ask:sess-1:abcd".into()),
            kind: "decision".into(),
            schema_version: 1,
            priority: 1,
            channel: Some("decisions".into()),
            tags: vec![],
            payload: json!({"title": "Old ask"}),
        })
        .unwrap();
        let active = std::collections::HashSet::new();
        let expired = bus.expire_stale_decisions("ask:", &active).unwrap();
        assert_eq!(expired, 1);
        assert!(bus.open_decisions(None, false, now_epoch()).unwrap().is_empty());
    }

    #[test]
    fn priority_scoring_pinning_and_p0_p1_notification_filter() {
        let mut cfg = ConductorConfig::default();
        cfg.channel_boosts.insert("pilot".into(), 50);

        let now = 100_000;
        let s_p0 = compute_decision_score(0, now, false, "incidents", &[], &cfg, now);
        let s_p3_old = compute_decision_score(3, now - 100 * 3600, false, "ideas", &[], &cfg, now);
        let s_p3_pinned = compute_decision_score(3, now, true, "ideas", &[], &cfg, now);
        assert!(s_p0 > s_p3_old, "age cap must prevent P3 from jumping P0");
        assert!(s_p3_pinned > s_p0, "manual pin must top the queue");

        let tmp = tempdir().unwrap();
        let bus = SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();
        let p3 = bus
            .publish(NewPacket {
                topic: "decisions".into(),
                partition_key: "IDEA-1".into(),
                parent_id: None,
                correlation_id: None,
                kind: "decision".into(),
                schema_version: 1,
                priority: 3,
                channel: Some("ideas".into()),
                tags: vec![],
                payload: json!({"title": "Low priority idea"}),
            })
            .unwrap();
        let p1 = bus
            .publish(NewPacket {
                topic: "decisions".into(),
                partition_key: "PR-42".into(),
                parent_id: None,
                correlation_id: None,
                kind: "decision".into(),
                schema_version: 1,
                priority: 1,
                channel: Some("pr-reviews".into()),
                tags: vec![],
                payload: json!({"title": "Review PR #42"}),
            })
            .unwrap();
        bus.pin_decision(&p3.id, true).unwrap();
        let open = bus.open_decisions(None, false, now_epoch()).unwrap();
        assert_eq!(open[0].card_id, p3.id);
        assert!(open[0].pinned);

        // Notification filter selects P0/P1 only, skipping P3 even when pinned, and honours cooldown
        let mut last = BTreeMap::new();
        let n1 = select_notifiable_decisions(&open, &last, &cfg, now);
        assert_eq!(n1.len(), 1);
        assert_eq!(n1[0].card_id, p1.id);

        last.insert("PR-42".into(), (now - 100, 1));
        let n2 = select_notifiable_decisions(&open, &last, &cfg, now);
        assert!(n2.is_empty());
    }

    #[test]
    fn bus_compact_archives_old_closed_packets_and_preserves_open_decisions() {
        let tmp = tempdir().unwrap();
        let bus = SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();

        let old_closed = bus
            .publish(NewPacket {
                topic: "progress".into(),
                partition_key: "OLD-1".into(),
                parent_id: None,
                correlation_id: None,
                kind: "progress".into(),
                schema_version: 1,
                priority: 2,
                channel: None,
                tags: vec![],
                payload: json!({"step": "done"}),
            })
            .unwrap();
        let old_open_dec = bus
            .publish(NewPacket {
                topic: "decisions".into(),
                partition_key: "OLD-2".into(),
                parent_id: None,
                correlation_id: None,
                kind: "decision".into(),
                schema_version: 1,
                priority: 1,
                channel: Some("ships".into()),
                tags: vec![],
                payload: json!({"title": "Still open"}),
            })
            .unwrap();

        // Backdate both packets 45 days
        let old_ts = now_epoch() - 45 * 86400;
        bus.with_conn(|c| {
            c.execute(
                "UPDATE packets SET created_at = ?1 WHERE offset IN (?2, ?3)",
                params![old_ts, old_closed.offset, old_open_dec.offset],
            )?;
            Ok(())
        })
        .unwrap();

        let arch_dir = tmp.path().join("archives");
        let rep = bus.compact(&arch_dir, 30, false, now_epoch()).unwrap();
        assert_eq!(rep.archived_packets, 1);
        let arch_path = PathBuf::from(rep.archive_path.unwrap());
        assert!(arch_path.exists());

        // Verify .jsonl.zst decodes cleanly back to the archived packet
        let mut dec = zstd::stream::read::Decoder::new(fs::File::open(&arch_path).unwrap()).unwrap();
        let mut raw = String::new();
        std::io::Read::read_to_string(&mut dec, &mut raw).unwrap();
        assert!(raw.contains("OLD-1"));

        // Open decision packet must NEVER be deleted by compaction!
        assert_eq!(bus.open_decisions(None, false, now_epoch()).unwrap().len(), 1);
    }

    #[test]
    fn bus_poll_500_packets_under_latency_budget_and_matches_cloud_schema() {
        let tmp = tempdir().unwrap();
        let bus = SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();
        for i in 0..500 {
            bus.publish(NewPacket {
                topic: "progress".into(),
                partition_key: format!("ORG-{}", i % 25),
                parent_id: None,
                correlation_id: None,
                kind: "progress".into(),
                schema_version: 1,
                priority: (i % 4) as i32,
                channel: Some("pilot".into()),
                tags: vec!["bench".into()],
                payload: json!({"idx": i}),
            })
            .unwrap();
        }
        let t0 = std::time::Instant::now();
        let polled = bus.poll("bench-consumer", &["progress".into()], 500).unwrap();
        let elapsed_ms = t0.elapsed().as_millis();
        assert_eq!(polled.len(), 500);
        // Generous 150ms ceiling for loaded CI runners; typically ~2-5ms locally
        assert!(elapsed_ms < 150, "500-packet poll took {}ms", elapsed_ms);

        // Verify PacketRecord JSON matches every required field in eventbus-packet.schema.json
        let schema: Value = serde_json::from_str(include_str!(
            "../eventbus-packet.schema.json"
        ))
        .unwrap();
        let sample = serde_json::to_value(&polled[0]).unwrap();
        for req in schema["required"].as_array().unwrap() {
            let k = req.as_str().unwrap();
            assert!(sample.get(k).is_some(), "missing required schema field '{}'", k);
        }
    }

    #[test]
    fn session_send_args_uses_valid_when_mode() {
        let args = session_send_args("a1e1c861", "decision-answer", "1");
        assert_eq!(args[3], "--when");
        assert!(matches!(args[4], "idle" | "now" | "interrupt"));
        assert_eq!(args[4], "now");
    }
}

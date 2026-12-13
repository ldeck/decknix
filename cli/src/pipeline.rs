//! Agent Conductor Slice 4: Declarative Phased Pipeline DAG Engine.
//!
//! Drives multi-phase software delivery workflows deterministically outside any
//! LLM context window: sequential stages, parallel fan-out, barrier & quorum
//! fan-in joins, cross-mission barriers, bounded retry/fix loops with automatic
//! DecisionCard escalation, zero-token `human_gate` phases, mid-flight `amend`
//! and `abort`, hierarchical sub-conductors (`parent_mission_id`), inline ASCII
//! phase bars, and Mermaid flowchart generation.

use crate::bus::{EventBus, NewPacket, SqliteEventBus};
use anyhow::{anyhow, Context, Result};
use clap::{Args, Subcommand};
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

// ── CLI Definition ──────────────────────────────────────────────────────────

#[derive(Subcommand, Debug, Clone)]
pub enum PipelineAction {
    /// List available pipeline templates (built-in + ~/.config/decknix/pipelines/*.toml)
    Templates {
        #[arg(long)]
        json: bool,
    },
    /// Start a new mission pipeline instance from a template
    Start(StartArgs),
    /// List active (and optionally completed/aborted) pipeline missions
    List(ListArgs),
    /// Show detailed status, phase bar, and artifacts for a mission
    Status(StatusArgs),
    /// Mark a phase completed (optionally attaching JSON artifacts) and advance the DAG
    Advance(AdvanceArgs),
    /// Record a phase failure (triggers bounded retry/fix loop or escalates a DecisionCard)
    Fail(FailArgs),
    /// Amend an active mission mid-flight, rewinding from a specific phase onward
    Amend(AmendArgs),
    /// Abort an active mission cleanly
    Abort(AbortArgs),
    /// Emit Mermaid flowchart source for one mission or the full in-flight portfolio
    Mermaid(MermaidArgs),
}

#[derive(Args, Debug, Clone)]
pub struct StartArgs {
    /// Unique mission ID (e.g. ORG-123, acme/widgets#42)
    pub mission_id: String,

    /// Pipeline template name (e.g. pr-delivery, bot-pr-ship, multi-model-review, multi-repo-rollout)
    #[arg(long, default_value = "pr-delivery")]
    pub template: String,

    /// Optional human-readable mission title
    #[arg(long, default_value = "")]
    pub title: String,

    /// Optional channel for human_gate DecisionCards (default: ships)
    #[arg(long, default_value = "ships")]
    pub channel: String,

    /// Optional parent mission ID (for hierarchical sub-conductors)
    #[arg(long)]
    pub parent: Option<String>,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct ListArgs {
    /// Include completed and aborted pipelines
    #[arg(long)]
    pub all: bool,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct StatusArgs {
    /// Mission ID
    pub mission_id: String,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct AdvanceArgs {
    /// Mission ID
    pub mission_id: String,

    /// Phase ID to mark completed
    #[arg(long)]
    pub phase: String,

    /// Optional JSON artifact object produced by this phase
    #[arg(long, default_value = "{}")]
    pub artifacts: String,

    /// Optional choice label when resolving a `human_gate` phase
    #[arg(long)]
    pub choice: Option<String>,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct FailArgs {
    /// Mission ID
    pub mission_id: String,

    /// Phase ID that failed
    #[arg(long)]
    pub phase: String,

    /// Failure summary / reason
    #[arg(long)]
    pub reason: String,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct AmendArgs {
    /// Mission ID
    pub mission_id: String,

    /// Phase ID to rewind and re-enter (downstream phases reset to pending)
    #[arg(long)]
    pub phase: String,

    /// Amendment instructions attached to the mission thread
    #[arg(long)]
    pub note: String,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct AbortArgs {
    /// Mission ID
    pub mission_id: String,

    /// Reason for aborting
    #[arg(long, default_value = "aborted by operator")]
    pub reason: String,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct MermaidArgs {
    /// Optional mission ID (omit for full in-flight portfolio overview)
    pub mission_id: Option<String>,
}

// ── Template & Runtime Models ───────────────────────────────────────────────

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PhaseSpec {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default = "default_phase_kind")]
    pub kind: String, // "task" | "human_gate"
    #[serde(default = "default_executor")]
    pub executor: String, // "cli:..." | "local-llm:..." | "agent:ephemeral" | "agent:warm-repo" | "human"
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub depends_on: Vec<String>,
    /// Quorum count for fan-in barriers (`None` = require ALL `depends_on`).
    #[serde(default)]
    pub quorum: Option<usize>,
    /// Cross-mission dependency barriers formatted as `"<mission_id>:<phase_id>"`.
    #[serde(default)]
    pub wait_for: Vec<String>,
    /// Optional loop-back target phase ID on failure (bounded by `max_rounds`).
    #[serde(default)]
    pub on_fail_goto: Option<String>,
    #[serde(default = "default_max_rounds")]
    pub max_rounds: u32,
    #[serde(default = "default_priority")]
    pub priority: i32,
    #[serde(default)]
    pub options: Vec<String>,
}

fn default_phase_kind() -> String {
    "task".to_string()
}
fn default_executor() -> String {
    "cli:default".to_string()
}
fn default_max_rounds() -> u32 {
    2
}
fn default_priority() -> i32 {
    1
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PipelineTemplate {
    pub name: String,
    #[serde(default = "default_version")]
    pub version: u32,
    #[serde(default)]
    pub description: String,
    pub phases: Vec<PhaseSpec>,
}

fn default_version() -> u32 {
    1
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PhaseRuntime {
    pub spec: PhaseSpec,
    /// `pending` | `ready` | `running` | `waiting_human` | `done` | `failed` | `aborted`
    pub status: String,
    pub round: u32,
    #[serde(default)]
    pub artifacts: Value,
    #[serde(default)]
    pub decision_card_id: Option<String>,
    #[serde(default)]
    pub note: Option<String>,
    #[serde(default)]
    pub entered_at: Option<i64>,
    #[serde(default)]
    pub completed_at: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PipelineInstance {
    pub mission_id: String,
    pub template: String,
    pub title: String,
    pub channel: String,
    #[serde(default)]
    pub parent_mission_id: Option<String>,
    /// `running` | `waiting_human` | `blocked` | `completed` | `aborted`
    pub state: String,
    pub phases: Vec<PhaseRuntime>,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PipelineSummary {
    pub mission_id: String,
    pub template: String,
    pub title: String,
    pub channel: String,
    #[serde(default)]
    pub parent_mission_id: Option<String>,
    pub state: String,
    pub current_phases: Vec<String>,
    pub done_count: usize,
    pub total_count: usize,
    pub phase_bar: String,
    pub mermaid: String,
    pub updated_at: i64,
}

// ── Built-in Reference Templates ────────────────────────────────────────────

pub fn builtin_templates() -> Vec<PipelineTemplate> {
    vec![
        PipelineTemplate {
            name: "pr-delivery".into(),
            version: 1,
            description: "End-to-end PR delivery: implement -> parallel lint + local-review -> draft PR -> bounded bot loop -> human review -> dev/stg -> human prd gate -> verify".into(),
            phases: vec![
                PhaseSpec {
                    id: "implement".into(),
                    name: "Implement".into(),
                    kind: "task".into(),
                    executor: "agent:warm-repo".into(),
                    role: "builder".into(),
                    depends_on: vec![],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 2,
                    priority: 2,
                    options: vec![],
                },
                PhaseSpec {
                    id: "lint".into(),
                    name: "Lint".into(),
                    kind: "task".into(),
                    executor: "cli:lint".into(),
                    role: "builder".into(),
                    depends_on: vec!["implement".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: Some("implement".into()),
                    max_rounds: 2,
                    priority: 2,
                    options: vec![],
                },
                PhaseSpec {
                    id: "local-review".into(),
                    name: "Local Review".into(),
                    kind: "task".into(),
                    executor: "cli:local-review".into(),
                    role: "verifier".into(),
                    depends_on: vec!["implement".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: Some("implement".into()),
                    max_rounds: 2,
                    priority: 2,
                    options: vec![],
                },
                PhaseSpec {
                    id: "open-draft".into(),
                    name: "Open Draft PR".into(),
                    kind: "task".into(),
                    executor: "cli:gh-pr-create".into(),
                    role: "builder".into(),
                    depends_on: vec!["lint".into(), "local-review".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 2,
                    options: vec![],
                },
                PhaseSpec {
                    id: "bot-settle".into(),
                    name: "Bot Settle".into(),
                    kind: "task".into(),
                    executor: "cli:pr-poll-reviews".into(),
                    role: "shepherd".into(),
                    depends_on: vec!["open-draft".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: Some("bot-fix".into()),
                    max_rounds: 2,
                    priority: 2,
                    options: vec![],
                },
                PhaseSpec {
                    id: "bot-fix".into(),
                    name: "Bot Fix".into(),
                    kind: "task".into(),
                    executor: "agent:ephemeral".into(),
                    role: "shepherd".into(),
                    depends_on: vec![],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 2,
                    priority: 2,
                    options: vec![],
                },
                PhaseSpec {
                    id: "ship-nonprod".into(),
                    name: "Merge & Dev/Stg".into(),
                    kind: "task".into(),
                    executor: "cli:ship-nonprod".into(),
                    role: "shipper".into(),
                    depends_on: vec!["bot-settle".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 2,
                    priority: 1,
                    options: vec![],
                },
                PhaseSpec {
                    id: "prd-gate".into(),
                    name: "Prod Approval".into(),
                    kind: "human_gate".into(),
                    executor: "human".into(),
                    role: "coordinator".into(),
                    depends_on: vec!["ship-nonprod".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 1,
                    options: vec!["promote".into(), "hold".into(), "rollback".into()],
                },
                PhaseSpec {
                    id: "verify-prd".into(),
                    name: "Verify Prod".into(),
                    kind: "task".into(),
                    executor: "agent:ephemeral".into(),
                    role: "verifier".into(),
                    depends_on: vec!["prd-gate".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 1,
                    options: vec![],
                },
            ],
        },
        PipelineTemplate {
            name: "bot-pr-ship".into(),
            version: 1,
            description: "Dependabot / ops bot PR verification, human approve gate, and progressive rollout".into(),
            phases: vec![
                PhaseSpec {
                    id: "triage".into(),
                    name: "Local LLM Triage".into(),
                    kind: "task".into(),
                    executor: "local-llm:bot-pr-review".into(),
                    role: "verifier".into(),
                    depends_on: vec![],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 3,
                    options: vec![],
                },
                PhaseSpec {
                    id: "approve-gate".into(),
                    name: "Approve & Merge Gate".into(),
                    kind: "human_gate".into(),
                    executor: "human".into(),
                    role: "coordinator".into(),
                    depends_on: vec!["triage".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 2,
                    options: vec!["approve-merge".into(), "hold".into(), "close".into()],
                },
                PhaseSpec {
                    id: "deploy-verify".into(),
                    name: "Deploy & Verify".into(),
                    kind: "task".into(),
                    executor: "cli:ship-verify".into(),
                    role: "shipper".into(),
                    depends_on: vec!["approve-gate".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 2,
                    options: vec![],
                },
            ],
        },
        PipelineTemplate {
            name: "multi-model-review".into(),
            version: 1,
            description: "Parallel fan-out across Claude, Gemini & Local LLM with quorum fan-in synthesis and human review gate".into(),
            phases: vec![
                PhaseSpec {
                    id: "fetch-ctx".into(),
                    name: "Fetch PR Context".into(),
                    kind: "task".into(),
                    executor: "cli:pr-review-context".into(),
                    role: "verifier".into(),
                    depends_on: vec![],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 1,
                    options: vec![],
                },
                PhaseSpec {
                    id: "review-claude".into(),
                    name: "Claude Review".into(),
                    kind: "task".into(),
                    executor: "agent:ephemeral".into(),
                    role: "verifier".into(),
                    depends_on: vec!["fetch-ctx".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 1,
                    options: vec![],
                },
                PhaseSpec {
                    id: "review-gemini".into(),
                    name: "Gemini Review".into(),
                    kind: "task".into(),
                    executor: "agent:ephemeral".into(),
                    role: "verifier".into(),
                    depends_on: vec!["fetch-ctx".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 1,
                    options: vec![],
                },
                PhaseSpec {
                    id: "review-local".into(),
                    name: "Local MLX Triage".into(),
                    kind: "task".into(),
                    executor: "local-llm:pr-review".into(),
                    role: "verifier".into(),
                    depends_on: vec!["fetch-ctx".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 1,
                    options: vec![],
                },
                PhaseSpec {
                    id: "synthesise".into(),
                    name: "Synthesise Plan".into(),
                    kind: "task".into(),
                    executor: "agent:ephemeral".into(),
                    role: "coordinator".into(),
                    depends_on: vec!["review-claude".into(), "review-gemini".into(), "review-local".into()],
                    quorum: Some(2),
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 1,
                    options: vec![],
                },
                PhaseSpec {
                    id: "submit-gate".into(),
                    name: "Submit Review Gate".into(),
                    kind: "human_gate".into(),
                    executor: "human".into(),
                    role: "coordinator".into(),
                    depends_on: vec!["synthesise".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 1,
                    options: vec!["approve".into(), "comment".into(), "request-changes".into()],
                },
            ],
        },
        PipelineTemplate {
            name: "multi-repo-rollout".into(),
            version: 1,
            description: "Parent sub-conductor coordinating prerequisite contracts, service rollout, and final verification".into(),
            phases: vec![
                PhaseSpec {
                    id: "align".into(),
                    name: "Align & Invariants".into(),
                    kind: "human_gate".into(),
                    executor: "human".into(),
                    role: "coordinator".into(),
                    depends_on: vec![],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 2,
                    options: vec!["approved".into(), "revise".into()],
                },
                PhaseSpec {
                    id: "contracts".into(),
                    name: "Contracts / Infra PR".into(),
                    kind: "task".into(),
                    executor: "agent:warm-repo".into(),
                    role: "builder".into(),
                    depends_on: vec!["align".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 2,
                    priority: 2,
                    options: vec![],
                },
                PhaseSpec {
                    id: "services".into(),
                    name: "Service PRs".into(),
                    kind: "task".into(),
                    executor: "agent:warm-repo".into(),
                    role: "builder".into(),
                    depends_on: vec!["contracts".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 2,
                    priority: 2,
                    options: vec![],
                },
                PhaseSpec {
                    id: "rollout-gate".into(),
                    name: "Prod Rollout Gate".into(),
                    kind: "human_gate".into(),
                    executor: "human".into(),
                    role: "coordinator".into(),
                    depends_on: vec!["services".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 1,
                    options: vec!["promote-all".into(), "hold".into()],
                },
                PhaseSpec {
                    id: "verify-e2e".into(),
                    name: "Verify End-to-End".into(),
                    kind: "task".into(),
                    executor: "agent:ephemeral".into(),
                    role: "verifier".into(),
                    depends_on: vec!["rollout-gate".into()],
                    quorum: None,
                    wait_for: vec![],
                    on_fail_goto: None,
                    max_rounds: 1,
                    priority: 1,
                    options: vec![],
                },
            ],
        },
    ]
}

pub fn load_all_templates(config_dir: &Path) -> Vec<PipelineTemplate> {
    let mut by_name: BTreeMap<String, PipelineTemplate> = BTreeMap::new();
    for t in builtin_templates() {
        by_name.insert(t.name.clone(), t);
    }
    for dir in [PathBuf::from("/etc/decknix/pipelines"), config_dir.join("pipelines")] {
        if let Ok(entries) = fs::read_dir(&dir) {
            for e in entries.flatten() {
                let p = e.path();
                let ext = p.extension().and_then(|x| x.to_str()).unwrap_or("");
                if ext != "toml" && ext != "json" {
                    continue;
                }
                if let Ok(raw) = fs::read_to_string(&p) {
                    let parsed = if ext == "toml" {
                        toml::from_str::<PipelineTemplate>(&raw).ok()
                    } else {
                        serde_json::from_str::<PipelineTemplate>(&raw).ok()
                    };
                    if let Some(tpl) = parsed {
                        by_name.insert(tpl.name.clone(), tpl);
                    }
                }
            }
        }
    }
    by_name.into_values().collect()
}

pub fn find_template(config_dir: &Path, name: &str) -> Result<PipelineTemplate> {
    load_all_templates(config_dir)
        .into_iter()
        .find(|t| t.name == name)
        .ok_or_else(|| anyhow!("unknown pipeline template '{}'", name))
}

// ── Persistence & State Machine ─────────────────────────────────────────────

fn now_epoch() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub fn save_instance(bus: &SqliteEventBus, inst: &PipelineInstance) -> Result<()> {
    let current: Vec<String> = inst
        .phases
        .iter()
        .filter(|p| matches!(p.status.as_str(), "ready" | "running" | "waiting_human"))
        .map(|p| p.spec.id.clone())
        .collect();
    let dag_json = serde_json::to_string(inst)?;
    let cur_json = serde_json::to_string(&current)?;
    bus.with_conn(|conn| {
        conn.execute(
            "INSERT INTO pipelines (mission_id, template, state, dag_json, current_phases_json, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(mission_id) DO UPDATE SET
               template = excluded.template,
               state = excluded.state,
               dag_json = excluded.dag_json,
               current_phases_json = excluded.current_phases_json,
               updated_at = excluded.updated_at",
            params![
                inst.mission_id,
                inst.template,
                inst.state,
                dag_json,
                cur_json,
                inst.updated_at
            ],
        )?;
        Ok(())
    })
}

pub fn load_instance(bus: &SqliteEventBus, mission_id: &str) -> Result<Option<PipelineInstance>> {
    bus.with_conn(|conn| {
        let raw: Option<String> = conn
            .query_row(
                "SELECT dag_json FROM pipelines WHERE mission_id = ?1",
                params![mission_id],
                |r| r.get(0),
            )
            .optional()?;
        match raw {
            Some(s) => Ok(Some(serde_json::from_str(&s)?)),
            None => Ok(None),
        }
    })
}

pub fn list_instances(bus: &SqliteEventBus, include_finished: bool) -> Result<Vec<PipelineInstance>> {
    bus.with_conn(|conn| {
        let mut stmt = conn.prepare(
            "SELECT dag_json FROM pipelines ORDER BY updated_at DESC",
        )?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
        let mut out = Vec::new();
        for r in rows {
            if let Ok(inst) = serde_json::from_str::<PipelineInstance>(&r?) {
                if include_finished
                    || !matches!(inst.state.as_str(), "completed" | "aborted")
                {
                    out.push(inst);
                }
            }
        }
        Ok(out)
    })
}

fn cross_mission_barrier_met(bus: &SqliteEventBus, barrier: &str) -> bool {
    let Some((other_mission, other_phase)) = barrier.split_once(':') else {
        return true;
    };
    let Ok(Some(other)) = load_instance(bus, other_mission) else {
        return false;
    };
    other
        .phases
        .iter()
        .any(|p| p.spec.id == other_phase && p.status == "done")
}

/// Evaluate DAG dependencies and promote any satisfied `pending` phases to
/// `ready` (or `waiting_human` with an automatic `DecisionCard` for `human_gate`).
pub fn evaluate_dag(bus: &SqliteEventBus, inst: &mut PipelineInstance, now: i64) -> Result<()> {
    if inst.state == "aborted" {
        return Ok(());
    }

    // Phases that are strictly loop-back targets (`on_fail_goto` with empty
    // `depends_on`, like `bot-fix`) do not auto-start at mission start.
    let loop_only: HashSet<String> = inst
        .phases
        .iter()
        .filter_map(|p| p.spec.on_fail_goto.clone())
        .filter(|target| {
            inst.phases
                .iter()
                .find(|p| &p.spec.id == target)
                .map(|p| p.spec.depends_on.is_empty())
                .unwrap_or(false)
        })
        .collect();

    let status_map: HashMap<String, String> = inst
        .phases
        .iter()
        .map(|p| (p.spec.id.clone(), p.status.clone()))
        .collect();

    let mut newly_ready: Vec<usize> = Vec::new();
    for (idx, ph) in inst.phases.iter().enumerate() {
        if ph.status != "pending" {
            continue;
        }
        if loop_only.contains(&ph.spec.id) {
            continue;
        }
        let deps = &ph.spec.depends_on;
        let deps_ok = if deps.is_empty() {
            true
        } else {
            let done_deps = deps
                .iter()
                .filter(|d| status_map.get(*d).map(|s| s == "done").unwrap_or(false))
                .count();
            let required = ph.spec.quorum.unwrap_or(deps.len());
            done_deps >= required
        };
        let barriers_ok = ph
            .spec
            .wait_for
            .iter()
            .all(|b| cross_mission_barrier_met(bus, b));
        if deps_ok && barriers_ok {
            newly_ready.push(idx);
        }
    }

    for idx in newly_ready {
        let is_gate = inst.phases[idx].spec.kind == "human_gate";
        let phase_id = inst.phases[idx].spec.id.clone();
        let phase_name = if inst.phases[idx].spec.name.is_empty() {
            phase_id.clone()
        } else {
            inst.phases[idx].spec.name.clone()
        };
        let prio = inst.phases[idx].spec.priority;
        let opts: Vec<Value> = if inst.phases[idx].spec.options.is_empty() {
            vec![
                json!({"key": "approve", "label": "Approve & continue", "recommended": true, "destructive": false}),
                json!({"key": "hold", "label": "Hold phase", "recommended": false, "destructive": false}),
            ]
        } else {
            inst.phases[idx]
                .spec
                .options
                .iter()
                .enumerate()
                .map(|(i, k)| {
                    json!({
                        "key": k,
                        "label": format!("Choose '{}'", k),
                        "recommended": i == 0,
                        "destructive": k.contains("promote") || k.contains("rollback") || k.contains("close")
                    })
                })
                .collect()
        };

        inst.phases[idx].entered_at = Some(now);
        if is_gate {
            inst.phases[idx].status = "waiting_human".into();
            let cid = format!(
                "pipeline-gate:{}:{}:r{}",
                inst.mission_id, phase_id, inst.phases[idx].round
            );
            let card = bus.publish(NewPacket {
                topic: "decisions".into(),
                partition_key: inst.mission_id.clone(),
                parent_id: None,
                correlation_id: Some(cid),
                kind: "decision".into(),
                schema_version: 1,
                priority: prio,
                channel: Some(inst.channel.clone()),
                tags: vec!["pipeline-gate".into(), inst.template.clone(), phase_id.clone()],
                payload: json!({
                    "title": format!("{}: {}", inst.mission_id, phase_name),
                    "context": format!("Pipeline `{}` ({}) parked at human gate `{}` (0 tokens consumed while waiting).",
                                       inst.template, inst.title, phase_name),
                    "mission_id": inst.mission_id,
                    "phase_id": phase_id,
                    "options": opts,
                }),
            })?;
            inst.phases[idx].decision_card_id = Some(card.id);
            let _ = bus.publish(NewPacket {
                topic: "pipelines.events".into(),
                partition_key: inst.mission_id.clone(),
                parent_id: None,
                correlation_id: None,
                kind: "progress".into(),
                schema_version: 1,
                priority: prio,
                channel: Some(inst.channel.clone()),
                tags: vec!["phase.waiting_human".into()],
                payload: json!({"event": "phase.waiting_human", "phase": phase_id}),
            });
        } else {
            inst.phases[idx].status = "ready".into();
            let _ = bus.publish(NewPacket {
                topic: "pipelines.events".into(),
                partition_key: inst.mission_id.clone(),
                parent_id: None,
                correlation_id: None,
                kind: "progress".into(),
                schema_version: 1,
                priority: prio,
                channel: Some(inst.channel.clone()),
                tags: vec!["phase.entered".into()],
                payload: json!({
                    "event": "phase.entered",
                    "phase": phase_id,
                    "executor": inst.phases[idx].spec.executor,
                    "role": inst.phases[idx].spec.role,
                }),
            });
        }
    }

    // Recompute mission-level state (ignoring dormant loop-only helper phases)
    let required_phases: Vec<&PhaseRuntime> = inst
        .phases
        .iter()
        .filter(|p| !(loop_only.contains(&p.spec.id) && p.status == "pending"))
        .collect();
    if required_phases.iter().all(|p| p.status == "done") {
        inst.state = "completed".into();
        let _ = bus.publish(NewPacket {
            topic: "pipelines.events".into(),
            partition_key: inst.mission_id.clone(),
            parent_id: None,
            correlation_id: Some(format!("pipeline-complete:{}", inst.mission_id)),
            kind: "progress".into(),
            schema_version: 1,
            priority: 2,
            channel: Some(inst.channel.clone()),
            tags: vec!["pipeline.completed".into()],
            payload: json!({"event": "pipeline.completed", "mission_id": inst.mission_id}),
        });
    } else if required_phases.iter().any(|p| p.status == "failed") {
        inst.state = "blocked".into();
    } else if required_phases.iter().any(|p| p.status == "waiting_human") {
        inst.state = "waiting_human".into();
    } else {
        inst.state = "running".into();
    }
    inst.updated_at = now;
    save_instance(bus, inst)?;
    Ok(())
}

pub fn start_pipeline(
    bus: &SqliteEventBus,
    template: PipelineTemplate,
    mission_id: &str,
    title: &str,
    channel: &str,
    parent_mission_id: Option<String>,
    now: i64,
) -> Result<PipelineInstance> {
    let phases = template
        .phases
        .into_iter()
        .map(|spec| PhaseRuntime {
            spec,
            status: "pending".into(),
            round: 0,
            artifacts: json!({}),
            decision_card_id: None,
            note: None,
            entered_at: None,
            completed_at: None,
        })
        .collect();
    let mut inst = PipelineInstance {
        mission_id: mission_id.to_string(),
        template: template.name.clone(),
        title: if title.is_empty() {
            mission_id.to_string()
        } else {
            title.to_string()
        },
        channel: channel.to_string(),
        parent_mission_id,
        state: "running".into(),
        phases,
        created_at: now,
        updated_at: now,
    };
    let _ = bus.publish(NewPacket {
        topic: "pipelines.events".into(),
        partition_key: inst.mission_id.clone(),
        parent_id: inst.parent_mission_id.clone(),
        correlation_id: Some(format!("pipeline-start:{}", inst.mission_id)),
        kind: "progress".into(),
        schema_version: 1,
        priority: 2,
        channel: Some(inst.channel.clone()),
        tags: vec!["pipeline.started".into(), inst.template.clone()],
        payload: json!({"event": "pipeline.started", "template": inst.template, "title": inst.title}),
    });
    evaluate_dag(bus, &mut inst, now)?;
    Ok(inst)
}

pub fn advance_phase(
    bus: &SqliteEventBus,
    mission_id: &str,
    phase_id: &str,
    artifacts: Value,
    choice: Option<&str>,
    now: i64,
) -> Result<PipelineInstance> {
    let mut inst = load_instance(bus, mission_id)?
        .ok_or_else(|| anyhow!("pipeline '{}' not found", mission_id))?;
    let Some(ph) = inst.phases.iter_mut().find(|p| p.spec.id == phase_id) else {
        anyhow::bail!("phase '{}' not found in pipeline '{}'", phase_id, mission_id);
    };
    ph.status = "done".into();
    ph.artifacts = artifacts.clone();
    ph.completed_at = Some(now);
    if let Some(c) = choice {
        ph.note = Some(format!("choice={}", c));
        if let Some(ref cid) = ph.decision_card_id {
            let _ = bus.answer_decision(cid, c, None, Some("resolved via pipeline advance"));
        }
    }
    let _ = bus.publish(NewPacket {
        topic: "pipelines.events".into(),
        partition_key: inst.mission_id.clone(),
        parent_id: None,
        correlation_id: None,
        kind: "progress".into(),
        schema_version: 1,
        priority: 2,
        channel: Some(inst.channel.clone()),
        tags: vec!["phase.completed".into(), phase_id.to_string()],
        payload: json!({"event": "phase.completed", "phase": phase_id, "artifacts": artifacts}),
    });
    evaluate_dag(bus, &mut inst, now)?;
    Ok(inst)
}

pub fn fail_phase(
    bus: &SqliteEventBus,
    mission_id: &str,
    phase_id: &str,
    reason: &str,
    now: i64,
) -> Result<PipelineInstance> {
    let mut inst = load_instance(bus, mission_id)?
        .ok_or_else(|| anyhow!("pipeline '{}' not found", mission_id))?;
    let Some(idx) = inst.phases.iter().position(|p| p.spec.id == phase_id) else {
        anyhow::bail!("phase '{}' not found in pipeline '{}'", phase_id, mission_id);
    };
    let goto = inst.phases[idx].spec.on_fail_goto.clone();
    let max_rounds = inst.phases[idx].spec.max_rounds;
    let next_round = inst.phases[idx].round + 1;

    if let Some(target_id) = goto {
        if next_round <= max_rounds {
            inst.phases[idx].round = next_round;
            inst.phases[idx].status = "pending".into();
            inst.phases[idx].note = Some(format!("retry {}/{}: {}", next_round, max_rounds, reason));
            if let Some(t) = inst.phases.iter_mut().find(|p| p.spec.id == target_id) {
                t.status = "ready".into();
                t.round += 1;
                t.entered_at = Some(now);
                t.note = Some(format!("triggered by {} failure: {}", phase_id, reason));
            }
            let _ = bus.publish(NewPacket {
                topic: "pipelines.events".into(),
                partition_key: inst.mission_id.clone(),
                parent_id: None,
                correlation_id: None,
                kind: "progress".into(),
                schema_version: 1,
                priority: 2,
                channel: Some(inst.channel.clone()),
                tags: vec!["phase.retried".into()],
                payload: json!({"event": "phase.retried", "phase": phase_id, "goto": target_id, "round": next_round, "reason": reason}),
            });
            inst.state = "running".into();
            inst.updated_at = now;
            save_instance(bus, &inst)?;
            return Ok(inst);
        }
    }

    // Loop exhausted or no retry edge -> escalate to human DecisionCard!
    inst.phases[idx].round = next_round;
    inst.phases[idx].status = "waiting_human".into();
    inst.phases[idx].note = Some(format!("escalated: {}", reason));
    let cid = format!("pipeline-escalate:{}:{}:r{}", inst.mission_id, phase_id, next_round);
    let card = bus.publish(NewPacket {
        topic: "decisions".into(),
        partition_key: inst.mission_id.clone(),
        parent_id: None,
        correlation_id: Some(cid),
        kind: "decision".into(),
        schema_version: 1,
        priority: 1,
        channel: Some(inst.channel.clone()),
        tags: vec!["pipeline-escalated".into(), phase_id.to_string()],
        payload: json!({
            "title": format!("Pipeline escalated: {} ({})", inst.mission_id, phase_id),
            "context": format!("Phase `{}` exhausted max_rounds ({}): {}", phase_id, max_rounds, reason),
            "mission_id": inst.mission_id,
            "phase_id": phase_id,
            "options": [
                {"key": "retry", "label": "Amend & retry phase", "recommended": true, "destructive": false},
                {"key": "skip", "label": "Mark phase done & continue", "recommended": false, "destructive": false},
                {"key": "abort", "label": "Abort mission", "recommended": false, "destructive": true}
            ]
        }),
    })?;
    inst.phases[idx].decision_card_id = Some(card.id);
    inst.state = "waiting_human".into();
    inst.updated_at = now;
    save_instance(bus, &inst)?;
    Ok(inst)
}

pub fn amend_pipeline(
    bus: &SqliteEventBus,
    mission_id: &str,
    from_phase: &str,
    note: &str,
    now: i64,
) -> Result<PipelineInstance> {
    let mut inst = load_instance(bus, mission_id)?
        .ok_or_else(|| anyhow!("pipeline '{}' not found", mission_id))?;
    if !inst.phases.iter().any(|p| p.spec.id == from_phase) {
        anyhow::bail!("phase '{}' not found in pipeline '{}'", from_phase, mission_id);
    }

    // BFS transitive downstream phases from `from_phase`
    let mut to_reset: HashSet<String> = HashSet::new();
    let mut queue: VecDeque<String> = VecDeque::new();
    to_reset.insert(from_phase.to_string());
    queue.push_back(from_phase.to_string());
    while let Some(cur) = queue.pop_front() {
        for ph in &inst.phases {
            if ph.spec.depends_on.contains(&cur) && !to_reset.contains(&ph.spec.id) {
                to_reset.insert(ph.spec.id.clone());
                queue.push_back(ph.spec.id.clone());
            }
        }
    }

    for ph in &mut inst.phases {
        if to_reset.contains(&ph.spec.id) {
            ph.status = "pending".into();
            ph.completed_at = None;
            ph.decision_card_id = None;
            if ph.spec.id == from_phase {
                ph.round += 1;
                ph.note = Some(format!("amended: {}", note));
            }
        }
    }
    inst.state = "running".into();
    let _ = bus.publish(NewPacket {
        topic: "pipelines.events".into(),
        partition_key: inst.mission_id.clone(),
        parent_id: None,
        correlation_id: None,
        kind: "directive".into(),
        schema_version: 1,
        priority: 1,
        channel: Some(inst.channel.clone()),
        tags: vec!["pipeline.amended".into(), from_phase.to_string()],
        payload: json!({"event": "pipeline.amended", "phase": from_phase, "note": note, "reset_phases": to_reset.into_iter().collect::<Vec<_>>()}),
    });
    evaluate_dag(bus, &mut inst, now)?;
    Ok(inst)
}

pub fn abort_pipeline(
    bus: &SqliteEventBus,
    mission_id: &str,
    reason: &str,
    now: i64,
) -> Result<PipelineInstance> {
    let mut inst = load_instance(bus, mission_id)?
        .ok_or_else(|| anyhow!("pipeline '{}' not found", mission_id))?;
    for ph in &mut inst.phases {
        if ph.status != "done" {
            ph.status = "aborted".into();
        }
    }
    inst.state = "aborted".into();
    inst.updated_at = now;
    save_instance(bus, &inst)?;
    let _ = bus.publish(NewPacket {
        topic: "pipelines.events".into(),
        partition_key: inst.mission_id.clone(),
        parent_id: None,
        correlation_id: Some(format!("pipeline-abort:{}:{}", inst.mission_id, now)),
        kind: "directive".into(),
        schema_version: 1,
        priority: 1,
        channel: Some(inst.channel.clone()),
        tags: vec!["pipeline.aborted".into()],
        payload: json!({"event": "pipeline.aborted", "reason": reason}),
    });
    Ok(inst)
}

// ── Visual Phase Bar & Mermaid Flowchart Generators ─────────────────────────

pub fn format_phase_bar(inst: &PipelineInstance) -> String {
    inst.phases
        .iter()
        .filter(|p| !(p.spec.depends_on.is_empty() && p.status == "pending" && p.round == 0 && p.spec.id.contains("fix")))
        .map(|p| {
            let glyph = match p.status.as_str() {
                "done" => "✓",
                "ready" | "running" => "◐",
                "waiting_human" => "⚑",
                "failed" | "aborted" => "✗",
                _ => "○",
            };
            if p.round > 0 {
                format!("{} {} (r{})", glyph, p.spec.id, p.round)
            } else {
                format!("{} {}", glyph, p.spec.id)
            }
        })
        .collect::<Vec<_>>()
        .join(" → ")
}

fn mermaid_safe_id(raw: &str) -> String {
    let mut out = String::from("n_");
    for c in raw.chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c);
        } else {
            out.push('_');
        }
    }
    out
}

fn mermaid_escape(s: &str) -> String {
    s.replace('"', "'").replace(['\n', '\r'], " ")
}

fn mermaid_class_defs() -> &'static str {
    "  classDef done fill:#dcfce7,stroke:#16a34a,color:#14532d;\n\
     classDef active fill:#dbeafe,stroke:#2563eb,color:#1e3a8a;\n\
     classDef waiting fill:#fef3c7,stroke:#d97706,color:#78350f,stroke-width:2px;\n\
     classDef blocked fill:#fee2e2,stroke:#dc2626,color:#7f1d1d,stroke-width:2px;\n\
     classDef pending fill:#f3f4f6,stroke:#9ca3af,color:#374151;\n"
}

/// Generate a Mermaid `flowchart LR` for a single mission's Phase DAG.
pub fn pipeline_to_mermaid(inst: &PipelineInstance) -> String {
    let mut out = String::from("flowchart LR\n");
    out.push_str(mermaid_class_defs());
    for ph in &inst.phases {
        let nid = mermaid_safe_id(&ph.spec.id);
        let label = if ph.spec.name.is_empty() {
            ph.spec.id.clone()
        } else {
            ph.spec.name.clone()
        };
        let suffix = if ph.round > 0 {
            format!(" (r{})", ph.round)
        } else {
            String::new()
        };
        let shape = if ph.spec.kind == "human_gate" {
            format!("  {}{{\"{}{}\"}}\n", nid, mermaid_escape(&label), suffix)
        } else {
            format!("  {}[\"{}{}\"]\n", nid, mermaid_escape(&label), suffix)
        };
        out.push_str(&shape);
        let cls = match ph.status.as_str() {
            "done" => "done",
            "ready" | "running" => "active",
            "waiting_human" => "waiting",
            "failed" | "aborted" => "blocked",
            _ => "pending",
        };
        out.push_str(&format!("  class {} {};\n", nid, cls));
    }
    for ph in &inst.phases {
        let dst = mermaid_safe_id(&ph.spec.id);
        for dep in &ph.spec.depends_on {
            let src = mermaid_safe_id(dep);
            if let Some(q) = ph.spec.quorum {
                out.push_str(&format!("  {} -->|quorum {}| {}\n", src, q, dst));
            } else {
                out.push_str(&format!("  {} --> {}\n", src, dst));
            }
        }
        if let Some(ref goto) = ph.spec.on_fail_goto {
            let target = mermaid_safe_id(goto);
            out.push_str(&format!(
                "  {} -.->|retry ≤{}| {}\n",
                dst, ph.spec.max_rounds, target
            ));
        }
        for b in &ph.spec.wait_for {
            let b_id = mermaid_safe_id(b);
            out.push_str(&format!(
                "  {}([\"{}\"]) -.->|barrier| {}\n",
                b_id,
                mermaid_escape(b),
                dst
            ));
        }
    }
    out
}

/// Generate a portfolio-wide Mermaid `flowchart LR` combining all active
/// Conductor `PipelineInstance`s plus active items from `pipeline.json`.
pub fn portfolio_to_mermaid(instances: &[PipelineInstance], router_pipeline_json: Option<&Value>) -> String {
    let mut out = String::from("flowchart LR\n");
    out.push_str(mermaid_class_defs());

    let mut stage_buckets: BTreeMap<&str, Vec<(String, String, &str)>> = BTreeMap::new();
    let mut dep_edges: Vec<(String, String)> = Vec::new();
    let mut seen_ids: BTreeSet<String> = BTreeSet::new();

    for inst in instances {
        if inst.state == "aborted" {
            continue;
        }
        let nid = mermaid_safe_id(&inst.mission_id);
        seen_ids.insert(inst.mission_id.clone());
        let done_n = inst.phases.iter().filter(|p| p.status == "done").count();
        let cur: Vec<&str> = inst
            .phases
            .iter()
            .filter(|p| matches!(p.status.as_str(), "ready" | "running" | "waiting_human"))
            .map(|p| p.spec.id.as_str())
            .collect();
        let lbl = format!(
            "{} [{}/{}]{}",
            mermaid_escape(&inst.mission_id),
            done_n,
            inst.phases.len(),
            if cur.is_empty() {
                String::new()
            } else {
                format!(" · {}", cur.join("+"))
            }
        );
        let (bucket, cls) = match inst.state.as_str() {
            "completed" => ("Shipped", "done"),
            "waiting_human" => ("Human Gate", "waiting"),
            "blocked" => ("Blocked", "blocked"),
            _ => ("In Flight", "active"),
        };
        stage_buckets
            .entry(bucket)
            .or_default()
            .push((nid.clone(), lbl, cls));
        if let Some(ref parent) = inst.parent_mission_id {
            dep_edges.push((mermaid_safe_id(parent), nid));
        }
    }

    if let Some(rj) = router_pipeline_json {
        if let Some(items) = rj.get("items").and_then(Value::as_array) {
            for it in items.iter().take(16) {
                let stage = it.get("stage").and_then(Value::as_str).unwrap_or("detected");
                let repo = it.get("repo").and_then(Value::as_str).unwrap_or("");
                let short_repo = repo.rsplit('/').next().unwrap_or(repo);
                let num = it.get("number").and_then(Value::as_u64);
                let key = it.get("key").and_then(Value::as_str).unwrap_or("");
                let subj = match num {
                    Some(n) => format!("{}#{}", short_repo, n),
                    None => key.to_string(),
                };
                if subj.is_empty() || seen_ids.contains(&subj) {
                    continue;
                }
                seen_ids.insert(subj.clone());
                let nid = mermaid_safe_id(&format!("r_{}", subj));
                let lbl = if key.is_empty() {
                    mermaid_escape(&subj)
                } else {
                    mermaid_escape(&format!("{} ({})", key, subj))
                };
                let (bucket, cls) = match stage {
                    "done" => ("Shipped", "done"),
                    "waiting-human" => ("Human Gate", "waiting"),
                    "blocked" => ("Blocked", "blocked"),
                    "shipping" => ("Shipping", "active"),
                    _ => ("In Flight", "active"),
                };
                stage_buckets
                    .entry(bucket)
                    .or_default()
                    .push((nid, lbl, cls));
            }
        }
    }

    let order = ["In Flight", "Shipping", "Human Gate", "Blocked", "Shipped"];
    let mut prev_anchor: Option<String> = None;
    for stage_name in order {
        let Some(nodes) = stage_buckets.get(stage_name) else {
            continue;
        };
        if nodes.is_empty() {
            continue;
        }
        let sg_id = mermaid_safe_id(stage_name);
        out.push_str(&format!("  subgraph {}[\"{}\"]\n", sg_id, stage_name));
        for (nid, lbl, cls) in nodes {
            out.push_str(&format!("    {}[\"{}\"]\n", nid, lbl));
            out.push_str(&format!("    class {} {};\n", nid, cls));
        }
        out.push_str("  end\n");
        if let Some(ref prev) = prev_anchor {
            if stage_name != "Blocked" {
                out.push_str(&format!("  {} --> {}\n", prev, sg_id));
            }
        }
        if stage_name != "Blocked" {
            prev_anchor = Some(sg_id);
        }
    }
    for (p, c) in dep_edges {
        out.push_str(&format!("  {} -.->|sub-mission| {}\n", p, c));
    }
    if stage_buckets.is_empty() {
        out.push_str("  idle[\"No active pipelines in flight\"]\n  class idle pending;\n");
    }
    out
}

pub fn summarize_instance(inst: &PipelineInstance) -> PipelineSummary {
    let current_phases: Vec<String> = inst
        .phases
        .iter()
        .filter(|p| matches!(p.status.as_str(), "ready" | "running" | "waiting_human"))
        .map(|p| p.spec.id.clone())
        .collect();
    let done_count = inst.phases.iter().filter(|p| p.status == "done").count();
    PipelineSummary {
        mission_id: inst.mission_id.clone(),
        template: inst.template.clone(),
        title: inst.title.clone(),
        channel: inst.channel.clone(),
        parent_mission_id: inst.parent_mission_id.clone(),
        state: inst.state.clone(),
        current_phases,
        done_count,
        total_count: inst.phases.len(),
        phase_bar: format_phase_bar(inst),
        mermaid: pipeline_to_mermaid(inst),
        updated_at: inst.updated_at,
    }
}

// ── CLI Runner ──────────────────────────────────────────────────────────────

pub fn run(action: PipelineAction) -> Result<i32> {
    let home = dirs::home_dir().unwrap_or_else(|| PathBuf::from("."));
    let config_dir = home.join(".config/decknix");
    let (db_path, hub_dir) = crate::bus::default_bus_paths();
    let bus = SqliteEventBus::open(&db_path)?;
    let now = now_epoch();

    match action {
        PipelineAction::Templates { json } => {
            let tpls = load_all_templates(&config_dir);
            if json {
                println!("{}", serde_json::to_string_pretty(&tpls)?);
            } else {
                for t in &tpls {
                    println!("  {:<20} ({} phases)  {}", t.name, t.phases.len(), t.description);
                }
            }
            Ok(0)
        }
        PipelineAction::Start(args) => {
            let tpl = find_template(&config_dir, &args.template)?;
            let inst = start_pipeline(
                &bus,
                tpl,
                &args.mission_id,
                &args.title,
                &args.channel,
                args.parent,
                now,
            )?;
            let _ = bus.export_summary(&hub_dir, now);
            if args.json {
                println!("{}", serde_json::to_string_pretty(&inst)?);
            } else {
                println!(
                    "Started pipeline {} (template={}, state={})\n  {}",
                    inst.mission_id,
                    inst.template,
                    inst.state,
                    format_phase_bar(&inst)
                );
            }
            Ok(0)
        }
        PipelineAction::List(args) => {
            let items = list_instances(&bus, args.all)?;
            if args.json {
                let sums: Vec<PipelineSummary> = items.iter().map(summarize_instance).collect();
                println!("{}", serde_json::to_string_pretty(&sums)?);
            } else if items.is_empty() {
                println!("No pipelines found (start one with: decknix pipeline start <mission_id>).");
            } else {
                for inst in &items {
                    println!(
                        "  {:<20} [{:<13}]  {}",
                        inst.mission_id,
                        inst.state,
                        format_phase_bar(inst)
                    );
                }
            }
            Ok(0)
        }
        PipelineAction::Status(args) => {
            let inst = load_instance(&bus, &args.mission_id)?
                .ok_or_else(|| anyhow!("pipeline '{}' not found", args.mission_id))?;
            if args.json {
                println!("{}", serde_json::to_string_pretty(&summarize_instance(&inst))?);
            } else {
                println!("{} ({}) [{}]", inst.mission_id, inst.template, inst.state);
                println!("  {}", format_phase_bar(&inst));
                for ph in &inst.phases {
                    println!(
                        "  - {:<16} {:<14} exec={:<18} r={}{}",
                        ph.spec.id,
                        ph.status,
                        ph.spec.executor,
                        ph.round,
                        ph.note
                            .as_deref()
                            .map(|n| format!("  ({})", n))
                            .unwrap_or_default()
                    );
                }
            }
            Ok(0)
        }
        PipelineAction::Advance(args) => {
            let artifacts: Value = serde_json::from_str(&args.artifacts)
                .with_context(|| format!("invalid JSON artifacts: {}", args.artifacts))?;
            let inst = advance_phase(
                &bus,
                &args.mission_id,
                &args.phase,
                artifacts,
                args.choice.as_deref(),
                now,
            )?;
            let _ = bus.export_summary(&hub_dir, now);
            if args.json {
                println!("{}", serde_json::to_string_pretty(&inst)?);
            } else {
                println!(
                    "Advanced {}:{} -> [{}]\n  {}",
                    inst.mission_id,
                    args.phase,
                    inst.state,
                    format_phase_bar(&inst)
                );
            }
            Ok(0)
        }
        PipelineAction::Fail(args) => {
            let inst = fail_phase(&bus, &args.mission_id, &args.phase, &args.reason, now)?;
            let _ = bus.export_summary(&hub_dir, now);
            if args.json {
                println!("{}", serde_json::to_string_pretty(&inst)?);
            } else {
                println!(
                    "Recorded failure on {}:{} -> [{}]\n  {}",
                    inst.mission_id,
                    args.phase,
                    inst.state,
                    format_phase_bar(&inst)
                );
            }
            Ok(0)
        }
        PipelineAction::Amend(args) => {
            let inst = amend_pipeline(&bus, &args.mission_id, &args.phase, &args.note, now)?;
            let _ = bus.export_summary(&hub_dir, now);
            if args.json {
                println!("{}", serde_json::to_string_pretty(&inst)?);
            } else {
                println!(
                    "Amended {} from phase `{}` -> [{}]\n  {}",
                    inst.mission_id,
                    args.phase,
                    inst.state,
                    format_phase_bar(&inst)
                );
            }
            Ok(0)
        }
        PipelineAction::Abort(args) => {
            let inst = abort_pipeline(&bus, &args.mission_id, &args.reason, now)?;
            let _ = bus.export_summary(&hub_dir, now);
            if args.json {
                println!("{}", serde_json::to_string_pretty(&inst)?);
            } else {
                println!("Aborted pipeline {} ({}).", inst.mission_id, args.reason);
            }
            Ok(0)
        }
        PipelineAction::Mermaid(args) => {
            if let Some(ref mid) = args.mission_id {
                let inst = load_instance(&bus, mid)?
                    .ok_or_else(|| anyhow!("pipeline '{}' not found", mid))?;
                println!("{}", pipeline_to_mermaid(&inst));
            } else {
                let items = list_instances(&bus, false)?;
                let router_json: Option<Value> = fs::read_to_string(hub_dir.join("pipeline.json"))
                    .ok()
                    .and_then(|s| serde_json::from_str(&s).ok());
                println!("{}", portfolio_to_mermaid(&items, router_json.as_ref()));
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
    fn fan_out_quorum_fan_in_human_gate_and_mermaid() {
        let tmp = tempdir().unwrap();
        let bus = SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();
        let tpl = builtin_templates()
            .into_iter()
            .find(|t| t.name == "multi-model-review")
            .unwrap();

        let inst = start_pipeline(&bus, tpl, "acme/widgets#42", "Review #42", "pr-reviews", None, 1000).unwrap();
        assert_eq!(inst.state, "running");
        assert_eq!(inst.phases[0].status, "ready"); // fetch-ctx

        // Completing fetch-ctx fans out to 3 parallel review phases
        let inst = advance_phase(&bus, "acme/widgets#42", "fetch-ctx", json!({"sha": "abc"}), None, 1010).unwrap();
        let ready: Vec<&str> = inst
            .phases
            .iter()
            .filter(|p| p.status == "ready")
            .map(|p| p.spec.id.as_str())
            .collect();
        assert_eq!(ready, vec!["review-claude", "review-gemini", "review-local"]);

        // Quorum=2 fan-in: completing 2 of 3 unblocks `synthesise`!
        let _ = advance_phase(&bus, "acme/widgets#42", "review-claude", json!({}), None, 1020).unwrap();
        let inst = advance_phase(&bus, "acme/widgets#42", "review-gemini", json!({}), None, 1030).unwrap();
        assert_eq!(
            inst.phases.iter().find(|p| p.spec.id == "synthesise").unwrap().status,
            "ready"
        );

        // Advancing `synthesise` parks `submit-gate` in `waiting_human` and emits a DecisionCard
        let inst = advance_phase(&bus, "acme/widgets#42", "synthesise", json!({}), None, 1040).unwrap();
        assert_eq!(inst.state, "waiting_human");
        let gate = inst.phases.iter().find(|p| p.spec.id == "submit-gate").unwrap();
        assert_eq!(gate.status, "waiting_human");
        assert!(gate.decision_card_id.is_some());
        assert_eq!(bus.open_decisions(Some("pr-reviews"), false, 1040).unwrap().len(), 1);

        let mmd = pipeline_to_mermaid(&inst);
        assert!(mmd.contains("flowchart LR"));
        assert!(mmd.contains("quorum 2"));
        assert!(mmd.contains("class n_submit_gate waiting;"));
    }

    #[test]
    fn bounded_retry_loop_escalates_and_midflight_amend_rewinds_downstream() {
        let tmp = tempdir().unwrap();
        let bus = SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();
        let tpl = builtin_templates()
            .into_iter()
            .find(|t| t.name == "pr-delivery")
            .unwrap();

        let _ = start_pipeline(&bus, tpl, "ORG-77", "Feature 77", "ships", None, 2000).unwrap();
        let _ = advance_phase(&bus, "ORG-77", "implement", json!({}), None, 2010).unwrap();
        let _ = advance_phase(&bus, "ORG-77", "lint", json!({}), None, 2020).unwrap();
        let _ = advance_phase(&bus, "ORG-77", "local-review", json!({}), None, 2030).unwrap();
        let _ = advance_phase(&bus, "ORG-77", "open-draft", json!({}), None, 2040).unwrap();

        // Fail bot-settle round 1 -> loops to bot-fix
        let i1 = fail_phase(&bus, "ORG-77", "bot-settle", "2 copilot comments", 2050).unwrap();
        assert_eq!(i1.state, "running");
        assert_eq!(i1.phases.iter().find(|p| p.spec.id == "bot-fix").unwrap().status, "ready");
        // Fail round 2 -> still within max_rounds=2
        let i2 = fail_phase(&bus, "ORG-77", "bot-settle", "1 more nit", 2060).unwrap();
        assert_eq!(i2.state, "running");
        // Fail round 3 -> exhausts max_rounds=2 and escalates DecisionCard!
        let i3 = fail_phase(&bus, "ORG-77", "bot-settle", "still failing", 2070).unwrap();
        assert_eq!(i3.state, "waiting_human");
        assert_eq!(bus.open_decisions(Some("ships"), false, 2070).unwrap().len(), 1);

        // Mid-flight amend from `lint` resets `lint`, `open-draft`, `bot-settle`, etc.
        // while preserving `implement` as `done`!
        let amended = amend_pipeline(&bus, "ORG-77", "lint", "update detekt rules", 2080).unwrap();
        assert_eq!(amended.phases.iter().find(|p| p.spec.id == "implement").unwrap().status, "done");
        assert_eq!(amended.phases.iter().find(|p| p.spec.id == "lint").unwrap().status, "ready");
        assert_eq!(amended.phases.iter().find(|p| p.spec.id == "open-draft").unwrap().status, "pending");

        // Abort marks mission aborted
        let aborted = abort_pipeline(&bus, "ORG-77", "superseded", 2090).unwrap();
        assert_eq!(aborted.state, "aborted");
    }

    #[test]
    fn cross_mission_barrier_and_portfolio_mermaid() {
        let tmp = tempdir().unwrap();
        let bus = SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();

        let parent_tpl = PipelineTemplate {
            name: "p".into(),
            version: 1,
            description: "".into(),
            phases: vec![PhaseSpec {
                id: "merged".into(),
                name: "Merged".into(),
                kind: "task".into(),
                executor: "cli:merge".into(),
                role: "shipper".into(),
                depends_on: vec![],
                quorum: None,
                wait_for: vec![],
                on_fail_goto: None,
                max_rounds: 1,
                priority: 1,
                options: vec![],
            }],
        };
        let child_tpl = PipelineTemplate {
            name: "c".into(),
            version: 1,
            description: "".into(),
            phases: vec![PhaseSpec {
                id: "deploy".into(),
                name: "Deploy".into(),
                kind: "task".into(),
                executor: "cli:deploy".into(),
                role: "shipper".into(),
                depends_on: vec![],
                quorum: None,
                wait_for: vec!["M1:merged".into()],
                on_fail_goto: None,
                max_rounds: 1,
                priority: 1,
                options: vec![],
            }],
        };

        let _ = start_pipeline(&bus, parent_tpl, "M1", "Parent", "ships", None, 3000).unwrap();
        let c1 = start_pipeline(&bus, child_tpl, "M2", "Child", "ships", Some("M1".into()), 3005).unwrap();
        assert_eq!(c1.phases[0].status, "pending"); // blocked on M1:merged

        // Complete M1:merged -> re-evaluating M2 unblocks deploy!
        let _ = advance_phase(&bus, "M1", "merged", json!({}), None, 3010).unwrap();
        let mut c2 = load_instance(&bus, "M2").unwrap().unwrap();
        evaluate_dag(&bus, &mut c2, 3020).unwrap();
        assert_eq!(c2.phases[0].status, "ready");

        let all = list_instances(&bus, true).unwrap();
        let mmd = portfolio_to_mermaid(&all, None);
        assert!(mmd.contains("flowchart LR"));
        assert!(mmd.contains("sub-mission"));
    }
}

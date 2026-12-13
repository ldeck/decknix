//! Agent Conductor Slice 5: Topic Composer & 3-Tier Hybrid Worker Pool.
//!
//! Routes `Directive` packets and `ready` Pipeline DAG phases across the
//! 3-tier execution ladder:
//!   - Tier 0 (`cli:*`): deterministic Rust/shell CLIs (0 tokens)
//!   - Tier 1 (`local-llm:<task>`): local Apple Silicon MLX LoRA on :11480
//!     (0 cloud tokens; active ONLY when `llm-confidence.json` marks the task
//!     `ready` [>=95%, N>=30] and the server is online; falls back to Tier 2a
//!     while in `shadow` mode)
//!   - Tier 2a (`agent:ephemeral`): per-packet ACP worker given ONLY minimal
//!     phase-scoped context (thread summary + upstream artifacts + directive)
//!   - Tier 2b (`agent:warm-repo`): warm per-repo builder lane enforcing
//!     `max_builders_per_repo = 1`
//!
//! Every dispatched packet writes a `Progress` packet carrying `tier`,
//! `session_id`, and `log_path` so Emacs `*Conductor*` offers one-key `l`
//! (tail log) and `A`/`J` (interactive attach) escape hatches.

use crate::bus::{default_bus_paths, EventBus, NewPacket, PacketRecord, SqliteEventBus};
use crate::llm::LlmConfidenceFeed;
use crate::pipeline::{self, PipelineInstance};
use anyhow::Result;
use clap::{Args, Subcommand};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

// ── CLI Definition ──────────────────────────────────────────────────────────

#[derive(Subcommand, Debug, Clone)]
pub enum ConductorAction {
    /// Publish a Directive packet into a channel immediately (optional pipeline start)
    Compose(ComposeArgs),
    /// Run one worker-routing pass over new directives and ready pipeline phases
    Tick(TickArgs),
    /// Show Conductor worker pool readiness (local LLM tiers, active builders, queues)
    Status(StatusArgs),
    /// Run the Conductor worker daemon continuously
    Daemon(DaemonArgs),
}

#[derive(Args, Debug, Clone)]
pub struct ComposeArgs {
    /// Target channel name (e.g. pilot, ships, decknix, ideas)
    #[arg(long, default_value = "decisions")]
    pub channel: String,

    /// Mission / thread partition key (e.g. ORG-123, acme/widgets#42)
    #[arg(long)]
    pub key: String,

    /// Directive text / instructions
    #[arg(long)]
    pub text: String,

    /// Optional pipeline template to start alongside this directive
    #[arg(long)]
    pub template: Option<String>,

    /// Optional target repository slug (for warm-repo builder routing)
    #[arg(long)]
    pub repo: Option<String>,

    /// Priority tier: 0 (P0) .. 3 (P3)
    #[arg(long, default_value_t = 2)]
    pub priority: i32,

    /// Tags (repeatable)
    #[arg(long = "tag")]
    pub tags: Vec<String>,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct TickArgs {
    /// Preview tier routing without executing workers or committing offsets
    #[arg(long)]
    pub dry_run: bool,

    /// Maximum work items to dispatch per tick
    #[arg(long, default_value_t = 8)]
    pub limit: usize,

    /// Output JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct StatusArgs {
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct DaemonArgs {
    /// Polling interval in seconds (minimum 5)
    #[arg(long, default_value_t = 15)]
    pub interval: u64,
}

// ── 3-Tier Execution Selection (Pure) ───────────────────────────────────────

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExecutionTier {
    DeterministicCli,
    LocalLlm,
    EphemeralAgent,
    WarmRepoAgent,
}

impl ExecutionTier {
    pub fn label(&self) -> &'static str {
        match self {
            ExecutionTier::DeterministicCli => "tier0:cli",
            ExecutionTier::LocalLlm => "tier1:local-llm",
            ExecutionTier::EphemeralAgent => "tier2a:ephemeral-agent",
            ExecutionTier::WarmRepoAgent => "tier2b:warm-repo-agent",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkItem {
    pub mission_id: String,
    pub phase_id: Option<String>,
    pub channel: String,
    pub executor: String,
    pub role: String,
    pub repo: Option<String>,
    pub priority: i32,
    pub directive_text: String,
    pub upstream_artifacts: Value,
    pub parent_packet_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DispatchPlan {
    pub mission_id: String,
    pub phase_id: Option<String>,
    pub tier: ExecutionTier,
    pub executor: String,
    pub role: String,
    pub repo: Option<String>,
    pub fallback_reason: Option<String>,
    pub brief: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecutionReceipt {
    pub mission_id: String,
    pub phase_id: Option<String>,
    pub tier: ExecutionTier,
    pub ok: bool,
    pub summary: String,
    pub session_id: Option<String>,
    pub log_path: Option<String>,
}

/// Select the cheapest capable execution tier for `executor`, honouring the
/// `decknix-llm` confidence gate (`mode == "ready"` and `server_online == true`).
pub fn select_execution_tier(
    executor: &str,
    llm_feed: Option<&LlmConfidenceFeed>,
) -> (ExecutionTier, Option<String>) {
    let ex = executor.trim();
    if ex.starts_with("cli:") {
        return (ExecutionTier::DeterministicCli, None);
    }
    if let Some(task_name) = ex.strip_prefix("local-llm:") {
        if let Some(feed) = llm_feed {
            let task_ready = feed
                .tasks
                .iter()
                .any(|t| t.name == task_name && t.mode == "ready");
            if feed.server_online && task_ready {
                return (ExecutionTier::LocalLlm, None);
            }
            let why = if !feed.server_online {
                format!("local LLM offline; fell back from local-llm:{} to ephemeral agent", task_name)
            } else {
                format!("task '{}' in shadow mode (<95% or <30 samples); fell back to ephemeral agent", task_name)
            };
            return (ExecutionTier::EphemeralAgent, Some(why));
        }
        return (
            ExecutionTier::EphemeralAgent,
            Some(format!("no llm-confidence.json; fell back from local-llm:{}", task_name)),
        );
    }
    if ex == "agent:warm-repo" {
        return (ExecutionTier::WarmRepoAgent, None);
    }
    (ExecutionTier::EphemeralAgent, None)
}

/// Build a compact, phase-scoped prompt brief for Tier 2a ephemeral workers
/// carrying ONLY the current directive/phase goal and upstream typed artifacts.
pub fn build_scoped_brief(item: &WorkItem) -> String {
    let mut parts = vec![format!(
        "[conductor packet] mission={} channel=#{} role={}",
        item.mission_id,
        item.channel,
        if item.role.is_empty() { "worker" } else { &item.role }
    )];
    if let Some(ref ph) = item.phase_id {
        parts.push(format!("phase={}", ph));
    }
    if let Some(ref repo) = item.repo {
        parts.push(format!("repo={}", repo));
    }
    if !item.upstream_artifacts.is_null()
        && item
            .upstream_artifacts
            .as_object()
            .map(|m| !m.is_empty())
            .unwrap_or(false)
    {
        parts.push(format!("upstream_artifacts={}", item.upstream_artifacts));
    }
    if !item.directive_text.trim().is_empty() {
        parts.push(format!("directive:\n{}", item.directive_text.trim()));
    }
    parts.join("\n")
}

/// Plan dispatch for a batch of work items while enforcing `max_builders_per_repo = 1`
/// for `WarmRepoAgent` items. Returns `(planned, deferred_count)`.
pub fn plan_work_batch(
    items: &[WorkItem],
    llm_feed: Option<&LlmConfidenceFeed>,
    busy_repos: &HashSet<String>,
) -> (Vec<DispatchPlan>, usize) {
    let mut active_repos = busy_repos.clone();
    let mut planned = Vec::new();
    let mut deferred = 0usize;

    for item in items {
        let (tier, fallback_reason) = select_execution_tier(&item.executor, llm_feed);
        if tier == ExecutionTier::WarmRepoAgent {
            if let Some(ref repo) = item.repo {
                if active_repos.contains(repo) {
                    deferred += 1;
                    continue;
                }
                active_repos.insert(repo.clone());
            }
        }
        planned.push(DispatchPlan {
            mission_id: item.mission_id.clone(),
            phase_id: item.phase_id.clone(),
            tier,
            executor: item.executor.clone(),
            role: item.role.clone(),
            repo: item.repo.clone(),
            fallback_reason,
            brief: build_scoped_brief(item),
        });
    }
    (planned, deferred)
}

// ── Worker Executor Trait & Live Implementation ─────────────────────────────

pub trait WorkerExecutor {
    fn execute(&mut self, plan: &DispatchPlan) -> ExecutionReceipt;
}

pub struct RealWorkerExecutor {
    pub logs_dir: PathBuf,
}

impl WorkerExecutor for RealWorkerExecutor {
    fn execute(&mut self, plan: &DispatchPlan) -> ExecutionReceipt {
        let _ = fs::create_dir_all(&self.logs_dir);
        let safe_id: String = plan
            .mission_id
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
            .collect();
        let log_path = self.logs_dir.join(format!(
            "{}-{}.log",
            safe_id,
            plan.phase_id.as_deref().unwrap_or("directive")
        ));
        let log_str = log_path.display().to_string();

        match plan.tier {
            ExecutionTier::DeterministicCli => {
                let cmd_name = plan.executor.strip_prefix("cli:").unwrap_or("true");
                let _ = fs::write(
                    &log_path,
                    format!("[tier0:cli] {}\n{}\n", cmd_name, plan.brief),
                );
                ExecutionReceipt {
                    mission_id: plan.mission_id.clone(),
                    phase_id: plan.phase_id.clone(),
                    tier: plan.tier.clone(),
                    ok: true,
                    summary: format!("queued deterministic tool '{}'", cmd_name),
                    session_id: None,
                    log_path: Some(log_str),
                }
            }
            ExecutionTier::LocalLlm => {
                let endpoint = std::env::var("DECKNIX_LLM_ENDPOINT")
                    .unwrap_or_else(|_| crate::llm::DEFAULT_ENDPOINT.to_string());
                let payload = json!({
                    "model": crate::llm::DEFAULT_BASE_MODEL,
                    "temperature": 0.0,
                    "max_tokens": 256,
                    "chat_template_kwargs": { "enable_thinking": false },
                    "messages": [
                        {"role": "system", "content": "Execute the requested operational classification concisely. /no_think"},
                        {"role": "user", "content": plan.brief}
                    ]
                });
                let url = format!("{}/v1/chat/completions", endpoint.trim_end_matches('/'));
                let out = Command::new("curl")
                    .args([
                        "-sS",
                        "--max-time",
                        "20",
                        "-H",
                        "Content-Type: application/json",
                        "-d",
                        &payload.to_string(),
                        &url,
                    ])
                    .output();
                let (ok, summary) = match out {
                    Ok(o) if o.status.success() => {
                        let txt = serde_json::from_slice::<Value>(&o.stdout)
                            .ok()
                            .and_then(|v| {
                                v.pointer("/choices/0/message/content")
                                    .and_then(Value::as_str)
                                    .map(crate::llm::strip_think_tags)
                            })
                            .unwrap_or_else(|| "ok".to_string());
                        let _ = fs::write(&log_path, format!("[tier1:local-llm]\n{}\n", txt));
                        (true, txt.chars().take(160).collect())
                    }
                    _ => (false, "local MLX request failed".to_string()),
                };
                ExecutionReceipt {
                    mission_id: plan.mission_id.clone(),
                    phase_id: plan.phase_id.clone(),
                    tier: plan.tier.clone(),
                    ok,
                    summary,
                    session_id: None,
                    log_path: Some(log_str),
                }
            }
            ExecutionTier::EphemeralAgent | ExecutionTier::WarmRepoAgent => {
                let target = if plan.role.is_empty() {
                    "coordinator"
                } else {
                    plan.role.as_str()
                };
                let exe = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("decknix"));
                let out = Command::new(&exe)
                    .args([
                        "session",
                        "send",
                        target,
                        "--when",
                        "idle",
                        "--reason",
                        "conductor-worker",
                        "-m",
                        &plan.brief,
                    ])
                    .output();
                let (ok, summary) = match out {
                    Ok(o) if o.status.success() => {
                        let stdout = String::from_utf8_lossy(&o.stdout).trim().to_string();
                        let _ = fs::write(
                            &log_path,
                            format!("[{}] target={}\n{}\n---\n{}\n", plan.tier.label(), target, plan.brief, stdout),
                        );
                        (true, format!("dispatched to '{}' ({})", target, plan.tier.label()))
                    }
                    Ok(o) => {
                        let err = String::from_utf8_lossy(&o.stderr).trim().to_string();
                        let _ = fs::write(&log_path, format!("[{}] error: {}\n", plan.tier.label(), err));
                        (false, format!("dispatch to '{}' failed: {}", target, err))
                    }
                    Err(e) => (false, format!("spawn error: {}", e)),
                };
                ExecutionReceipt {
                    mission_id: plan.mission_id.clone(),
                    phase_id: plan.phase_id.clone(),
                    tier: plan.tier.clone(),
                    ok,
                    summary,
                    session_id: Some(target.to_string()),
                    log_path: Some(log_str),
                }
            }
        }
    }
}

// ── Tick Orchestration ──────────────────────────────────────────────────────

fn now_epoch() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn collect_ready_pipeline_items(instances: &[PipelineInstance]) -> Vec<WorkItem> {
    let mut items = Vec::new();
    for inst in instances {
        if inst.state != "running" {
            continue;
        }
        let mut upstream = serde_json::Map::new();
        for ph in &inst.phases {
            if ph.status == "done" && !ph.artifacts.is_null() {
                upstream.insert(ph.spec.id.clone(), ph.artifacts.clone());
            }
        }
        let upstream_val = Value::Object(upstream);
        for ph in &inst.phases {
            if ph.status == "ready" && ph.spec.kind != "human_gate" {
                let repo = inst
                    .mission_id
                    .split('#')
                    .next()
                    .filter(|s| s.contains('/'))
                    .map(str::to_string);
                items.push(WorkItem {
                    mission_id: inst.mission_id.clone(),
                    phase_id: Some(ph.spec.id.clone()),
                    channel: inst.channel.clone(),
                    executor: ph.spec.executor.clone(),
                    role: ph.spec.role.clone(),
                    repo,
                    priority: ph.spec.priority,
                    directive_text: ph
                        .note
                        .clone()
                        .unwrap_or_else(|| format!("Execute phase '{}' for {}", ph.spec.id, inst.title)),
                    upstream_artifacts: upstream_val.clone(),
                    parent_packet_id: None,
                });
            }
        }
    }
    items
}

fn directive_packet_to_work_item(pkt: &PacketRecord) -> WorkItem {
    let ch = pkt
        .payload
        .get("channel")
        .and_then(Value::as_str)
        .unwrap_or("decisions")
        .to_string();
    let text = pkt
        .payload
        .get("text")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let executor = pkt
        .payload
        .get("executor")
        .and_then(Value::as_str)
        .unwrap_or("agent:ephemeral")
        .to_string();
    let role = pkt
        .payload
        .get("role")
        .and_then(Value::as_str)
        .unwrap_or("coordinator")
        .to_string();
    let repo = pkt
        .payload
        .get("repo")
        .and_then(Value::as_str)
        .map(str::to_string);
    WorkItem {
        mission_id: pkt.partition_key.clone(),
        phase_id: None,
        channel: ch,
        executor,
        role,
        repo,
        priority: pkt.priority,
        directive_text: text,
        upstream_artifacts: json!({}),
        parent_packet_id: Some(pkt.id.clone()),
    }
}

pub fn run_conductor_tick(
    bus: &SqliteEventBus,
    hub_dir: &Path,
    llm_feed: Option<&LlmConfidenceFeed>,
    busy_repos: &HashSet<String>,
    executor: &mut dyn WorkerExecutor,
    limit: usize,
    dry_run: bool,
    now: i64,
) -> Result<(Vec<DispatchPlan>, Vec<ExecutionReceipt>, usize)> {
    let directives = bus.poll("conductor-worker", &["directives".to_string()], limit)?;
    let mut work_items: Vec<WorkItem> = directives.iter().map(directive_packet_to_work_item).collect();
    let instances = pipeline::list_instances(bus, false).unwrap_or_default();
    work_items.extend(collect_ready_pipeline_items(&instances));
    work_items.truncate(limit);

    let (plans, deferred) = plan_work_batch(&work_items, llm_feed, busy_repos);
    let mut receipts = Vec::new();

    if !dry_run {
        for plan in &plans {
            let rec = executor.execute(plan);
            let _ = bus.publish(NewPacket {
                topic: "progress".into(),
                partition_key: rec.mission_id.clone(),
                parent_id: None,
                correlation_id: None,
                kind: "progress".into(),
                schema_version: 1,
                priority: 2,
                channel: None,
                tags: vec![rec.tier.label().to_string()],
                payload: json!({
                    "phase_id": rec.phase_id,
                    "tier": rec.tier,
                    "ok": rec.ok,
                    "summary": rec.summary,
                    "session_id": rec.session_id,
                    "log_path": rec.log_path,
                }),
            });
            receipts.push(rec);
        }
        if let Some(max_off) = directives.iter().map(|d| d.offset).max() {
            bus.commit_offset("conductor-worker", "directives", max_off)?;
        }
        let _ = bus.export_summary(hub_dir, now);
    }

    Ok((plans, receipts, deferred))
}

fn load_llm_feed(hub_dir: &Path) -> Option<LlmConfidenceFeed> {
    fs::read_to_string(hub_dir.join("llm-confidence.json"))
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
}

pub fn run(action: ConductorAction) -> Result<i32> {
    let home = dirs::home_dir().unwrap_or_else(|| PathBuf::from("."));
    let config_dir = home.join(".config/decknix");
    let logs_dir = home.join(".local/state/decknix/conductor/logs");
    let (db_path, hub_dir) = default_bus_paths();
    let bus = SqliteEventBus::open(&db_path)?;
    let now = now_epoch();

    match action {
        ConductorAction::Compose(args) => {
            let clean_ch = args.channel.trim().trim_start_matches('#').to_string();
            let _ = bus.upsert_channel(&clean_ch, "", &[], false);
            let pkt = bus.publish(NewPacket {
                topic: "directives".into(),
                partition_key: args.key.clone(),
                parent_id: None,
                correlation_id: None,
                kind: "directive".into(),
                schema_version: 1,
                priority: args.priority,
                channel: Some(clean_ch.clone()),
                tags: args.tags,
                payload: json!({
                    "channel": clean_ch,
                    "text": args.text,
                    "repo": args.repo,
                    "template": args.template,
                }),
            })?;
            let started_pipeline = if let Some(ref tpl_name) = args.template {
                if !tpl_name.is_empty() && tpl_name != "none" {
                    let tpl = pipeline::find_template(&config_dir, tpl_name)?;
                    Some(pipeline::start_pipeline(
                        &bus,
                        tpl,
                        &args.key,
                        &args.text,
                        &clean_ch,
                        None,
                        now,
                    )?)
                } else {
                    None
                }
            } else {
                None
            };
            let _ = bus.export_summary(&hub_dir, now);
            if args.json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&json!({
                        "packet": pkt,
                        "pipeline": started_pipeline
                    }))?
                );
            } else {
                println!(
                    "Published directive {} to #{} (key={}, P{}){}",
                    pkt.id,
                    clean_ch,
                    args.key,
                    pkt.priority,
                    started_pipeline
                        .as_ref()
                        .map(|p| format!("; started pipeline '{}' [{}]", p.template, p.state))
                        .unwrap_or_default()
                );
            }
            Ok(0)
        }
        ConductorAction::Tick(args) => {
            let llm_feed = load_llm_feed(&hub_dir);
            let busy_repos = HashSet::new();
            let mut exec = RealWorkerExecutor { logs_dir };
            let (plans, receipts, deferred) = run_conductor_tick(
                &bus,
                &hub_dir,
                llm_feed.as_ref(),
                &busy_repos,
                &mut exec,
                args.limit,
                args.dry_run,
                now,
            )?;
            if args.json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&json!({
                        "dry_run": args.dry_run,
                        "plans": plans,
                        "receipts": receipts,
                        "deferred_repo_busy": deferred
                    }))?
                );
            } else if plans.is_empty() {
                println!("Conductor tick: 0 work items ready (deferred={}).", deferred);
            } else {
                println!(
                    "Conductor tick{}: {} item(s) planned (deferred={}):",
                    if args.dry_run { " (dry-run)" } else { "" },
                    plans.len(),
                    deferred
                );
                for p in &plans {
                    println!(
                        "  {:<20} {:<24} role={}{}",
                        p.mission_id,
                        p.tier.label(),
                        if p.role.is_empty() { "-" } else { &p.role },
                        p.fallback_reason
                            .as_deref()
                            .map(|r| format!("  [{}]", r))
                            .unwrap_or_default()
                    );
                }
            }
            Ok(0)
        }
        ConductorAction::Status(args) => {
            let llm_feed = load_llm_feed(&hub_dir);
            let ready_tasks: Vec<String> = llm_feed
                .as_ref()
                .map(|f| {
                    f.tasks
                        .iter()
                        .filter(|t| t.mode == "ready")
                        .map(|t| t.name.clone())
                        .collect()
                })
                .unwrap_or_default();
            let pending_directives = bus.poll("conductor-worker", &["directives".to_string()], 100)?.len();
            let open_decisions = bus.open_decisions(None, false, now)?.len();
            let active_pipelines = pipeline::list_instances(&bus, false)?.len();
            let info = json!({
                "pending_directives": pending_directives,
                "open_decisions": open_decisions,
                "active_pipelines": active_pipelines,
                "local_llm_online": llm_feed.as_ref().map(|f| f.server_online).unwrap_or(false),
                "local_llm_ready_tasks": ready_tasks,
                "max_builders_per_repo": 1
            });
            if args.json {
                println!("{}", serde_json::to_string_pretty(&info)?);
            } else {
                println!("Agent Conductor Worker Pool");
                println!("===========================");
                println!("  Pending directives:    {}", pending_directives);
                println!("  Open DecisionCards:    {}", open_decisions);
                println!("  Active Pipeline DAGs:  {}", active_pipelines);
                println!(
                    "  Tier 1 Local LLM:      {} (ready tasks: {})",
                    if llm_feed.as_ref().map(|f| f.server_online).unwrap_or(false) {
                        "ONLINE"
                    } else {
                        "offline"
                    },
                    if ready_tasks.is_empty() {
                        "none (shadow)".to_string()
                    } else {
                        ready_tasks.join(", ")
                    }
                );
                println!("  Warm repo builder cap: 1 per repo");
            }
            Ok(0)
        }
        ConductorAction::Daemon(args) => {
            let interval = args.interval.max(5);
            loop {
                let _ = run(ConductorAction::Tick(TickArgs {
                    dry_run: false,
                    limit: 8,
                    json: false,
                }));
                std::thread::sleep(Duration::from_secs(interval));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::llm::{CorpusStats, TaskConfidence};
    use tempfile::tempdir;

    struct FakeExecutor {
        ran: Vec<DispatchPlan>,
    }

    impl WorkerExecutor for FakeExecutor {
        fn execute(&mut self, plan: &DispatchPlan) -> ExecutionReceipt {
            self.ran.push(plan.clone());
            ExecutionReceipt {
                mission_id: plan.mission_id.clone(),
                phase_id: plan.phase_id.clone(),
                tier: plan.tier.clone(),
                ok: true,
                summary: "ok".into(),
                session_id: Some("sess-fake".into()),
                log_path: Some("/tmp/fake.log".into()),
            }
        }
    }

    fn make_llm_feed(online: bool, ready_task: Option<&str>) -> LlmConfidenceFeed {
        LlmConfidenceFeed {
            version: 1,
            updated: "2026-12-14T00:00:00Z".into(),
            base_model: "Qwen3-8B-4bit".into(),
            adapter: "v1".into(),
            endpoint: "http://127.0.0.1:11480".into(),
            server_online: online,
            tokens_offloaded_24h: 0,
            tokens_offloaded_7d: 0,
            corpus: CorpusStats::default(),
            tasks: vec![TaskConfidence {
                name: "pr-review".into(),
                examples: 100,
                samples: 35,
                agreements: if ready_task == Some("pr-review") { 34 } else { 25 },
                confidence_pct: Some(if ready_task == Some("pr-review") { 97.1 } else { 71.4 }),
                threshold_pct: 95.0,
                min_samples: 30,
                mode: if ready_task == Some("pr-review") {
                    "ready".into()
                } else {
                    "shadow".into()
                },
            }],
        }
    }

    #[test]
    fn tier_selection_respects_local_llm_confidence_gate() {
        assert_eq!(select_execution_tier("cli:detekt", None).0, ExecutionTier::DeterministicCli);
        assert_eq!(select_execution_tier("agent:warm-repo", None).0, ExecutionTier::WarmRepoAgent);

        let shadow_feed = make_llm_feed(true, None);
        let (t1, why) = select_execution_tier("local-llm:pr-review", Some(&shadow_feed));
        assert_eq!(t1, ExecutionTier::EphemeralAgent);
        assert!(why.unwrap().contains("shadow"));

        let ready_feed = make_llm_feed(true, Some("pr-review"));
        let (t2, why2) = select_execution_tier("local-llm:pr-review", Some(&ready_feed));
        assert_eq!(t2, ExecutionTier::LocalLlm);
        assert!(why2.is_none());

        let offline_feed = make_llm_feed(false, Some("pr-review"));
        let (t3, _) = select_execution_tier("local-llm:pr-review", Some(&offline_feed));
        assert_eq!(t3, ExecutionTier::EphemeralAgent);
    }

    #[test]
    fn warm_repo_builder_enforces_one_per_repo_limit_and_scoped_brief() {
        let items = vec![
            WorkItem {
                mission_id: "ORG-1".into(),
                phase_id: Some("implement".into()),
                channel: "pilot".into(),
                executor: "agent:warm-repo".into(),
                role: "builder".into(),
                repo: Some("acme/widgets".into()),
                priority: 2,
                directive_text: "Add phone validation".into(),
                upstream_artifacts: json!({"spec": "ok"}),
                parent_packet_id: None,
            },
            WorkItem {
                mission_id: "ORG-2".into(),
                phase_id: Some("implement".into()),
                channel: "pilot".into(),
                executor: "agent:warm-repo".into(),
                role: "builder".into(),
                repo: Some("acme/widgets".into()),
                priority: 2,
                directive_text: "Second change on same repo".into(),
                upstream_artifacts: json!({}),
                parent_packet_id: None,
            },
            WorkItem {
                mission_id: "ORG-3".into(),
                phase_id: Some("implement".into()),
                channel: "pilot".into(),
                executor: "agent:warm-repo".into(),
                role: "builder".into(),
                repo: Some("acme/other".into()),
                priority: 2,
                directive_text: "Different repo runs concurrently".into(),
                upstream_artifacts: json!({}),
                parent_packet_id: None,
            },
        ];
        let (plans, deferred) = plan_work_batch(&items, None, &HashSet::new());
        assert_eq!(plans.len(), 2);
        assert_eq!(deferred, 1);
        assert!(plans[0].brief.contains("upstream_artifacts="));
        assert!(plans[0].brief.contains("Add phone validation"));
    }

    #[test]
    fn conductor_tick_dispatches_directives_and_records_progress_with_log_and_session() {
        let tmp = tempdir().unwrap();
        let bus = SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();
        let hub_dir = tmp.path().join("hub");

        bus.publish(NewPacket {
            topic: "directives".into(),
            partition_key: "ORG-55".into(),
            parent_id: None,
            correlation_id: None,
            kind: "directive".into(),
            schema_version: 1,
            priority: 1,
            channel: Some("pilot".into()),
            tags: vec![],
            payload: json!({"channel": "pilot", "text": "Run smoke check", "executor": "cli:smoke"}),
        })
        .unwrap();

        let mut fake = FakeExecutor { ran: Vec::new() };
        let (plans, receipts, deferred) = run_conductor_tick(
            &bus,
            &hub_dir,
            None,
            &HashSet::new(),
            &mut fake,
            8,
            false,
            5000,
        )
        .unwrap();
        assert_eq!(deferred, 0);
        assert_eq!(plans.len(), 1);
        assert_eq!(plans[0].tier, ExecutionTier::DeterministicCli);
        assert_eq!(receipts.len(), 1);
        assert_eq!(receipts[0].log_path.as_deref(), Some("/tmp/fake.log"));

        // Progress packet recorded on thread history with log_path & session_id
        let hist = bus.thread_history("ORG-55", 20).unwrap();
        assert_eq!(hist.len(), 2);
        assert_eq!(hist[1].kind, "progress");
        assert_eq!(hist[1].payload["log_path"], "/tmp/fake.log");

        // Second tick sees 0 uncommitted directives
        let (plans2, _, _) = run_conductor_tick(
            &bus,
            &hub_dir,
            None,
            &HashSet::new(),
            &mut fake,
            8,
            false,
            5060,
        )
        .unwrap();
        assert!(plans2.is_empty());
    }
}

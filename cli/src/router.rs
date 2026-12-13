use clap::{Args, Subcommand};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[derive(Subcommand, Debug, Clone)]
pub enum RouterAction {
    /// Run a single event-router poll cycle over hub feeds and live session state
    Tick(RouterTickArgs),
    /// Show daily summary of routed/shadowed events by rule and target role
    Summary(RouterSummaryArgs),
    /// Show router configuration, mode, kill switches, and persisted state count
    Status(RouterStatusArgs),
    /// Run the event router continuously at a fixed poll interval
    Daemon(RouterDaemonArgs),
    /// Acknowledge or snooze a PR/stage alert so it stops re-firing until state changes or expiry
    Ack(RouterAckArgs),
    /// List or prune active acknowledgements
    Acks(RouterAcksArgs),
}

#[derive(Args, Debug, Clone)]
pub struct RouterAckArgs {
    /// Subject (`owner/repo#N` or `owner/repo:stage`)
    pub subject: String,

    /// Optional rule ID to scope the acknowledgement (e.g. `pr.approved_with_comments`, `kargo.prd_ready`)
    #[arg(long)]
    pub rule: Option<String>,

    /// Optional head SHA / commit to scope the acknowledgement
    #[arg(long)]
    pub sha: Option<String>,

    /// Optional Kargo stage name (e.g. `au-prd`, `uk-prd`) to mark not-applicable / snoozed
    #[arg(long)]
    pub stage: Option<String>,

    /// Short reason for the acknowledgement (e.g. "rendered chart identical", "non-blocking nit replied")
    #[arg(long, default_value = "acknowledged")]
    pub reason: String,

    /// Snooze duration (`24h`, `7d`, `forever`; default: `forever` until SHA/state changes)
    #[arg(long, default_value = "forever")]
    pub until: String,
}

#[derive(Args, Debug, Clone)]
pub struct RouterAcksArgs {
    /// Remove an acknowledgement matching this subject (or `all` to clear all)
    #[arg(long)]
    pub clear: Option<String>,

    /// Output JSON format
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct RouterTickArgs {
    /// Override operating mode (`shadow`, `assist`, `active`)
    #[arg(long)]
    pub mode: Option<RouterMode>,

    /// Evaluate and print transitions without sending messages or updating state
    #[arg(long)]
    pub dry_run: bool,

    /// Output results in JSON format
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct RouterSummaryArgs {
    /// Output summary in JSON format
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct RouterStatusArgs {
    /// Output status in JSON format
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct RouterDaemonArgs {
    /// Poll interval in seconds (default from router.json, or 60s)
    #[arg(long)]
    pub interval: Option<u64>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum RouterMode {
    Shadow,
    Assist,
    Active,
}

impl Default for RouterMode {
    fn default() -> Self {
        Self::Shadow
    }
}

impl RouterMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Shadow => "shadow",
            Self::Assist => "assist",
            Self::Active => "active",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct RouterConfig {
    pub enabled: bool,
    pub mode: RouterMode,
    /// Poll interval in seconds (Lachlan: 120s = 2 minutes).
    pub interval_secs: u64,
    pub cooldown_secs: i64,
    pub blocked_turn_secs: u64,
    /// Quiet hours in local time (Lachlan: outside 07:00..19:00 is shadow summary only).
    pub active_start_hour: u32,
    pub active_end_hour: u32,
    /// Maximum concurrent builder lanes per repository (Lachlan: 1).
    pub max_builders_per_repo: u32,
    /// Default coordinator tag target (avoids ambiguity when multiple coordinators are live, e.g. `coordinator,hx,us`).
    pub default_coordinator: String,
    /// Optional repo substring -> coordinator tag target map (e.g. `experiment-nix-platform -> helix,nix,rea-integration`).
    pub repo_coordinators: BTreeMap<String, String>,
    /// Optional allow-list of GitHub orgs (e.g. `["acme-org"]`); when non-empty, repos outside these orgs are ignored.
    pub allowed_orgs: Vec<String>,
    /// Optional exact `owner/repo` exclusions ignored by both router alerts and `pipeline.json`.
    pub excluded_repos: BTreeSet<String>,
    pub disabled_rules: BTreeSet<String>,
}

impl Default for RouterConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            mode: RouterMode::Shadow,
            interval_secs: 120,
            cooldown_secs: 1800,
            blocked_turn_secs: 1800,
            active_start_hour: 7,
            active_end_hour: 19,
            max_builders_per_repo: 1,
            default_coordinator: "coordinator".to_string(),
            repo_coordinators: BTreeMap::new(),
            allowed_orgs: Vec::new(),
            excluded_repos: BTreeSet::new(),
            disabled_rules: BTreeSet::new(),
        }
    }
}

impl RouterConfig {
    pub fn repo_in_scope(&self, repo: &str) -> bool {
        let trimmed = repo.trim();
        if trimmed.is_empty() {
            return false;
        }
        if self.excluded_repos.iter().any(|r| r.eq_ignore_ascii_case(trimmed)) {
            return false;
        }
        if self.allowed_orgs.is_empty() {
            return true;
        }
        let owner = trimmed.split('/').next().unwrap_or("");
        self.allowed_orgs.iter().any(|o| o.eq_ignore_ascii_case(owner))
    }
}

impl RouterConfig {
    pub fn load(config_dir: &Path) -> Self {
        let path = config_dir.join("router.json");
        fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    /// True when `local_hour` (0..23) is outside `[active_start_hour, active_end_hour)`.
    pub fn is_quiet_hour(&self, local_hour: u32) -> bool {
        if self.active_start_hour == 0 && self.active_end_hour >= 24 {
            return false;
        }
        !(self.active_start_hour..self.active_end_hour).contains(&local_hour)
    }

    /// Effective mode at `local_hour`: quiet hours force `Shadow` (summary only overnight).
    pub fn effective_mode_at(&self, local_hour: u32) -> RouterMode {
        if self.is_quiet_hour(local_hour) {
            RouterMode::Shadow
        } else {
            self.mode
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RoutedEvent {
    pub rule_id: String,
    pub subject: String,
    pub token: String,
    pub intended_role: String,
    pub effective_target: String,
    pub mode: String,
    pub message: String,
    pub at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PipelineHistoryEntry {
    pub stage: String,
    pub at: String,
    pub by: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PipelineLinks {
    pub url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PipelineItem {
    pub id: String,
    pub kind: String,
    pub repo: String,
    pub number: Option<u64>,
    pub key: Option<String>,
    pub title: String,
    pub stage: String,
    pub role: String,
    pub lane: Option<String>,
    pub since: String,
    pub entered_stage_at: String,
    pub history: Vec<PipelineHistoryEntry>,
    pub last_event: String,
    pub next_action: String,
    pub blocked_reason: Option<String>,
    pub stuck_reason: Option<String>,
    pub links: PipelineLinks,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PipelineLane {
    pub tag: String,
    pub buffer: String,
    pub role: String,
    pub engine: String,
    pub state: String,
    pub since: String,
    pub queued: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PipelineRuleStatus {
    pub name: String,
    pub enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PipelineFeed {
    pub version: u32,
    pub mode: String,
    pub interval_secs: u64,
    pub updated: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kargo_warning: Option<String>,
    pub counts: BTreeMap<String, usize>,
    pub items: Vec<PipelineItem>,
    pub lanes: Vec<PipelineLane>,
    pub rules: Vec<PipelineRuleStatus>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RouterAck {
    pub subject: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rule: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stage: Option<String>,
    pub reason: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<i64>,
    pub created_at: i64,
}

impl RouterAck {
    pub fn is_active(&self, now: i64) -> bool {
        self.expires_at.map(|e| now < e).unwrap_or(true)
    }

    pub fn matches(&self, subject: &str, rule: Option<&str>, sha: Option<&str>, stage: Option<&str>, now: i64) -> bool {
        if !self.is_active(now) {
            return false;
        }
        let subj_match = self.subject.eq_ignore_ascii_case(subject)
            || subject.to_ascii_lowercase().starts_with(&format!("{}:", self.subject.to_ascii_lowercase()));
        if !subj_match {
            return false;
        }
        if let Some(ref r) = self.rule {
            if rule.map(|x| !r.eq_ignore_ascii_case(x)).unwrap_or(true) {
                return false;
            }
        }
        if let Some(ref s) = self.sha {
            if sha.map(|x| !s.eq_ignore_ascii_case(x) && !x.starts_with(s.as_str())).unwrap_or(true) {
                return false;
            }
        }
        if let Some(ref st) = self.stage {
            if stage.map(|x| !st.eq_ignore_ascii_case(x)).unwrap_or(true) {
                return false;
            }
        }
        true
    }
}

pub fn parse_snooze_duration(spec: &str) -> Option<i64> {
    let s = spec.trim().to_ascii_lowercase();
    if s.is_empty() || s == "forever" || s == "none" {
        return None;
    }
    if let Some(h) = s.strip_suffix('h').and_then(|v| v.parse::<i64>().ok()) {
        return Some(h * 3600);
    }
    if let Some(d) = s.strip_suffix('d').and_then(|v| v.parse::<i64>().ok()) {
        return Some(d * 86400);
    }
    if let Some(m) = s.strip_suffix('m').and_then(|v| v.parse::<i64>().ok()) {
        return Some(m * 60);
    }
    s.parse::<i64>().ok()
}

#[derive(Debug, Default, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct RouterState {
    /// Key `"<rule_id>|<subject>"` -> `(token, epoch_secs)`
    pub seen: BTreeMap<String, (String, i64)>,
    /// Key `"<item_id>"` -> persisted `PipelineItem` (for stage transition history and 24h `done` retention)
    pub items: BTreeMap<String, PipelineItem>,
    /// Explicit acknowledgements / snoozes set via `decknix router ack`
    pub acks: Vec<RouterAck>,
}

impl RouterState {
    pub fn load(state_dir: &Path) -> Self {
        let path = state_dir.join("state.json");
        fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, state_dir: &Path) -> anyhow::Result<()> {
        fs::create_dir_all(state_dir)?;
        let path = state_dir.join("state.json");
        let tmp = state_dir.join("state.json.tmp");
        fs::write(&tmp, serde_json::to_string_pretty(self)?)?;
        fs::rename(&tmp, &path)?;
        Ok(())
    }

    /// Fire once per distinct `(rule_id, subject, token)` — never repeat every
    /// 30 minutes while the underlying state token is unchanged!
    pub fn should_fire(&self, rule_id: &str, subject: &str, token: &str, _now: i64, _cooldown: i64) -> bool {
        let key = format!("{}|{}", rule_id, subject);
        match self.seen.get(&key) {
            None => true,
            Some((prev_tok, _prev_at)) => prev_tok != token,
        }
    }

    pub fn is_acked(&self, subject: &str, rule: Option<&str>, sha: Option<&str>, stage: Option<&str>, now: i64) -> bool {
        self.acks.iter().any(|a| a.matches(subject, rule, sha, stage, now))
    }

    pub fn record(&mut self, rule_id: &str, subject: &str, token: &str, now: i64) {
        let key = format!("{}|{}", rule_id, subject);
        self.seen.insert(key, (token.to_string(), now));
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LiveLaneSnapshot {
    pub id: String,
    pub buffer: String,
    pub tags: Vec<String>,
    pub state: String,
    pub working_secs: u64,
    pub queued: u32,
    pub prs: Vec<String>,
}

pub trait EventDispatcher {
    fn dispatch_session(&mut self, target_tag: &str, rule_id: &str, message: &str) -> bool;
    fn record_inbox(&mut self, event: &RoutedEvent);
}

pub struct RealDispatcher {
    pub state_root: PathBuf,
}

impl EventDispatcher for RealDispatcher {
    fn dispatch_session(&mut self, target_tag: &str, rule_id: &str, message: &str) -> bool {
        Command::new("decknix")
            .args([
                "session",
                "send",
                target_tag,
                "--when",
                "idle",
                "--notify",
                "--reason",
                rule_id,
                "-m",
                message,
            ])
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    }

    fn record_inbox(&mut self, event: &RoutedEvent) {
        let inbox = self.state_root.join("agent-inbox.jsonl");
        if let Some(parent) = inbox.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(&inbox) {
            let line = serde_json::json!({
                "timestamp": event.at,
                "source": "decknix-router",
                "rule": event.rule_id,
                "subject": event.subject,
                "intended_role": event.intended_role,
                "target": event.effective_target,
                "mode": event.mode,
                "message": event.message,
            });
            let _ = writeln!(f, "{}", line);
        }
        let summary_path = self.state_root.join("router/daily-summary.jsonl");
        if let Some(parent) = summary_path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(mut f) = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&summary_path)
        {
            if let Ok(s) = serde_json::to_string(event) {
                let _ = writeln!(f, "{}", s);
            }
        }
    }
}

pub fn effective_target_for(mode: RouterMode, intended_role: &str) -> String {
    match mode {
        RouterMode::Shadow => "coordinator".to_string(),
        RouterMode::Assist => {
            if intended_role == "shipper" {
                "coordinator".to_string()
            } else {
                intended_role.to_string()
            }
        }
        RouterMode::Active => intended_role.to_string(),
    }
}

pub fn resolve_coordinator_target(config: &RouterConfig, subject: &str) -> String {
    let lower = subject.to_ascii_lowercase();
    for (pattern, target) in &config.repo_coordinators {
        if !pattern.is_empty() && lower.contains(&pattern.to_ascii_lowercase()) {
            return target.clone();
        }
    }
    if config.default_coordinator.trim().is_empty() {
        "coordinator".to_string()
    } else {
        config.default_coordinator.clone()
    }
}

pub fn effective_target_for_subject(
    config: &RouterConfig,
    intended_role: &str,
    subject: &str,
) -> String {
    let role = effective_target_for(config.mode, intended_role);
    if role == "coordinator" {
        resolve_coordinator_target(config, subject)
    } else {
        role
    }
}

/// Evaluate hub feeds + live lanes and return newly triggered `RoutedEvent`s.
pub fn evaluate_feeds(
    config: &RouterConfig,
    state: &mut RouterState,
    wip_json: &Value,
    kargo_json: &Value,
    lanes: &[LiveLaneSnapshot],
    now: i64,
) -> Vec<RoutedEvent> {
    if !config.enabled {
        return Vec::new();
    }
    let mut events = Vec::new();
    let viewer = wip_json
        .get("viewer")
        .and_then(Value::as_str)
        .unwrap_or("");

    let acks_snapshot = state.acks.clone();
    let is_acked = |subject: &str, rule: Option<&str>, sha: Option<&str>, stage: Option<&str>| -> bool {
        acks_snapshot.iter().any(|a| a.matches(subject, rule, sha, stage, now))
    };

    let mut push_event = |rule_id: &str, subject: String, token: String, intended_role: &str, raw_msg: String| {
        if config.disabled_rules.contains(rule_id) {
            return;
        }
        if !state.should_fire(rule_id, &subject, &token, now, config.cooldown_secs) {
            return;
        }
        state.record(rule_id, &subject, &token, now);
        let eff = effective_target_for_subject(config, intended_role, &subject);
        let formatted_msg = if config.mode == RouterMode::Shadow && intended_role != "coordinator" {
            format!("[SHADOW ROUTER -> {}] {}", intended_role, raw_msg)
        } else {
            raw_msg
        };
        events.push(RoutedEvent {
            rule_id: rule_id.to_string(),
            subject,
            token,
            intended_role: intended_role.to_string(),
            effective_target: eff,
            mode: config.mode.as_str().to_string(),
            message: formatted_msg,
            at: now,
        });
    };

    // 1. Scan github-wip.json PRs
    if let Some(repos) = wip_json.get("repos").and_then(Value::as_array) {
        for repo_obj in repos {
            let repo_name = repo_obj.get("repo").and_then(Value::as_str).unwrap_or("");
            if !config.repo_in_scope(repo_name) {
                continue;
            }
            let Some(prs) = repo_obj.get("prs").and_then(Value::as_array) else {
                continue;
            };
            for pr in prs {
                let pr_state = pr.get("state").and_then(Value::as_str).unwrap_or("");
                if pr_state != "OPEN" {
                    continue;
                }
                let draft = pr.get("draft").and_then(Value::as_bool).unwrap_or(false);
                if draft {
                    continue;
                }
                let author = pr.get("author").and_then(Value::as_str).unwrap_or("");
                if !viewer.is_empty() && !author.eq_ignore_ascii_case(viewer) {
                    continue;
                }
                let num = pr.get("number").and_then(Value::as_u64).unwrap_or(0);
                let url = pr
                    .get("url")
                    .and_then(Value::as_str)
                    .map(String::from)
                    .unwrap_or_else(|| format!("https://github.com/{}/pull/{}", repo_name, num));
                let subject = format!("{}#{}", repo_name, num);
                let head_sha = pr
                    .get("head_sha")
                    .and_then(Value::as_str)
                    .unwrap_or("unknown");
                let ci_status = pr
                    .pointer("/ci/status")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let decision = pr
                    .get("review_decision")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let review_stale = pr
                    .get("review_stale")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let mergeable = pr
                    .get("mergeable")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let merge_state = pr
                    .get("merge_state")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let unres = pr
                    .get("unresolved_total")
                    .and_then(Value::as_u64)
                    .unwrap_or(0);
                let human_unres = pr
                    .get("human_unresolved")
                    .and_then(Value::as_u64)
                    .unwrap_or(0);
                let bot_unres_raw = pr
                    .get("bot_unresolved")
                    .and_then(Value::as_u64)
                    .unwrap_or(0);
                let human_said = pr
                    .get("human_said_something")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let i_replied_last = pr
                    .get("i_replied_last")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let needs_reply = pr
                    .get("needs_reply")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let has_approvers = pr
                    .get("approvers")
                    .and_then(Value::as_array)
                    .map(|a| !a.is_empty())
                    .unwrap_or(false);
                let has_actionable_comments = if i_replied_last && !needs_reply && human_unres == 0 && bot_unres_raw == 0 {
                    // Threads already replied to and awaiting external resolution (e.g. non-blocking nits).
                    false
                } else {
                    unres > 0 || human_said || needs_reply
                };

                // Rule A: pr.merge_ready -> shipper
                let is_clean_merge_ready = decision == "APPROVED"
                    && !review_stale
                    && ci_status == "pass"
                    && mergeable == "MERGEABLE"
                    && matches!(merge_state, "CLEAN" | "HAS_HOOKS")
                    && unres == 0
                    && !human_said;

                if is_clean_merge_ready {
                    if !is_acked(&subject, Some("pr.merge_ready"), Some(head_sha), None) {
                        push_event(
                            "pr.merge_ready",
                            subject.clone(),
                            format!("sha:{}", head_sha),
                            "shipper",
                            format!(
                                "[router: pr.merge_ready] {} is approved, green, and clean at {}. Re-check live state, check for freezes/incidents, and merge & ship per policy.",
                                url, head_sha
                            ),
                        );
                    }
                } else if (decision == "APPROVED" || (has_approvers && decision != "REVIEW_REQUIRED"))
                    && !review_stale
                    && has_actionable_comments
                {
                    // Rule B: pr.approved_with_comments -> shepherd
                    if !is_acked(&subject, Some("pr.approved_with_comments"), Some(head_sha), None) {
                        push_event(
                            "pr.approved_with_comments",
                            subject.clone(),
                            format!("sha:{}:unres:{}:said:{}", head_sha, unres, human_said),
                            "shepherd",
                            format!(
                                "[router: pr.approved_with_comments] {} is approved with {} unresolved thread(s). Classify blocking vs follow-up per policy, reply/resolve, then ship.",
                                url, unres
                            ),
                        );
                    }
                }

                // Rule C: pr.ci_red -> shepherd
                if ci_status == "fail" {
                    let failed_names: Vec<&str> = pr
                        .pointer("/ci/checks")
                        .and_then(Value::as_array)
                        .map(|arr| {
                            arr.iter()
                                .filter(|c| {
                                    matches!(
                                        c.get("conclusion").and_then(Value::as_str),
                                        Some("FAILURE" | "ERROR")
                                    )
                                })
                                .filter_map(|c| c.get("name").and_then(Value::as_str))
                                .collect()
                        })
                        .unwrap_or_default();
                    push_event(
                        "pr.ci_red",
                        subject.clone(),
                        format!("sha:{}", head_sha),
                        "shepherd",
                        format!(
                            "[router: pr.ci_red] {} has failing CI at {} ({}). Inspect failure and fix or re-run.",
                            url,
                            head_sha,
                            if failed_names.is_empty() {
                                "check failed".to_string()
                            } else {
                                failed_names.join(", ")
                            }
                        ),
                    );
                }

                // Rule D: pr.changes_requested -> shepherd
                if decision == "CHANGES_REQUESTED" {
                    push_event(
                        "pr.changes_requested",
                        subject.clone(),
                        format!("sha:{}", head_sha),
                        "shepherd",
                        format!(
                            "[router: pr.changes_requested] {} has CHANGES_REQUESTED at {}. Address blocking feedback, squash, push, and resolve threads.",
                            url, head_sha
                        ),
                    );
                }

                // Rule E: pr.approval_dismissed -> shepherd (gated on CI green + bots settled!)
                let bot_pending = pr
                    .get("bot_pending")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let bot_unres = pr
                    .get("bot_unresolved")
                    .and_then(Value::as_u64)
                    .unwrap_or(0);
                if review_stale && ci_status == "pass" && !bot_pending && bot_unres == 0 {
                    push_event(
                        "pr.approval_dismissed",
                        subject.clone(),
                        format!("sha:{}", head_sha),
                        "shepherd",
                        format!(
                            "[router: pr.approval_dismissed] {} had its prior approval invalidated at {}. HARD GATE: confirm all bots (Copilot, Augment, local review) and CI have settled on {} with 0 unresolved bot threads BEFORE re-requesting or notifying human reviewers.",
                            url, head_sha, head_sha
                        ),
                    );
                }
            }
        }
    }

    // 2. Scan kargo-stages.json (skip stale/expired-auth entries, out-of-scope repos,
    //    and collapse failures / prd_ready by `(repo, stage)` to eliminate per-PR floods).
    if let Some(prs) = kargo_json.get("prs").and_then(Value::as_array) {
        // Grouped maps: `(repo, stage)` -> `(Vec<pr_number>, newest_commit)`
        let mut failed_groups: BTreeMap<(String, String), (Vec<u64>, String)> = BTreeMap::new();
        let mut prd_ready_groups: BTreeMap<(String, String), (Vec<u64>, String)> = BTreeMap::new();

        for entry in prs {
            if entry.get("stale").and_then(Value::as_bool).unwrap_or(false) {
                continue;
            }
            let repo = entry.get("repo").and_then(Value::as_str).unwrap_or("");
            if !config.repo_in_scope(repo) {
                continue;
            }
            let num = entry.get("number").and_then(Value::as_u64).unwrap_or(0);
            let commit = entry
                .get("merge_commit")
                .and_then(Value::as_str)
                .unwrap_or("unknown");
            let subject = format!("{}#{}", repo, num);

            if let Some(wf) = entry.get("build_failed").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                if !is_acked(&subject, Some("kargo.build_failed"), Some(commit), None) {
                    let run_url = entry
                        .get("build_failed_url")
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    push_event(
                        "kargo.build_failed",
                        subject.clone(),
                        format!("commit:{}:build:{}", commit, wf),
                        "coordinator",
                        format!(
                            "[router: kargo.build_failed] {} post-merge build `{}` failed at commit {}{}. No Kargo freight was produced.",
                            subject,
                            wf,
                            commit,
                            if run_url.is_empty() { String::new() } else { format!(" ({})", run_url) }
                        ),
                    );
                }
            }

            let stages: Vec<&str> = entry
                .get("stages")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();
            let reached: BTreeSet<&str> = entry
                .get("reached")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();
            let promoting: BTreeSet<&str> = entry
                .get("promoting")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();
            let verifying: BTreeSet<&str> = entry
                .get("verifying")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();
            let manual: BTreeSet<&str> = entry
                .get("manual")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();
            let failed: Vec<&str> = entry
                .get("failed")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();

            let already_in_final = stages.last().map(|s| reached.contains(s)).unwrap_or(false);

            for st in &failed {
                // Skip already-shipped PRs if an earlier stage is failing on a newer freight
                if already_in_final && !st.contains("prd") {
                    continue;
                }
                if is_acked(&subject, None, Some(commit), Some(st)) {
                    continue;
                }
                let grp = failed_groups
                    .entry((repo.to_string(), (*st).to_string()))
                    .or_insert_with(|| (Vec::new(), commit.to_string()));
                if num > 0 && !grp.0.contains(&num) {
                    grp.0.push(num);
                }
                // Track highest PR number's commit as the freight signature
                if grp.0.iter().copied().max() == Some(num) {
                    grp.1 = commit.to_string();
                }
            }

            if !already_in_final {
                if let Some(&next_stage) = stages.iter().find(|&&s| !reached.contains(s)) {
                    let already_in_flight = promoting.contains(next_stage) || verifying.contains(next_stage);
                    if manual.contains(next_stage)
                        && next_stage.contains("prd")
                        && !already_in_flight
                        && !is_acked(&subject, Some("kargo.prd_ready"), Some(commit), Some(next_stage))
                        && !is_acked(&subject, None, None, Some(next_stage))
                    {
                        let grp = prd_ready_groups
                            .entry((repo.to_string(), next_stage.to_string()))
                            .or_insert_with(|| (Vec::new(), commit.to_string()));
                        if num > 0 && !grp.0.contains(&num) {
                            grp.0.push(num);
                        }
                        if grp.0.iter().copied().max() == Some(num) {
                            grp.1 = commit.to_string();
                        }
                    }
                }
            }
        }

        // Emit ONE collapsed alert per `(repo, failed_stage)`
        for ((repo, stage), (mut pr_nums, latest_commit)) in failed_groups {
            pr_nums.sort_unstable();
            let stage_subj = format!("{}:{}", repo, stage);
            let pr_list = pr_nums.iter().map(|n| format!("#{n}")).collect::<Vec<_>>().join(", ");
            if is_acked(&stage_subj, None, Some(&latest_commit), Some(&stage)) {
                continue;
            }
            if stage.contains("prd") {
                push_event(
                    "kargo.stage_failed",
                    stage_subj,
                    format!("freight:{}:stage:{}:failed", latest_commit, stage),
                    "coordinator",
                    format!(
                        "[router: kargo.stage_failed] {} failed production Kargo stage `{}` (PRs: {}, latest commit {}). Production re-verify and promotion are human-gated.",
                        repo, stage, pr_list, latest_commit
                    ),
                );
            } else {
                push_event(
                    "kargo.dev_stg_reverify",
                    stage_subj,
                    format!("freight:{}:stage:{}:failed", latest_commit, stage),
                    "shipper",
                    format!(
                        "[router: kargo.dev_stg_reverify] {} failed non-prd Kargo stage `{}` (PRs: {}, latest commit {}). Check that GKE pods are healthy and RepoSync has been idle; if so, re-run `kargo verify stage` (do NOT promote any stage; dev/stg auto-promote and prd is human-gated) and send evidence to coordinator.",
                        repo, stage, pr_list, latest_commit
                    ),
                );
            }
        }

        // Emit ONE collapsed alert per `(repo, manual_prd_stage)`
        for ((repo, stage), (mut pr_nums, latest_commit)) in prd_ready_groups {
            pr_nums.sort_unstable();
            let stage_subj = format!("{}:{}", repo, stage);
            let pr_list = pr_nums.iter().map(|n| format!("#{n}")).collect::<Vec<_>>().join(", ");
            if is_acked(&stage_subj, Some("kargo.prd_ready"), Some(&latest_commit), Some(&stage))
                || is_acked(&stage_subj, None, None, Some(&stage))
            {
                continue;
            }
            // Production promotion is ALWAYS reserved for the human/coordinator, NEVER shipper
            push_event(
                "kargo.prd_ready",
                stage_subj,
                format!("freight:{}:stage:{}", latest_commit, stage),
                "coordinator",
                format!(
                    "[router: kargo.prd_ready] {} ({}) has reached pre-production stages and is awaiting human approval to promote manual stage `{}` (or `decknix router ack {} --stage {} --reason ...` if not applicable).",
                    repo, pr_list, stage, format!("{}#{}", repo, pr_nums.last().copied().unwrap_or(0)), stage
                ),
            );
        }
    }

    // 3. Scan live lanes for blocked turns or dead sessions with open work
    for lane in lanes {
        if lane.state == "working"
            && lane.working_secs >= config.blocked_turn_secs
            && lane.queued > 0
        {
            push_event(
                "lane.blocked_turn",
                lane.buffer.clone(),
                format!("queued:{}:bucket:{}", lane.queued, lane.working_secs / 600),
                "coordinator",
                format!(
                    "[router: lane.blocked_turn] Lane {} has been in `working` state for {}m with {} queued message(s). Consider reassigning work or checking for a foreground poll loop.",
                    lane.buffer,
                    lane.working_secs / 60,
                    lane.queued
                ),
            );
        }
        if matches!(lane.state.as_str(), "killed" | "netfail" | "dead") && !lane.prs.is_empty() {
            push_event(
                "lane.dead_with_work",
                lane.buffer.clone(),
                format!("state:{}:prs:{}", lane.state, lane.prs.join(",")),
                "coordinator",
                format!(
                    "[router: lane.dead_with_work] Lane {} is `{}` while owning PR(s) [{}]. Resume the lane or reassign.",
                    lane.buffer,
                    lane.state,
                    lane.prs.join(", ")
                ),
            );
        }
    }

    events
}

const ALL_RULES: &[&str] = &[
    "pr.merge_ready",
    "pr.approved_with_comments",
    "pr.ci_red",
    "pr.changes_requested",
    "pr.approval_dismissed",
    "kargo.build_failed",
    "kargo.dev_stg_reverify",
    "kargo.stage_failed",
    "kargo.prd_ready",
    "lane.blocked_turn",
    "lane.dead_with_work",
];

fn extract_ticket_key(title: &str, branch: &str) -> Option<String> {
    for src in [title, branch] {
        for word in src.split(|c: char| !c.is_ascii_alphanumeric() && c != '-') {
            if let Some((prefix, num)) = word.split_once('-') {
                if prefix.len() >= 2
                    && prefix.chars().all(|c| c.is_ascii_alphabetic())
                    && !num.is_empty()
                    && num.chars().all(|c| c.is_ascii_digit())
                {
                    return Some(format!("{}-{}", prefix.to_ascii_uppercase(), num));
                }
            }
        }
    }
    None
}

fn format_iso8601(epoch: i64) -> String {
    chrono::DateTime::from_timestamp(epoch, 0)
        .map(|dt| dt.format("%Y-%m-%dT%H:%M:%SZ").to_string())
        .unwrap_or_else(|| "1970-01-01T00:00:00Z".to_string())
}

/// Build the `PipelineFeed` (`~/.config/decknix/hub/pipeline.json`) from current hub feeds,
/// live lanes, and `RouterState`, updating stage transition history and retaining `done` items for 24h.
pub fn build_pipeline_feed(
    config: &RouterConfig,
    state: &mut RouterState,
    wip_json: &Value,
    kargo_json: &Value,
    lanes: &[LiveLaneSnapshot],
    now: i64,
) -> PipelineFeed {
    let now_iso = format_iso8601(now);
    let viewer = wip_json.get("viewer").and_then(Value::as_str).unwrap_or("");
    let mut active_ids = BTreeSet::new();

    // Map PR key (`repo#num`) to Kargo entry
    let mut kargo_by_pr: BTreeMap<String, &Value> = BTreeMap::new();
    if let Some(kprs) = kargo_json.get("prs").and_then(Value::as_array) {
        for entry in kprs {
            let repo = entry.get("repo").and_then(Value::as_str).unwrap_or("");
            let num = entry.get("number").and_then(Value::as_u64).unwrap_or(0);
            if !repo.is_empty() && num > 0 {
                kargo_by_pr.insert(format!("{}#{}", repo.to_ascii_lowercase(), num), entry);
            }
        }
    }

    if let Some(repos) = wip_json.get("repos").and_then(Value::as_array) {
        for repo_obj in repos {
            let repo_name = repo_obj.get("repo").and_then(Value::as_str).unwrap_or("");
            if !config.repo_in_scope(repo_name) {
                continue;
            }
            let Some(prs) = repo_obj.get("prs").and_then(Value::as_array) else {
                continue;
            };
            for pr in prs {
                let pr_state = pr.get("state").and_then(Value::as_str).unwrap_or("");
                let draft = pr.get("draft").and_then(Value::as_bool).unwrap_or(false);
                if draft {
                    continue;
                }
                let author = pr.get("author").and_then(Value::as_str).unwrap_or("");
                if !viewer.is_empty() && !author.is_empty() && !author.eq_ignore_ascii_case(viewer) {
                    continue;
                }
                let num = pr.get("number").and_then(Value::as_u64).unwrap_or(0);
                let title = pr.get("title").and_then(Value::as_str).unwrap_or("").to_string();
                let branch = pr.get("branch").and_then(Value::as_str).unwrap_or("");
                let url = pr.get("url").and_then(Value::as_str).map(String::from);
                let pr_ref = format!("{}#{}", repo_name, num);
                let id = format!("pr:{}", pr_ref);
                let ci_status = pr.pointer("/ci/status").and_then(Value::as_str).unwrap_or("");
                let decision = pr.get("review_decision").and_then(Value::as_str).unwrap_or("");
                let review_stale = pr.get("review_stale").and_then(Value::as_bool).unwrap_or(false);
                let mergeable = pr.get("mergeable").and_then(Value::as_str).unwrap_or("");
                let merge_state = pr.get("merge_state").and_then(Value::as_str).unwrap_or("");
                let unres = pr.get("unresolved_total").and_then(Value::as_u64).unwrap_or(0);
                let human_unres = pr.get("human_unresolved").and_then(Value::as_u64).unwrap_or(0);
                let bot_unres_raw = pr.get("bot_unresolved").and_then(Value::as_u64).unwrap_or(0);
                let human_said = pr.get("human_said_something").and_then(Value::as_bool).unwrap_or(false);
                let i_replied_last = pr.get("i_replied_last").and_then(Value::as_bool).unwrap_or(false);
                let needs_reply = pr.get("needs_reply").and_then(Value::as_bool).unwrap_or(false);
                let head_sha = pr.get("head_sha").and_then(Value::as_str).unwrap_or("");
                let has_actionable_comments = if i_replied_last && !needs_reply && human_unres == 0 && bot_unres_raw == 0 {
                    false
                } else {
                    unres > 0 || human_said || needs_reply
                };

                let kentry = kargo_by_pr.get(&pr_ref.to_ascii_lowercase()).copied();
                let kentry_stale = kentry
                    .and_then(|ke| ke.get("stale"))
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                if pr_state == "MERGED" && kentry_stale {
                    // Kargo auth/poll failed for this repo; do not fabricate phantom `shipping` rows
                    // from empty `reached: []`.
                    continue;
                }
                let (stage, role, last_event, next_action, blocked_reason, stuck_reason) =
                    if pr_state == "MERGED" {
                        if let Some(ke) = kentry {
                            let build_failed = ke
                                .get("build_failed")
                                .and_then(Value::as_str)
                                .filter(|s| !s.is_empty());
                            let no_deploy = ke
                                .get("no_deploy")
                                .and_then(Value::as_str)
                                .filter(|s| !s.is_empty());
                            let failed: Vec<&str> = ke
                                .get("failed")
                                .and_then(Value::as_array)
                                .map(|a| a.iter().filter_map(Value::as_str).collect())
                                .unwrap_or_default();
                            let stages: Vec<&str> = ke
                                .get("stages")
                                .and_then(Value::as_array)
                                .map(|a| a.iter().filter_map(Value::as_str).collect())
                                .unwrap_or_default();
                            let reached: BTreeSet<&str> = ke
                                .get("reached")
                                .and_then(Value::as_array)
                                .map(|a| a.iter().filter_map(Value::as_str).collect())
                                .unwrap_or_default();
                            let promoting: BTreeSet<&str> = ke
                                .get("promoting")
                                .and_then(Value::as_array)
                                .map(|a| a.iter().filter_map(Value::as_str).collect())
                                .unwrap_or_default();
                            let verifying: BTreeSet<&str> = ke
                                .get("verifying")
                                .and_then(Value::as_array)
                                .map(|a| a.iter().filter_map(Value::as_str).collect())
                                .unwrap_or_default();
                            let manual: BTreeSet<&str> = ke
                                .get("manual")
                                .and_then(Value::as_array)
                                .map(|a| a.iter().filter_map(Value::as_str).collect())
                                .unwrap_or_default();
                            let remaining_unacked = stages
                                .iter()
                                .copied()
                                .find(|&s| !reached.contains(s) && !state.is_acked(&pr_ref, None, None, Some(s), now));
                            if no_deploy.is_some() {
                                ("done", "shipper", "pr.merged", "no deploy needed", None, None)
                            } else if let Some(wf) = build_failed {
                                (
                                    "blocked",
                                    "coordinator",
                                    "kargo.build_failed",
                                    "fix failing post-merge build",
                                    Some(format!("post-merge `{}` failed (no freight)", wf)),
                                    None,
                                )
                            } else if !failed.is_empty() && !stages.last().map(|s| reached.contains(s)).unwrap_or(false) {
                                (
                                    "blocked",
                                    "verifier",
                                    "kargo.stage_failed",
                                    "inspect failed Kargo stage",
                                    Some(format!("Kargo failed: {}", failed.join(", "))),
                                    Some("kargo failed, needs verifier".to_string()),
                                )
                            } else if stages.last().map(|s| reached.contains(s)).unwrap_or(false)
                                || remaining_unacked.is_none()
                            {
                                // Already verified in the final (production) stage, or every
                                // remaining stage was explicitly acked not-applicable.
                                ("done", "shipper", "kargo.verified", "close Jira card", None, None)
                            } else if let Some(next_st) = remaining_unacked {
                                if promoting.contains(next_st) || verifying.contains(next_st) {
                                    (
                                        "shipping",
                                        "shipper",
                                        "kargo.pr_open",
                                        "promoted; awaiting GitOps PR / verification",
                                        None,
                                        None,
                                    )
                                } else if manual.contains(next_st) && next_st.contains("prd") {
                                    (
                                        "waiting-human",
                                        "coordinator",
                                        "kargo.prd_ready",
                                        "human go for prd promotion",
                                        None,
                                        None,
                                    )
                                } else {
                                    let no_freight_stuck = if reached.is_empty() {
                                        pr.get("updated")
                                            .and_then(Value::as_str)
                                            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                                            .map(|dt| now - dt.timestamp())
                                            .filter(|&age| age >= 2700)
                                            .map(|age| {
                                                if age >= 3600 {
                                                    format!("no freight built after {}h", age / 3600)
                                                } else {
                                                    format!("no freight built after {}m", age / 60)
                                                }
                                            })
                                    } else {
                                        None
                                    };
                                    (
                                        "shipping",
                                        "shipper",
                                        "kargo.promoting",
                                        "watch Kargo verification",
                                        None,
                                        no_freight_stuck,
                                    )
                                }
                            } else {
                                ("done", "shipper", "kargo.verified", "close Jira card", None, None)
                            }
                        } else {
                            ("done", "shipper", "pr.merged", "verified", None, None)
                        }
                    } else if pr_state == "OPEN" {
                        if mergeable == "CONFLICTING" {
                            (
                                "blocked",
                                "shepherd",
                                "pr.conflict",
                                "rebase onto base branch",
                                Some("merge conflict".to_string()),
                                None,
                            )
                        } else if ci_status == "fail" {
                            (
                                "blocked",
                                "shepherd",
                                "pr.ci_red",
                                "fix failing CI check",
                                Some("CI red".to_string()),
                                None,
                            )
                        } else if decision == "CHANGES_REQUESTED" {
                            (
                                "processing",
                                "shepherd",
                                "pr.changes_requested",
                                "address review changes",
                                None,
                                None,
                            )
                        } else if decision == "APPROVED"
                            && !review_stale
                            && ci_status == "pass"
                            && mergeable == "MERGEABLE"
                            && matches!(merge_state, "CLEAN" | "HAS_HOOKS")
                            && unres == 0
                            && !human_said
                            && !state.is_acked(&pr_ref, Some("pr.merge_ready"), Some(head_sha), None, now)
                        {
                            (
                                "queued",
                                "shipper",
                                "pr.merge_ready",
                                "re-check live & merge",
                                None,
                                None,
                            )
                        } else if has_actionable_comments
                            && !state.is_acked(&pr_ref, Some("pr.approved_with_comments"), Some(head_sha), None, now)
                        {
                            (
                                "queued",
                                "shepherd",
                                "pr.approved_with_comments",
                                "reply & resolve threads",
                                None,
                                None,
                            )
                        } else {
                            (
                                "waiting-human",
                                "coordinator",
                                "pr.awaiting_review",
                                "await human review",
                                None,
                                None,
                            )
                        }
                    } else {
                        continue;
                    };

                active_ids.insert(id.clone());
                let lane_match = lanes
                    .iter()
                    .find(|l| l.prs.iter().any(|p| p.eq_ignore_ascii_case(&pr_ref)))
                    .and_then(|l| l.tags.iter().find(|t| t.starts_with("lane-")).cloned());

                let pr_updated_iso = pr
                    .get("updated")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| now_iso.clone());
                let default_stage_ts = if stage == "done" {
                    pr_updated_iso.clone()
                } else {
                    now_iso.clone()
                };
                let prev = state.items.get(&id).cloned();
                let (since, entered_stage_at, mut history) = match prev {
                    Some(ref old) => {
                        let mut h = old.history.clone();
                        let entered = if old.stage != stage {
                            h.push(PipelineHistoryEntry {
                                stage: stage.to_string(),
                                at: default_stage_ts.clone(),
                                by: role.to_string(),
                            });
                            default_stage_ts.clone()
                        } else if stage == "done" && old.entered_stage_at == old.since {
                            pr_updated_iso.clone()
                        } else {
                            old.entered_stage_at.clone()
                        };
                        (old.since.clone(), entered, h)
                    }
                    None => (
                        default_stage_ts.clone(),
                        default_stage_ts.clone(),
                        vec![PipelineHistoryEntry {
                            stage: stage.to_string(),
                            at: default_stage_ts,
                            by: role.to_string(),
                        }],
                    ),
                };
                if history.len() > 8 {
                    let drop = history.len() - 8;
                    history.drain(0..drop);
                }

                state.items.insert(
                    id.clone(),
                    PipelineItem {
                        id,
                        kind: "pr".to_string(),
                        repo: repo_name.to_string(),
                        number: Some(num),
                        key: extract_ticket_key(&title, branch),
                        title,
                        stage: stage.to_string(),
                        role: role.to_string(),
                        lane: lane_match,
                        since,
                        entered_stage_at,
                        history,
                        last_event: last_event.to_string(),
                        next_action: next_action.to_string(),
                        blocked_reason,
                        stuck_reason,
                        links: PipelineLinks { url },
                    },
                );
            }
        }
    }

    // Retain `done` items for 24h (86400s); drop disappeared non-done items
    state.items.retain(|id, item| {
        if item.stage == "done" {
            if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(&item.entered_stage_at) {
                return now - dt.timestamp() <= 86400;
            }
            return false;
        }
        active_ids.contains(id)
    });

    let mut counts = BTreeMap::new();
    for st in [
        "detected",
        "queued",
        "claimed",
        "processing",
        "waiting-human",
        "shipping",
        "done",
        "blocked",
    ] {
        counts.insert(st.to_string(), 0);
    }
    let mut items: Vec<PipelineItem> = state.items.values().cloned().collect();
    items.sort_by_key(|it| {
        let rank = match it.stage.as_str() {
            "blocked" => 0,
            "waiting-human" => 1,
            "queued" => 2,
            "claimed" => 3,
            "processing" => 4,
            "shipping" => 5,
            "detected" => 6,
            "done" => 7,
            _ => 8,
        };
        (rank, it.id.clone())
    });
    for item in &items {
        *counts.entry(item.stage.clone()).or_insert(0) += 1;
    }

    let pipeline_lanes: Vec<PipelineLane> = lanes
        .iter()
        .map(|l| {
            let role = l
                .tags
                .iter()
                .find(|t| {
                    matches!(
                        t.as_str(),
                        "shipper" | "shepherd" | "builder" | "verifier" | "researcher" | "coordinator"
                    )
                })
                .cloned()
                .unwrap_or_else(|| "builder".to_string());
            let tag = l
                .tags
                .iter()
                .find(|t| t.starts_with("lane-"))
                .cloned()
                .unwrap_or_else(|| role.clone());
            PipelineLane {
                tag,
                buffer: l.buffer.clone(),
                role,
                engine: "v8".to_string(),
                state: l.state.clone(),
                since: format_iso8601(now - l.working_secs as i64),
                queued: l.queued,
            }
        })
        .collect();

    let rules: Vec<PipelineRuleStatus> = ALL_RULES
        .iter()
        .map(|r| PipelineRuleStatus {
            name: (*r).to_string(),
            enabled: config.enabled && !config.disabled_rules.contains(*r),
        })
        .collect();

    let kargo_warning = kargo_json
        .get("errors")
        .and_then(Value::as_array)
        .and_then(|a| a.first())
        .and_then(Value::as_str)
        .map(|s| {
            if s.to_ascii_lowercase().contains("login expired") {
                "Kargo login expired (run `decknix login kargo`)".to_string()
            } else {
                s.chars().take(80).collect()
            }
        });

    PipelineFeed {
        version: 1,
        mode: config.mode.as_str().to_string(),
        interval_secs: config.interval_secs,
        updated: now_iso,
        kargo_warning,
        counts,
        items,
        lanes: pipeline_lanes,
        rules,
    }
}

pub fn write_pipeline_feed(hub_dir: &Path, feed: &PipelineFeed) -> anyhow::Result<PathBuf> {
    fs::create_dir_all(hub_dir)?;
    let final_path = hub_dir.join("pipeline.json");
    let tmp_path = hub_dir.join("pipeline.json.tmp");
    fs::write(&tmp_path, serde_json::to_string_pretty(feed)?)?;
    fs::rename(&tmp_path, &final_path)?;
    Ok(final_path)
}
pub fn execute_events(events: &[RoutedEvent], dispatcher: &mut dyn EventDispatcher, dry_run: bool) -> usize {
    if dry_run {
        return 0;
    }
    let mut sent = 0;
    for ev in events {
        let _ = dispatcher.dispatch_session(&ev.effective_target, &ev.rule_id, &ev.message);
        dispatcher.record_inbox(ev);
        sent += 1;
    }
    sent
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DailySummary {
    pub total_events: usize,
    pub by_rule: BTreeMap<String, usize>,
    pub by_intended_role: BTreeMap<String, usize>,
    pub events: Vec<RoutedEvent>,
}

pub fn summarize_events(events: &[RoutedEvent]) -> DailySummary {
    let mut by_rule = BTreeMap::new();
    let mut by_role = BTreeMap::new();
    for e in events {
        *by_rule.entry(e.rule_id.clone()).or_insert(0) += 1;
        *by_role.entry(e.intended_role.clone()).or_insert(0) += 1;
    }
    DailySummary {
        total_events: events.len(),
        by_rule,
        by_intended_role: by_role,
        events: events.to_vec(),
    }
}

fn now_epoch() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn default_dirs() -> (PathBuf, PathBuf) {
    let home = dirs::home_dir().unwrap_or_default();
    let config_dir = home.join(".config/decknix");
    let state_root = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".local/state"))
        .join("decknix");
    (config_dir, state_root)
}

pub fn load_live_lanes(sessions_dir: &Path, now: i64) -> Vec<LiveLaneSnapshot> {
    let Ok(entries) = fs::read_dir(sessions_dir) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        if path
            .file_name()
            .and_then(|n| n.to_str())
            .map(|n| n.starts_with('_'))
            .unwrap_or(false)
        {
            continue;
        }
        let Ok(raw) = fs::read_to_string(&path) else {
            continue;
        };
        let Ok(val) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        let state = val.get("state").and_then(Value::as_str).unwrap_or("idle").to_string();
        let status = val.get("status").and_then(Value::as_str).unwrap_or("");
        if state == "dead" || status == "killed" {
            continue;
        }
        let tags: Vec<String> = val
            .get("tags")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).map(String::from).collect())
            .unwrap_or_default();
        let is_lane_or_role = tags.iter().any(|t| {
            t.starts_with("lane-")
                || matches!(
                    t.as_str(),
                    "shipper" | "builder" | "shepherd" | "verifier" | "researcher" | "coordinator"
                )
        });
        if !is_lane_or_role {
            continue;
        }
        let id = val.get("id").and_then(Value::as_str).unwrap_or("").to_string();
        let buffer = val.get("buffer").and_then(Value::as_str).unwrap_or("").to_string();
        let since_ts = val
            .get("busy_since")
            .and_then(Value::as_i64)
            .or_else(|| val.get("state_since").and_then(Value::as_i64))
            .or_else(|| val.get("last_activity").and_then(Value::as_i64));
        let working_secs = since_ts.map(|ts| (now - ts).max(0) as u64).unwrap_or(0);
        let queued = match val.get("queued") {
            Some(Value::Number(n)) => n.as_u64().unwrap_or(0) as u32,
            Some(Value::Object(m)) => {
                let c = m.get("compose").and_then(Value::as_u64).unwrap_or(0);
                let d = m.get("dispatch").and_then(Value::as_u64).unwrap_or(0);
                (c + d) as u32
            }
            _ => 0,
        };
        out.push(LiveLaneSnapshot {
            id,
            buffer,
            tags,
            state,
            working_secs,
            queued,
            prs: Vec::new(),
        });
    }
    out.sort_by(|a, b| a.buffer.cmp(&b.buffer));
    out
}

/// Extract numbered options (`1. ...`, `2. ...`) from an `asking` session tail.
pub fn parse_asking_options(tail: &str) -> Vec<Value> {
    let mut opts = Vec::new();
    for line in tail.lines() {
        let trimmed = line.trim();
        let mut chars = trimmed.chars();
        let Some(first) = chars.next() else { continue };
        if !first.is_ascii_digit() || first == '0' {
            continue;
        }
        let rest = chars.as_str();
        let Some(body) = rest.strip_prefix(". ").or_else(|| rest.strip_prefix(") ")) else {
            continue;
        };
        let recommended = body.to_ascii_lowercase().contains("[recommended]");
        let label = body
            .replace("[recommended]", "")
            .replace("[RECOMMENDED]", "")
            .trim()
            .to_string();
        opts.push(serde_json::json!({
            "key": first.to_string(),
            "label": label,
            "recommended": recommended,
            "destructive": body.to_ascii_lowercase().contains("irreversible") || body.to_ascii_lowercase().contains("destructive"),
        }));
    }
    if opts.is_empty() {
        opts.push(serde_json::json!({"key": "yes", "label": "Approve / proceed", "recommended": false, "destructive": false}));
        opts.push(serde_json::json!({"key": "no", "label": "Hold / cancel", "recommended": false, "destructive": false}));
    }
    opts
}

fn short_sha8(s: &str) -> String {
    use sha2::{Digest, Sha256};
    let mut h = Sha256::new();
    h.update(s.as_bytes());
    h.finalize()[..4]
        .iter()
        .map(|b| format!("{:02x}", b))
        .collect()
}

/// Publish human-gated router events and live `asking` (`CHOOSE ONE`) sessions
/// into the Agent Conductor SQLite EventBus, auto-expiring resolved asks, and
/// atomically exporting `~/.config/decknix/hub/conductor-summary.json`.
pub fn sync_decisions_to_bus(
    bus: &crate::bus::SqliteEventBus,
    events: &[RoutedEvent],
    sessions_dir: &Path,
    hub_dir: &Path,
    now: i64,
) -> anyhow::Result<usize> {
    use crate::bus::{EventBus, NewPacket};
    let mut published = 0usize;

    // 1. Human-gated router events
    for ev in events {
        let (channel, priority, title, options, on_answer) = match ev.rule_id.as_str() {
            "kargo.prd_ready" => (
                "ships",
                1,
                format!("Production promotion ready: {}", ev.subject),
                serde_json::json!([
                    {"key": "promote", "label": "Promote to production", "recommended": false, "destructive": true},
                    {"key": "hold", "label": "Hold in staging", "recommended": true, "destructive": false},
                    {"key": "ack", "label": "Acknowledge / dismiss alert", "recommended": false, "destructive": false}
                ]),
                serde_json::json!({
                    "choices": {
                        "promote": { "kind": "session_send", "session_id": ev.effective_target, "message": format!("User approved production promotion for {}: proceed with prd promotion and verify.", ev.subject) },
                        "ack": { "kind": "router_ack", "subject": ev.subject, "rule": "kargo.prd_ready" }
                    }
                }),
            ),
            "kargo.stage_failed" | "kargo.build_failed" => {
                let is_prd = ev.message.to_ascii_lowercase().contains("-prd");
                (
                    if is_prd { "incidents" } else { "ships" },
                    if is_prd { 0 } else { 2 },
                    format!("Delivery failure: {}", ev.subject),
                    serde_json::json!([
                        {"key": "investigate", "label": "Investigate failure via lane", "recommended": true, "destructive": false},
                        {"key": "ack", "label": "Acknowledge / silence alert", "recommended": false, "destructive": false}
                    ]),
                    serde_json::json!({
                        "choices": {
                            "investigate": { "kind": "session_send", "session_id": ev.effective_target, "message": format!("Investigate {}: {}", ev.subject, ev.message) },
                            "ack": { "kind": "router_ack", "subject": ev.subject, "rule": ev.rule_id }
                        }
                    }),
                )
            }
            "pr.approved_with_comments" => (
                "pr-reviews",
                1,
                format!("Approved with comments: {}", ev.subject),
                serde_json::json!([
                    {"key": "ship", "label": "Ship now + follow-up PR for nits", "recommended": true, "destructive": false},
                    {"key": "fix", "label": "Fix comments in this PR", "recommended": false, "destructive": false},
                    {"key": "ack", "label": "Acknowledge (already handled)", "recommended": false, "destructive": false}
                ]),
                serde_json::json!({
                    "choices": {
                        "ship": { "kind": "session_send", "session_id": ev.effective_target, "message": format!("Classify comments on {} as non-blocking follow-ups, reply/resolve, and ship.", ev.subject) },
                        "fix": { "kind": "session_send", "session_id": ev.effective_target, "message": format!("Fix remaining review comments in {} before merging.", ev.subject) },
                        "ack": { "kind": "router_ack", "subject": ev.subject, "rule": "pr.approved_with_comments" }
                    }
                }),
            ),
            "lane.blocked_turn" => (
                "lanes",
                1,
                format!("Lane blocked >30m: {}", ev.subject),
                serde_json::json!([
                    {"key": "nudge", "label": "Nudge lane for status", "recommended": true, "destructive": false},
                    {"key": "ack", "label": "Acknowledge (known long run)", "recommended": false, "destructive": false}
                ]),
                serde_json::json!({
                    "choices": {
                        "nudge": { "kind": "session_send", "session_id": ev.subject, "message": "Status check: you have been in a single turn >30m. Report progress or blockers." },
                        "ack": { "kind": "router_ack", "subject": ev.subject, "rule": "lane.blocked_turn" }
                    }
                }),
            ),
            _ => continue,
        };
        let cid = format!("router:{}:{}:{}", ev.rule_id, ev.subject, short_sha8(&ev.message));
        let rec = bus.publish(NewPacket {
            topic: "decisions".to_string(),
            partition_key: ev.subject.clone(),
            parent_id: None,
            correlation_id: Some(cid),
            kind: "decision".to_string(),
            schema_version: 1,
            priority,
            channel: Some(channel.to_string()),
            tags: vec![ev.rule_id.clone(), ev.intended_role.clone()],
            payload: serde_json::json!({
                "title": title,
                "context": ev.message,
                "rule_id": ev.rule_id,
                "subject": ev.subject,
                "options": options,
                "on_answer": on_answer,
            }),
        })?;
        if !rec.deduplicated {
            published += 1;
        }
    }

    // 2. Live `asking` sessions (CHOOSE ONE / human decisions)
    let mut active_ask_cids = std::collections::HashSet::new();
    if let Ok(entries) = fs::read_dir(sessions_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            if path
                .file_name()
                .and_then(|n| n.to_str())
                .map(|n| n.starts_with('_'))
                .unwrap_or(false)
            {
                continue;
            }
            let Ok(raw) = fs::read_to_string(&path) else {
                continue;
            };
            let Ok(val) = serde_json::from_str::<Value>(&raw) else {
                continue;
            };
            let state = val.get("state").and_then(Value::as_str).unwrap_or("");
            if state != "asking" {
                continue;
            }
            let id = val.get("id").and_then(Value::as_str).unwrap_or("");
            let tail = val.get("tail").and_then(Value::as_str).unwrap_or("").trim();
            if id.is_empty() || tail.is_empty() {
                continue;
            }
            let buffer = val.get("buffer").and_then(Value::as_str).unwrap_or(id);
            let tags: Vec<String> = val
                .get("tags")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).map(String::from).collect())
                .unwrap_or_default();
            let cid = format!("ask:{}:{}", id, short_sha8(tail));
            active_ask_cids.insert(cid.clone());
            let options = parse_asking_options(tail);
            let short_id = if id.len() >= 8 { &id[..8] } else { id };
            let rec = bus.publish(NewPacket {
                topic: "decisions".to_string(),
                partition_key: format!("session:{}", short_id),
                parent_id: None,
                correlation_id: Some(cid),
                kind: "decision".to_string(),
                schema_version: 1,
                priority: 1,
                channel: Some("decisions".to_string()),
                tags,
                payload: serde_json::json!({
                    "title": format!("{} needs your decision", buffer),
                    "context": tail,
                    "session_id": id,
                    "buffer": buffer,
                    "options": options,
                    "on_answer": {
                        "kind": "session_send",
                        "session_id": id,
                        "reason": "conductor-decision"
                    }
                }),
            })?;
            if !rec.deduplicated {
                published += 1;
            }
        }
    }
    let _ = bus.expire_stale_decisions("ask:", &active_ask_cids);
    let _ = bus.export_summary(hub_dir, now);
    Ok(published)
}

pub fn run(action: RouterAction) -> anyhow::Result<i32> {
    let (config_dir, state_root) = default_dirs();
    let router_state_dir = state_root.join("router");
    match action {
        RouterAction::Tick(args) => {
            use chrono::Timelike;
            let mut cfg = RouterConfig::load(&config_dir);
            if let Some(m) = args.mode {
                cfg.mode = m;
            } else {
                cfg.mode = cfg.effective_mode_at(chrono::Local::now().hour());
            }
            let mut state = RouterState::load(&router_state_dir);
            let wip_json: Value = fs::read_to_string(config_dir.join("hub/github-wip.json"))
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or(Value::Null);
            let kargo_json: Value = fs::read_to_string(config_dir.join("hub/kargo-stages.json"))
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or(Value::Null);
            let now = now_epoch();
            let lanes = load_live_lanes(&state_root.join("sessions"), now);
            let events = evaluate_feeds(&cfg, &mut state, &wip_json, &kargo_json, &lanes, now);
            let feed = build_pipeline_feed(&cfg, &mut state, &wip_json, &kargo_json, &lanes, now);
            let mut dispatcher = RealDispatcher {
                state_root: state_root.clone(),
            };
            let _ = execute_events(&events, &mut dispatcher, args.dry_run);
            if !args.dry_run {
                let _ = write_pipeline_feed(&config_dir.join("hub"), &feed);
                state.save(&router_state_dir)?;
                let (bus_db, _) = crate::bus::default_bus_paths();
                if let Ok(bus) = crate::bus::SqliteEventBus::open(&bus_db) {
                    let _ = sync_decisions_to_bus(
                        &bus,
                        &events,
                        &state_root.join("sessions"),
                        &config_dir.join("hub"),
                        now,
                    );
                    if let Ok(open) = crate::bus::EventBus::open_decisions(&bus, None, false, now) {
                        let cond_cfg = crate::bus::ConductorConfig::load(&config_dir);
                        let _ = crate::bus::notify_high_priority_decisions(
                            &open,
                            &state_root.join("conductor"),
                            &cond_cfg,
                            now,
                        );
                    }
                }
                for ev in events.iter().take(3) {
                    if crate::llm::shadow_eval_router_event(
                        &ev.rule_id,
                        &ev.subject,
                        &ev.intended_role,
                        &ev.message,
                        now,
                    )
                    .is_none()
                    {
                        break;
                    }
                }
            }
            if args.json {
                println!("{}", serde_json::to_string_pretty(&events)?);
            } else if events.is_empty() {
                println!("Router tick ({}): 0 new transitions.", cfg.mode.as_str());
            } else {
                println!(
                    "Router tick ({}): {} transition(s):",
                    cfg.mode.as_str(),
                    events.len()
                );
                for e in &events {
                    println!(
                        "  [{}] {} -> {} ({})",
                        e.rule_id, e.subject, e.effective_target, e.intended_role
                    );
                }
            }
            Ok(0)
        }
        RouterAction::Summary(args) => {
            let summary_path = router_state_dir.join("daily-summary.jsonl");
            let mut events = Vec::new();
            if let Ok(raw) = fs::read_to_string(&summary_path) {
                for line in raw.lines() {
                    if let Ok(ev) = serde_json::from_str::<RoutedEvent>(line) {
                        events.push(ev);
                    }
                }
            }
            let sum = summarize_events(&events);
            if args.json {
                println!("{}", serde_json::to_string_pretty(&sum)?);
            } else {
                println!("Decknix Event Router Summary ({} total events)", sum.total_events);
                println!("==============================================");
                println!("\nBy Rule:");
                for (r, n) in &sum.by_rule {
                    println!("  {:<28} {}", r, n);
                }
                println!("\nBy Intended Role:");
                for (role, n) in &sum.by_intended_role {
                    println!("  {:<28} {}", role, n);
                }
            }
            Ok(0)
        }
        RouterAction::Status(args) => {
            let cfg = RouterConfig::load(&config_dir);
            let state = RouterState::load(&router_state_dir);
            let payload = serde_json::json!({
                "enabled": cfg.enabled,
                "mode": cfg.mode.as_str(),
                "interval_secs": cfg.interval_secs,
                "cooldown_secs": cfg.cooldown_secs,
                "blocked_turn_secs": cfg.blocked_turn_secs,
                "disabled_rules": cfg.disabled_rules,
                "tracked_transitions": state.seen.len(),
            });
            if args.json {
                println!("{}", serde_json::to_string_pretty(&payload)?);
            } else {
                println!("Decknix Event Router Status");
                println!("===========================");
                println!("  Enabled:             {}", cfg.enabled);
                println!("  Mode:                {}", cfg.mode.as_str());
                println!("  Interval:            {}s", cfg.interval_secs);
                println!("  Cooldown:            {}s", cfg.cooldown_secs);
                println!("  Blocked turn limit:  {}s", cfg.blocked_turn_secs);
                println!("  Tracked transitions: {}", state.seen.len());
            }
            Ok(0)
        }
        RouterAction::Daemon(args) => {
            let cfg = RouterConfig::load(&config_dir);
            let interval = args.interval.unwrap_or(cfg.interval_secs).max(10);
            loop {
                let _ = run(RouterAction::Tick(RouterTickArgs {
                    mode: None,
                    dry_run: false,
                    json: false,
                }));
                std::thread::sleep(Duration::from_secs(interval));
            }
        }
        RouterAction::Ack(args) => {
            let now = now_epoch();
            let mut state = RouterState::load(&router_state_dir);
            let expires_at = parse_snooze_duration(&args.until).map(|secs| now + secs);
            state.acks.retain(|a| {
                a.is_active(now)
                    && !(a.subject.eq_ignore_ascii_case(&args.subject)
                        && a.rule == args.rule
                        && a.sha == args.sha
                        && a.stage == args.stage)
            });
            let ack = RouterAck {
                subject: args.subject.clone(),
                rule: args.rule.clone(),
                sha: args.sha.clone(),
                stage: args.stage.clone(),
                reason: args.reason.clone(),
                expires_at,
                created_at: now,
            };
            state.acks.push(ack);
            state.save(&router_state_dir)?;
            println!(
                "Acknowledged {} (rule={}, stage={}, until={}): {}",
                args.subject,
                args.rule.as_deref().unwrap_or("any"),
                args.stage.as_deref().unwrap_or("any"),
                args.until,
                args.reason
            );
            Ok(0)
        }
        RouterAction::Acks(args) => {
            let now = now_epoch();
            let mut state = RouterState::load(&router_state_dir);
            if let Some(ref target) = args.clear {
                let before = state.acks.len();
                if target.eq_ignore_ascii_case("all") {
                    state.acks.clear();
                } else {
                    state.acks.retain(|a| !a.subject.eq_ignore_ascii_case(target));
                }
                state.save(&router_state_dir)?;
                println!("Cleared {} acknowledgement(s).", before - state.acks.len());
                return Ok(0);
            }
            let active: Vec<&RouterAck> = state.acks.iter().filter(|a| a.is_active(now)).collect();
            if args.json {
                println!("{}", serde_json::to_string_pretty(&active)?);
            } else if active.is_empty() {
                println!("No active router acknowledgements.");
            } else {
                for a in active {
                    println!(
                        "  {}  rule={}  stage={}  sha={}  reason={}",
                        a.subject,
                        a.rule.as_deref().unwrap_or("*"),
                        a.stage.as_deref().unwrap_or("*"),
                        a.sha.as_deref().unwrap_or("*"),
                        a.reason
                    );
                }
            }
            Ok(0)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[derive(Default)]
    struct FakeDispatcher {
        sent: Vec<(String, String, String)>,
        inbox: Vec<RoutedEvent>,
    }

    impl EventDispatcher for FakeDispatcher {
        fn dispatch_session(&mut self, target_tag: &str, rule_id: &str, message: &str) -> bool {
            self.sent.push((
                target_tag.to_string(),
                rule_id.to_string(),
                message.to_string(),
            ));
            true
        }

        fn record_inbox(&mut self, event: &RoutedEvent) {
            self.inbox.push(event.clone());
        }
    }

    #[test]
    fn merge_ready_fixture_routes_once_to_shipper_and_dedupes_replay() {
        let mut cfg = RouterConfig::default();
        cfg.mode = RouterMode::Active;
        let mut state = RouterState::default();
        let wip = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/widgets",
                "prs": [{
                    "number": 42,
                    "state": "OPEN",
                    "draft": false,
                    "author": "alice",
                    "url": "https://github.com/acme/widgets/pull/42",
                    "head_sha": "cb0d540",
                    "ci": { "status": "pass", "checks": [] },
                    "review_decision": "APPROVED",
                    "review_stale": false,
                    "mergeable": "MERGEABLE",
                    "merge_state": "CLEAN",
                    "unresolved_total": 0,
                    "human_said_something": false
                }]
            }]
        });

        let mut dispatcher = FakeDispatcher::default();
        let ev1 = evaluate_feeds(&cfg, &mut state, &wip, &Value::Null, &[], 1000);
        assert_eq!(ev1.len(), 1);
        assert_eq!(ev1[0].rule_id, "pr.merge_ready");
        assert_eq!(ev1[0].effective_target, "shipper");
        execute_events(&ev1, &mut dispatcher, false);
        assert_eq!(dispatcher.sent.len(), 1);
        assert_eq!(dispatcher.inbox.len(), 1);

        // Replay within cooldown window produces 0 messages
        let ev2 = evaluate_feeds(&cfg, &mut state, &wip, &Value::Null, &[], 1060);
        assert!(ev2.is_empty());

        // New head SHA triggers a fresh event
        let wip_new_sha = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/widgets",
                "prs": [{
                    "number": 42,
                    "state": "OPEN",
                    "draft": false,
                    "author": "alice",
                    "url": "https://github.com/acme/widgets/pull/42",
                    "head_sha": "9999999",
                    "ci": { "status": "pass", "checks": [] },
                    "review_decision": "APPROVED",
                    "review_stale": false,
                    "mergeable": "MERGEABLE",
                    "merge_state": "CLEAN",
                    "unresolved_total": 0,
                    "human_said_something": false
                }]
            }]
        });
        let ev3 = evaluate_feeds(&cfg, &mut state, &wip_new_sha, &Value::Null, &[], 1120);
        assert_eq!(ev3.len(), 1);
    }

    #[test]
    fn ci_red_and_review_comment_route_to_shepherd_and_prd_ready_routes_to_coordinator_only() {
        let mut cfg = RouterConfig::default();
        cfg.mode = RouterMode::Active;
        let mut state = RouterState::default();
        let wip = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/widgets",
                "prs": [{
                    "number": 50,
                    "state": "OPEN",
                    "draft": false,
                    "author": "alice",
                    "head_sha": "abc1234",
                    "ci": {
                        "status": "fail",
                        "checks": [{ "name": "unit-tests", "conclusion": "FAILURE" }]
                    },
                    "review_decision": "APPROVED",
                    "review_stale": false,
                    "mergeable": "MERGEABLE",
                    "merge_state": "BLOCKED",
                    "unresolved_total": 1,
                    "human_said_something": false
                }]
            }]
        });
        let kargo = json!({
            "prs": [{
                "repo": "acme/widgets",
                "number": 49,
                "merge_commit": "77d4207",
                "stages": ["us-dev", "us-stg", "us-prd"],
                "reached": ["us-dev", "us-stg"],
                "manual": ["us-prd"],
                "failed": []
            }]
        });
        let lanes = vec![
            LiveLaneSnapshot {
                id: "l1".into(),
                buffer: "*Claude: lane-03*".into(),
                tags: vec!["lane-03".into()],
                state: "working".into(),
                working_secs: 2400,
                queued: 2,
                prs: vec!["acme/widgets#50".into()],
            },
            LiveLaneSnapshot {
                id: "l2".into(),
                buffer: "*Claude: lane-04*".into(),
                tags: vec!["lane-04".into()],
                state: "killed".into(),
                working_secs: 0,
                queued: 0,
                prs: vec!["acme/widgets#51".into()],
            },
        ];

        let events = evaluate_feeds(&cfg, &mut state, &wip, &kargo, &lanes, 2000);
        let by_rule: BTreeMap<&str, &RoutedEvent> =
            events.iter().map(|e| (e.rule_id.as_str(), e)).collect();

        assert_eq!(by_rule["pr.approved_with_comments"].effective_target, "shepherd");
        assert_eq!(by_rule["pr.ci_red"].effective_target, "shepherd");
        assert_eq!(by_rule["kargo.prd_ready"].effective_target, "coordinator");
        assert_eq!(by_rule["lane.blocked_turn"].effective_target, "coordinator");
        assert_eq!(by_rule["lane.dead_with_work"].effective_target, "coordinator");
    }

    #[test]
    fn shadow_mode_routes_only_to_coordinator_and_records_daily_summary() {
        let cfg = RouterConfig::default(); // Shadow by default
        let mut state = RouterState::default();
        let wip = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/widgets",
                "prs": [{
                    "number": 77,
                    "state": "OPEN",
                    "draft": false,
                    "author": "alice",
                    "head_sha": "deadbeef",
                    "ci": { "status": "pass", "checks": [] },
                    "review_decision": "APPROVED",
                    "review_stale": false,
                    "mergeable": "MERGEABLE",
                    "merge_state": "CLEAN",
                    "unresolved_total": 0,
                    "human_said_something": false
                }]
            }]
        });

        let events = evaluate_feeds(&cfg, &mut state, &wip, &Value::Null, &[], 3000);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].intended_role, "shipper");
        assert_eq!(events[0].effective_target, "coordinator");
        assert!(events[0].message.starts_with("[SHADOW ROUTER -> shipper]"));

        let summary = summarize_events(&events);
        assert_eq!(summary.total_events, 1);
        assert_eq!(summary.by_rule.get("pr.merge_ready"), Some(&1));
        assert_eq!(summary.by_intended_role.get("shipper"), Some(&1));
    }

    #[test]
    fn kill_switch_disables_global_or_per_rule_routing() {
        let mut cfg = RouterConfig::default();
        cfg.enabled = false;
        let mut state = RouterState::default();
        let wip = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/widgets",
                "prs": [{
                    "number": 88,
                    "state": "OPEN",
                    "draft": false,
                    "author": "alice",
                    "head_sha": "111",
                    "ci": { "status": "fail", "checks": [] }
                }]
            }]
        });
        assert!(evaluate_feeds(&cfg, &mut state, &wip, &Value::Null, &[], 4000).is_empty());

        cfg.enabled = true;
        cfg.disabled_rules.insert("pr.ci_red".to_string());
        assert!(evaluate_feeds(&cfg, &mut state, &wip, &Value::Null, &[], 4000).is_empty());
    }

    #[test]
    fn pipeline_feed_tracks_stage_transitions_and_writes_atomically() {
        let cfg = RouterConfig::default();
        let mut state = RouterState::default();
        let wip_open = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/widgets",
                "prs": [{
                    "number": 42,
                    "title": "WID-101: Add widget validation",
                    "state": "OPEN",
                    "draft": false,
                    "author": "alice",
                    "head_sha": "cb0d540",
                    "ci": { "status": "pass", "checks": [] },
                    "review_decision": "APPROVED",
                    "review_stale": false,
                    "mergeable": "MERGEABLE",
                    "merge_state": "CLEAN",
                    "unresolved_total": 0,
                    "human_said_something": false
                }]
            }]
        });

        let feed1 = build_pipeline_feed(&cfg, &mut state, &wip_open, &Value::Null, &[], 1000);
        assert_eq!(feed1.items.len(), 1);
        assert_eq!(feed1.items[0].stage, "queued");
        assert_eq!(feed1.items[0].key.as_deref(), Some("WID-101"));
        assert_eq!(feed1.items[0].history.len(), 1);

        // Now PR merges and enters Kargo shipping
        let wip_merged = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/widgets",
                "prs": [{
                    "number": 42,
                    "title": "WID-101: Add widget validation",
                    "state": "MERGED",
                    "draft": false,
                    "author": "alice"
                }]
            }]
        });
        let kargo = json!({
            "prs": [{
                "repo": "acme/widgets",
                "number": 42,
                "merge_commit": "cb0d540",
                "stages": ["us-dev", "us-stg", "us-prd"],
                "reached": ["us-dev"],
                "manual": ["us-prd"],
                "failed": []
            }]
        });
        let feed2 = build_pipeline_feed(&cfg, &mut state, &wip_merged, &kargo, &[], 1100);
        assert_eq!(feed2.items[0].stage, "shipping");
        assert_eq!(feed2.items[0].history.len(), 2);
        assert_eq!(feed2.items[0].history[0].stage, "queued");
        assert_eq!(feed2.items[0].history[1].stage, "shipping");

        let tmp = tempfile::tempdir().unwrap();
        let path = write_pipeline_feed(tmp.path(), &feed2).unwrap();
        assert!(path.exists());
    }

    #[test]
    fn approval_dismissed_waits_for_bots_settled_and_dev_stg_reverify_routes_to_shipper() {
        let mut cfg = RouterConfig::default();
        cfg.mode = RouterMode::Active;
        let mut state = RouterState::default();

        // 1. Stale approval with bot_pending = true must NOT fire yet
        let wip_bot_busy = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/widgets",
                "prs": [{
                    "number": 91,
                    "state": "OPEN",
                    "draft": false,
                    "author": "alice",
                    "head_sha": "sha1",
                    "ci": { "status": "pass", "checks": [] },
                    "review_decision": "REVIEW_REQUIRED",
                    "review_stale": true,
                    "bot_pending": true,
                    "bot_unresolved": 0
                }]
            }]
        });
        assert!(evaluate_feeds(&cfg, &mut state, &wip_bot_busy, &Value::Null, &[], 5000).is_empty());

        // 2. Once bots settle (bot_pending = false, bot_unresolved = 0, ci = pass), it fires with HARD GATE
        let wip_settled = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/widgets",
                "prs": [{
                    "number": 91,
                    "state": "OPEN",
                    "draft": false,
                    "author": "alice",
                    "head_sha": "sha1",
                    "ci": { "status": "pass", "checks": [] },
                    "review_decision": "REVIEW_REQUIRED",
                    "review_stale": true,
                    "bot_pending": false,
                    "bot_unresolved": 0
                }]
            }]
        });
        let ev = evaluate_feeds(&cfg, &mut state, &wip_settled, &Value::Null, &[], 5060);
        assert_eq!(ev.len(), 1);
        assert_eq!(ev[0].rule_id, "pr.approval_dismissed");
        assert!(ev[0].message.contains("HARD GATE"));

        // 3. Kargo us-dev failure routes to shipper (`kargo.dev_stg_reverify`), while us-prd failure routes to coordinator
        let kargo = json!({
            "prs": [
                {
                    "repo": "acme/widgets",
                    "number": 92,
                    "merge_commit": "c1",
                    "stages": ["us-dev", "us-stg", "us-prd"],
                    "reached": [],
                    "failed": ["us-dev"]
                },
                {
                    "repo": "acme/widgets",
                    "number": 93,
                    "merge_commit": "c2",
                    "stages": ["us-dev", "us-stg", "us-prd"],
                    "reached": ["us-dev", "us-stg"],
                    "failed": ["us-prd"]
                }
            ]
        });
        let kev = evaluate_feeds(&cfg, &mut state, &Value::Null, &kargo, &[], 5120);
        assert_eq!(kev.len(), 2);
        assert_eq!(kev[0].rule_id, "kargo.dev_stg_reverify");
        assert_eq!(kev[0].effective_target, "shipper");
        assert_eq!(kev[1].rule_id, "kargo.stage_failed");
        assert_eq!(kev[1].effective_target, "coordinator");

        // 4. Quiet hours check: 07:00..19:00 active, 21:00 quiet (falls back to Shadow)
        assert!(!cfg.is_quiet_hour(10));
        assert!(cfg.is_quiet_hour(21));
        assert_eq!(cfg.effective_mode_at(21), RouterMode::Shadow);
    }

    #[test]
    fn stale_kargo_entries_do_not_flood_pipeline_shipping() {
        let cfg = RouterConfig::default();
        let mut state = RouterState::default();
        let wip = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/widgets",
                "prs": [{
                    "number": 429,
                    "state": "MERGED",
                    "draft": false,
                    "author": "alice",
                    "title": "US-1: Fix thing",
                    "updated": "2026-12-03T01:00:00Z"
                }]
            }]
        });
        let kargo = json!({
            "errors": ["login expired, run `decknix login kargo`"],
            "prs": [{
                "repo": "acme/widgets",
                "number": 429,
                "merge_commit": "abc",
                "stages": ["us-dev", "us-stg", "us-prd"],
                "reached": [],
                "stale": true
            }]
        });
        assert!(evaluate_feeds(&cfg, &mut state, &wip, &kargo, &[], 5000).is_empty());
        let feed = build_pipeline_feed(&cfg, &mut state, &wip, &kargo, &[], 5000);
        assert_eq!(*feed.counts.get("shipping").unwrap_or(&99), 0);
        assert!(feed.items.is_empty());
        assert!(feed.kargo_warning.as_deref().unwrap_or("").contains("decknix login kargo"));
    }

    #[test]
    fn repo_coordinators_and_default_coordinator_avoid_ambiguous_target() {
        let mut cfg = RouterConfig::default();
        cfg.mode = RouterMode::Shadow;
        cfg.default_coordinator = "coordinator,hx,us".to_string();
        cfg.repo_coordinators
            .insert("experiment-nix-platform".to_string(), "helix,nix,rea-integration".to_string());

        assert_eq!(
            effective_target_for_subject(&cfg, "shepherd", "acme/experiment-nix-platform#30"),
            "helix,nix,rea-integration"
        );
        assert_eq!(
            effective_target_for_subject(&cfg, "shipper", "acme/widgets#42"),
            "coordinator,hx,us"
        );
    }

    #[test]
    fn kargo_build_failed_blocks_pipeline_and_no_freight_after_45m_warns_stuck() {
        let mut cfg = RouterConfig::default();
        cfg.mode = RouterMode::Active;
        let mut state = RouterState::default();
        let now = chrono::DateTime::parse_from_rfc3339("2026-12-07T03:30:00Z")
            .unwrap()
            .timestamp();
        let wip = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/monolith",
                "prs": [
                    {
                        "number": 22578,
                        "state": "MERGED",
                        "draft": false,
                        "author": "alice",
                        "title": "US-372: Fix address",
                        "updated": "2026-12-06T23:53:58Z"
                    },
                    {
                        "number": 22579,
                        "state": "MERGED",
                        "draft": false,
                        "author": "alice",
                        "title": "US-373: Slow build",
                        "updated": "2026-12-07T01:00:00Z"
                    }
                ]
            }]
        });
        let kargo = json!({
            "prs": [
                {
                    "repo": "acme/monolith",
                    "number": 22578,
                    "merge_commit": "88854d3",
                    "stages": ["us-dev", "us-stg", "us-prd"],
                    "reached": [],
                    "build_failed": "Build",
                    "build_failed_url": "https://github.com/acme/monolith/actions/runs/47718930258"
                },
                {
                    "repo": "acme/monolith",
                    "number": 22579,
                    "merge_commit": "9999999",
                    "stages": ["us-dev", "us-stg", "us-prd"],
                    "reached": []
                }
            ]
        });
        let ev = evaluate_feeds(&cfg, &mut state, &wip, &kargo, &[], now);
        assert_eq!(ev.len(), 1);
        assert_eq!(ev[0].rule_id, "kargo.build_failed");
        assert!(ev[0].message.contains("47718930258"));

        let feed = build_pipeline_feed(&cfg, &mut state, &wip, &kargo, &[], now);
        let it1 = feed.items.iter().find(|i| i.number == Some(22578)).unwrap();
        assert_eq!(it1.stage, "blocked");
        assert!(it1.blocked_reason.as_deref().unwrap_or("").contains("Build"));
        let it2 = feed.items.iter().find(|i| i.number == Some(22579)).unwrap();
        assert_eq!(it2.stage, "shipping");
        assert!(it2.stuck_reason.as_deref().unwrap_or("").contains("no freight built after 2h"));
    }

    #[test]
    fn pr_already_in_final_stage_stays_done_while_dev_verifies_newer_freight() {
        let cfg = RouterConfig::default();
        let mut state = RouterState::default();
        let now = chrono::DateTime::parse_from_rfc3339("2026-12-09T01:00:00Z")
            .unwrap()
            .timestamp();
        let wip = json!({
            "viewer": "alice",
            "repos": [{
                "repo": "acme/monolith",
                "prs": [{
                    "number": 22617,
                    "state": "MERGED",
                    "draft": false,
                    "author": "alice",
                    "title": "US-1: Already in prod",
                    "updated": "2026-12-08T20:00:00Z"
                }]
            }]
        });
        let kargo = json!({
            "prs": [{
                "repo": "acme/monolith",
                "number": 22617,
                "merge_commit": "abc",
                "stages": ["us-dev", "us-stg", "us-prd"],
                "reached": ["us-stg", "us-prd"],
                "verifying": ["us-dev"]
            }]
        });
        let feed = build_pipeline_feed(&cfg, &mut state, &wip, &kargo, &[], now);
        let it = feed.items.iter().find(|i| i.number == Some(22617)).unwrap();
        assert_eq!(it.stage, "done");
        assert_eq!(*feed.counts.get("shipping").unwrap_or(&99), 0);
    }

    #[test]
    fn router_fixes_fire_once_collapse_kargo_respect_promoting_acks_and_org_scope() {
        let mut cfg = RouterConfig::default();
        cfg.mode = RouterMode::Active;
        cfg.allowed_orgs = vec!["acme".to_string()];
        let mut state = RouterState::default();
        let now = 1_800_000_000;

        // 1. Out-of-scope repo (external/nix-docker#37) is dropped; replied-last PR (#22659) stops firing;
        //    and identical token does NOT re-fire after cooldown (even +10_000s later).
        let wip = json!({
            "viewer": "alice",
            "repos": [
                {
                    "repo": "external/nix-docker",
                    "prs": [{
                        "number": 37, "state": "OPEN", "draft": false, "author": "alice",
                        "head_sha": "ext1", "ci": {"status": "pass", "checks": []},
                        "review_decision": "APPROVED", "mergeable": "MERGEABLE", "merge_state": "CLEAN"
                    }]
                },
                {
                    "repo": "acme/monolith",
                    "prs": [
                        {
                            "number": 22659, "state": "OPEN", "draft": false, "author": "alice",
                            "head_sha": "sha22659", "ci": {"status": "pass", "checks": []},
                            "review_decision": "APPROVED", "unresolved_total": 1,
                            "human_unresolved": 0, "bot_unresolved": 0,
                            "i_replied_last": true, "needs_reply": false
                        },
                        {
                            "number": 22604, "state": "OPEN", "draft": false, "author": "alice",
                            "head_sha": "sha22604", "ci": {"status": "pass", "checks": []},
                            "review_decision": "APPROVED", "unresolved_total": 2,
                            "human_unresolved": 1, "i_replied_last": false, "needs_reply": true
                        }
                    ]
                }
            ]
        });

        // 2. Kargo: 3 PRs share ONE `us-dev` failure -> collapses to 1 event!
        //    `do-not-call#194` has `promoting: ["au-prd"]` -> NOT `kargo.prd_ready`!
        //    `dlq#89` has `au-prd` acked not-applicable -> suppressed!
        state.acks.push(RouterAck {
            subject: "acme/dlq#89".to_string(),
            rule: None,
            sha: None,
            stage: Some("au-prd".to_string()),
            reason: "rendered chart identical".to_string(),
            expires_at: None,
            created_at: now - 10,
        });
        let kargo = json!({
            "prs": [
                {"repo": "acme/monolith", "number": 22617, "merge_commit": "c1", "stages": ["us-dev","us-stg","us-prd"], "reached": [], "failed": ["us-dev"]},
                {"repo": "acme/monolith", "number": 22632, "merge_commit": "c2", "stages": ["us-dev","us-stg","us-prd"], "reached": [], "failed": ["us-dev"]},
                {"repo": "acme/do-not-call", "number": 194, "merge_commit": "c3", "stages": ["au-dev","au-stg","au-prd"], "reached": ["au-dev","au-stg"], "promoting": ["au-prd"], "manual": ["au-prd"]},
                {"repo": "acme/dlq", "number": 89, "merge_commit": "c4", "stages": ["au-dev","au-stg","au-prd"], "reached": ["au-dev","au-stg"], "manual": ["au-prd"]}
            ]
        });

        let ev1 = evaluate_feeds(&cfg, &mut state, &wip, &kargo, &[], now);
        // Expect exactly 2 events: 1 pr.approved_with_comments (#22604) + 1 collapsed kargo.dev_stg_reverify (acme/monolith:us-dev)
        assert_eq!(ev1.len(), 2, "got: {:?}", ev1);
        assert!(ev1.iter().any(|e| e.rule_id == "pr.approved_with_comments" && e.subject == "acme/monolith#22604"));
        let k_ev = ev1.iter().find(|e| e.rule_id == "kargo.dev_stg_reverify").unwrap();
        assert_eq!(k_ev.subject, "acme/monolith:us-dev");
        assert!(k_ev.message.contains("#22617") && k_ev.message.contains("#22632"));

        // Re-running 10 hours later with unchanged state produces ZERO repeat alerts!
        let ev2 = evaluate_feeds(&cfg, &mut state, &wip, &kargo, &[], now + 36_000);
        assert!(ev2.is_empty(), "unchanged state must not repeat: {:?}", ev2);

        // External repo is absent from pipeline.json
        let feed = build_pipeline_feed(&cfg, &mut state, &wip, &kargo, &[], now);
        assert!(!feed.items.iter().any(|i| i.repo.contains("nix-docker")));
    }

    #[test]
    fn sync_decisions_extracts_choose_one_idempotently_and_expires_when_answered() {
        let tmp = tempfile::tempdir().unwrap();
        let sessions_dir = tmp.path().join("sessions");
        let hub_dir = tmp.path().join("hub");
        fs::create_dir_all(&sessions_dir).unwrap();
        let bus = crate::bus::SqliteEventBus::open(&tmp.path().join("bus.db")).unwrap();

        let tail = "CHOOSE ONE\n----------\n1. Merge #35  [recommended]\n2. Hold #35\n";
        let opts = parse_asking_options(tail);
        assert_eq!(opts.len(), 2);
        assert_eq!(opts[0]["key"], "1");
        assert_eq!(opts[0]["recommended"], true);

        let sess_path = sessions_dir.join("a1e1c861.json");
        fs::write(
            &sess_path,
            json!({
                "id": "a1e1c861",
                "buffer": "*Claude: test/repo*",
                "state": "asking",
                "tags": ["test"],
                "tail": tail
            })
            .to_string(),
        )
        .unwrap();

        let n1 = sync_decisions_to_bus(&bus, &[], &sessions_dir, &hub_dir, 1000).unwrap();
        assert_eq!(n1, 1);
        // Second sync with identical state deduplicates cleanly
        let n2 = sync_decisions_to_bus(&bus, &[], &sessions_dir, &hub_dir, 1060).unwrap();
        assert_eq!(n2, 0);
        assert!(hub_dir.join("conductor-summary.json").exists());

        // Session leaves asking state -> card auto-expires
        fs::write(
            &sess_path,
            json!({"id": "a1e1c861", "buffer": "*Claude: test/repo*", "state": "idle", "tail": ""})
                .to_string(),
        )
        .unwrap();
        sync_decisions_to_bus(&bus, &[], &sessions_dir, &hub_dir, 1120).unwrap();
        assert!(crate::bus::EventBus::open_decisions(&bus, None, false, 1120)
            .unwrap()
            .is_empty());
    }
}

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
    pub interval_secs: u64,
    pub cooldown_secs: i64,
    pub blocked_turn_secs: u64,
    pub disabled_rules: BTreeSet<String>,
}

impl Default for RouterConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            mode: RouterMode::Shadow,
            interval_secs: 60,
            cooldown_secs: 1800,
            blocked_turn_secs: 1800,
            disabled_rules: BTreeSet::new(),
        }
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

#[derive(Debug, Default, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct RouterState {
    /// Key `"<rule_id>|<subject>"` -> `(token, epoch_secs)`
    pub seen: BTreeMap<String, (String, i64)>,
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

    pub fn should_fire(&self, rule_id: &str, subject: &str, token: &str, now: i64, cooldown: i64) -> bool {
        let key = format!("{}|{}", rule_id, subject);
        match self.seen.get(&key) {
            None => true,
            Some((prev_tok, prev_at)) => {
                if prev_tok != token {
                    true
                } else {
                    now - *prev_at >= cooldown
                }
            }
        }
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

    let mut push_event = |rule_id: &str, subject: String, token: String, intended_role: &str, raw_msg: String| {
        if config.disabled_rules.contains(rule_id) {
            return;
        }
        if !state.should_fire(rule_id, &subject, &token, now, config.cooldown_secs) {
            return;
        }
        state.record(rule_id, &subject, &token, now);
        let eff = effective_target_for(config.mode, intended_role);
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
                let human_said = pr
                    .get("human_said_something")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let has_approvers = pr
                    .get("approvers")
                    .and_then(Value::as_array)
                    .map(|a| !a.is_empty())
                    .unwrap_or(false);

                // Rule A: pr.merge_ready -> shipper
                let is_clean_merge_ready = decision == "APPROVED"
                    && !review_stale
                    && ci_status == "pass"
                    && mergeable == "MERGEABLE"
                    && matches!(merge_state, "CLEAN" | "HAS_HOOKS")
                    && unres == 0
                    && !human_said;

                if is_clean_merge_ready {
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
                } else if (decision == "APPROVED" || (has_approvers && decision != "REVIEW_REQUIRED"))
                    && !review_stale
                    && (unres > 0 || human_said)
                {
                    // Rule B: pr.approved_with_comments -> shepherd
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

                // Rule E: pr.approval_dismissed -> shepherd
                if review_stale {
                    push_event(
                        "pr.approval_dismissed",
                        subject.clone(),
                        format!("sha:{}", head_sha),
                        "shepherd",
                        format!(
                            "[router: pr.approval_dismissed] {} had its prior approval invalidated at {}. Re-request review once CI and bots settle.",
                            url, head_sha
                        ),
                    );
                }
            }
        }
    }

    // 2. Scan kargo-stages.json
    if let Some(prs) = kargo_json.get("prs").and_then(Value::as_array) {
        for entry in prs {
            let repo = entry.get("repo").and_then(Value::as_str).unwrap_or("");
            let num = entry.get("number").and_then(Value::as_u64).unwrap_or(0);
            let commit = entry
                .get("merge_commit")
                .and_then(Value::as_str)
                .unwrap_or("unknown");
            let subject = format!("{}#{}", repo, num);

            let failed: Vec<&str> = entry
                .get("failed")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();
            if !failed.is_empty() {
                push_event(
                    "kargo.stage_failed",
                    subject.clone(),
                    format!("commit:{}:failed:{}", commit, failed.join(",")),
                    "verifier",
                    format!(
                        "[router: kargo.stage_failed] {} failed Kargo stage(s) [{}] at commit {}. Inspect Kargo/GKE verification logs.",
                        subject,
                        failed.join(", "),
                        commit
                    ),
                );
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
            let manual: BTreeSet<&str> = entry
                .get("manual")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();

            if let Some(&next_stage) = stages.iter().find(|&&s| !reached.contains(s)) {
                if manual.contains(next_stage) && next_stage.contains("prd") {
                    // Production promotion is ALWAYS reserved for the human/coordinator, NEVER shipper
                    push_event(
                        "kargo.prd_ready",
                        subject.clone(),
                        format!("commit:{}:stage:{}", commit, next_stage),
                        "coordinator",
                        format!(
                            "[router: kargo.prd_ready] {} has reached pre-production stages and is awaiting human approval to promote manual stage `{}`.",
                            subject, next_stage
                        ),
                    );
                }
            }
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

pub fn run(action: RouterAction) -> anyhow::Result<i32> {
    let (config_dir, state_root) = default_dirs();
    let router_state_dir = state_root.join("router");
    match action {
        RouterAction::Tick(args) => {
            let mut cfg = RouterConfig::load(&config_dir);
            if let Some(m) = args.mode {
                cfg.mode = m;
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
            let events = evaluate_feeds(&cfg, &mut state, &wip_json, &kargo_json, &[], now_epoch());
            let mut dispatcher = RealDispatcher {
                state_root: state_root.clone(),
            };
            let _ = execute_events(&events, &mut dispatcher, args.dry_run);
            if !args.dry_run {
                state.save(&router_state_dir)?;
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
}

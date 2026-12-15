//! `decknix inputs`: inspect upstream drift across all managed Nix flake locks,
//! enforce per-input update policies (`live`, `scheduled`, `notify`, `pinned`),
//! perform safe atomic lock updates with rollback on verification failure, and
//! write `~/.config/decknix/hub/flake-inputs.json`.

use clap::{Args, Subcommand, ValueEnum};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Subcommand, Debug, Clone)]
pub enum InputsAction {
    /// Check pinned dates/revs vs upstream latest across all configured flake locks
    Status(InputsStatusArgs),
    /// Safely update flake input(s) matching a name or policy, with rollback on eval failure
    Update(InputsUpdateArgs),
}

#[derive(Args, Debug, Clone)]
pub struct InputsStatusArgs {
    /// Only check a single named flake (e.g. `decknix`, `deckmacs`, `system`)
    #[arg(long)]
    pub flake: Option<String>,

    /// Read local flake.lock files only without querying upstream GitHub/git
    #[arg(long)]
    pub offline: bool,

    /// Suppress table output (still writes ~/.config/decknix/hub/flake-inputs.json)
    #[arg(long)]
    pub quiet: bool,

    /// Output JSON format
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct InputsUpdateArgs {
    /// Specific input name to update (omit when using --policy)
    pub input: Option<String>,

    /// Restrict update to a single named flake
    #[arg(long)]
    pub flake: Option<String>,

    /// Update all inputs assigned this policy (`live`, `scheduled`, `notify`, `all`)
    #[arg(long)]
    pub policy: Option<PolicyFilter>,

    /// Run each updated `live`-policy input's in-place sync hook immediately
    #[arg(long)]
    pub apply_live: bool,

    /// Run `decknix switch --warm` after any lockfile changes
    #[arg(long)]
    pub warm: bool,

    /// Show which inputs would be updated without modifying any flake.lock
    #[arg(long)]
    pub dry_run: bool,

    /// Output JSON summary
    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum InputPolicy {
    Live,
    Scheduled,
    Notify,
    Pinned,
}

impl Default for InputPolicy {
    fn default() -> Self {
        Self::Notify
    }
}

impl InputPolicy {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Live => "live",
            Self::Scheduled => "scheduled",
            Self::Notify => "notify",
            Self::Pinned => "pinned",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, ValueEnum)]
pub enum PolicyFilter {
    Live,
    Scheduled,
    Notify,
    All,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct InputRuleConfig {
    pub policy: InputPolicy,
    /// Optional shell command run after a `live` input updates to provision
    /// editable artifacts (skills/rules/plugins) in-place before the next switch.
    pub live_sync_cmd: Option<String>,
    /// Optional verification command run after `nix flake update` (default: `nix flake metadata`).
    pub verify_cmd: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FlakeConfigEntry {
    pub name: String,
    pub path: String,
    #[serde(default)]
    pub inputs: BTreeMap<String, InputRuleConfig>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct FlakeUpdaterConfig {
    pub flakes: Vec<FlakeConfigEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LockedInput {
    pub flake: String,
    pub flake_path: String,
    pub name: String,
    pub policy: InputPolicy,
    pub kind: String,
    pub repo: Option<String>,
    pub git_ref: Option<String>,
    pub url: Option<String>,
    pub pinned_rev: Option<String>,
    pub pinned_version: Option<String>,
    pub pinned_date: Option<String>,
    pub pinned_epoch: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InputStatusRow {
    pub flake: String,
    pub flake_path: String,
    pub name: String,
    pub policy: String,
    pub kind: String,
    pub source: String,
    pub git_ref: Option<String>,
    pub pinned_rev: Option<String>,
    pub pinned_date: Option<String>,
    pub upstream_rev: Option<String>,
    pub upstream_date: Option<String>,
    pub commits_behind: Option<u64>,
    pub days_behind: Option<i64>,
    pub state: String, // "current" | "behind" | "pinned" | "offline" | "error"
    pub note: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ActiveVersionsState {
    pub system_path: String,
    pub switched_at: i64,
    #[serde(default)]
    pub revisions: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActiveComponentStatus {
    pub name: String,
    pub mode: String, // "override" | "locked"
    pub checkout_path: Option<String>,
    pub active_rev: Option<String>,
    pub target_rev: Option<String>,
    pub pending_commits: u64,
    pub dirty_files: usize,
    pub behind_origin: u64,
    pub switch_needed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FlakeInputsFeed {
    pub version: u32,
    pub updated: String,
    pub total: usize,
    pub behind: usize,
    pub items: Vec<InputStatusRow>,
    #[serde(default)]
    pub active_system: Vec<ActiveComponentStatus>,
}

// ── Pure Parsing Helpers ───────────────────────────────────────────────

pub fn format_date(epoch: i64) -> String {
    chrono::DateTime::from_timestamp(epoch, 0)
        .map(|dt| dt.format("%Y-%m-%d").to_string())
        .unwrap_or_else(|| "?".to_string())
}

pub fn format_iso8601(epoch: i64) -> String {
    chrono::DateTime::from_timestamp(epoch, 0)
        .map(|dt| dt.format("%Y-%m-%dT%H:%M:%SZ").to_string())
        .unwrap_or_else(|| "1970-01-01T00:00:00Z".to_string())
}

/// Extract `(owner/repo)` from a GitHub SSH or HTTPS git URL. Pure.
pub fn parse_github_repo_from_url(url: &str) -> Option<String> {
    let trimmed = url.trim().trim_end_matches('/');
    let rest = if let Some(r) = trimmed.strip_prefix("ssh://git@github.com/") {
        r
    } else if let Some(r) = trimmed.strip_prefix("git@github.com:") {
        r
    } else if let Some(r) = trimmed.strip_prefix("https://github.com/") {
        r
    } else if let Some(r) = trimmed.strip_prefix("http://github.com/") {
        r
    } else {
        return None;
    };
    let clean = rest.trim_end_matches(".git");
    let mut parts = clean.split('/');
    let owner = parts.next()?;
    let repo = parts.next()?;
    if owner.is_empty() || repo.is_empty() {
        None
    } else {
        Some(format!("{owner}/{repo}"))
    }
}

/// Extract `(owner/repo, tag)` from a GitHub release download URL:
/// `https://github.com/OWNER/REPO/releases/download/<TAG>/...`. Pure.
pub fn parse_github_release_url(url: &str) -> Option<(String, String)> {
    let rest = url.trim().strip_prefix("https://github.com/")?;
    let parts: Vec<&str> = rest.split('/').collect();
    if parts.len() >= 5 && parts[2] == "releases" && parts[3] == "download" {
        Some((format!("{}/{}", parts[0], parts[1]), parts[4].to_string()))
    } else {
        None
    }
}

/// Parse direct root inputs from a `flake.lock` JSON value. Pure.
pub fn parse_flake_lock(
    flake_name: &str,
    flake_path: &Path,
    lock_json: &Value,
    policies: &BTreeMap<String, InputRuleConfig>,
) -> Vec<LockedInput> {
    let root_name = lock_json
        .get("root")
        .and_then(Value::as_str)
        .unwrap_or("root");
    let Some(nodes) = lock_json.get("nodes").and_then(Value::as_object) else {
        return Vec::new();
    };
    let Some(root_inputs) = nodes
        .get(root_name)
        .and_then(|n| n.get("inputs"))
        .and_then(Value::as_object)
    else {
        return Vec::new();
    };

    let mut out = Vec::new();
    for (input_name, target_val) in root_inputs {
        // Skip `follows` array references — they inherit another node's pin.
        let Some(node_key) = target_val.as_str() else {
            continue;
        };
        let Some(node) = nodes.get(node_key) else {
            continue;
        };
        let locked = node.get("locked").unwrap_or(&Value::Null);
        let original = node.get("original").unwrap_or(&Value::Null);
        let kind = locked
            .get("type")
            .or_else(|| original.get("type"))
            .and_then(Value::as_str)
            .unwrap_or("unknown")
            .to_string();

        let owner = locked
            .get("owner")
            .or_else(|| original.get("owner"))
            .and_then(Value::as_str);
        let repo_only = locked
            .get("repo")
            .or_else(|| original.get("repo"))
            .and_then(Value::as_str);
        let url = locked
            .get("url")
            .or_else(|| original.get("url"))
            .and_then(Value::as_str)
            .map(String::from);

        let mut repo = match (owner, repo_only) {
            (Some(o), Some(r)) => Some(format!("{o}/{r}")),
            _ => url.as_deref().and_then(parse_github_repo_from_url),
        };
        let mut pinned_version = None;
        if kind == "file" {
            if let Some((r, tag)) = url.as_deref().and_then(parse_github_release_url) {
                repo = Some(r);
                pinned_version = Some(tag);
            }
        }

        let git_ref = original
            .get("ref")
            .or_else(|| locked.get("ref"))
            .and_then(Value::as_str)
            .map(|r| r.trim_start_matches("refs/heads/").to_string());
        let pinned_rev = locked.get("rev").and_then(Value::as_str).map(String::from);
        let pinned_epoch = locked.get("lastModified").and_then(Value::as_i64);
        let pinned_date = pinned_epoch.map(format_date);
        let policy = policies
            .get(input_name)
            .map(|c| c.policy)
            .unwrap_or(InputPolicy::Notify);

        out.push(LockedInput {
            flake: flake_name.to_string(),
            flake_path: flake_path.to_string_lossy().into_owned(),
            name: input_name.clone(),
            policy,
            kind,
            repo,
            git_ref,
            url,
            pinned_rev,
            pinned_version,
            pinned_date,
            pinned_epoch,
        });
    }
    out.sort_by(|a, b| a.name.cmp(&b.name));
    out
}

// ── Upstream Probing ───────────────────────────────────────────────────

fn short_rev(rev: Option<&str>) -> Option<String> {
    rev.map(|r| r.chars().take(10).collect())
}

fn gh_api_json(endpoint: &str) -> Option<Value> {
    let out = Command::new("gh")
        .args(["api", endpoint])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    serde_json::from_slice(&out.stdout).ok()
}

fn probe_upstream(input: &LockedInput, offline: bool) -> InputStatusRow {
    let source = input
        .repo
        .clone()
        .or_else(|| input.url.clone())
        .unwrap_or_else(|| "?".to_string());
    let pinned_display = input
        .pinned_version
        .clone()
        .or_else(|| short_rev(input.pinned_rev.as_deref()));

    if offline {
        return InputStatusRow {
            flake: input.flake.clone(),
            flake_path: input.flake_path.clone(),
            name: input.name.clone(),
            policy: input.policy.as_str().to_string(),
            kind: input.kind.clone(),
            source,
            git_ref: input.git_ref.clone(),
            pinned_rev: pinned_display,
            pinned_date: input.pinned_date.clone(),
            upstream_rev: None,
            upstream_date: None,
            commits_behind: None,
            days_behind: None,
            state: "offline".to_string(),
            note: None,
        };
    }

    // Release-pinned binary URL (`file` type pointing at GitHub releases)
    if input.kind == "file" {
        if let (Some(repo), Some(cur_tag)) = (&input.repo, &input.pinned_version) {
            if let Some(rel) = gh_api_json(&format!("repos/{repo}/releases/latest")) {
                let latest_tag = rel.get("tag_name").and_then(Value::as_str).map(String::from);
                let latest_date = rel
                    .get("published_at")
                    .and_then(Value::as_str)
                    .map(|s| s.chars().take(10).collect::<String>());
                let is_current = latest_tag.as_deref() == Some(cur_tag.as_str());
                return InputStatusRow {
                    flake: input.flake.clone(),
                    flake_path: input.flake_path.clone(),
                    name: input.name.clone(),
                    policy: input.policy.as_str().to_string(),
                    kind: input.kind.clone(),
                    source,
                    git_ref: input.git_ref.clone(),
                    pinned_rev: Some(cur_tag.clone()),
                    pinned_date: input.pinned_date.clone(),
                    upstream_rev: latest_tag,
                    upstream_date: latest_date,
                    commits_behind: None,
                    days_behind: None,
                    state: if is_current {
                        "current".to_string()
                    } else if input.policy == InputPolicy::Pinned {
                        "pinned".to_string()
                    } else {
                        "behind".to_string()
                    },
                    note: None,
                };
            }
        }
    }

    // GitHub / git-on-GitHub commit probe
    if let Some(repo) = &input.repo {
        let ref_spec = input.git_ref.as_deref().unwrap_or("HEAD");
        let ep = format!("repos/{repo}/commits/{ref_spec}");
        if let Some(commit_json) = gh_api_json(&ep) {
            let up_sha = commit_json
                .get("sha")
                .and_then(Value::as_str)
                .map(String::from);
            let up_iso = commit_json
                .pointer("/commit/committer/date")
                .or_else(|| commit_json.pointer("/commit/author/date"))
                .and_then(Value::as_str);
            let up_epoch = up_iso
                .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                .map(|d| d.timestamp());
            let up_date = up_epoch.map(format_date);

            let same_sha = match (&input.pinned_rev, &up_sha) {
                (Some(p), Some(u)) => p.eq_ignore_ascii_case(u),
                _ => false,
            };

            let commits_behind = if same_sha {
                Some(0)
            } else if let (Some(p), Some(u)) = (&input.pinned_rev, &up_sha) {
                gh_api_json(&format!("repos/{repo}/compare/{p}...{u}"))
                    .and_then(|c| c.get("ahead_by").and_then(Value::as_u64))
            } else {
                None
            };

            let days_behind = match (input.pinned_epoch, up_epoch) {
                (Some(pe), Some(ue)) if ue > pe => Some((ue - pe) / 86_400),
                _ => Some(0),
            };

            let state = if same_sha {
                "current".to_string()
            } else if input.policy == InputPolicy::Pinned {
                "pinned".to_string()
            } else {
                "behind".to_string()
            };

            return InputStatusRow {
                flake: input.flake.clone(),
                flake_path: input.flake_path.clone(),
                name: input.name.clone(),
                policy: input.policy.as_str().to_string(),
                kind: input.kind.clone(),
                source,
                git_ref: input.git_ref.clone(),
                pinned_rev: pinned_display,
                pinned_date: input.pinned_date.clone(),
                upstream_rev: short_rev(up_sha.as_deref()),
                upstream_date: up_date,
                commits_behind,
                days_behind,
                state,
                note: None,
            };
        }
    }

    InputStatusRow {
        flake: input.flake.clone(),
        flake_path: input.flake_path.clone(),
        name: input.name.clone(),
        policy: input.policy.as_str().to_string(),
        kind: input.kind.clone(),
        source,
        git_ref: input.git_ref.clone(),
        pinned_rev: pinned_display,
        pinned_date: input.pinned_date.clone(),
        upstream_rev: None,
        upstream_date: None,
        commits_behind: None,
        days_behind: None,
        state: "error".to_string(),
        note: Some("upstream lookup failed".to_string()),
    }
}

// ── Atomic Update with Rollback ────────────────────────────────────────

/// Safely update `input_name` inside `flake_dir`, running `verify_fn` before
/// committing the updated `flake.lock`. Restores the original `flake.lock`
/// byte-for-byte if either update or verification fails.
pub fn update_lock_with_rollback<U, V>(
    flake_dir: &Path,
    update_fn: U,
    verify_fn: V,
) -> anyhow::Result<bool>
where
    U: FnOnce(&Path) -> anyhow::Result<()>,
    V: FnOnce(&Path) -> anyhow::Result<()>,
{
    let lock_path = flake_dir.join("flake.lock");
    let backup = fs::read(&lock_path)?;
    if let Err(e) = update_fn(flake_dir) {
        let _ = fs::write(&lock_path, &backup);
        return Err(e);
    }
    let after = fs::read(&lock_path)?;
    if after == backup {
        return Ok(false);
    }
    if let Err(e) = verify_fn(flake_dir) {
        let _ = fs::write(&lock_path, &backup);
        anyhow::bail!("verification failed (rolled back flake.lock): {e}");
    }
    Ok(true)
}

fn run_nix_flake_update(flake_dir: &Path, input_name: &str) -> anyhow::Result<()> {
    let out = Command::new("nix")
        .current_dir(flake_dir)
        .args([
            "--extra-experimental-features",
            "nix-command flakes",
            "flake",
            "update",
            input_name,
        ])
        .output()?;
    if !out.status.success() {
        anyhow::bail!(
            "nix flake update {} failed: {}",
            input_name,
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(())
}

fn run_nix_verify(flake_dir: &Path, custom_cmd: Option<&str>) -> anyhow::Result<()> {
    if let Some(cmd) = custom_cmd {
        let out = Command::new("/bin/sh")
            .current_dir(flake_dir)
            .args(["-c", cmd])
            .output()?;
        if !out.status.success() {
            anyhow::bail!(
                "verify_cmd failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            );
        }
        return Ok(());
    }
    let out = Command::new("nix")
        .current_dir(flake_dir)
        .args([
            "--extra-experimental-features",
            "nix-command flakes",
            "flake",
            "metadata",
            "--no-write-lock-file",
        ])
        .output()?;
    if !out.status.success() {
        anyhow::bail!(
            "nix flake metadata failed: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(())
}

// ── Config Discovery & Feed Writing ────────────────────────────────────

fn expand_tilde(p: &str) -> PathBuf {
    if let Some(rest) = p.strip_prefix("~/") {
        dirs::home_dir().unwrap_or_default().join(rest)
    } else {
        PathBuf::from(p)
    }
}

pub fn load_updater_config() -> FlakeUpdaterConfig {
    let home = dirs::home_dir().unwrap_or_default();
    let user_cfg = home.join(".config/decknix/flake-inputs.json");
    let sys_cfg = PathBuf::from("/etc/decknix/flake-inputs.json");

    for p in [&user_cfg, &sys_cfg] {
        if let Ok(raw) = fs::read_to_string(p) {
            if let Ok(cfg) = serde_json::from_str::<FlakeUpdaterConfig>(&raw) {
                if !cfg.flakes.is_empty() {
                    return cfg;
                }
            }
        }
    }

    // Fallback: auto-discover ~/.config/decknix + any local overrides in settings.toml
    let mut flakes = Vec::new();
    let config_dir = home.join(".config/decknix");
    if config_dir.join("flake.lock").exists() {
        flakes.push(FlakeConfigEntry {
            name: "system".to_string(),
            path: config_dir.to_string_lossy().into_owned(),
            inputs: BTreeMap::new(),
        });
    }
    let settings_path = config_dir.join("settings.toml");
    if let Ok(raw) = fs::read_to_string(&settings_path) {
        if let Ok(val) = toml::from_str::<toml::Value>(&raw) {
            if let Some(tbl) = val
                .get("switch")
                .and_then(|s| s.get("overrides"))
                .and_then(toml::Value::as_table)
            {
                for (name, pval) in tbl {
                    if let Some(pstr) = pval.as_str() {
                        let resolved = expand_tilde(pstr);
                        if resolved.join("flake.lock").exists() {
                            flakes.push(FlakeConfigEntry {
                                name: name.clone(),
                                path: resolved.to_string_lossy().into_owned(),
                                inputs: BTreeMap::new(),
                            });
                        }
                    }
                }
            }
        }
    }
    FlakeUpdaterConfig { flakes }
}

pub fn write_inputs_feed(hub_dir: &Path, feed: &FlakeInputsFeed) -> anyhow::Result<PathBuf> {
    fs::create_dir_all(hub_dir)?;
    let path = hub_dir.join("flake-inputs.json");
    let tmp = hub_dir.join("flake-inputs.json.tmp");
    fs::write(&tmp, serde_json::to_string_pretty(feed)?)?;
    fs::rename(&tmp, &path)?;
    Ok(path)
}

fn now_epoch() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn print_status_table(rows: &[InputStatusRow]) {
    let mut cur_flake = String::new();
    for r in rows {
        if r.flake != cur_flake {
            if !cur_flake.is_empty() {
                println!();
            }
            println!("=== {} ({}) ===", r.flake, r.flake_path);
            println!(
                "  {:<24} {:<10} {:<22} {:<22} {}",
                "INPUT", "POLICY", "PINNED", "UPSTREAM", "STATUS"
            );
            println!(
                "  {:<24} {:<10} {:<22} {:<22} {}",
                "------------------------",
                "----------",
                "----------------------",
                "----------------------",
                "-------------------------"
            );
            cur_flake = r.flake.clone();
        }
        let pinned = format!(
            "{} {}",
            r.pinned_date.as_deref().unwrap_or("?"),
            r.pinned_rev.as_deref().unwrap_or("-")
        );
        let upstream = format!(
            "{} {}",
            r.upstream_date.as_deref().unwrap_or("-"),
            r.upstream_rev.as_deref().unwrap_or("-")
        );
        let status = match r.state.as_str() {
            "current" => "✓ current".to_string(),
            "behind" | "pinned" => {
                let mut parts = Vec::new();
                if let Some(c) = r.commits_behind {
                    if c > 0 {
                        parts.push(format!("+{c} commits"));
                    }
                }
                if let Some(d) = r.days_behind {
                    if d > 0 {
                        parts.push(format!("{d}d behind"));
                    }
                }
                if parts.is_empty() {
                    parts.push("update available".to_string());
                }
                let tag = if r.state == "pinned" { " [pinned]" } else { "" };
                format!("{}{}", parts.join(", "), tag)
            }
            "offline" => "offline".to_string(),
            _ => r.note.clone().unwrap_or_else(|| "error".to_string()),
        };
        println!(
            "  {:<24} {:<10} {:<22} {:<22} {}",
            r.name, r.policy, pinned, upstream, status
        );
    }
}

pub fn collect_status(cfg: &FlakeUpdaterConfig, flake_filter: Option<&str>, offline: bool) -> Vec<InputStatusRow> {
    let mut locked_all = Vec::new();
    for entry in &cfg.flakes {
        if let Some(f) = flake_filter {
            if !entry.name.eq_ignore_ascii_case(f) {
                continue;
            }
        }
        let dir = expand_tilde(&entry.path);
        let lock_path = dir.join("flake.lock");
        let Ok(raw) = fs::read_to_string(&lock_path) else {
            continue;
        };
        let Ok(val) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        locked_all.extend(parse_flake_lock(&entry.name, &dir, &val, &entry.inputs));
    }

    std::thread::scope(|s| {
        let handles: Vec<_> = locked_all
            .iter()
            .map(|inp| s.spawn(move || probe_upstream(inp, offline)))
            .collect();
        handles
            .into_iter()
            .filter_map(|h| h.join().ok())
            .collect()
    })
}

pub fn active_versions_path() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_default()
        .join(".local/state/decknix/active-versions.json")
}

fn git_short_rev(repo: &Path) -> Option<String> {
    let out = Command::new("git")
        .args(["-C", &repo.to_string_lossy(), "rev-parse", "HEAD"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let full = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if full.is_empty() { None } else { Some(full) }
}

fn git_dirty_count(repo: &Path) -> usize {
    Command::new("git")
        .args(["-C", &repo.to_string_lossy(), "status", "--porcelain"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| {
            String::from_utf8_lossy(&o.stdout)
                .lines()
                .filter(|l| !l.trim().is_empty())
                .count()
        })
        .unwrap_or(0)
}

fn git_commit_distance(repo: &Path, from_rev: &str, to_ref: &str) -> Option<u64> {
    let range = format!("{}..{}", from_rev, to_ref);
    let out = Command::new("git")
        .args(["-C", &repo.to_string_lossy(), "rev-list", "--count", &range])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    String::from_utf8_lossy(&out.stdout).trim().parse::<u64>().ok()
}

fn short7(s: &str) -> String {
    s.chars().take(7).collect()
}

/// Persist the exact revisions active after a successful `decknix switch`
/// (local override HEADs + `~/.config/decknix/flake.lock` pins) and refresh
/// `flake-inputs.json` offline so `*Agent Sidebar*` updates immediately.
pub fn record_active_versions(
    config_dir: &Path,
    overrides: &[(String, PathBuf)],
    system_path: &Path,
) {
    let mut revs: BTreeMap<String, String> = BTreeMap::new();
    if let Ok(raw) = fs::read_to_string(config_dir.join("flake.lock")) {
        if let Ok(lock_json) = serde_json::from_str::<Value>(&raw) {
            for li in parse_flake_lock("system", config_dir, &lock_json, &BTreeMap::new()) {
                if let Some(r) = li.pinned_rev {
                    revs.insert(li.name, r);
                }
            }
        }
    }
    for (name, path) in overrides {
        if let Some(head) = git_short_rev(path) {
            revs.insert(name.clone(), head);
        }
    }
    let state = ActiveVersionsState {
        system_path: system_path.display().to_string(),
        switched_at: now_epoch(),
        revisions: revs,
    };
    let dest = active_versions_path();
    if let Some(parent) = dest.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = dest.with_extension("json.tmp");
    if let Ok(body) = serde_json::to_string_pretty(&state) {
        if fs::write(&tmp, body).is_ok() {
            let _ = fs::rename(&tmp, &dest);
        }
    }
    // Fast offline refresh so sidebar clears pending badges immediately.
    let _ = run(InputsAction::Status(InputsStatusArgs {
        flake: None,
        offline: true,
        quiet: true,
        json: false,
    }));
}

fn load_switch_overrides_map(config_dir: &Path) -> BTreeMap<String, PathBuf> {
    let mut out = BTreeMap::new();
    let Ok(raw) = fs::read_to_string(config_dir.join("settings.toml")) else {
        return out;
    };
    let Ok(doc) = toml::from_str::<toml::Value>(&raw) else {
        return out;
    };
    if let Some(tbl) = doc
        .get("switch")
        .and_then(|s| s.get("overrides"))
        .and_then(|o| o.as_table())
    {
        for (k, v) in tbl {
            if let Some(p) = v.as_str() {
                out.insert(k.clone(), expand_tilde(p));
            }
        }
    }
    out
}

pub fn compute_active_system(
    _config_dir: &Path,
    active_state: Option<&ActiveVersionsState>,
    overrides: &BTreeMap<String, PathBuf>,
    rows: &[InputStatusRow],
) -> Vec<ActiveComponentStatus> {
    let mut names: Vec<String> = Vec::new();
    for preferred in ["decknix", "deckmacs", "nc-config"] {
        if overrides.contains_key(preferred)
            || rows.iter().any(|r| r.flake == "system" && r.name == preferred)
            || active_state.map(|s| s.revisions.contains_key(preferred)).unwrap_or(false)
        {
            names.push(preferred.to_string());
        }
    }
    for k in overrides.keys() {
        if !names.contains(k) {
            names.push(k.clone());
        }
    }

    let mut out = Vec::new();
    for name in names {
        let sys_row = rows.iter().find(|r| r.flake == "system" && r.name == name);
        let active_full = active_state
            .and_then(|s| s.revisions.get(&name).cloned())
            .or_else(|| sys_row.and_then(|r| r.pinned_rev.clone()));

        if let Some(ov_path) = overrides.get(&name) {
            let head_full = git_short_rev(ov_path);
            let dirty_files = if ov_path.join(".git").exists() {
                git_dirty_count(ov_path)
            } else {
                0
            };
            let behind_origin = git_commit_distance(ov_path, "HEAD", "@{u}").unwrap_or(0);
            let pending_commits = match (active_full.as_deref(), head_full.as_deref()) {
                (Some(a), Some(h)) if !a.is_empty() && !h.is_empty() => {
                    if h.starts_with(a) || a.starts_with(h) {
                        0
                    } else {
                        git_commit_distance(ov_path, a, "HEAD").unwrap_or(1)
                    }
                }
                _ => 0,
            };
            let switch_needed = pending_commits > 0 || dirty_files > 0;
            out.push(ActiveComponentStatus {
                name,
                mode: "override".into(),
                checkout_path: Some(ov_path.display().to_string()),
                active_rev: active_full.as_deref().map(short7),
                target_rev: head_full.as_deref().map(short7),
                pending_commits,
                dirty_files,
                behind_origin,
                switch_needed,
            });
        } else {
            let pending = sys_row.and_then(|r| r.commits_behind).unwrap_or(0);
            let target = sys_row.and_then(|r| r.upstream_rev.clone());
            out.push(ActiveComponentStatus {
                name,
                mode: "locked".into(),
                checkout_path: None,
                active_rev: active_full.as_deref().map(short7),
                target_rev: target.as_deref().map(short7),
                pending_commits: pending,
                dirty_files: 0,
                behind_origin: 0,
                switch_needed: pending > 0,
            });
        }
    }
    out
}

pub fn run(action: InputsAction) -> anyhow::Result<i32> {
    let cfg = load_updater_config();
    let config_dir = dirs::home_dir().unwrap_or_default().join(".config/decknix");
    let hub_dir = config_dir.join("hub");

    match action {
        InputsAction::Status(args) => {
            let rows = collect_status(&cfg, args.flake.as_deref(), args.offline);
            let behind = rows.iter().filter(|r| r.state == "behind").count();
            let active_state: Option<ActiveVersionsState> = fs::read_to_string(active_versions_path())
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok());
            let overrides = load_switch_overrides_map(&config_dir);
            let active_system =
                compute_active_system(&config_dir, active_state.as_ref(), &overrides, &rows);
            let feed = FlakeInputsFeed {
                version: 1,
                updated: format_iso8601(now_epoch()),
                total: rows.len(),
                behind,
                items: rows.clone(),
                active_system,
            };
            let _ = write_inputs_feed(&hub_dir, &feed);
            if args.json {
                println!("{}", serde_json::to_string_pretty(&feed)?);
            } else if !args.quiet {
                if rows.is_empty() {
                    println!("No flake inputs found.");
                } else {
                    print_status_table(&rows);
                    println!("\nSummary: {} total inputs, {} behind upstream.", feed.total, feed.behind);
                }
            }
            Ok(0)
        }
        InputsAction::Update(args) => {
            if args.input.is_none() && args.policy.is_none() {
                anyhow::bail!("specify either an <INPUT> name or --policy <live|scheduled|notify|all>");
            }
            let rows = collect_status(&cfg, args.flake.as_deref(), false);
            let mut updated_any = false;
            let mut failed = 0usize;
            let mut report = Vec::new();

            for row in &rows {
                if let Some(ref target_name) = args.input {
                    if !row.name.eq_ignore_ascii_case(target_name) {
                        continue;
                    }
                }
                if let Some(pf) = args.policy {
                    let matches_policy = match pf {
                        PolicyFilter::Live => row.policy == "live",
                        PolicyFilter::Scheduled => row.policy == "scheduled",
                        PolicyFilter::Notify => row.policy == "notify",
                        PolicyFilter::All => row.policy != "pinned",
                    };
                    if !matches_policy {
                        continue;
                    }
                }
                if row.state == "current" {
                    if !args.json {
                        println!("✓ {}/{}: already current ({})", row.flake, row.name, row.pinned_rev.as_deref().unwrap_or("-"));
                    }
                    continue;
                }
                let rule_cfg = cfg
                    .flakes
                    .iter()
                    .find(|f| f.name == row.flake)
                    .and_then(|f| f.inputs.get(&row.name));

                if args.dry_run {
                    println!(
                        "DRY-RUN would update {}/{} [{}]: {} -> {}",
                        row.flake,
                        row.name,
                        row.policy,
                        row.pinned_rev.as_deref().unwrap_or("?"),
                        row.upstream_rev.as_deref().unwrap_or("?")
                    );
                    continue;
                }

                let dir = PathBuf::from(&row.flake_path);
                let verify_cmd = rule_cfg.and_then(|r| r.verify_cmd.as_deref());
                let res = update_lock_with_rollback(
                    &dir,
                    |d| run_nix_flake_update(d, &row.name),
                    |d| run_nix_verify(d, verify_cmd),
                );
                match res {
                    Ok(true) => {
                        updated_any = true;
                        let mut live_synced = false;
                        if args.apply_live && row.policy == "live" {
                            if let Some(cmd) = rule_cfg.and_then(|r| r.live_sync_cmd.as_deref()) {
                                let st = Command::new("/bin/sh")
                                    .current_dir(&dir)
                                    .args(["-c", cmd])
                                    .status();
                                live_synced = st.map(|s| s.success()).unwrap_or(false);
                            }
                        }
                        if !args.json {
                            println!(
                                "✅ Updated {}/{} [{}]: {} -> {}{}",
                                row.flake,
                                row.name,
                                row.policy,
                                row.pinned_rev.as_deref().unwrap_or("?"),
                                row.upstream_rev.as_deref().unwrap_or("?"),
                                if live_synced { " (synced in-place)" } else { "" }
                            );
                        }
                        report.push(serde_json::json!({
                            "flake": row.flake,
                            "input": row.name,
                            "status": "updated",
                            "live_synced": live_synced
                        }));
                    }
                    Ok(false) => {
                        if !args.json {
                            println!("✓ {}/{}: lock unchanged", row.flake, row.name);
                        }
                    }
                    Err(e) => {
                        failed += 1;
                        eprintln!("❌ Failed updating {}/{}: {}", row.flake, row.name, e);
                        report.push(serde_json::json!({
                            "flake": row.flake,
                            "input": row.name,
                            "status": "rolled_back",
                            "error": e.to_string()
                        }));
                    }
                }
            }

            if updated_any {
                // Refresh flake-inputs.json after updates
                let fresh = collect_status(&cfg, None, false);
                let behind = fresh.iter().filter(|r| r.state == "behind").count();
                let _ = write_inputs_feed(
                    &hub_dir,
                    &FlakeInputsFeed {
                        version: 1,
                        updated: format_iso8601(now_epoch()),
                        total: fresh.len(),
                        behind,
                        items: fresh.clone(),
                        active_system: compute_active_system(
                            &config_dir,
                            fs::read_to_string(active_versions_path())
                                .ok()
                                .and_then(|s| serde_json::from_str::<ActiveVersionsState>(&s).ok())
                                .as_ref(),
                            &load_switch_overrides_map(&config_dir),
                            &fresh,
                        ),
                    },
                );
                if args.warm {
                    let _ = Command::new("decknix")
                        .args(["switch", "--warm"])
                        .status();
                }
            }

            if args.json {
                println!("{}", serde_json::to_string_pretty(&report)?);
            }
            Ok(if failed == 0 { 0 } else { 1 })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use tempfile::tempdir;

    #[test]
    fn parse_github_urls_and_release_urls() {
        assert_eq!(
            parse_github_repo_from_url("ssh://git@github.com/acme/tools.git").as_deref(),
            Some("acme/tools")
        );
        assert_eq!(
            parse_github_repo_from_url("https://github.com/acme/tools").as_deref(),
            Some("acme/tools")
        );
        assert_eq!(
            parse_github_release_url(
                "https://github.com/GoogleContainerTools/config-sync/releases/download/v1.24.1/nomos_darwin_arm64"
            ),
            Some((
                "GoogleContainerTools/config-sync".to_string(),
                "v1.24.1".to_string()
            ))
        );
    }

    #[test]
    fn parse_flake_lock_reads_github_git_and_release_inputs_and_skips_follows() {
        let lock = json!({
            "root": "root",
            "nodes": {
                "root": {
                    "inputs": {
                        "ai-plugins": "ai-plugins",
                        "tool-repo": "tool-repo",
                        "nomos": "nomos",
                        "followed": ["decknix", "nixpkgs"]
                    }
                },
                "ai-plugins": {
                    "locked": {
                        "type": "github", "owner": "acme", "repo": "ai-plugins",
                        "rev": "3df43a466bbb1ce53dd3ac805f08b5bc2309e3f0",
                        "lastModified": 1796000000
                    },
                    "original": { "type": "github", "owner": "acme", "repo": "ai-plugins" }
                },
                "tool-repo": {
                    "locked": {
                        "type": "git", "url": "ssh://git@github.com/acme/tool-repo.git",
                        "ref": "refs/heads/main",
                        "rev": "446884845b000000000000000000000000000000",
                        "lastModified": 1795500000
                    },
                    "original": { "type": "git", "url": "ssh://git@github.com/acme/tool-repo.git", "ref": "main" }
                },
                "nomos": {
                    "locked": {
                        "type": "file",
                        "url": "https://github.com/GoogleContainerTools/config-sync/releases/download/v1.24.1/nomos_darwin_arm64"
                    },
                    "original": {
                        "type": "file",
                        "url": "https://github.com/GoogleContainerTools/config-sync/releases/download/v1.24.1/nomos_darwin_arm64"
                    }
                }
            }
        });
        let mut pol = BTreeMap::new();
        pol.insert(
            "ai-plugins".to_string(),
            InputRuleConfig {
                policy: InputPolicy::Live,
                ..Default::default()
            },
        );
        let items = parse_flake_lock("org", Path::new("/tmp/org"), &lock, &pol);
        assert_eq!(items.len(), 3);
        assert_eq!(items[0].name, "ai-plugins");
        assert_eq!(items[0].policy, InputPolicy::Live);
        assert_eq!(items[0].repo.as_deref(), Some("acme/ai-plugins"));
        assert_eq!(items[1].name, "nomos");
        assert_eq!(items[1].pinned_version.as_deref(), Some("v1.24.1"));
        assert_eq!(items[2].name, "tool-repo");
        assert_eq!(items[2].git_ref.as_deref(), Some("main"));
    }

    #[test]
    fn update_lock_with_rollback_restores_lockfile_on_verify_failure() {
        let tmp = tempdir().unwrap();
        let lock = tmp.path().join("flake.lock");
        let original = b"{\"version\":7,\"rev\":\"old\"}\n";
        fs::write(&lock, original).unwrap();

        let err = update_lock_with_rollback(
            tmp.path(),
            |d| {
                fs::write(d.join("flake.lock"), b"{\"version\":7,\"rev\":\"broken\"}\n")?;
                Ok(())
            },
            |_| anyhow::bail!("eval failed"),
        );
        assert!(err.is_err());
        assert_eq!(fs::read(&lock).unwrap(), original);
    }

    #[test]
    fn active_system_detects_override_pending_commits_and_dirty_files() {
        let tmp = tempdir().unwrap();
        let repo = tmp.path().join("decknix");
        fs::create_dir_all(&repo).unwrap();
        let run_git = |args: &[&str]| {
            let st = Command::new("git")
                .args(["-C", &repo.to_string_lossy()])
                .args(args)
                .env("GIT_AUTHOR_NAME", "Test")
                .env("GIT_AUTHOR_EMAIL", "test@example.com")
                .env("GIT_COMMITTER_NAME", "Test")
                .env("GIT_COMMITTER_EMAIL", "test@example.com")
                .status()
                .unwrap();
            assert!(st.success(), "git {:?} failed", args);
        };
        run_git(&["init", "-q"]);
        fs::write(repo.join("a.txt"), "v1\n").unwrap();
        run_git(&["add", "a.txt"]);
        run_git(&["commit", "-q", "-m", "c1"]);
        let c1 = git_short_rev(&repo).unwrap();

        fs::write(repo.join("a.txt"), "v2\n").unwrap();
        run_git(&["add", "a.txt"]);
        run_git(&["commit", "-q", "-m", "c2"]);
        fs::write(repo.join("a.txt"), "v3\n").unwrap();
        run_git(&["add", "a.txt"]);
        run_git(&["commit", "-q", "-m", "c3"]);
        // Plus 1 dirty unstaged edit
        fs::write(repo.join("dirty.txt"), "wip\n").unwrap();

        let mut revs = BTreeMap::new();
        revs.insert("decknix".into(), c1.clone());
        let active_state = ActiveVersionsState {
            system_path: "/nix/store/fake".into(),
            switched_at: 1000,
            revisions: revs,
        };
        let mut overrides = BTreeMap::new();
        overrides.insert("decknix".into(), repo.clone());

        // Also verify load_switch_overrides_map parses real [switch.overrides] TOML
        fs::write(
            tmp.path().join("settings.toml"),
            format!("[switch.overrides]\ndecknix = \"{}\"\n", repo.display()),
        )
        .unwrap();
        let loaded = load_switch_overrides_map(tmp.path());
        assert_eq!(loaded.get("decknix"), Some(&repo));

        let status = compute_active_system(tmp.path(), Some(&active_state), &overrides, &[]);
        assert_eq!(status.len(), 1);
        assert_eq!(status[0].name, "decknix");
        assert_eq!(status[0].mode, "override");
        assert_eq!(status[0].pending_commits, 2);
        assert_eq!(status[0].dirty_files, 1);
        assert!(status[0].switch_needed);
    }
}

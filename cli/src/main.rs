use clap::{Parser, Subcommand, Args, CommandFactory};
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::process::Command;
use std::fs;
use std::path::{Path, PathBuf};
use std::io::Write;
use std::time::{SystemTime, UNIX_EPOCH, Duration};

mod session;
mod session_msg;
mod session_lookup;
mod session_lifecycle;
mod session_archive;
mod repo_sync;
mod wt_finished;
mod emacs_cycle;
mod hub_settings;
mod login;
mod onboarding;
mod brew;
mod router;
mod llm;
mod inputs;
mod bus;
mod pipeline;
mod conductor;
mod secrets;

// 1. Static Core Commands
#[derive(Parser)]
#[command(name = "decknix")]
#[command(about = "The Decknix Framework CLI", long_about = None)]
#[command(disable_help_subcommand = true)] // we take over 'help'
struct Cli {
    #[command(subcommand)]
    command: Option<Commands>,
}

#[derive(Subcommand)]
enum Commands {
    /// Update flake inputs
    Update {
        /// Specific input to update
        input: Option<String>,
    },
    /// Switch system configuration
    Switch {
        /// Build only — don't activate (uses darwin-rebuild build instead of switch)
        #[arg(long)]
        dry_run: bool,

        /// Bypass the preflight equality check and always run darwin-rebuild switch.
        /// Useful when you want to re-run activation scripts even though the built
        /// system derivation is already the currently-active one.
        #[arg(long)]
        force: bool,

        /// Override flake input(s) with local paths (repeatable, INPUT=PATH).
        /// Example: --override decknix=~/Code/me/decknix --override my-org=~/Code/my-org/my-org-config
        #[arg(long, value_name = "INPUT=PATH")]
        r#override: Vec<String>,

        /// Ignore the [switch.overrides] table in ~/.config/decknix/settings.toml.
        /// Only overrides supplied on the CLI (if any) will be applied, so the switch
        /// resolves against the published flake inputs.
        #[arg(long)]
        no_overrides: bool,

        /// Also restart the Emacs daemon and bring every window and agent session
        /// back: saves the layout first, switches, restarts the daemon (only if the
        /// switch succeeded and Emacs is behind the profile), opens a frame, restores
        /// without prompting and prints what came back.
        #[arg(long, conflicts_with = "dry_run")]
        restart_emacs: bool,

        /// Pre-build the system derivation unprivileged and cache its store path
        /// (~/.local/state/decknix/switch-warm.json) so the next `decknix switch`
        /// prompts for sudo immediately and activates without re-evaluating Nix.
        #[arg(long, conflicts_with_all = ["dry_run", "restart_emacs"])]
        warm: bool,
    },
    /// Manage git worktrees
    Wt {
        #[command(subcommand)]
        action: WtAction,
    },
    /// Find, create, and resume Claude sessions (workspace + tag aware)
    #[command(alias = "s")]
    Session {
        #[command(subcommand)]
        action: session::SessionAction,
    },
    /// Keep local clones fresh: fetch + fast-forward each repo's default branch
    #[command(alias = "repo")]
    Repos {
        #[command(subcommand)]
        action: repo_sync::RepoAction,
    },
    /// Settings the decknix-hub daemon reads at runtime (no rebuild needed)
    Hub {
        #[command(subcommand)]
        action: hub_settings::HubAction,
    },
    /// Store credentials in the OS keychain (never inside ~/.config/decknix)
    Secrets {
        #[command(subcommand)]
        action: secrets::SecretsAction,
    },
    /// Check status of and perform logins across core and org tools
    Login(login::LoginArgs),
    /// Install decknix with a tiered adoption plan
    Install(onboarding::InstallArgs),
    /// Adopt or remove a tier or component in ~/.config/decknix/adoption.toml
    Adopt(onboarding::AdoptArgs),
    /// Uninstall a tier, component, or the full decknix system
    Uninstall(onboarding::UninstallArgs),
    /// Verify decknix health or scan for leftover artifacts (--leftovers)
    Doctor(onboarding::DoctorArgs),
    /// Read-only Homebrew audit helper (classifies leaves and casks as duplicate, migratable, or keep)
    Brew {
        #[command(subcommand)]
        action: brew::BrewAction,
    },
    /// Model-free event router for role-specialised agent lanes (shipper, shepherd, builder, verifier, coordinator)
    Router {
        #[command(subcommand)]
        action: router::RouterAction,
    },
    /// Continuous local LLM distillation, corpus harvesting, and shadow confidence tracking
    Llm {
        #[command(subcommand)]
        action: llm::LlmAction,
    },
    /// Inspect flake input drift vs upstream and run policy-driven lockfile updates (`live`, `scheduled`, `notify`, `pinned`)
    Inputs {
        #[command(subcommand)]
        action: inputs::InputsAction,
    },
    /// Agent Conductor local EventBus (Kafka-shaped SQLite WAL topics, threads, channels & DecisionCards)
    Bus {
        #[command(subcommand)]
        action: bus::BusAction,
    },
    /// Declarative Phased Pipeline DAG Engine (fan-out, barrier joins, bounded loops, human gates, Mermaid overview)
    Pipeline {
        #[command(subcommand)]
        action: pipeline::PipelineAction,
    },
    /// Agent Conductor Topic Composer & 3-Tier Hybrid Worker Pool (CLI, local MLX, ephemeral/warm agents)
    Conductor {
        #[command(subcommand)]
        action: conductor::ConductorAction,
    },
    /// Pull local changes to agent skills/commands back into repositories
    PullLocalChanges {
        /// Actually perform the copies and commits
        #[arg(long)]
        apply: bool,
        /// Commit message (generated if not provided)
        #[arg(long)]
        message: Option<String>,
        /// Destination for new files (defaults to the org overlay for files in its workspace, else decknix)
        #[arg(long)]
        to: Option<String>,
        /// Pull files even when their content looks STALE (matches an older
        /// committed revision of the source, i.e. pulling would regress it)
        #[arg(long)]
        force: bool,
    },
    Help {
        /// The command to look up
        subcommand: Option<String>,
    },
    // This variant catches unknown commands to check extensions
    #[command(external_subcommand)]
    External(Vec<String>),
}

#[derive(Subcommand)]
enum WtAction {
    /// List all worktrees from the registry
    List {
        /// Filter by owner/repo
        #[arg(long)]
        repo: Option<String>,
    },
    /// Re-probe worktrees and update the cache
    Refresh {
        /// Specific repo to refresh
        #[arg(long)]
        repo: Option<String>,
    },
    /// Prune git worktree metadata (only)
    PruneMetadata {
        /// Specific repo to prune metadata
        #[arg(long)]
        repo: Option<String>,
    },
    /// Expunge stale worktrees (full sweep: directory + branch + metadata + fork-remotes)
    Prune {
        /// Actually perform the deletion
        #[arg(long)]
        apply: bool,
        /// Only include these worktree paths (file with one path per line)
        #[arg(long)]
        paths_file: Option<PathBuf>,
        /// Use 'git branch -d' instead of '-D'
        #[arg(long)]
        safe_delete_branch: bool,
        /// Pass --force to 'git worktree remove' (removes a dirty or locked worktree)
        #[arg(long)]
        force: bool,
        #[command(flatten)]
        filter: WtFilter,
    },
    /// Sweep orphan fork remotes
    CleanForkRemotes {
        /// Don't actually delete
        #[arg(long)]
        dry_run: bool,
    },
    /// Dump the registry
    Registry {
        /// Output in JSON format
        #[arg(long)]
        json: bool,
    },
    /// Dry-run report: stale / dirty / orphan-fork / branch-deleted-upstream
    Audit {
        /// Output in JSON format
        #[arg(long)]
        json: bool,
        #[command(flatten)]
        filter: WtFilter,
        /// Remove matching worktrees (use --apply to actually delete; otherwise dry-run)
        #[arg(long)]
        clean: bool,
        /// Actually perform the deletion (only meaningful with --clean)
        #[arg(long)]
        apply: bool,
    },
    /// List worktrees whose upstream branch has been deleted
    Orphans {
        /// Output in JSON format
        #[arg(long)]
        json: bool,
        #[command(flatten)]
        filter: WtFilter,
        /// Remove matching orphan worktrees (use --apply to actually delete)
        #[arg(long)]
        clean: bool,
        /// Actually perform the deletion (only meaningful with --clean)
        #[arg(long)]
        apply: bool,
    },
    /// Remove worktrees whose PR is merged or closed (by GitHub's PR state)
    ///
    /// Covers review worktrees (`pr-N`, detached) and squash- or rebase-merged
    /// or closed PRs of your own, which the git-based verbs cannot see.  Keeps
    /// anything with uncommitted changes, commits not in the PR, or an open
    /// session.  Previews unless --apply is given.
    Finished {
        /// Output the plan as JSON
        #[arg(long)]
        json: bool,
        #[command(flatten)]
        filter: WtFilter,
        /// Actually remove the worktrees marked for removal
        #[arg(long)]
        apply: bool,
    },
    /// Clean up old merged worktrees
    Clean {
        #[command(flatten)]
        filter: WtFilter,
        /// Restrict to orphan worktrees (upstream branch deleted), ignoring --older-than default
        #[arg(long)]
        orphans: bool,
        /// Actually perform the deletion
        #[arg(long)]
        apply: bool,
    },
}

/// Find-style filter options shared by audit / orphans / clean.
#[derive(Args, Debug, Clone, Default)]
struct WtFilter {
    /// Regex matched against repo identifier or worktree path
    #[arg(long, short = 'r')]
    regex: Option<String>,
    /// Only include worktrees whose mtime is older than this (e.g. 7d, 12h, 30m)
    #[arg(long)]
    older_than: Option<String>,
}

/// Expand ~ and validate a directory path, returning a canonical path.
fn resolve_path(raw: &str, context: &str) -> anyhow::Result<PathBuf> {
    let expanded = if raw.starts_with("~/") {
        dirs::home_dir()
            .unwrap_or_default()
            .join(&raw[2..])
    } else {
        PathBuf::from(raw)
    };
    let path = expanded.canonicalize().unwrap_or(expanded);
    if !path.is_dir() {
        anyhow::bail!("{}: '{}' is not a directory", context, path.display());
    }
    Ok(path)
}

/// Where an override value came from — used to annotate status output.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OverrideSource {
    Config,
    Cli,
}

/// Parse the `[switch.overrides]` table out of a settings.toml string.
///
/// Returns an empty map when the section (or the file) is missing so callers
/// can treat "no config" and "config with no overrides" identically.
fn parse_switch_overrides(toml_str: &str) -> anyhow::Result<BTreeMap<String, String>> {
    if toml_str.trim().is_empty() {
        return Ok(BTreeMap::new());
    }
    let value: toml::Value = toml::from_str(toml_str)
        .map_err(|e| anyhow::anyhow!("failed to parse settings.toml: {}", e))?;
    let Some(overrides) = value
        .get("switch")
        .and_then(|s| s.get("overrides"))
        .and_then(|o| o.as_table())
    else {
        return Ok(BTreeMap::new());
    };
    let mut out = BTreeMap::new();
    for (k, v) in overrides {
        let s = v.as_str().ok_or_else(|| anyhow::anyhow!(
            "settings.toml: [switch.overrides] '{}' must be a string path, got {}",
            k, v.type_str()
        ))?;
        out.insert(k.clone(), s.to_string());
    }
    Ok(out)
}

/// Merge config-file overrides with CLI overrides, tagging each with its source.
///
/// - `no_overrides = true` drops the config layer entirely; only CLI wins.
/// - Otherwise, config entries are kept in their original order; any input that
///   also appears on the CLI flips to the CLI value and is tagged `Cli`.
/// - CLI-only inputs are appended after the config ones.
fn merge_override_sources(
    config: &[(String, String)],
    cli: &[(String, String)],
    no_overrides: bool,
) -> Vec<(String, String, OverrideSource)> {
    if no_overrides {
        return cli.iter()
            .map(|(k, v)| (k.clone(), v.clone(), OverrideSource::Cli))
            .collect();
    }
    let cli_map: BTreeMap<&str, &str> = cli.iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let mut seen: HashSet<String> = HashSet::new();
    let mut out: Vec<(String, String, OverrideSource)> = Vec::new();
    for (k, v) in config {
        if let Some(cli_v) = cli_map.get(k.as_str()) {
            out.push((k.clone(), cli_v.to_string(), OverrideSource::Cli));
        } else {
            out.push((k.clone(), v.clone(), OverrideSource::Config));
        }
        seen.insert(k.clone());
    }
    for (k, v) in cli {
        if !seen.contains(k) {
            out.push((k.clone(), v.clone(), OverrideSource::Cli));
        }
    }
    out
}

/// Read `~/.config/decknix/settings.toml` and return its `[switch.overrides]`.
/// Missing file returns an empty vec; malformed file surfaces an error.
/// Ordering is preserved by insertion; the underlying BTreeMap gives us a
/// stable alphabetical order across runs.
fn load_switch_overrides_from_settings(settings_path: &Path) -> anyhow::Result<Vec<(String, String)>> {
    if !settings_path.exists() {
        return Ok(Vec::new());
    }
    let contents = fs::read_to_string(settings_path)
        .map_err(|e| anyhow::anyhow!("reading {}: {}", settings_path.display(), e))?;
    let map = parse_switch_overrides(&contents)?;
    Ok(map.into_iter().collect())
}

// 2. Dynamic Configuration Schema
#[derive(Deserialize, Debug, Clone)]
struct ExtensionConfig {
    description: String,
    command: String, // Path to script or executable
}

type ExtensionMap = HashMap<String, ExtensionConfig>;

// 3. Agent Sync Manifest Schema
#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct AgentSyncManifest {
    pub version: u32,
    pub files: HashMap<String, ManifestEntry>,
}

#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct ManifestEntry {
    /// SHA256 hash of the file when last deployed or pulled
    pub hash: String,
    /// The Nix store path it was deployed from (if known)
    pub nix_store_path: Option<String>,
    /// The repository name it belongs to (e.g. "decknix", "my-org-config")
    pub source_repo: String,
    /// The relative path within that repository
    pub repo_path: String,
}

impl AgentSyncManifest {
    pub fn load() -> anyhow::Result<Self> {
        let path = manifest_path();
        if !path.exists() {
            return Ok(AgentSyncManifest {
                version: 1,
                files: HashMap::new(),
            });
        }
        let content = fs::read_to_string(path)?;
        let manifest = serde_json::from_str(&content)?;
        Ok(manifest)
    }

    pub fn save(&self) -> anyhow::Result<()> {
        let path = manifest_path();
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let content = serde_json::to_string_pretty(self)?;
        fs::write(path, content)?;
        Ok(())
    }
}

fn manifest_path() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_default()
        .join(".config/decknix/agent-sync-manifest.json")
}

/// Compute the lowercase-hex SHA-256 of a file by shelling out to the same
/// tool the agent-sync activation script uses (`sha256sum`), so the hashes the
/// CLI compares against are byte-for-byte identical to what Nix wrote into the
/// manifest. Falls back to `shasum -a 256` (macOS base system) if `sha256sum`
/// (coreutils) is not on PATH. Avoids pulling crypto crates into the CLI's
/// dependency tree (and the cargoHash churn that comes with it).
fn calculate_hash(path: &Path) -> anyhow::Result<String> {
    let run = |program: &str, args: &[&str]| -> Option<String> {
        let out = Command::new(program)
            .args(args)
            .arg(path)
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        String::from_utf8(out.stdout)
            .ok()?
            .split_whitespace()
            .next()
            .map(|s| s.to_string())
    };

    run("sha256sum", &[])
        .or_else(|| run("shasum", &["-a", "256"]))
        .ok_or_else(|| anyhow::anyhow!("failed to compute sha256 for {}", path.display()))
}

/// Expand a manifest live-path (`~/…`) into an absolute path.
fn expand_live_path(raw: &str) -> PathBuf {
    if let Some(rest) = raw.strip_prefix("~/") {
        dirs::home_dir().unwrap_or_default().join(rest)
    } else {
        PathBuf::from(raw)
    }
}

/// Look `repo_name` up in a `{"name": "~/path"}` JSON object, as written by
/// `decknix.cli.agentSync.repoRoots` to `~/.config/decknix/agent-sync-repos.json`.
fn declared_repo_root(json: &str, repo_name: &str) -> Option<PathBuf> {
    let map: HashMap<String, String> = serde_json::from_str(json).ok()?;
    map.get(repo_name).map(|p| expand_live_path(p))
}

/// Resolve a manifest `source_repo` name to its checkout root on disk.
///
/// `DECKNIX_DEV` wins for the framework itself; then the roots declared in
/// Nix; then a `[switch.overrides]` entry of the same name, since a local
/// override already says where that input's checkout is. Only the framework
/// has a built-in default: every other repository is named by whoever
/// registers its files.
fn resolve_repo_root(repo_name: &str) -> Option<PathBuf> {
    let config_dir = dirs::home_dir().unwrap_or_default().join(".config/decknix");
    if repo_name == "decknix" {
        if let Ok(dev) = std::env::var("DECKNIX_DEV") {
            return Some(PathBuf::from(dev));
        }
    }
    if let Some(root) = fs::read_to_string(config_dir.join("agent-sync-repos.json"))
        .ok()
        .and_then(|json| declared_repo_root(&json, repo_name))
    {
        return Some(root);
    }
    if let Some((_, path)) = load_switch_overrides_from_settings(&config_dir.join("settings.toml"))
        .unwrap_or_default()
        .into_iter()
        .find(|(name, _)| name == repo_name)
    {
        return Some(expand_live_path(&path));
    }
    match repo_name {
        "decknix" => {
            let home = dirs::home_dir().unwrap_or_default();
            let preferred = home.join("Code/ldeck/decknix");
            Some(if preferred.exists() { preferred } else { home.join("tools/decknix") })
        }
        "deckmacs" => {
            let home = dirs::home_dir().unwrap_or_default();
            let preferred = home.join("Code/ldeck/deckmacs");
            Some(if preferred.exists() { preferred } else { home.join("tools/deckmacs") })
        }
        _ => None,
    }
}

/// Run `git -C <repo> <args>` and return trimmed stdout regardless of exit
/// status. Some git porcelain we rely on (notably `diff --no-index`) exits
/// non-zero precisely *because* the files differ, yet still prints the output
/// we want; and lookups like `rev-parse <sha>:<missing-path>` exit non-zero
/// with empty stdout, which callers treat as "no match". Returns None only if
/// git could not be spawned at all.
fn git_stdout(repo: &Path, args: &[&str]) -> Option<String> {
    let out = Command::new("git").arg("-C").arg(repo).args(args).output().ok()?;
    Some(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// How a live file that diverges from its recorded manifest hash relates to the
/// *current* source in its repo and that source's git history. This is what lets
/// `pull-local-changes` tell a genuine new local edit apart from a stale copy
/// whose pull would silently regress the tracked source.
enum DriftClass {
    /// Live content already equals the on-disk source — the manifest hash is
    /// merely stale (e.g. after a redeploy); pulling is a harmless no-op that
    /// just re-syncs the manifest hash.
    Identical,
    /// Live content is not present anywhere in the source's history — a genuine
    /// local edit worth pulling. Carries an approximate added/removed line count
    /// versus the current source.
    NewEdit { added: u64, removed: u64 },
    /// Live content matches an *older* committed revision of the source — pulling
    /// it back would REGRESS the source. Carries that commit (short sha +
    /// subject) and how many later commits changed the file after it.
    Stale { short: String, subject: String, behind: usize },
    /// Could not compute the live file's git blob at all (git binary missing or
    /// the file is unreadable) — cannot classify. Note this is *not* reached
    /// merely because the source is untracked or its root isn't a repo: in that
    /// case history/identity lookups simply come up empty and the file falls
    /// through to the conservative [`DriftClass::NewEdit`], so we never falsely
    /// mark an unverifiable file as `Stale` (which would wrongly skip it).
    Untracked,
}

/// Classify a live file against its source's git history. See [`DriftClass`].
fn classify_drift(repo_root: &Path, repo_path: &str, live_path: &Path) -> DriftClass {
    let live_str = live_path.to_string_lossy().to_string();
    // Blob hash git would assign to the live content.
    let live_blob = match git_stdout(repo_root, &["hash-object", "--", &live_str]) {
        Some(h) if !h.is_empty() => h,
        _ => return DriftClass::Untracked,
    };

    // Same for the on-disk source in the repo working tree.
    let src_on_disk = repo_root.join(repo_path);
    let src_str = src_on_disk.to_string_lossy().to_string();
    if let Some(src_blob) = git_stdout(repo_root, &["hash-object", "--", &src_str]) {
        if !src_blob.is_empty() && src_blob == live_blob {
            return DriftClass::Identical;
        }
    }

    // Walk the source file's history newest-first; if some commit's blob equals
    // the live blob, the live file *is* that older revision -> stale/regression.
    if let Some(log) = git_stdout(repo_root, &["log", "--format=%H%x1f%s", "--", repo_path]) {
        for (behind, line) in log.lines().enumerate() {
            let mut parts = line.splitn(2, '\u{1f}');
            let commit = parts.next().unwrap_or("");
            let subject = parts.next().unwrap_or("").to_string();
            if commit.is_empty() {
                continue;
            }
            let spec = format!("{}:{}", commit, repo_path);
            if let Some(blob) = git_stdout(repo_root, &["rev-parse", "--verify", "-q", &spec]) {
                if !blob.is_empty() && blob == live_blob {
                    let short = commit.chars().take(9).collect::<String>();
                    return DriftClass::Stale { short, subject, behind };
                }
            }
        }
    }

    // Genuine new/divergent content: report churn versus the on-disk source.
    let (mut added, mut removed) = (0u64, 0u64);
    if let Some(numstat) = git_stdout(
        repo_root,
        &["diff", "--numstat", "--no-index", "--", &src_str, &live_str],
    ) {
        if let Some(first) = numstat.lines().next() {
            let mut cols = first.split_whitespace();
            added = cols.next().and_then(|s| s.parse().ok()).unwrap_or(0);
            removed = cols.next().and_then(|s| s.parse().ok()).unwrap_or(0);
        }
    }
    DriftClass::NewEdit { added, removed }
}

// Merge configs from decknix, and custom system and home extensions
fn load_merged_extensions() -> ExtensionMap {
    let mut map = HashMap::new();

    let paths = vec![
        PathBuf::from("/etc/decknix/extensions.json"),
        dirs::home_dir().unwrap_or_default().join(".config/decknix/extensions.json"),
    ];

    for path in paths {
        if let Ok(file) = fs::File::open(&path) {
            if let Ok(m) = serde_json::from_reader::<_, ExtensionMap>(file) {
                map.extend(m);
            }
        }
    }

    if let Ok(env_path) = std::env::var("DECKNIX_CONFIG") {
        if let Ok(file) = fs::File::open(env_path) {
            if let Ok(env_map) = serde_json::from_reader::<_, ExtensionMap>(file) {
                map.extend(env_map);
            }
        }
    }

    map
}

// 1. Define the styles
#[allow(dead_code)]
enum Style {
    B, // bold
    U, // underline
    I, // Italic
    Dim,
    Cyan,
    Green,
    Yellow,
}

fn styled_str(text: &str, styles: &[Style]) -> String {
    let mut codes = String::new();
    for style in styles {
        match style {
            Style::B => codes.push_str("\x1b[1m"),
            Style::U => codes.push_str("\x1b[4m"),
            Style::I => codes.push_str("\x1b[3m"),
            Style::Dim => codes.push_str("\x1b[2m"),
            Style::Cyan => codes.push_str("\x1b[36m"),
            Style::Green => codes.push_str("\x1b[32m"),
            Style::Yellow => codes.push_str("\x1b[33m"),
        }
    }
    // apply codes, then text, then reset everything at the end
    format!("{}{}\x1b[0m", codes, text)
}

#[derive(Debug, Clone, Serialize)]
struct WorktreeEntry {
    repo: String,
    primary: PathBuf,
    worktrees: Vec<(String, PathBuf)>,
    ts: f64,
    stale: bool,
}

impl WorktreeEntry {
    fn to_value(&self) -> lexpr::Value {
        let mut wt_list = Vec::new();
        for (branch, path) in &self.worktrees {
            wt_list.push(lexpr::Value::cons(
                lexpr::Value::string(branch.clone()),
                lexpr::Value::string(path.to_string_lossy().to_string())
            ));
        }
        lexpr::Value::list(vec![
            lexpr::Value::string(self.repo.clone()),
            lexpr::Value::keyword("primary"),
            lexpr::Value::string(self.primary.to_string_lossy().to_string()),
            lexpr::Value::keyword("worktrees"),
            lexpr::Value::list(wt_list),
            lexpr::Value::keyword("ts"),
            lexpr::Value::from(self.ts),
            lexpr::Value::keyword("stale"),
            if self.stale { lexpr::Value::symbol("t") } else { lexpr::Value::Nil },
        ])
    }
}

fn registry_path() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_default()
        .join(".config/decknix/hub/worktrees.el")
}

fn load_registry() -> anyhow::Result<Vec<WorktreeEntry>> {
    let path = registry_path();
    if !path.exists() {
        return Ok(Vec::new());
    }
    let content = fs::read_to_string(&path)?;
    let sexp_str = content.lines()
        .filter(|l| !l.trim_start().starts_with(";;"))
        .collect::<Vec<_>>()
        .join("\n");

    if sexp_str.trim().is_empty() {
        return Ok(Vec::new());
    }

    let value = lexpr::from_str(&sexp_str)?;
    let mut entries = Vec::new();

    if let Some(list) = value.list_iter() {
        for entry_val in list {
            if let Some(items) = entry_val.list_iter() {
                let items: Vec<_> = items.collect();
                if items.is_empty() { continue; }
                let repo = items[0].as_str().unwrap_or_default().to_string();
                let mut primary = PathBuf::new();
                let mut worktrees = Vec::new();
                let mut ts = 0.0;
                let mut stale = false;

                let mut i = 1;
                while i + 1 < items.len() {
                    let key_opt = items[i].as_symbol().or_else(|| items[i].as_keyword());
                    if let Some(key) = key_opt {
                        let val = items[i+1];
                        match key {
                            "primary" | ":primary" => primary = PathBuf::from(val.as_str().unwrap_or_default()),
                            "ts" | ":ts" => ts = val.as_f64().unwrap_or_default(),
                            "stale" | ":stale" => stale = !val.is_nil() && val.as_symbol() != Some("nil"),
                            "worktrees" | ":worktrees" => {
                                if let Some(wt_list) = val.list_iter() {
                                    for wt_pair in wt_list {
                                        if let Some(pair) = wt_pair.as_cons() {
                                            let branch = pair.car().as_str().unwrap_or_default().to_string();
                                            let path = PathBuf::from(pair.cdr().as_str().unwrap_or_default());
                                            worktrees.push((branch, path));
                                        }
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                    i += 2;
                }
                entries.push(WorktreeEntry { repo, primary, worktrees, ts, stale });
            }
        }
    }
    Ok(entries)
}

fn save_registry(entries: &[WorktreeEntry]) -> anyhow::Result<()> {
    let path = registry_path();
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }

    let sexps: Vec<_> = entries.iter().map(|e| e.to_value()).collect();
    let value = lexpr::Value::list(sexps);

    let mut f = fs::File::create(&path)?;
    writeln!(f, ";; Auto-generated worktree registry — do not edit")?;
    writeln!(f, ";; Format: ((\"owner/repo\" :primary PATH :worktrees ((BRANCH . PATH) ...) :ts FLOAT :stale BOOL) ...)")?;
    lexpr::to_writer_custom(&mut f, &value, lexpr::print::Options::elisp())?;
    writeln!(f)?;

    let _ = Command::new("touch").arg(&path).status();
    Ok(())
}

fn with_lock<F, R>(f: F) -> anyhow::Result<R>
where F: FnOnce() -> anyhow::Result<R> {
    let lock_path = dirs::home_dir().unwrap_or_default().join(".config/decknix/hub/worktrees.lock");
    if let Some(parent) = lock_path.parent() {
        fs::create_dir_all(parent)?;
    }
    let file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .open(&lock_path)?;

    let fd = std::os::unix::io::AsRawFd::as_raw_fd(&file);
    let mut retries = 0;
    loop {
        let res = unsafe { libc::flock(fd, libc::LOCK_EX | libc::LOCK_NB) };
        if res == 0 { break; }
        if retries >= 10 {
            anyhow::bail!("Lock contention on worktrees.lock; wait timeout (1s)");
        }
        std::thread::sleep(Duration::from_millis(100));
        retries += 1;
    }

    let result = f();
    unsafe { libc::flock(fd, libc::LOCK_UN) };
    result
}

fn get_git_root(path: &Path) -> Option<PathBuf> {
    if !path.exists() { return None; }
    let output = Command::new("git")
        .args(["rev-parse", "--show-toplevel"])
        .current_dir(path)
        .output()
        .ok()?;
    if output.status.success() {
        let s = String::from_utf8_lossy(&output.stdout).trim().to_string();
        return Some(PathBuf::from(s));
    }
    None
}

fn get_repo_identity(path: &Path) -> Option<String> {
    let output = Command::new("git")
        .args(["remote", "get-url", "origin"])
        .current_dir(path)
        .output()
        .ok()?;
    if output.status.success() {
        let url = String::from_utf8_lossy(&output.stdout).trim().to_string();
        let path_part = if let Some((_, p)) = url.split_once(':') {
            p
        } else if let Some(p) = url.strip_prefix("https://") {
            p.split_once('/').map(|(_, rest)| rest).unwrap_or(p)
        } else {
            &url
        };
        let parts: Vec<&str> = path_part.trim_end_matches(".git").split('/').collect();
        if parts.len() >= 2 {
            let repo = format!("{}/{}", parts[parts.len()-2], parts[parts.len()-1]);
            return Some(repo.to_lowercase());
        }
    }
    None
}

fn list_worktrees(path: &Path) -> anyhow::Result<Vec<(String, PathBuf)>> {
    let output = Command::new("git")
        .args(["--no-optional-locks", "worktree", "list", "--porcelain"])
        .current_dir(path)
        .output()?;
    if !output.status.success() {
        anyhow::bail!("git worktree list failed");
    }
    let s = String::from_utf8_lossy(&output.stdout);
    let mut wts = Vec::new();
    let mut curr_path = PathBuf::new();
    for line in s.lines() {
        if line.starts_with("worktree ") {
            curr_path = PathBuf::from(&line[9..]);
        } else if line.starts_with("branch ") {
            let branch = line[7..].trim_start_matches("refs/heads/").to_string();
            wts.push((branch, curr_path.clone()));
        }
    }
    Ok(wts)
}

fn discover_clones(registry: &[WorktreeEntry]) -> anyhow::Result<HashSet<PathBuf>> {
    let mut clones = HashSet::new();
    for entry in registry {
        if entry.primary.exists() {
            clones.insert(entry.primary.clone());
        }
    }
    clones.extend(repo_sync::configured_clone_paths());
    let sessions_path = dirs::home_dir().unwrap_or_default().join(".config/decknix/agent-sessions.json");
    if sessions_path.exists() {
        if let Ok(content) = fs::read_to_string(&sessions_path) {
            if let Ok(json) = serde_json::from_str::<serde_json::Value>(&content) {
                if let Some(convs) = json.get("conversations").and_then(|v| v.as_object()) {
                    for conv in convs.values() {
                        if let Some(ws) = conv.get("workspace").and_then(|v| v.as_str()) {
                            let path = PathBuf::from(ws);
                            if let Some(root) = get_git_root(&path) {
                                clones.insert(root);
                            }
                        }
                    }
                }
            }
        }
    }
    Ok(clones)
}

fn clean_fork_remotes(dry_run: bool) -> anyhow::Result<()> {
    let registry = load_registry()?;
    for entry in registry {
        if !entry.primary.exists() { continue; }
        let output = Command::new("git").args(["remote"]).current_dir(&entry.primary).output()?;
        let remotes: Vec<String> = String::from_utf8_lossy(&output.stdout).lines().map(|s| s.to_string()).collect();
        let output = Command::new("git").args(["for-each-ref", "--format=%(refname:short) %(upstream:remotename)", "refs/heads/"]).current_dir(&entry.primary).output()?;
        let mut tracked_remotes = HashSet::new();
        for line in String::from_utf8_lossy(&output.stdout).lines() {
            let parts: Vec<&str> = line.split_whitespace().collect();
            if parts.len() == 2 { tracked_remotes.insert(parts[1].to_string()); }
        }
        for remote in remotes {
            if remote == "origin" || remote == "upstream" { continue; }
            if remote.starts_with("origin-") || remote.starts_with("pr/") {
                if !tracked_remotes.contains(&remote) {
                    if dry_run {
                        println!("🔍 [{}] Would remove orphan remote: {}", entry.repo, remote);
                    } else {
                        println!("🗑️  [{}] Removing orphan remote: {}", entry.repo, remote);
                        let _ = Command::new("git").args(["remote", "remove", &remote]).current_dir(&entry.primary).status();
                    }
                }
            }
        }
    }
    Ok(())
}

// Help Printer
fn print_extended_help(extensions: &ExtensionMap) {
    // Print standard built-in help first
    let _ = Cli::command().print_help();

    if !extensions.is_empty() {
        println!("\n\n{}", styled_str("User Extensions:", &[Style::B, Style::U]));

        let mut keys: Vec<&String> = extensions.keys().collect();
        keys.sort(); // sort keys for consistent output

        for key in keys {
            let ext = extensions.get(key).unwrap();
            println!("  {:<12} {}", styled_str(key, &[Style::B]), ext.description);
        }
    } else {
        println!();
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
struct SwitchWarmCache {
    fingerprint: String,
    out_path: String,
    built_at: i64,
}

fn switch_warm_cache_path() -> PathBuf {
    emacs_cycle::state_dir().join("switch-warm.json")
}

/// Fast (<20ms) fingerprint of `~/.config/decknix` and all local flake override
/// repos (HEAD SHA + working-tree status + modified file mtimes). Any edit in
/// any override or local config invalidates the warm cache immediately.
fn switch_inputs_fingerprint(config_dir: &Path, overrides: &[(String, PathBuf)]) -> String {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();

    let hash_file_meta = |h: &mut Sha256, p: &Path| {
        h.update(p.to_string_lossy().as_bytes());
        if let Ok(m) = fs::metadata(p) {
            h.update(m.len().to_le_bytes());
            if let Ok(mt) = m.modified().and_then(|t| t.duration_since(UNIX_EPOCH).map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))) {
                h.update(mt.as_secs().to_le_bytes());
                h.update(mt.subsec_nanos().to_le_bytes());
            }
        }
    };

    for rel in ["flake.nix", "flake.lock", "settings.toml", "local/system.nix", "local/home.nix", "local/secrets.nix"] {
        hash_file_meta(&mut hasher, &config_dir.join(rel));
    }
    for (name, dir) in overrides {
        hasher.update(b"|ovr:");
        hasher.update(name.as_bytes());
        hasher.update(b"=");
        hasher.update(dir.to_string_lossy().as_bytes());
        if let Ok(out) = Command::new("git")
            .args(["-C", &dir.to_string_lossy(), "rev-parse", "HEAD"])
            .output()
        {
            hasher.update(&out.stdout);
        }
        if let Ok(out) = Command::new("git")
            .args(["-C", &dir.to_string_lossy(), "status", "--porcelain"])
            .output()
        {
            hasher.update(&out.stdout);
            for line in String::from_utf8_lossy(&out.stdout).lines() {
                if line.len() > 3 {
                    let rel = line[3..].trim().trim_matches('"');
                    hash_file_meta(&mut hasher, &dir.join(rel));
                }
            }
        }
    }
    format!("{:x}", hasher.finalize())
}

fn load_switch_warm_cache() -> Option<SwitchWarmCache> {
    let raw = fs::read_to_string(switch_warm_cache_path()).ok()?;
    serde_json::from_str(&raw).ok()
}

fn save_switch_warm_cache(fingerprint: &str, out_path: &Path) {
    let path = switch_warm_cache_path();
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let rec = SwitchWarmCache {
        fingerprint: fingerprint.to_string(),
        out_path: out_path.to_string_lossy().into_owned(),
        built_at: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0),
    };
    if let Ok(txt) = serde_json::to_string_pretty(&rec) {
        let tmp = path.with_extension("json.tmp");
        if fs::write(&tmp, txt).is_ok() {
            let _ = fs::rename(&tmp, &path);
        }
    }
}

/// Format a flake `--override-input` URL for a local checkout.
/// Uses `git+file://` for git repositories so Nix respects `.gitignore`
/// (never copying gigabytes of Rust `target/` or `.git/` into `/nix/store`)
/// and matches the clean source tree built by the pre-commit build-guard.
fn override_input_url(path: &Path) -> String {
    if path.join(".git").exists() {
        format!("git+file://{}", path.display())
    } else {
        format!("path:{}", path.display())
    }
}

/// Realize the system derivation ONCE (unprivileged) and return its `/nix/store`
/// output path. Eliminates the old double evaluation (`nix eval` + `darwin-rebuild`).
fn build_system_path(config_dir: &Path, overrides: &[(String, PathBuf)]) -> anyhow::Result<PathBuf> {
    let mut cmd = Command::new("nix");
    cmd.current_dir(config_dir)
        .args([
            "--extra-experimental-features",
            "nix-command flakes",
            "build",
            ".#darwinConfigurations.default.system",
            "--no-link",
            "--print-out-paths",
            "--impure",
        ]);
    for (input_name, path) in overrides {
        cmd.arg("--override-input")
            .arg(input_name)
            .arg(override_input_url(path));
    }
    let output = cmd.output()?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        anyhow::bail!("nix build failed:\n{}", stderr);
    }
    let path_str = String::from_utf8_lossy(&output.stdout)
        .lines()
        .last()
        .unwrap_or("")
        .trim()
        .to_string();
    if path_str.is_empty() {
        anyhow::bail!("nix build produced no output path");
    }
    Ok(PathBuf::from(path_str))
}

/// Currently-active system store path (`readlink /run/current-system`).
/// Returns None if the symlink doesn't exist (fresh install / unusual state).
fn current_system_path() -> Option<PathBuf> {
    fs::read_link("/run/current-system").ok()
}

/// Given `launchctl list` stdout and a set of labels, return labels that are
/// either absent from the list or present with PID == "-" (loaded but not running).
///
/// `launchctl list` output columns are tab-separated: PID<TAB>Status<TAB>Label.
fn find_down_agents(launchctl_list_output: &str, labels: &[String]) -> Vec<String> {
    let mut down = Vec::new();
    for label in labels {
        let line = launchctl_list_output
            .lines()
            .find(|l| l.split('\t').nth(2).map(|s| s.trim()) == Some(label.as_str()));
        match line {
            Some(l) => {
                let pid = l.split('\t').next().unwrap_or("-").trim();
                if pid == "-" {
                    down.push(label.clone());
                }
            }
            None => down.push(label.clone()),
        }
    }
    down
}

/// Kickstart any user LaunchAgents that are loaded (plist present) but not currently running.
/// Called on no-op switches to keep long-running daemons healthy without re-activating the system.
fn verify_launch_agents() {
    let agents = snapshot_launch_agents();
    if agents.is_empty() {
        return;
    }
    let list_output = match Command::new("launchctl").arg("list").output() {
        Ok(o) => String::from_utf8_lossy(&o.stdout).into_owned(),
        Err(_) => return,
    };
    let labels: Vec<String> = agents.keys().cloned().collect();
    let agents_dir = dirs::home_dir()
        .unwrap_or_default()
        .join("Library/LaunchAgents");
    let down: Vec<String> = find_down_agents(&list_output, &labels)
        .into_iter()
        .filter(|label| {
            let plist_path = agents_dir.join(format!("{}.plist", label));
            fs::read_to_string(&plist_path)
                .map(|xml| plist_xml_is_persistent_daemon(&xml))
                .unwrap_or(false)
        })
        .collect();
    if down.is_empty() {
        eprintln!("✅ All persistent LaunchAgents running.");
        return;
    }
    let uid = unsafe { libc::getuid() };
    for label in &down {
        let target = format!("gui/{}/{}", uid, label);
        eprintln!("🔄 Kickstarting {} (was down)...", label);
        let status = Command::new("launchctl")
            .args(["kickstart", &target])
            .status();
        match status {
            Ok(s) if s.success() => eprintln!("   ✅ {}", label),
            _ => eprintln!("   ⚠️  Failed to kickstart {}", label),
        }
    }
}

/// Snapshot org.nixos.* LaunchAgent plists: returns map of label -> file content hash.
fn snapshot_launch_agents() -> HashMap<String, u64> {
    let agents_dir = dirs::home_dir()
        .unwrap_or_default()
        .join("Library/LaunchAgents");
    let mut map = HashMap::new();
    if let Ok(entries) = fs::read_dir(&agents_dir) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with("org.nixos.") && name.ends_with(".plist") {
                if let Ok(content) = fs::read(entry.path()) {
                    // Simple hash for change detection
                    let hash = content.iter().fold(0u64, |acc, &b| {
                        acc.wrapping_mul(31).wrapping_add(b as u64)
                    });
                    let label = name.trim_end_matches(".plist").to_string();
                    map.insert(label, hash);
                }
            }
        }
    }
    map
}

/// Read the real Emacs binary and Elisp aggregator from an emacsWithPackages wrapper.
/// Comparing wrapper store paths alone would call every Elisp change a binary change.
fn emacs_wrapper_paths(wrapper: &str) -> Option<(String, String)> {
    let binary = wrapper.lines().find_map(|line| {
        line.strip_prefix("exec /nix/store/")
            .and_then(|rest| rest.split_whitespace().next())
            .map(|rest| format!("/nix/store/{rest}"))
    })?;
    let config = wrapper.lines().find_map(|line| {
        line.strip_prefix("export emacsWithPackages_siteLisp=")
            .and_then(|path| path.strip_suffix("/share/emacs/site-lisp"))
            .map(str::to_owned)
    })?;
    Some((binary, config))
}

fn emacs_switch_status(old_binary: &str, new_binary: &str, loaded: &str, current: &str, reload: bool) -> &'static str {
    if old_binary != new_binary {
        "Emacs binary changed; restart the server to use the new binary."
    } else if loaded == current {
        "Emacs is up to date; no restart needed."
    } else if reload {
        "Emacs config changed; restart the server to load it safely (automatic hot reload is disabled)."
    } else {
        "Emacs config changed; restart the server to load it safely."
    }
}

/// What the running Emacs daemon has loaded, relative to the profile.
enum EmacsStatus {
    /// Could not tell; the message says why.
    Unknown(&'static str),
    /// Running the profile's binary and config.
    Current(&'static str),
    /// Behind the profile; a restart loads the change.
    Stale(&'static str),
}

impl EmacsStatus {
    /// Whether a restart is needed, or None when unknown.
    fn stale(&self) -> Option<bool> {
        match self {
            EmacsStatus::Unknown(_) => None,
            EmacsStatus::Current(_) => Some(false),
            EmacsStatus::Stale(_) => Some(true),
        }
    }
}

fn emacs_status() -> EmacsStatus {
    let Some(home) = dirs::home_dir() else { return EmacsStatus::Unknown("no home directory") };
    let profile = home.join(".nix-profile/bin/emacs");
    let Ok(profile) = fs::canonicalize(profile) else { return EmacsStatus::Unknown("no Emacs in the profile") };
    let Some(new_wrapper) = profile.parent().map(|p| p.join(".emacs-wrapped")) else {
        return EmacsStatus::Unknown("no Emacs wrapper in the profile");
    };
    let Some((new_binary, current)) = fs::read_to_string(new_wrapper)
        .ok().and_then(|s| emacs_wrapper_paths(&s)) else {
        return EmacsStatus::Unknown("could not read the profile's Emacs wrapper");
    };

    // A bounded query: the daemon can be busy restoring sessions. Do not hang
    // `decknix switch` waiting for it. invocation-directory points to the
    // wrapper used to start this daemon, even when the profile has moved on.
    let output = Command::new("timeout").args(["5", "emacsclient", "-s", "server", "-e",
        "(format \"%s|%s|%s\" invocation-directory (if (boundp 'deckmacs--loaded-store-path) (or deckmacs--loaded-store-path \"\") \"\") (if (fboundp 'deckmacs-reload) \"yes\" \"no\"))"])
        .output();
    let Ok(output) = output else {
        return EmacsStatus::Unknown("Could not check Emacs daemon status; check it before restarting.");
    };
    if !output.status.success() {
        return EmacsStatus::Unknown("Emacs daemon did not respond within 5s; cannot tell whether a restart is needed.");
    }
    let reply = String::from_utf8_lossy(&output.stdout);
    let reply = reply.trim().trim_matches('"');
    let mut fields = reply.split('|');
    let (Some(directory), Some(loaded), Some(reload)) = (fields.next(), fields.next(), fields.next()) else {
        return EmacsStatus::Unknown("Could not read Emacs daemon status; no restart attempted.");
    };
    let Some((old_binary, _)) = fs::read_to_string(Path::new(directory).join(".emacs-wrapped"))
        .ok().and_then(|s| emacs_wrapper_paths(&s)) else {
        return EmacsStatus::Unknown("Could not identify running Emacs binary; no restart attempted.");
    };
    let status = emacs_switch_status(&old_binary, &new_binary, loaded, &current, reload == "yes");
    if old_binary != new_binary || loaded != current {
        EmacsStatus::Stale(status)
    } else {
        EmacsStatus::Current(status)
    }
}

/// Run registered post-switch hooks from `~/.config/decknix/post-switch-hooks.json`.
/// Falls back to `report_emacs_switch_status()` if `deckmacs-post-switch` is not
/// registered yet.
fn run_post_switch_hooks() {
    let hooks_path = dirs::home_dir()
        .unwrap_or_default()
        .join(".config/decknix/post-switch-hooks.json");
    let mut ran_deckmacs = false;
    if let Ok(content) = fs::read_to_string(&hooks_path) {
        if let Ok(hooks) = serde_json::from_str::<ExtensionMap>(&content) {
            let mut keys: Vec<&String> = hooks.keys().collect();
            keys.sort();
            for key in keys {
                if key == "deckmacs-post-switch" {
                    ran_deckmacs = true;
                }
                if let Some(ext) = hooks.get(key) {
                    let _ = Command::new(&ext.command).status();
                }
            }
        }
    }
    if !ran_deckmacs {
        report_emacs_switch_status();
    }
}

/// Report daemon status after activation (or a no-op switch). This is diagnostic
/// only: never kill a daemon holding active agent sessions just to load Elisp.
fn report_emacs_switch_status() {
    match emacs_status() {
        EmacsStatus::Unknown(msg) => eprintln!("⚠️  {msg}"),
        EmacsStatus::Current(msg) => eprintln!("ℹ️  {msg}"),
        EmacsStatus::Stale(msg) => {
            eprintln!("\x1b[1;33m⚠️  EMACS RESTART NEEDED: {msg}\x1b[0m");
            eprintln!("   To restart and restore every session: decknix switch --restart-emacs");
            eprintln!("   (or by hand: launchctl kickstart -k gui/$(id -u)/org.nixos.emacs-server)");
        }
    }
}

/// Gracefully stop the Emacs daemon before restarting via launchd.
///
/// Tries `emacsclient --eval '(kill-emacs)'` first for a clean shutdown
/// (no macOS crash dialog). Falls back to `pkill` for orphaned daemons
/// from the old `--daemon` (forking) mode that launchd lost track of.
fn kill_emacs_daemon() {
    // Try graceful shutdown via emacsclient first.
    // This avoids the macOS "application quit unexpectedly" dialog.
    let graceful = Command::new("emacsclient")
        .args(["--eval", "(kill-emacs)"])
        .stderr(std::process::Stdio::null())
        .status();
    match graceful {
        Ok(s) if s.success() => {
            eprintln!("   🧹 Emacs daemon stopped gracefully");
            std::thread::sleep(std::time::Duration::from_millis(500));
            return;
        }
        _ => {}
    }
    // Fallback: pkill for orphaned daemons (old --daemon forking mode).
    let result = Command::new("pkill")
        .args(["-f", "Emacs.*--.*daemon"])
        .status();
    match result {
        Ok(s) if s.success() => {
            eprintln!("   🧹 Killed orphaned Emacs daemon(s)");
            std::thread::sleep(std::time::Duration::from_millis(500));
        }
        _ => {
            // No matching processes — that's fine
        }
    }
}

/// Return true when plist XML marks an on-demand service (`RunAtLoad` is false
/// and `KeepAlive` is not true), e.g. `org.nixos.decknix-local-llm` or prod IAP proxies.
fn plist_xml_is_on_demand(xml: &str) -> bool {
    let has_run_at_load_false = xml.contains("<key>RunAtLoad</key>")
        && xml
            .split("<key>RunAtLoad</key>")
            .nth(1)
            .map(|rest| rest.trim_start().starts_with("<false/>"))
            .unwrap_or(false);
    let has_keep_alive_true = xml.contains("<key>KeepAlive</key>")
        && xml
            .split("<key>KeepAlive</key>")
            .nth(1)
            .map(|rest| rest.trim_start().starts_with("<true/>"))
            .unwrap_or(false);
    has_run_at_load_false && !has_keep_alive_true
}

/// True ONLY for long-running persistent daemons that should always stay alive
/// (i.e. `KeepAlive = true`, or `RunAtLoad = true` without a periodic schedule).
/// Returns `false` for dormant on-demand services (e.g. prod IAP proxies, local-llm)
/// and for scheduled/interval timer jobs (`StartInterval` / `StartCalendarInterval`).
fn plist_xml_is_persistent_daemon(xml: &str) -> bool {
    if plist_xml_is_on_demand(xml) {
        return false;
    }
    let has_keep_alive_true = xml
        .split("<key>KeepAlive</key>")
        .nth(1)
        .map(|rest| rest.trim_start().starts_with("<true/>") || rest.trim_start().starts_with("<dict>"))
        .unwrap_or(false);
    if has_keep_alive_true {
        return true;
    }
    let is_periodic = xml.contains("<key>StartInterval</key>")
        || xml.contains("<key>StartCalendarInterval</key>");
    let has_run_at_load_true = xml
        .split("<key>RunAtLoad</key>")
        .nth(1)
        .map(|rest| rest.trim_start().starts_with("<true/>"))
        .unwrap_or(false);
    has_run_at_load_true && !is_periodic
}

fn running_launchd_agents() -> HashSet<String> {
    Command::new("launchctl")
        .arg("list")
        .output()
        .ok()
        .map(|out| {
            String::from_utf8_lossy(&out.stdout)
                .lines()
                .filter_map(|line| {
                    let mut cols = line.split_whitespace();
                    let pid = cols.next()?;
                    let _status = cols.next()?;
                    let name = cols.next()?;
                    (pid != "-").then(|| name.to_string())
                })
                .collect()
        })
        .unwrap_or_default()
}

/// After a successful switch, restart changed user LaunchAgents in parallel and remove obsolete ones.
fn restart_changed_agents(
    before: &HashMap<String, u64>,
    after: &HashMap<String, u64>,
    skip_emacs: bool,
) {
    let uid = unsafe { libc::getuid() };

    // Find changed services (present in both but content differs)
    let mut changed: Vec<&str> = Vec::new();
    for (label, new_hash) in after {
        if let Some(old_hash) = before.get(label) {
            if old_hash != new_hash {
                changed.push(label);
            }
        }
        // New services are handled by nix-darwin activation (launchctl load)
    }

    // Find removed services (in before but not in after)
    let after_labels: HashSet<&String> = after.keys().collect();
    let mut removed: Vec<&str> = Vec::new();
    for label in before.keys() {
        if !after_labels.contains(label) {
            removed.push(label);
        }
    }

    let running = if changed.is_empty() {
        HashSet::new()
    } else {
        running_launchd_agents()
    };
    let mut to_restart: Vec<&str> = Vec::new();
    for label in &changed {
        if skip_emacs && label.contains("emacs") {
            eprintln!("⏭️  {} changed; restarting it after the switch (--restart-emacs).", label);
            continue;
        }
        let plist_path = dirs::home_dir()
            .unwrap_or_default()
            .join(format!("Library/LaunchAgents/{}.plist", label));
        if let Ok(xml) = fs::read_to_string(&plist_path) {
            if !plist_xml_is_persistent_daemon(&xml) && !running.contains(*label) {
                eprintln!("⏭️  {} changed (on-demand or scheduled, dormant — not auto-started).", label);
                continue;
            }
        }
        to_restart.push(label);
    }

    // Restart all eligible changed services concurrently
    if !to_restart.is_empty() {
        eprintln!("🔄 Restarting {} LaunchAgent(s) in parallel...", to_restart.len());
        std::thread::scope(|s| {
            let handles: Vec<_> = to_restart
                .iter()
                .map(|&label| {
                    s.spawn(move || {
                        let target = format!("gui/{}/{}", uid, label);
                        if label.contains("emacs") {
                            kill_emacs_daemon();
                        }
                        let status = Command::new("launchctl")
                            .args(["kickstart", "-k", &target])
                            .status();
                        match status {
                            Ok(st) if st.success() => format!("   ✅ {}", label),
                            _ => {
                                let plist = dirs::home_dir()
                                    .unwrap_or_default()
                                    .join(format!("Library/LaunchAgents/{}.plist", label));
                                let _ = Command::new("launchctl")
                                    .args(["bootout", &target])
                                    .status();
                                let _ = Command::new("launchctl")
                                    .args(["bootstrap", &format!("gui/{}", uid), &plist.to_string_lossy()])
                                    .status();
                                format!("   ✅ {} (re-bootstrapped)", label)
                            }
                        }
                    })
                })
                .collect();
            for h in handles {
                if let Ok(msg) = h.join() {
                    eprintln!("{msg}");
                }
            }
        });
    }

    // Remove obsolete services
    for label in &removed {
        let target = format!("gui/{}/{}", uid, label);
        eprintln!("🗑️  Removing {}...", label);
        let _ = Command::new("launchctl")
            .args(["bootout", &target])
            .status();
        eprintln!("   ✅ {}", label);
    }

    if changed.is_empty() && removed.is_empty() {
        eprintln!("✅ No user LaunchAgent changes detected.");
    }
}

fn get_active_sessions() -> HashSet<PathBuf> {
    let mut sessions = HashSet::new();
    let sessions_path = dirs::home_dir().unwrap_or_default().join(".config/decknix/agent-sessions.json");
    if sessions_path.exists() {
        if let Ok(content) = fs::read_to_string(&sessions_path) {
            if let Ok(json) = serde_json::from_str::<serde_json::Value>(&content) {
                if let Some(convs) = json.get("conversations").and_then(|v| v.as_object()) {
                    for conv in convs.values() {
                        if let Some(ws) = conv.get("workspace").and_then(|v| v.as_str()) {
                            sessions.insert(PathBuf::from(ws));
                        }
                    }
                }
            }
        }
    }
    sessions
}

fn merged_branches_for_repo(primary: &Path) -> HashSet<String> {
    let mut merged = HashSet::new();
    for base in &[
        "origin/main",
        "origin/master",
        "origin/development",
        "main",
        "master",
        "development",
    ] {
        if let Ok(o) = Command::new("git")
            .args(["--no-optional-locks", "branch", "--merged", base])
            .current_dir(primary)
            .output()
        {
            if o.status.success() {
                for line in String::from_utf8_lossy(&o.stdout).lines() {
                    let b = line
                        .trim()
                        .trim_start_matches('*')
                        .trim_start_matches('+')
                        .trim();
                    if !b.is_empty() {
                        merged.insert(b.to_string());
                    }
                }
                break;
            }
        }
    }
    merged
}

fn orphan_branches_for_repo(primary: &Path) -> HashSet<String> {
    let mut orphans = HashSet::new();
    if let Ok(o) = Command::new("git")
        .args(["--no-optional-locks", "branch", "-vv"])
        .current_dir(primary)
        .output()
    {
        if o.status.success() {
            for line in String::from_utf8_lossy(&o.stdout).lines() {
                if line.contains(": gone]") {
                    let trimmed = line
                        .trim()
                        .trim_start_matches('*')
                        .trim_start_matches('+')
                        .trim();
                    if let Some(branch) = trimmed.split_whitespace().next() {
                        orphans.insert(branch.to_string());
                    }
                }
            }
        }
    }
    orphans
}

fn audit_repo_worktrees(
    entry: &WorktreeEntry,
    sessions: &HashSet<PathBuf>,
    compiled: &CompiledFilter,
    now: SystemTime,
) -> (Vec<(String, PathBuf)>, Vec<serde_json::Value>) {
    if !entry.primary.exists() {
        return (entry.worktrees.clone(), Vec::new());
    }
    let live_wts = list_worktrees(&entry.primary).unwrap_or_else(|_| entry.worktrees.clone());
    // Fast path: repos with only their primary checkout have no linked worktrees
    // to audit, so skip branch --merged, branch -vv, and status spawns.
    if live_wts.len() <= 1 {
        let mut wt_reports = Vec::new();
        for (branch, path) in &live_wts {
            let age = mtime_age(path, now);
            if !filter_matches(compiled, &entry.repo, path, age) {
                continue;
            }
            wt_reports.push(serde_json::json!({
                "branch": branch,
                "path": path,
                "dirty": false,
                "orphan": false,
                "active": sessions.contains(path),
                "merged": false,
                "age_days": age.as_secs() / 86400,
            }));
        }
        return (live_wts, wt_reports);
    }

    let merged_set = merged_branches_for_repo(&entry.primary);
    let orphan_set = orphan_branches_for_repo(&entry.primary);
    // Bound inner concurrency to chunks of 4 so giant monoliths don't thrash disk I/O.
    let mut dirty_flags: Vec<bool> = Vec::with_capacity(live_wts.len());
    for chunk in live_wts.chunks(4) {
        let mut chunk_flags: Vec<bool> = std::thread::scope(|s| {
            let handles: Vec<_> = chunk
                .iter()
                .map(|(_, p)| s.spawn(move || is_dirty(p)))
                .collect();
            handles
                .into_iter()
                .map(|h| h.join().unwrap_or(false))
                .collect()
        });
        dirty_flags.append(&mut chunk_flags);
    }
    let mut wt_reports = Vec::new();
    for ((branch, path), dirty) in live_wts.iter().zip(dirty_flags.into_iter()) {
        let age = mtime_age(path, now);
        if !filter_matches(compiled, &entry.repo, path, age) {
            continue;
        }
        wt_reports.push(serde_json::json!({
            "branch": branch,
            "path": path,
            "dirty": dirty,
            "orphan": orphan_set.contains(branch),
            "active": sessions.contains(path),
            "merged": merged_set.contains(branch),
            "age_days": age.as_secs() / 86400,
        }));
    }
    (live_wts, wt_reports)
}

fn is_dirty(path: &Path) -> bool {
    // `--no-optional-locks` avoids contending on `.git/index.lock` with live
    // agents/Gradle; `--untracked-files=no` avoids 11s+ filesystem crawls per
    // worktree on large monoliths while detecting all tracked staged/unstaged edits.
    let output = Command::new("git")
        .args(["--no-optional-locks", "status", "--porcelain", "--untracked-files=no"])
        .current_dir(path)
        .output();
    match output {
        Ok(o) => !o.stdout.is_empty(),
        Err(_) => false,
    }
}

fn is_merged(path: &Path, branch: &str) -> bool {
    for base in &["origin/main", "origin/master", "main", "master"] {
        let output = Command::new("git")
            .args(["branch", "--merged", base])
            .current_dir(path)
            .output();
        if let Ok(o) = output {
            if o.status.success() {
                let stdout = String::from_utf8_lossy(&o.stdout);
                if stdout.lines().any(|l| {
                    let b = l.trim().trim_start_matches('*').trim();
                    b == branch
                }) {
                    return true;
                }
            }
        }
    }
    false
}

fn is_orphan(path: &Path, branch: &str) -> bool {
    let output = Command::new("git")
        .args(["branch", "-vv"])
        .current_dir(path)
        .output();
    if let Ok(o) = output {
        let stdout = String::from_utf8_lossy(&o.stdout);
        for line in stdout.lines() {
            if line.contains(branch) && line.contains(": gone]") {
                return true;
            }
        }
    }
    false
}

fn parse_duration(s: &str) -> anyhow::Result<Duration> {
    let s = s.trim().to_lowercase();
    // Most-specific suffix first: "mo" (month) must be checked before "m" (minute).
    // Month ≈ 30d, year ≈ 365d — coarse but fine for retention thresholds.
    for (suffix, mult) in [
        ("mo", 30 * 24 * 3600u64),
        ("y", 365 * 24 * 3600),
        ("w", 7 * 24 * 3600),
        ("d", 24 * 3600),
        ("h", 3600),
        ("m", 60),
        ("s", 1),
    ] {
        if let Some(n) = s.strip_suffix(suffix) {
            let v: u64 = n.parse()?;
            return Ok(Duration::from_secs(v * mult));
        }
    }
    Ok(Duration::from_secs(s.parse()?))
}

/// Compiled filter — regex + age threshold pre-parsed once per command.
struct CompiledFilter {
    regex: Option<Regex>,
    min_age: Option<Duration>,
}

fn compile_filter(filter: &WtFilter) -> anyhow::Result<CompiledFilter> {
    let regex = match &filter.regex {
        Some(pat) => Some(Regex::new(pat).map_err(|e| anyhow::anyhow!("invalid --regex {:?}: {}", pat, e))?),
        None => None,
    };
    let min_age = match &filter.older_than {
        Some(s) => Some(parse_duration(s)?),
        None => None,
    };
    Ok(CompiledFilter { regex, min_age })
}

/// Returns true if a worktree (identified by repo + path + age) passes the filter.
/// All predicates AND together; an empty filter matches everything.
fn filter_matches(filter: &CompiledFilter, repo: &str, path: &Path, age: Duration) -> bool {
    if let Some(re) = &filter.regex {
        let path_s = path.to_string_lossy();
        if !re.is_match(repo) && !re.is_match(&path_s) {
            return false;
        }
    }
    if let Some(min) = filter.min_age {
        if age < min { return false; }
    }
    true
}

fn is_stale(merged: bool, orphan: bool, dirty: bool, active: bool) -> bool {
    (merged || orphan) && !dirty && !active
}

fn parse_paths_file(path: &Path) -> anyhow::Result<HashSet<PathBuf>> {
    let content = fs::read_to_string(path)?;
    Ok(content.lines()
        .map(|l| l.trim())
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .map(PathBuf::from)
        .collect())
}

/// Age of `path` as the wall-clock interval since its mtime, or 0 on error.
/// Whether two paths refer to the same directory, ignoring a trailing
/// separator. The registry stores a repo's `primary' with a trailing slash and
/// its worktree paths without, so a plain comparison never matched.
fn paths_equal(a: &std::path::Path, b: &std::path::Path) -> bool {
    let norm = |p: &std::path::Path| {
        let s = p.to_string_lossy().to_string();
        s.trim_end_matches('/').to_string()
    };
    norm(a) == norm(b)
}

fn mtime_age(path: &Path, now: SystemTime) -> Duration {
    fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|m| now.duration_since(m).ok())
        .unwrap_or(Duration::from_secs(0))
}

/// Iterate the registry applying `filter` (and optionally `orphans_only`) and
/// remove matching worktrees via `clean_one_worktree`. Used by audit --clean,
/// orphans --clean, and the standalone clean subcommand.
fn run_clean(
    registry: &[WorktreeEntry],
    sessions: &HashSet<PathBuf>,
    filter: &CompiledFilter,
    orphans_only: bool,
    require_merged: bool,
    apply: bool,
) {
    let now = SystemTime::now();
    if !apply {
        println!("{}", styled_str("Dry-run: Worktree Cleanup", &[Style::B, Style::U]));
    }
    let mut considered = 0usize;
    for entry in registry {
        if !entry.primary.exists() { continue; }
        for (branch, path) in &entry.worktrees {
            let age = mtime_age(path, now);
            if !filter_matches(filter, &entry.repo, path, age) { continue; }
            let orphan = is_orphan(&entry.primary, branch);
            if orphans_only && !orphan { continue; }
            considered += 1;
            let dirty = is_dirty(path);
            let merged = is_merged(&entry.primary, branch);
            let active = sessions.contains(path);
            clean_one_worktree(
                &entry.repo, branch, path, &entry.primary,
                dirty, merged, active, age, apply, require_merged,
            );
        }
    }
    if considered == 0 {
        println!("(no worktrees matched the filter)");
    }
    if !apply {
        println!("\n(Use --apply to perform actual deletion)");
    }
}

/// Remove a single worktree honouring safety interlocks (active session, dirty,
/// unmerged). Prints a skip/remove line per worktree. `require_merged` lets
/// orphan-targeted cleans bypass the "must be merged" check, since an orphan
/// upstream means the merge state is no longer meaningful.
#[allow(clippy::too_many_arguments)]
fn clean_one_worktree(
    repo: &str,
    branch: &str,
    path: &Path,
    primary: &Path,
    dirty: bool,
    merged: bool,
    active: bool,
    age: Duration,
    apply: bool,
    require_merged: bool,
) {
    let skip_reason = if active { Some("Active session") }
        else if dirty { Some("Uncommitted changes") }
        else if require_merged && !merged { Some("Not merged into base branch") }
        else { None };

    if let Some(reason) = skip_reason {
        println!("\u{23e9} Skipping {} [{}]: {}", repo, branch, reason);
    } else if apply {
        println!("\u{1f5d1}\u{fe0f}  Removing {} [{}]...", repo, branch);
        let _ = Command::new("git")
            .args(["worktree", "remove", &path.to_string_lossy()])
            .current_dir(primary)
            .status();
    } else {
        println!("\u{1f5d1}\u{fe0f}  Would remove {} [{}] (age: {}d)", repo, branch, age.as_secs() / 86400);
    }
}

/// A switch that failed, carrying the exit code to propagate.
#[derive(Debug)]
struct SwitchFailed(i32);

impl std::fmt::Display for SwitchFailed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "switch failed (exit {})", self.0)
    }
}

impl std::error::Error for SwitchFailed {}

fn git_behind_upstream_count(repo: &Path) -> Option<usize> {
    if !repo.join(".git").exists() {
        return None;
    }
    let out = Command::new("git")
        .args(["-C", &repo.to_string_lossy(), "rev-list", "--count", "HEAD..@{u}"])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    String::from_utf8_lossy(&out.stdout).trim().parse::<usize>().ok()
}

/// Fast (<30ms) pre-switch freshness check over local git overrides and cached
/// `flake-inputs.json` status for `~/.config/decknix`. Prompts interactively
/// only when stdin is a TTY and drift is actually detected.
fn check_pre_switch_freshness(config_dir: &Path, overrides: &[(String, PathBuf)]) -> anyhow::Result<bool> {
    use std::io::{IsTerminal, Write};
    if !std::io::stdin().is_terminal() {
        return Ok(true);
    }

    let mut behind_overrides: Vec<(String, PathBuf, usize)> = Vec::new();
    for (name, path) in overrides {
        if let Some(n) = git_behind_upstream_count(path) {
            if n > 0 {
                behind_overrides.push((name.clone(), path.clone(), n));
            }
        }
    }

    let override_names: std::collections::HashSet<&str> =
        overrides.iter().map(|(n, _)| n.as_str()).collect();
    let mut behind_system: Vec<(String, String)> = Vec::new();
    let feed_path = config_dir.join("hub/flake-inputs.json");
    if let Ok(raw) = fs::read_to_string(&feed_path) {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
            if let Some(items) = v.get("items").and_then(|x| x.as_array()) {
                for it in items {
                    if it.get("flake").and_then(|x| x.as_str()) == Some("system")
                        && it.get("state").and_then(|x| x.as_str()) == Some("behind")
                    {
                        if let Some(name) = it.get("name").and_then(|x| x.as_str()) {
                            if !override_names.contains(name) {
                                let detail = it
                                    .get("commits_behind")
                                    .and_then(|x| x.as_u64())
                                    .map(|c| format!("+{} commits", c))
                                    .unwrap_or_else(|| "update available".to_string());
                                behind_system.push((name.to_string(), detail));
                            }
                        }
                    }
                }
            }
        }
    }

    if behind_overrides.is_empty() && behind_system.is_empty() {
        return Ok(true);
    }

    println!("⚠️  Upstream updates available before switch:");
    for (name, path, n) in &behind_overrides {
        println!(
            "   override {:<12} {} commit(s) behind upstream ({})",
            name,
            n,
            path.display()
        );
    }
    for (name, detail) in &behind_system {
        println!("   system   {:<12} {} (in ~/.config/decknix/flake.lock)", name, detail);
    }

    print!("Action: [p] pull --rebase overrides · [u] update ~/.config/decknix lock · [c] continue · [q] abort [c]: ");
    let _ = std::io::stdout().flush();
    let mut choice = String::new();
    if std::io::stdin().read_line(&mut choice).is_err() {
        return Ok(true);
    }
    match choice.trim().to_ascii_lowercase().as_str() {
        "q" | "quit" | "abort" => {
            println!("Switch aborted.");
            return Ok(false);
        }
        "p" | "pull" | "rebase" => {
            for (name, path, _) in &behind_overrides {
                println!("🔄 Pulling --rebase {} ({})...", name, path.display());
                let st = Command::new("git")
                    .args(["-C", &path.to_string_lossy(), "pull", "--rebase", "--autostash"])
                    .status()?;
                if !st.success() {
                    anyhow::bail!("git pull --rebase failed in {}", path.display());
                }
            }
        }
        "u" | "update" => {
            println!("🔄 Updating machine-local ~/.config/decknix/flake.lock...");
            let st = Command::new("nix")
                .args(["flake", "update"])
                .current_dir(config_dir)
                .status()?;
            if !st.success() {
                anyhow::bail!("nix flake update failed in {}", config_dir.display());
            }
        }
        _ => {}
    }
    Ok(true)
}

/// Build and activate the system.  With CYCLING, the Emacs daemon is left
/// to `--restart-emacs` (not restarted here even if its plist changed) and
/// its status is not reported, since the cycle checks and restarts it.
fn run_switch(
    dry_run: bool,
    force: bool,
    warm: bool,
    r#override: Vec<String>,
    no_overrides: bool,
    cycling: bool,
) -> anyhow::Result<emacs_cycle::SwitchOutcome> {
    // Always run from the decknix config directory so --flake .#default resolves correctly
    let config_dir = dirs::home_dir()
        .unwrap_or_default()
        .join(".config/decknix");
    if !config_dir.is_dir() {
        anyhow::bail!(
            "Config directory '{}' not found. Run bootstrap first.",
            config_dir.display()
        );
    }

    secrets::warn_flake_dir(&config_dir);

    // Load persistent overrides from settings.toml (silently empty if absent).
    let settings_path = config_dir.join("settings.toml");
    let config_overrides = load_switch_overrides_from_settings(&settings_path)?;

    // Collect raw CLI overrides as (name, raw_path) pairs before resolving,
    // so merge_override_sources can decide which layer wins per-input.
    let cli_raw: Vec<(String, String)> = r#override.iter()
        .map(|s| s.split_once('=')
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .ok_or_else(|| anyhow::anyhow!(
                "--override '{}': expected INPUT=PATH format (e.g. my-org=~/Code/my-org/my-org-config)",
                s
            )))
        .collect::<anyhow::Result<Vec<_>>>()?;

    // Merge, then resolve each raw path. Resolution errors are attributed
    // to their source so users know which layer produced a bad path.
    let merged = merge_override_sources(&config_overrides, &cli_raw, no_overrides);
    let mut overrides: Vec<(String, PathBuf)> = Vec::with_capacity(merged.len());
    let mut sources: Vec<OverrideSource> = Vec::with_capacity(merged.len());
    for (name, raw_path, src) in &merged {
        let context = match src {
            OverrideSource::Cli => format!("--override {}", name),
            OverrideSource::Config => format!("settings.toml [switch.overrides].{}", name),
        };
        let path = resolve_path(raw_path, &context)?;
        overrides.push((name.clone(), path));
        sources.push(*src);
    }

    if !dry_run && !warm {
        if !check_pre_switch_freshness(&config_dir, &overrides)? {
            return Ok(emacs_cycle::SwitchOutcome::UpToDate);
        }
    }

    let fingerprint = switch_inputs_fingerprint(&config_dir, &overrides);
    let current_path = current_system_path();
    let warm_hit = load_switch_warm_cache()
        .filter(|c| c.fingerprint == fingerprint)
        .map(|c| PathBuf::from(c.out_path))
        .filter(|p| p.exists());

    // Instant warm-cache up-to-date check (<20ms, zero sudo, zero nix eval).
    if !dry_run && !force && !warm {
        if let (Some(ref wp), Some(ref cur)) = (&warm_hit, &current_path) {
            if wp == cur {
                if !inputs::active_versions_path().exists() {
                    inputs::record_active_versions(&config_dir, &overrides, cur);
                }
                println!("✅ Already up to date (warm cache)");
                println!("   {}", wp.display());
                verify_launch_agents();
                if !cycling {
                    run_post_switch_hooks();
                }
                return Ok(emacs_cycle::SwitchOutcome::UpToDate);
            }
        }
    }

    // Acquire sudo credentials IMMEDIATELY (before any slow nix build) so the
    // user authenticates right away instead of waiting 30-60s for a prompt.
    if !dry_run && !warm {
        let sudo_ok = Command::new("sudo")
            .arg("-v")
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if !sudo_ok {
            return Err(SwitchFailed(1).into());
        }
    }

    // Status message — annotate each override with its source.
    let action_label = if warm {
        "🔥 Warming"
    } else if dry_run {
        "🔍 Dry run"
    } else {
        "🔄 Switching"
    };
    if overrides.is_empty() {
        println!("{}...", action_label);
    } else {
        let labels: Vec<String> = overrides.iter()
            .zip(sources.iter())
            .map(|((name, path), src)| {
                let tag = match src {
                    OverrideSource::Config => " [config]",
                    OverrideSource::Cli => "",
                };
                format!("{}={}{}", name, path.display(), tag)
            })
            .collect();
        println!("{} ({})...", action_label, labels.join(", "));
    }

    // Single unprivileged build (or instant reuse of pre-warmed store path):
    // eliminates the old double evaluation (`nix eval` + `darwin-rebuild`).
    let new_path = if let Some(wp) = warm_hit {
        eprintln!("⚡ Using pre-warmed system derivation: {}", wp.display());
        wp
    } else {
        match build_system_path(&config_dir, &overrides) {
            Ok(p) => {
                save_switch_warm_cache(&fingerprint, &p);
                p
            }
            Err(e) => {
                eprintln!("❌ Build failed:");
                eprintln!("{}", e);
                return Err(SwitchFailed(1).into());
            }
        }
    };

    if warm {
        println!("✅ Warm cache ready: {}", new_path.display());
        return Ok(emacs_cycle::SwitchOutcome::UpToDate);
    }

    if dry_run {
        println!("✅ Dry-run build succeeded: {}", new_path.display());
        return Ok(emacs_cycle::SwitchOutcome::UpToDate);
    }

    if !force {
        if let Some(ref cur) = current_path {
            if &new_path == cur {
                println!("✅ Already up to date");
                println!("   {}", new_path.display());
                verify_launch_agents();
                if !cycling {
                    run_post_switch_hooks();
                }
                return Ok(emacs_cycle::SwitchOutcome::UpToDate);
            }
            eprintln!("📦 System will change:");
            eprintln!("   old: {}", cur.display());
            eprintln!("   new: {}", new_path.display());
        }
    }

    // Snapshot LaunchAgents before switch (for restart detection)
    let agents_before = snapshot_launch_agents();

    // Activate the already-built store path directly (identical to darwin-rebuild
    // switch after its build step, with zero redundant Nix evaluation).
    let set_status = Command::new("sudo")
        .args([
            "nix-env",
            "-p",
            "/nix/var/nix/profiles/system",
            "--set",
            &new_path.to_string_lossy(),
        ])
        .status()?;
    if !set_status.success() {
        return Err(SwitchFailed(set_status.code().unwrap_or(1)).into());
    }

    let activate_script = new_path.join("activate");
    let mut act = Command::new("sudo");
    if cycling {
        act.arg("--preserve-env=DECKNIX_CYCLING_EMACS")
            .env("DECKNIX_CYCLING_EMACS", "1");
    }
    act.arg(&activate_script);
    let act_status = act.status()?;
    if !act_status.success() {
        return Err(SwitchFailed(act_status.code().unwrap_or(1)).into());
    }

    inputs::record_active_versions(&config_dir, &overrides, &new_path);

    // After successful switch, restart any changed non-dormant user LaunchAgents
    let agents_after = snapshot_launch_agents();
    restart_changed_agents(&agents_before, &agents_after, cycling);
    if !cycling {
        run_post_switch_hooks();
    }
    Ok(emacs_cycle::SwitchOutcome::Switched)
}

/// `decknix switch --restart-emacs`: see `emacs_cycle`.  Exits non-zero
/// when the switch or the restart failed.
fn run_switch_restart_emacs(force: bool, r#override: Vec<String>, no_overrides: bool) {
    // Prompt for sudo credentials IMMEDIATELY so the user authenticates up front
    // (before Emacs prepare/save and any Nix build) instead of waiting 30-60s.
    let sudo_ok = Command::new("sudo")
        .arg("-v")
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    if !sudo_ok {
        eprintln!("❌ sudo authentication failed.");
        std::process::exit(1);
    }

    let mut env = emacs_cycle::RealEnv::new();
    let paths = emacs_cycle::CyclePaths::in_dir(&emacs_cycle::state_dir());
    let timeouts = emacs_cycle::CycleTimeouts::default();
    let result = emacs_cycle::run_cycle(
        &mut env,
        &paths,
        &timeouts,
        |_| run_switch(false, force, false, r#override, no_overrides, true),
        |_| emacs_status().stale(),
    );
    match result {
        Ok(emacs_cycle::CycleOutcome::NothingToRestart) => {
            eprintln!("✅ Emacs already runs the current config; nothing to restart.");
        }
        Ok(emacs_cycle::CycleOutcome::Restarted(report)) => {
            eprintln!(
                "✅ Emacs restarted (pid {} -> {}).",
                report.old_pid.map(|p| p.to_string()).unwrap_or_else(|| "none".into()),
                report.new_pid
            );
            if !report.frame_opened {
                eprintln!("⚠️  Could not open a frame; run `nix-open emacs` to restore.");
            }
            match &report.summary {
                Some(v) => {
                    for line in emacs_cycle::format_summary(v) {
                        eprintln!("   {line}");
                    }
                }
                None => eprintln!(
                    "⚠️  No restore report within {}s; the restore may still be running (see *Messages*, or {}).",
                    timeouts.summary.as_secs(),
                    paths.summary.display()
                ),
            }
        }
        Err(e) => match e.downcast_ref::<SwitchFailed>() {
            Some(SwitchFailed(code)) => {
                eprintln!("❌ Switch failed; the Emacs daemon was not restarted.");
                std::process::exit(*code)
            }
            None => {
                eprintln!("❌ {e}");
                std::process::exit(1)
            }
        },
    }
}

fn main() -> anyhow::Result<()> {

    let extensions = load_merged_extensions();

    // parse args
    let cli = Cli::parse();

    match cli.command {
        Some(Commands::Switch { dry_run, force, r#override, no_overrides, restart_emacs, warm }) => {
            if !restart_emacs {
                if let Err(e) = run_switch(dry_run, force, warm, r#override, no_overrides, false) {
                    match e.downcast_ref::<SwitchFailed>() {
                        Some(SwitchFailed(code)) => std::process::exit(*code),
                        None => return Err(e),
                    }
                }
            } else {
                run_switch_restart_emacs(force, r#override, no_overrides);
            }
        }
        Some(Commands::Update { input }) => {
            println!("⬇️  Updating...");
            let mut cmd = Command::new("nix");
            cmd.arg("flake").arg("update");
            if let Some(inp) = input { cmd.arg(inp); }
            let status = cmd.status()?;
            std::process::exit(status.code().unwrap_or(1));
        }
        Some(Commands::PullLocalChanges { apply, message, to, force }) => {
            let mut manifest = AgentSyncManifest::load()?;
            let mut repos_to_commit = HashSet::new();
            let mut changed_files = Vec::new();

            for (live_path_raw, entry) in &mut manifest.files {
                let live_path = if live_path_raw.starts_with("~/") {
                    dirs::home_dir().unwrap_or_default().join(&live_path_raw[2..])
                } else {
                    PathBuf::from(live_path_raw)
                };

                if !live_path.exists() { continue; }

                let live_hash = calculate_hash(&live_path)?;
                if live_hash != entry.hash {
                    changed_files.push((live_path_raw.clone(), entry.clone(), live_hash.clone()));

                    if apply {
                        let repo_name = to.as_deref().unwrap_or(&entry.source_repo);
                        let Some(repo_root) = resolve_repo_root(repo_name) else {
                            eprintln!("⚠️  Unknown repo '{}' for {}; skipping copy", repo_name, live_path_raw);
                            continue;
                        };

                        if !repo_root.is_dir() {
                            eprintln!("⚠️  Repo root '{}' not found; skipping copy for {}", repo_root.display(), live_path_raw);
                            continue;
                        }

                        let target_path = repo_root.join(&entry.repo_path);

                        // Guard: never silently pull a stale copy back over a newer
                        // tracked source (that would regress it). Skip unless --force.
                        if !force {
                            if let DriftClass::Stale { short, subject, behind } =
                                classify_drift(&repo_root, &entry.repo_path, &live_path)
                            {
                                eprintln!(
                                    "{} Skipping {} — content matches older commit {} \"{}\" ({} commit(s) behind source HEAD); pulling would REGRESS. Re-run with --force to override.",
                                    styled_str("⚠", &[Style::Yellow]),
                                    live_path_raw, short, subject, behind
                                );
                                continue;
                            }
                        }

                        if let Some(parent) = target_path.parent() {
                            fs::create_dir_all(parent)?;
                        }

                        println!("💾 Pulling {} -> {}", live_path_raw, target_path.display());
                        fs::copy(&live_path, &target_path)?;

                        entry.hash = live_hash;
                        entry.source_repo = repo_name.to_string();
                        repos_to_commit.insert(repo_root);
                    }
                }
            }

            // Scan for NEW files in the slash-command directory.  Only the
            // canonical ~/.claude/commands is scanned (Claude Code AND Auggie
            // both read from it); the legacy ~/.augment/commands is no longer
            // a deployment target.
            for cmd_rel in [".claude/commands"] {
                let command_dir = dirs::home_dir().unwrap_or_default().join(cmd_rel);
                if command_dir.is_dir() {
                    if let Ok(entries) = fs::read_dir(command_dir) {
                        for entry in entries.flatten() {
                            let path = entry.path();
                            if path.is_file() && path.extension().and_then(|s| s.to_str()) == Some("md") {
                                let live_path_raw = format!("~/{}/{}", cmd_rel, path.file_name().unwrap().to_string_lossy());
                                if !manifest.files.contains_key(&live_path_raw) {
                                    // Found a NEW file
                                    let live_hash = calculate_hash(&path)?;

                                    // New commands default to decknix; `--to` routes them elsewhere.
                                    let repo_name = to.as_deref().unwrap_or("decknix");
                                    let repo_path = format!("modules/home/options/editors/emacs/agent-shell/commands/{}", path.file_name().unwrap().to_string_lossy());

                                    let new_entry = ManifestEntry {
                                        hash: live_hash.clone(),
                                        nix_store_path: None,
                                        source_repo: repo_name.to_string(),
                                        repo_path,
                                    };

                                    changed_files.push((live_path_raw.clone(), new_entry.clone(), live_hash.clone()));

                                    if apply {
                                        let Some(repo_root) = resolve_repo_root(repo_name) else {
                                            continue;
                                        };

                                        let target_path = repo_root.join(&new_entry.repo_path);
                                        if let Some(parent) = target_path.parent() {
                                            fs::create_dir_all(parent)?;
                                        }

                                        println!("💾 Pulling NEW {} -> {}", live_path_raw, target_path.display());
                                        fs::copy(&path, &target_path)?;

                                        manifest.files.insert(live_path_raw, new_entry);
                                        repos_to_commit.insert(repo_root);
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if changed_files.is_empty() {
                println!("✅ No local changes found.");
                return Ok(());
            }

            if !apply {
                println!("{}", styled_str("Local changes detected (dry-run):", &[Style::B, Style::U]));
                let mut stale_count = 0usize;
                for (path, entry, _) in &changed_files {
                    let repo_name = to.as_deref().unwrap_or(&entry.source_repo);
                    let live_path = expand_live_path(path);
                    let class = resolve_repo_root(repo_name)
                        .filter(|root| root.is_dir())
                        .map(|root| classify_drift(&root, &entry.repo_path, &live_path));

                    let (marker, detail) = match &class {
                        Some(DriftClass::Identical) => (
                            styled_str("≡", &[Style::Dim]),
                            styled_str(
                                "identical to source — manifest hash stale, pull is a no-op",
                                &[Style::Dim],
                            ),
                        ),
                        Some(DriftClass::NewEdit { added, removed }) => (
                            styled_str("✎", &[Style::Green]),
                            format!(
                                "local edit vs source ({}) — pull brings new content",
                                styled_str(&format!("+{}/-{}", added, removed), &[Style::Green])
                            ),
                        ),
                        Some(DriftClass::Stale { short, subject, behind }) => {
                            stale_count += 1;
                            (
                                styled_str("⚠", &[Style::Yellow]),
                                styled_str(
                                    &format!(
                                        "STALE — matches older commit {} \"{}\" ({} behind source HEAD); pulling would REGRESS",
                                        short, subject, behind
                                    ),
                                    &[Style::Yellow],
                                ),
                            )
                        }
                        Some(DriftClass::Untracked) | None => (
                            "·".to_string(),
                            styled_str("source not git-tracked — cannot classify", &[Style::Dim]),
                        ),
                    };

                    println!(
                        "  {} {} {} {}/{}",
                        marker,
                        path,
                        styled_str("→", &[Style::Dim]),
                        entry.source_repo,
                        entry.repo_path
                    );
                    println!("      {}", detail);
                }
                if stale_count > 0 {
                    println!(
                        "\n{}",
                        styled_str(
                            &format!(
                                "⚠  {} file(s) look STALE (older than the tracked source). `--apply` will SKIP them; pass --force to pull anyway.",
                                stale_count
                            ),
                            &[Style::Yellow, Style::B]
                        )
                    );
                }
                println!("\nUse --apply to pull these changes back into your repositories.");
                return Ok(());
            }

            // Save updated manifest
            manifest.save()?;

            // Commit changes
            for repo in repos_to_commit {
                println!("📝 Committing changes in {}...", repo.display());

                // git add
                Command::new("git").arg("add").arg("-A").current_dir(&repo).status()?;

                // git commit
                let mut commit_cmd = Command::new("git");
                commit_cmd.arg("commit").arg("-m");

                let default_msg = "feat(agent): pull local changes for agent skills/commands".to_string();
                commit_cmd.arg(message.as_deref().unwrap_or(&default_msg));
                commit_cmd.current_dir(&repo);

                let status = commit_cmd.status()?;
                if status.success() {
                    println!("   ✅ Committed");
                } else {
                    println!("   ⚠️  Commit failed (possibly no changes staged)");
                }
            }
        }
        // Handle: decknix help [cmd]
        Some(Commands::Help { subcommand }) => {
            match subcommand {
                Some(cmd) => {
                    // Check extensions first
                    if let Some(ext) = extensions.get(&cmd) {
                        println!("Extension:   {}", cmd);
                        println!("Description: {}", ext.description);
                        println!("Command:     {}", ext.command);
                    }
                    // Fallback to Clap help for built-ins
                    else {
                        let _ = Cli::command().print_help();
                    }
                }
                None => print_extended_help(&extensions),
            }
        }
        Some(Commands::Wt { action }) => {
            match action {
                WtAction::List { repo } => {
                    let registry = load_registry()?;
                    for entry in registry {
                        if let Some(r) = &repo {
                            if !entry.repo.contains(r) { continue; }
                        }
                        let stale_marker = if entry.stale { " [STALE]" } else { "" };
                        println!("{} ({}){}", styled_str(&entry.repo, &[Style::B, Style::Cyan]), entry.primary.display(), stale_marker);
                        for (branch, path) in &entry.worktrees {
                            println!("  \u{2514}\u{2500} {} -> {}", styled_str(branch, &[Style::Dim]), path.display());
                        }
                    }
                }
                WtAction::Refresh { repo } => {
                    with_lock(|| {
                        let mut registry = load_registry()?;
                        let clones = discover_clones(&registry)?;
                        let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs_f64();

                        let mut found_any = false;
                        for path in clones {
                            if let Some(identity) = get_repo_identity(&path) {
                                if let Some(r) = &repo {
                                    if !identity.contains(r) { continue; }
                                }
                                found_any = true;
                                let wts = list_worktrees(&path)?;
                                if let Some(existing) = registry.iter_mut().find(|e| e.repo == identity) {
                                    existing.worktrees = wts;
                                    existing.ts = now;
                                    existing.stale = false;
                                    println!("\u{2705} Refreshed {}", identity);
                                } else {
                                    registry.push(WorktreeEntry {
                                        repo: identity.clone(),
                                        primary: path,
                                        worktrees: wts,
                                        ts: now,
                                        stale: false,
                                    });
                                    println!("\u{2728} Discovered {}", identity);
                                }
                            }
                        }

                        // Mark entries as stale if they no longer exist on disk
                        for entry in registry.iter_mut() {
                            if !entry.primary.exists() {
                                if !entry.stale {
                                    println!("\u{26a0}\u{fe0f}  Marking stale: {}", entry.repo);
                                    entry.stale = true;
                                }
                            }
                        }

                        save_registry(&registry)?;
                        if !found_any && repo.is_some() {
                            println!("\u{274c} No matches found for repo: {:?}", repo.unwrap());
                        }
                        Ok(())
                    })?;
                }
                WtAction::PruneMetadata { repo } => {
                    with_lock(|| {
                        let mut registry = load_registry()?;
                        let count_before = registry.len();
                        registry.retain(|e| {
                            if let Some(r) = &repo {
                                if !e.repo.contains(r) { return true; }
                            }
                            if !e.primary.exists() {
                                println!("\u{1f5d1}\u{fe0f}  Pruning registry entry: {}", e.repo);
                                return false;
                            }
                            true
                        });

                        for entry in &registry {
                            if let Some(r) = &repo {
                                if !entry.repo.contains(r) { continue; }
                            }
                            println!("\u{267b}\u{fe0f}  Pruning git worktrees: {}", entry.repo);
                            let _ = Command::new("git")
                                .args(["worktree", "prune"])
                                .current_dir(&entry.primary)
                                .status();
                        }

                        save_registry(&registry)?;
                        println!("\u{2705} Pruned {} entries", count_before - registry.len());
                        Ok(())
                    })?;
                }
                WtAction::Prune { apply, paths_file, safe_delete_branch, force, filter } => {
                    let compiled = compile_filter(&filter)?;
                    let mut registry = load_registry()?;
                    let sessions = get_active_sessions();
                    let now = SystemTime::now();

                    let paths_to_prune = if let Some(pf) = &paths_file {
                        Some(parse_paths_file(pf)?)
                    } else {
                        None
                    };

                    let mut repos_to_git_prune = HashSet::new();
                    let mut any_removed = false;
                    let mut failed_removals: Vec<(String, String)> = Vec::new();

                    for entry in registry.iter_mut() {
                        if !entry.primary.exists() { continue; }

                        let mut to_remove = Vec::new();
                        for (branch, path) in &entry.worktrees {
                            // A repo's own primary checkout appears in its
                            // worktree list, and `git worktree remove' refuses a
                            // main working tree -- so proposing it is noise at
                            // best and, before the status check landed, deleted
                            // its branch and registry entry on the refusal.
                            if paths_equal(path, &entry.primary) {
                                continue;
                            }
                            let age = mtime_age(path, now);
                            let matches_filter = filter_matches(&compiled, &entry.repo, path, age);

                            let should_prune = if let Some(allowed) = &paths_to_prune {
                                matches_filter && allowed.contains(path)
                            } else {
                                matches_filter && is_stale(
                                    is_merged(&entry.primary, branch),
                                    is_orphan(&entry.primary, branch),
                                    is_dirty(path),
                                    sessions.contains(path)
                                )
                            };

                            if should_prune {
                                to_remove.push((branch.clone(), path.clone()));
                            }
                        }

                        for (branch, path) in to_remove {
                            println!("{} Pruning worktree: {} ({})",
                                if apply { "\u{1f5d1}\u{fe0f} " } else { "\u{1f50d} [DRY RUN]" },
                                path.display(), branch);

                            if apply {
                                let mut remove_args = vec!["worktree", "remove"];
                                if force {
                                    remove_args.push("--force");
                                }
                                let path_arg = path.to_string_lossy().to_string();
                                remove_args.push(&path_arg);

                                let removed = Command::new("git")
                                    .args(&remove_args)
                                    .current_dir(&entry.primary)
                                    .status()
                                    .map(|s| s.success())
                                    .unwrap_or(false);

                                // Discarding this status let a refused removal
                                // report success, delete the branch, and drop the
                                // registry entry while the worktree stayed on disk.
                                if !removed {
                                    eprintln!("\u{26a0}\u{fe0f}  git worktree remove refused {} -- leaving branch {} and the registry entry alone{}",
                                        path.display(),
                                        branch,
                                        if force { "" } else { " (retry with --force)" });
                                    failed_removals.push((entry.repo.clone(), branch.clone()));
                                    continue;
                                }

                                let branch_flag = if safe_delete_branch { "-d" } else { "-D" };
                                let _ = Command::new("git")
                                    .args(["branch", branch_flag, &branch])
                                    .current_dir(&entry.primary)
                                    .status();

                                entry.worktrees.retain(|(b, _)| b != &branch);
                                any_removed = true;
                            }
                            repos_to_git_prune.insert(entry.primary.clone());
                        }
                    }

                    if apply && !failed_removals.is_empty() {
                        eprintln!();
                        eprintln!("\u{26a0}\u{fe0f}  {} worktree(s) were NOT removed:", failed_removals.len());
                        for (repo, branch) in &failed_removals {
                            eprintln!("    {} [{}]", repo, branch);
                        }
                        eprintln!("Their branches and registry entries are untouched. Retry with --force.");
                    }

                    if apply {
                        if any_removed {
                            save_registry(&registry)?;
                        }
                        for repo_path in repos_to_git_prune {
                            let _ = Command::new("git")
                                .args(["worktree", "prune"])
                                .current_dir(&repo_path)
                                .status();
                        }
                        // 4. clean fork remotes
                        clean_fork_remotes(false)?;
                    } else {
                        println!("\nUse --apply to perform these actions.");
                    }
                }
                WtAction::CleanForkRemotes { dry_run } => {
                    clean_fork_remotes(dry_run)?;
                }
                WtAction::Registry { json } => {
                    if json {
                        let registry = load_registry()?;
                        println!("{}", serde_json::to_string_pretty(&registry)?);
                    } else {
                        println!("{}", registry_path().display());
                    }
                }
                WtAction::Audit { json, filter, clean, apply } => {
                    let compiled = compile_filter(&filter)?;
                    let mut registry = load_registry()?;
                    let sessions = get_active_sessions();
                    let now = SystemTime::now();
                    let now_ts = now.duration_since(UNIX_EPOCH).unwrap_or_default().as_secs_f64();

                    // Discover any newly cloned workspace repos not yet present in worktrees.el.
                    let known_primaries: HashSet<PathBuf> = registry
                        .iter()
                        .map(|e| e.primary.canonicalize().unwrap_or_else(|_| e.primary.clone()))
                        .collect();
                    for clone_path in repo_sync::configured_clone_paths() {
                        let canon = clone_path.canonicalize().unwrap_or_else(|_| clone_path.clone());
                        if !known_primaries.contains(&canon) {
                            if let Some(repo_id) = get_repo_identity(&clone_path) {
                                if !registry.iter().any(|e| e.repo == repo_id) {
                                    registry.push(WorktreeEntry {
                                        repo: repo_id,
                                        primary: clone_path,
                                        worktrees: Vec::new(),
                                        ts: 0.0,
                                        stale: false,
                                    });
                                }
                            }
                        }
                    }

                    if clean {
                        // Refresh worktrees live before running clean.
                        for entry in &mut registry {
                            if entry.primary.exists() {
                                if let Ok(wts) = list_worktrees(&entry.primary) {
                                    entry.worktrees = wts;
                                    entry.ts = now_ts;
                                }
                            }
                        }
                        run_clean(&registry, &sessions, &compiled, /*orphans_only*/ false, /*require_merged*/ true, apply);
                    } else if json {
                        // Probe repos concurrently (bounded chunks) with per-repo merged/orphan sets
                        // so `decknix wt audit --json` stays fresh and finishes in ~1-2s instead of >60s.
                        let mut results: Vec<(usize, Vec<(String, PathBuf)>, Vec<serde_json::Value>)> =
                            Vec::with_capacity(registry.len());
                        for chunk_start in (0..registry.len()).step_by(8) {
                            let chunk_end = (chunk_start + 8).min(registry.len());
                            let slice = &registry[chunk_start..chunk_end];
                            let mut chunk_res: Vec<(usize, Vec<(String, PathBuf)>, Vec<serde_json::Value>)> =
                                std::thread::scope(|s| {
                                    let handles: Vec<_> = slice
                                        .iter()
                                        .enumerate()
                                        .map(|(offset, entry)| {
                                            let idx = chunk_start + offset;
                                            let sess_ref = &sessions;
                                            let comp_ref = &compiled;
                                            s.spawn(move || {
                                                let (wts, reports) =
                                                    audit_repo_worktrees(entry, sess_ref, comp_ref, now);
                                                (idx, wts, reports)
                                            })
                                        })
                                        .collect();
                                    handles.into_iter().filter_map(|h| h.join().ok()).collect()
                                });
                            results.append(&mut chunk_res);
                        }
                        results.sort_by_key(|(idx, _, _)| *idx);

                        let mut changed = false;
                        let mut report = Vec::with_capacity(registry.len());
                        for (idx, live_wts, wt_reports) in results {
                            let entry = &mut registry[idx];
                            if entry.primary.exists() && entry.worktrees != live_wts {
                                entry.worktrees = live_wts;
                                entry.ts = now_ts;
                                entry.stale = false;
                                changed = true;
                            }
                            report.push(serde_json::json!({
                                "repo": entry.repo,
                                "primary": entry.primary,
                                "stale": entry.stale || !entry.primary.exists(),
                                "worktrees": wt_reports,
                            }));
                        }
                        if changed {
                            let _ = with_lock(|| save_registry(&registry));
                        }
                        println!("{}", serde_json::to_string_pretty(&report)?);
                    } else {
                        println!("{}", styled_str("Worktree Audit Report", &[Style::B, Style::U]));
                        let mut changed = false;
                        for entry in &mut registry {
                            if !entry.primary.exists() {
                                if !filter_matches(&compiled, &entry.repo, &entry.primary, Duration::from_secs(0)) { continue; }
                                println!("{} - {} ({})", styled_str(&entry.repo, &[Style::B, Style::Cyan]), styled_str("STALE (primary missing)", &[Style::Green]), entry.primary.display());
                                continue;
                            }
                            let live_wts = list_worktrees(&entry.primary).unwrap_or_else(|_| entry.worktrees.clone());
                            if entry.worktrees != live_wts {
                                entry.worktrees = live_wts;
                                entry.ts = now_ts;
                                entry.stale = false;
                                changed = true;
                            }
                            let merged_set = merged_branches_for_repo(&entry.primary);
                            let orphan_set = orphan_branches_for_repo(&entry.primary);
                            let mut printed_header = false;
                            for (branch, path) in &entry.worktrees {
                                let age = mtime_age(path, now);
                                if !filter_matches(&compiled, &entry.repo, path, age) { continue; }
                                if !printed_header {
                                    println!("{} ({})", styled_str(&entry.repo, &[Style::B, Style::Cyan]), entry.primary.display());
                                    printed_header = true;
                                }
                                let mut issues = Vec::new();
                                if is_dirty(path) { issues.push(styled_str("DIRTY", &[Style::Green])); }
                                if orphan_set.contains(branch) { issues.push(styled_str("ORPHAN (upstream gone)", &[Style::Green])); }
                                if sessions.contains(path) { issues.push(styled_str("SESSION ACTIVE", &[Style::Cyan])); }
                                if merged_set.contains(branch) { issues.push(styled_str("MERGED", &[Style::Dim])); }

                                let status = if issues.is_empty() { "[OK]".to_string() } else { issues.join(", ") };
                                println!("  \u{2514}\u{2500} {} -> {} [{}]", styled_str(branch, &[Style::Dim]), path.display(), status);
                            }
                        }
                        if changed {
                            let _ = with_lock(|| save_registry(&registry));
                        }
                    }
                }
                WtAction::Finished { json, filter, apply } => {
                    let compiled = compile_filter(&filter)?;
                    let registry = load_registry()?;
                    let sessions = session::live_workspaces();
                    let now = SystemTime::now();
                    let mut candidates = Vec::new();
                    for entry in &registry {
                        if !entry.primary.exists() { continue; }
                        for (branch, path) in &entry.worktrees {
                            if path == &entry.primary || !path.exists() { continue; }
                            if !filter_matches(&compiled, &entry.repo, path, mtime_age(path, now)) { continue; }
                            candidates.push((entry.repo.clone(), entry.primary.clone(), branch.clone(), path.clone()));
                        }
                    }
                    let plan = wt_finished::plan(candidates, &sessions);
                    let mut removed = 0;
                    let mut failures = Vec::new();
                    if apply {
                        for p in plan.iter().filter(|p| matches!(p.decision, wt_finished::Decision::Remove(_))) {
                            match wt_finished::remove(p) {
                                Ok(()) => removed += 1,
                                Err(e) => failures.push(format!("{}: {e}", p.path.display())),
                            }
                        }
                    }
                    if json {
                        println!("{}", serde_json::to_string_pretty(&serde_json::json!({
                            "applied": apply, "removed": removed, "failures": failures, "plan": plan,
                        }))?);
                    } else {
                        for (label, pick) in [("Remove", 0), ("Keep", 1), ("Skip", 2)] {
                            let rows: Vec<_> = plan.iter().filter(|p| match (&p.decision, pick) {
                                (wt_finished::Decision::Remove(_), 0) | (wt_finished::Decision::Keep(_), 1)
                                | (wt_finished::Decision::Skip(_), 2) => true,
                                _ => false,
                            }).collect();
                            if rows.is_empty() { continue; }
                            println!("{} ({})", styled_str(label, &[Style::B]), rows.len());
                            for p in rows {
                                let why = match &p.decision {
                                    wt_finished::Decision::Remove(r) | wt_finished::Decision::Keep(r)
                                    | wt_finished::Decision::Skip(r) => r,
                                };
                                let home = dirs::home_dir().unwrap_or_default();
                                let shown = p.path.strip_prefix(&home).map(|r| format!("~/{}", r.display()))
                                    .unwrap_or_else(|_| p.path.display().to_string());
                                println!("  {}  {}", shown, styled_str(why, &[Style::Dim]));
                            }
                        }
                        if apply {
                            println!("Removed {removed} worktree(s).");
                            for f in &failures { eprintln!("  failed: {f}"); }
                        } else {
                            println!("Dry run: pass --apply to remove the worktrees listed under Remove.");
                        }
                    }
                }
                WtAction::Orphans { json, filter, clean, apply } => {
                    let compiled = compile_filter(&filter)?;
                    let registry = load_registry()?;
                    let sessions = get_active_sessions();
                    let now = SystemTime::now();

                    if clean {
                        // Orphan-targeted cleans bypass the merged check (upstream is gone).
                        run_clean(&registry, &sessions, &compiled, /*orphans_only*/ true, /*require_merged*/ false, apply);
                    } else if json {
                        let mut orphans = Vec::new();
                        for entry in &registry {
                            if !entry.primary.exists() { continue; }
                            for (branch, path) in &entry.worktrees {
                                if !is_orphan(&entry.primary, branch) { continue; }
                                let age = mtime_age(path, now);
                                if !filter_matches(&compiled, &entry.repo, path, age) { continue; }
                                orphans.push(serde_json::json!({
                                    "repo": entry.repo,
                                    "branch": branch,
                                    "path": path,
                                    "age_days": age.as_secs() / 86400,
                                }));
                            }
                        }
                        println!("{}", serde_json::to_string_pretty(&orphans)?);
                    } else {
                        println!("{}", styled_str("Worktrees with Deleted Upstream Branches", &[Style::B, Style::U]));
                        for entry in &registry {
                            if !entry.primary.exists() { continue; }
                            for (branch, path) in &entry.worktrees {
                                if !is_orphan(&entry.primary, branch) { continue; }
                                let age = mtime_age(path, now);
                                if !filter_matches(&compiled, &entry.repo, path, age) { continue; }
                                println!("{} [{}] -> {}", styled_str(&entry.repo, &[Style::Cyan]), branch, path.display());
                            }
                        }
                    }
                }
                WtAction::Clean { mut filter, orphans, apply } => {
                    // Backward-compat: if no age filter is given, default to 7d
                    // (unless --orphans is set, in which case age is irrelevant).
                    if filter.older_than.is_none() && !orphans {
                        filter.older_than = Some("7d".to_string());
                    }
                    let compiled = compile_filter(&filter)?;
                    let registry = load_registry()?;
                    let sessions = get_active_sessions();

                    // Orphan-targeted cleans bypass the merged check; age-targeted cleans
                    // still require a merged branch as a safety net (matches old default).
                    run_clean(&registry, &sessions, &compiled, orphans, /*require_merged*/ !orphans, apply);
                }
            }
        }
        Some(Commands::Session { action }) => {
            session::run(action)?;
        }
        Some(Commands::Repos { action }) => {
            repo_sync::run(action)?;
        }
        Some(Commands::Hub { action }) => {
            hub_settings::run(action)?;
        }
        Some(Commands::Secrets { action }) => {
            secrets::run(action)?;
        }
        Some(Commands::Login(args)) => {
            let code = login::run(&args);
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Install(args)) => {
            let code = onboarding::run_install(args)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Adopt(args)) => {
            let code = onboarding::run_adopt(args)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Uninstall(args)) => {
            let code = onboarding::run_uninstall(args)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Doctor(args)) => {
            let code = onboarding::run_doctor(args)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Brew { action }) => {
            let code = brew::run(action)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Router { action }) => {
            let code = router::run(action)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Llm { action }) => {
            let code = llm::run(action)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Inputs { action }) => {
            let code = inputs::run(action)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Bus { action }) => {
            let code = bus::run(action)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Pipeline { action }) => {
            let code = pipeline::run(action)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::Conductor { action }) => {
            let code = conductor::run(action)?;
            if code != 0 {
                std::process::exit(code);
            }
        }
        Some(Commands::External(args)) => {
            let cmd_name = &args[0];

            // Handle: decknix <cmd> --help
            if args.contains(&String::from("--help")) || args.contains(&String::from("-h")) {
                if  let Some(ext) = extensions.get(cmd_name) {
                    println!("Extension:   {}", cmd_name);
                    println!("Description: {}", ext.description);
                    println!("Command:     {}", ext.command);
                    return Ok(());
                }
            }

            if let Some(ext) = extensions.get(cmd_name) {
                // Pass remaining arguments to the script
                let remaining_args = &args[1..];

                let mut shell_cmd = Command::new("sh");
                shell_cmd.arg("-c").arg(&ext.command).arg(cmd_name); // $0 is name
                shell_cmd.args(remaining_args); // $1.. are args

                let status = shell_cmd.status()?;
                std::process::exit(status.code().unwrap_or(1));
            } else {
                eprintln!("Unknown command: {}", cmd_name);
                eprintln!("Run 'decknix help' to see available commands.");
                std::process::exit(1);
            }
        }
        None => {
            // Override default help to show dynamic commands
            print_extended_help(&extensions);
        }
    }
    Ok(())
}


#[cfg(test)]
mod tests {
    // The docs site includes cli/reference.md verbatim. Rendering it from the
    // clap definitions in a test means the Nix build (which runs cargo test)
    // fails as soon as the committed reference drifts from the real CLI.
    // Regenerate with: DECKNIX_UPDATE_CLI_REFERENCE=1 cargo test cli_reference
    fn cli_reference_markdown() -> String {
        fn walk(cmd: &clap::Command, path: &str, out: &mut String) {
            let help = cmd.clone().render_long_help().to_string();
            let help: Vec<&str> = help.lines().map(str::trim_end).collect();
            out.push_str(&format!("\n## `{}`\n\n```text\n{}\n```\n", path, help.join("\n").trim_end()));
            for sub in cmd.get_subcommands().filter(|c| !c.is_hide_set()) {
                walk(sub, &format!("{} {}", path, sub.get_name()), out);
            }
        }
        let mut root = Cli::command();
        root.build();
        let mut out = String::from(
            "# CLI reference\n\n\
             <!-- Generated from the clap definitions in cli/src by the `cli_reference` test. Do not edit by hand. -->\n\n\
             Every built-in `decknix` command and its flags. Extensions registered through\n\
             `extensions.json` are listed by `decknix help` on each machine and are not shown here.\n",
        );
        walk(&root, "decknix", &mut out);
        out
    }

    #[test]
    fn cli_reference_is_current() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("reference.md");
        let rendered = cli_reference_markdown();
        if std::env::var_os("DECKNIX_UPDATE_CLI_REFERENCE").is_some() {
            fs::write(&path, &rendered).unwrap();
        }
        let committed = fs::read_to_string(&path).unwrap_or_default();
        assert!(committed == rendered,
            "cli/reference.md is stale; regenerate with DECKNIX_UPDATE_CLI_REFERENCE=1 cargo test cli_reference");
    }

    #[test]
    fn emacs_switch_status_distinguishes_binary_from_elisp_change() {
        assert_eq!(super::emacs_switch_status("/store/emacs-a", "/store/emacs-b", "old", "new", true),
                   "Emacs binary changed; restart the server to use the new binary.");
        assert_eq!(super::emacs_switch_status("/store/emacs-a", "/store/emacs-a", "old", "new", true),
                   "Emacs config changed; restart the server to load it safely (automatic hot reload is disabled).");
        assert_eq!(super::emacs_switch_status("/store/emacs-a", "/store/emacs-a", "old", "new", false),
                   "Emacs config changed; restart the server to load it safely.");
        assert_eq!(super::emacs_switch_status("/store/emacs-a", "/store/emacs-a", "new", "new", true),
                   "Emacs is up to date; no restart needed.");
    }

    #[test]
    fn emacs_wrapper_paths_extract_binary_and_config() {
        let wrapper = "export emacsWithPackages_siteLisp=/nix/store/abc-emacs-packages-deps/share/emacs/site-lisp\nexec /nix/store/def-emacs-30/bin/emacs \"$@\"\n";
        assert_eq!(super::emacs_wrapper_paths(wrapper), Some((
            "/nix/store/def-emacs-30/bin/emacs".to_string(),
            "/nix/store/abc-emacs-packages-deps".to_string())));
    }

    use super::*;

    #[test]
    fn declared_repo_root_reads_the_named_checkout() {
        let json = r#"{"my-org-config": "/w/my-org-config"}"#;
        assert_eq!(
            declared_repo_root(json, "my-org-config"),
            Some(PathBuf::from("/w/my-org-config"))
        );
        assert_eq!(declared_repo_root(json, "other"), None);
        assert_eq!(declared_repo_root("not json", "my-org-config"), None);
    }

    fn git_in(repo: &Path, args: &[&str]) {
        let ok = Command::new("git")
            .arg("-C")
            .arg(repo)
            .args(args)
            .output()
            .expect("spawn git")
            .status
            .success();
        assert!(ok, "git {:?} failed in {}", args, repo.display());
    }

    fn init_repo(dir: &Path) {
        git_in(dir, &["init", "-q"]);
        git_in(dir, &["config", "user.email", "test@example.com"]);
        git_in(dir, &["config", "user.name", "Test"]);
        git_in(dir, &["config", "commit.gpgsign", "false"]);
    }

    fn commit_file(repo: &Path, rel: &str, content: &str, msg: &str) {
        fs::write(repo.join(rel), content).unwrap();
        git_in(repo, &["add", rel]);
        git_in(repo, &["commit", "-q", "-m", msg]);
    }

    // classify_drift must tell a genuine local edit apart from a stale copy whose
    // pull would silently regress the tracked source — the whole point of the
    // content-diff smarts. Exercise every DriftClass branch against a real repo.
    #[test]
    fn classify_drift_covers_all_branches() {
        let repo = tempfile::tempdir().unwrap();
        let live = tempfile::tempdir().unwrap();
        let rp = repo.path();
        init_repo(rp);

        // Two revisions of the source at a stable path: v1, then v2 (= HEAD).
        commit_file(rp, "f.md", "line1\nline2\n", "v1");
        commit_file(rp, "f.md", "line1\nline2\nline3-new\n", "v2");

        // Identical: live equals the current on-disk source (v2).
        let l_ident = live.path().join("ident.md");
        fs::write(&l_ident, "line1\nline2\nline3-new\n").unwrap();
        assert!(
            matches!(classify_drift(rp, "f.md", &l_ident), DriftClass::Identical),
            "live matching current source should be Identical"
        );

        // Stale: live equals the older committed revision (v1) — one commit behind.
        let l_stale = live.path().join("stale.md");
        fs::write(&l_stale, "line1\nline2\n").unwrap();
        match classify_drift(rp, "f.md", &l_stale) {
            DriftClass::Stale { behind, .. } => {
                assert_eq!(behind, 1, "v1 is exactly one commit behind HEAD")
            }
            _ => panic!("live matching an older revision should be Stale"),
        }

        // NewEdit: novel content not present anywhere in history (+1 line vs source).
        let l_new = live.path().join("new.md");
        fs::write(&l_new, "line1\nline2\nline3-new\nline4-local\n").unwrap();
        match classify_drift(rp, "f.md", &l_new) {
            DriftClass::NewEdit { added, removed } => {
                assert_eq!((added, removed), (1, 0), "one added line, none removed")
            }
            _ => panic!("novel content should be NewEdit"),
        }

        // Safety fallback: when the source root isn't a git repo, history and
        // identity lookups come up empty, so classification must degrade to the
        // conservative NewEdit — never Stale (which would wrongly skip the file
        // on --apply). This is the property that keeps an unverifiable file from
        // being silently dropped.
        let non_repo = tempfile::tempdir().unwrap();
        assert!(
            matches!(
                classify_drift(non_repo.path(), "f.md", &l_ident),
                DriftClass::NewEdit { .. }
            ),
            "a non-repo source root must degrade to NewEdit, not Stale"
        );
    }

    #[test]
    fn test_parse_duration() {
        assert_eq!(parse_duration("1d").unwrap(), Duration::from_secs(86400));
        assert_eq!(parse_duration("2h").unwrap(), Duration::from_secs(7200));
        assert_eq!(parse_duration("30m").unwrap(), Duration::from_secs(1800));
        assert_eq!(parse_duration("45").unwrap(), Duration::from_secs(45));
        assert_eq!(parse_duration(" 1D ").unwrap(), Duration::from_secs(86400));
    }

    #[test]
    fn test_parse_duration_invalid() {
        assert!(parse_duration("abc").is_err());
        assert!(parse_duration("").is_err());
    }

    #[test]
    fn test_filter_empty_matches_everything() {
        let f = compile_filter(&WtFilter::default()).unwrap();
        assert!(filter_matches(&f, "owner/repo", Path::new("/tmp/foo"), Duration::from_secs(0)));
        assert!(filter_matches(&f, "x", Path::new("/y"), Duration::from_secs(999_999)));
    }
    #[test]
    fn test_is_stale() {
        // stale = (merged or orphan) and not dirty and not active
        assert!(is_stale(true, false, false, false)); // merged
        assert!(is_stale(false, true, false, false)); // orphan
        assert!(is_stale(true, true, false, false));  // both
        assert!(!is_stale(false, false, false, false)); // neither
        assert!(!is_stale(true, false, true, false));  // dirty
        assert!(!is_stale(true, false, false, true));  // active session
    }

    #[test]
    fn test_parse_paths_file() {
        let temp = tempfile::NamedTempFile::new().unwrap();
        let path = temp.path();
        fs::write(path, "/path/1\n  /path/2  \n\n# comment\n/path/3").unwrap();

        let paths = parse_paths_file(path).unwrap();
        assert_eq!(paths.len(), 3);
        assert!(paths.contains(&PathBuf::from("/path/1")));
        assert!(paths.contains(&PathBuf::from("/path/2")));
        assert!(paths.contains(&PathBuf::from("/path/3")));
    }


    #[test]
    fn test_filter_regex_matches_repo_or_path() {
        let f = compile_filter(&WtFilter { regex: Some("market".into()), older_than: None }).unwrap();
        assert!(filter_matches(&f, "acmeland/marketx-integration", Path::new("/x"), Duration::from_secs(0)));
        assert!(filter_matches(&f, "x", Path::new("/tmp/market-stuff/wt"), Duration::from_secs(0)));
        assert!(!filter_matches(&f, "acmeland/other", Path::new("/tmp/other/wt"), Duration::from_secs(0)));
    }

    #[test]
    fn test_filter_invalid_regex_errors() {
        let bad = WtFilter { regex: Some("[unclosed".into()), older_than: None };
        assert!(compile_filter(&bad).is_err());
    }

    #[test]
    fn test_filter_older_than_threshold() {
        let f = compile_filter(&WtFilter { regex: None, older_than: Some("7d".into()) }).unwrap();
        let week = Duration::from_secs(7 * 86400);
        assert!(!filter_matches(&f, "r", Path::new("/x"), week - Duration::from_secs(1)));
        assert!(filter_matches(&f, "r", Path::new("/x"), week));
        assert!(filter_matches(&f, "r", Path::new("/x"), week + Duration::from_secs(86400)));
    }

    #[test]
    fn test_filter_combines_regex_and_age() {
        // Both predicates must match (AND, find-style).
        let f = compile_filter(&WtFilter { regex: Some("foo".into()), older_than: Some("1d".into()) }).unwrap();
        let day = Duration::from_secs(86400);
        assert!(filter_matches(&f, "owner/foo", Path::new("/x"), day));
        assert!(!filter_matches(&f, "owner/foo", Path::new("/x"), Duration::from_secs(0))); // regex ok, age fails
        assert!(!filter_matches(&f, "owner/bar", Path::new("/x"), day)); // age ok, regex fails
    }

    #[test]
    fn find_down_agents_identifies_dead_and_missing() {
        // `launchctl list` output: PID<TAB>Status<TAB>Label. PID == "-" means loaded but not running.
        let output = "\
PID\tStatus\tLabel
1234\t0\torg.nixos.emacs-server
-\t0\torg.nixos.decknix-hub
";
        let labels = vec![
            "org.nixos.emacs-server".to_string(),
            "org.nixos.decknix-hub".to_string(),
            "org.nixos.not-loaded".to_string(),
        ];
        let down = find_down_agents(output, &labels);
        assert_eq!(down, vec!["org.nixos.decknix-hub", "org.nixos.not-loaded"]);
    }

    #[test]
    fn find_down_agents_empty_when_all_running() {
        let output = "\
PID\tStatus\tLabel
1234\t0\torg.nixos.emacs-server
5678\t0\torg.nixos.decknix-hub
";
        let labels = vec![
            "org.nixos.emacs-server".to_string(),
            "org.nixos.decknix-hub".to_string(),
        ];
        let down = find_down_agents(output, &labels);
        assert!(down.is_empty());
    }

    #[test]
    fn find_down_agents_empty_labels_returns_empty() {
        let output = "PID\tStatus\tLabel\n1234\t0\torg.nixos.foo\n";
        let down = find_down_agents(output, &[]);
        assert!(down.is_empty());
    }

    // ---- settings.toml loader + override merge --------------------------------

    #[test]
    fn parse_switch_overrides_reads_flat_table() {
        let toml = r#"
[switch.overrides]
decknix = "~/tools/decknix"
org-config = "~/Code/my-org/decknix-config"
"#;
        let map = parse_switch_overrides(toml).unwrap();
        assert_eq!(map.get("decknix").map(String::as_str), Some("~/tools/decknix"));
        assert_eq!(map.get("org-config").map(String::as_str), Some("~/Code/my-org/decknix-config"));
        assert_eq!(map.len(), 2);
    }

    #[test]
    fn parse_switch_overrides_missing_section_is_empty() {
        // A settings.toml that exists but has no [switch.overrides] section
        // must parse cleanly to an empty map, not error.
        let toml = "[other]\nfoo = 1\n";
        let map = parse_switch_overrides(toml).unwrap();
        assert!(map.is_empty());
    }

    #[test]
    fn parse_switch_overrides_empty_file_is_empty() {
        let map = parse_switch_overrides("").unwrap();
        assert!(map.is_empty());
    }

    #[test]
    fn parse_switch_overrides_rejects_invalid_toml() {
        assert!(parse_switch_overrides("this is not = = valid toml").is_err());
    }

    #[test]
    fn merge_override_sources_no_overrides_flag_drops_config() {
        let config = vec![("decknix".to_string(), "cfg".to_string())];
        let cli = vec![("org-config".to_string(), "cli".to_string())];
        let merged = merge_override_sources(&config, &cli, /* no_overrides = */ true);
        assert_eq!(merged, vec![
            ("org-config".to_string(), "cli".to_string(), OverrideSource::Cli),
        ]);
    }

    #[test]
    fn merge_override_sources_cli_wins_per_input() {
        let config = vec![
            ("decknix".to_string(), "cfg-decknix".to_string()),
            ("org-config".to_string(), "cfg-nc".to_string()),
        ];
        let cli = vec![("decknix".to_string(), "cli-decknix".to_string())];
        let merged = merge_override_sources(&config, &cli, false);
        // Config entries retain their order; CLI-overridden ones flip to Cli source and CLI value.
        assert_eq!(merged, vec![
            ("decknix".to_string(), "cli-decknix".to_string(), OverrideSource::Cli),
            ("org-config".to_string(), "cfg-nc".to_string(), OverrideSource::Config),
        ]);
    }

    #[test]
    fn merge_override_sources_cli_only_input_is_appended() {
        let config = vec![("decknix".to_string(), "cfg".to_string())];
        let cli = vec![("brand-new".to_string(), "cli-only".to_string())];
        let merged = merge_override_sources(&config, &cli, false);
        assert_eq!(merged, vec![
            ("decknix".to_string(), "cfg".to_string(), OverrideSource::Config),
            ("brand-new".to_string(), "cli-only".to_string(), OverrideSource::Cli),
        ]);
    }

    #[test]
    fn merge_override_sources_empty_inputs_gives_empty() {
        let merged = merge_override_sources(&[], &[], false);
        assert!(merged.is_empty());
    }

    #[test]
    fn plist_xml_is_persistent_daemon_skips_on_demand_and_scheduled_timers() {
        let keepalive = "<dict><key>KeepAlive</key><true/><key>RunAtLoad</key><true/></dict>";
        let on_demand = "<dict><key>KeepAlive</key><false/><key>RunAtLoad</key><false/></dict>";
        let interval = "<dict><key>RunAtLoad</key><true/><key>StartInterval</key><integer>1800</integer></dict>";
        let calendar = "<dict><key>RunAtLoad</key><false/><key>StartCalendarInterval</key><dict/></dict>";
        assert!(plist_xml_is_persistent_daemon(keepalive));
        assert!(!plist_xml_is_persistent_daemon(on_demand));
        assert!(!plist_xml_is_persistent_daemon(interval));
        assert!(!plist_xml_is_persistent_daemon(calendar));
    }

    #[test]
    fn audit_repo_worktrees_discovers_newly_created_worktree_live() {
        let tmp = tempfile::tempdir().unwrap();
        let primary = tmp.path().join("upside");
        let wt_dir = tmp.path().join("upside-worktrees/US-518-chilhomes-hold");
        fs::create_dir_all(&primary).unwrap();
        let run_git = |dir: &Path, args: &[&str]| {
            let st = Command::new("git")
                .args(args)
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .env("GIT_AUTHOR_NAME", "Test")
                .env("GIT_AUTHOR_EMAIL", "test@example.com")
                .env("GIT_COMMITTER_NAME", "Test")
                .env("GIT_COMMITTER_EMAIL", "test@example.com")
                .current_dir(dir)
                .status()
                .unwrap();
            assert!(st.success(), "git {:?} failed", args);
        };
        run_git(&primary, &["init", "-q", "-b", "development"]);
        fs::write(primary.join("README.md"), "init\n").unwrap();
        run_git(&primary, &["add", "README.md"]);
        run_git(&primary, &["commit", "-q", "-m", "init"]);
        run_git(
            &primary,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "US-518-chilhomes-hold",
                wt_dir.to_str().unwrap(),
            ],
        );
        fs::write(wt_dir.join("README.md"), "committed on branch\n").unwrap();
        run_git(&wt_dir, &["add", "README.md"]);
        run_git(&wt_dir, &["commit", "-q", "-m", "branch work"]);
        fs::write(wt_dir.join("README.md"), "edited uncommitted\n").unwrap();

        // Simulate stale worktrees.el entry that only knew about the primary branch
        let stale_entry = WorktreeEntry {
            repo: "example/upside".to_string(),
            primary: primary.clone(),
            worktrees: vec![("development".to_string(), primary.clone())],
            ts: 0.0,
            stale: false,
        };
        let compiled = compile_filter(&WtFilter {
            regex: None,
            older_than: None,
        })
        .unwrap();
        let (live_wts, reports) =
            audit_repo_worktrees(&stale_entry, &HashSet::new(), &compiled, SystemTime::now());
        assert!(live_wts.iter().any(|(b, _)| b == "US-518-chilhomes-hold"));
        let us518 = reports
            .iter()
            .find(|r| r["branch"] == "US-518-chilhomes-hold")
            .expect("new worktree must appear in audit JSON");
        assert_eq!(us518["dirty"], true);
        assert_eq!(us518["merged"], false);
    }
}

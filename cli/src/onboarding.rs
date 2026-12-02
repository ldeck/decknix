use clap::Args;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;

pub const FORMAT_VERSION: u32 = 1;
pub const MIN_TIER: u8 = 1;
pub const MAX_TIER: u8 = 5;

pub const FRAMEWORK_COMPONENTS: &[(&str, u8, &str)] = &[
    ("gortex", 2, "Gortex code-intelligence MCP server"),
    ("apps", 3, "GUI apps installed by default (Ungoogled Chromium)"),
    ("fonts", 3, "Nerd Fonts installed system-wide"),
    ("linux-builder", 3, "On-demand Linux builder VM"),
    ("repo-sync", 3, "Periodic workspace repository fast-forward agent"),
    ("session-gc", 3, "Weekly stale session archiver agent"),
    ("emacs", 4, "Full deckmacs Emacs distribution and launchd daemon"),
];

pub fn tier_title(tier: u8) -> &'static str {
    match tier {
        0 => "Tier 0: Nix with flakes only",
        1 => "Tier 1: Base (nix-darwin, home-manager, decknix CLI, zsh, git, basic Emacs)",
        2 => "Tier 2: AI Agents (Claude, Pi, Gemini, agent-sync)",
        3 => "Tier 3: Workstation (GUI casks, Nerd Fonts, Linux builder, repo-sync, session-gc)",
        4 => "Tier 4: deckmacs Editor & Daemon",
        5 => "Tier 5: deckmacs Agent Workspace, Sidebar & Boards",
        _ => "Unknown tier",
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdoptionState {
    #[serde(default = "default_version")]
    pub version: u32,
    pub tier: u8,
    #[serde(default)]
    pub components: BTreeMap<String, bool>,
    #[serde(default)]
    pub org: BTreeMap<String, bool>,
}

fn default_version() -> u32 {
    FORMAT_VERSION
}

impl Default for AdoptionState {
    fn default() -> Self {
        Self {
            version: FORMAT_VERSION,
            tier: 4,
            components: BTreeMap::new(),
            org: BTreeMap::new(),
        }
    }
}

impl AdoptionState {
    pub fn load(config_dir: &Path) -> anyhow::Result<Option<Self>> {
        let path = config_dir.join("adoption.toml");
        if !path.exists() {
            return Ok(None);
        }
        let raw = fs::read_to_string(&path)?;
        let state: Self = toml::from_str(&raw)?;
        Ok(Some(state))
    }

    pub fn save(&self, config_dir: &Path) -> anyhow::Result<PathBuf> {
        fs::create_dir_all(config_dir)?;
        let path = config_dir.join("adoption.toml");
        let text = toml::to_string_pretty(self)?;
        fs::write(&path, text)?;
        Ok(path)
    }

    pub fn effective_component(&self, name: &str) -> bool {
        if let Some(&v) = self.components.get(name) {
            return v;
        }
        FRAMEWORK_COMPONENTS
            .iter()
            .find(|(n, _, _)| *n == name)
            .map(|(_, min_t, _)| self.tier >= *min_t)
            .unwrap_or(false)
    }

    /// Apply a tier change and cascade layer dependencies (Section 6.0).
    pub fn set_tier(&mut self, new_tier: u8) -> Vec<String> {
        let mut cascaded = Vec::new();
        self.tier = new_tier.clamp(MIN_TIER, MAX_TIER);
        if self.tier < 4 {
            if self.components.get("emacs") == Some(&true) {
                self.components.insert("emacs".to_string(), false);
                cascaded.push("components.emacs -> false (requires tier >= 4)".to_string());
            }
            for org_comp in ["emacs", "dos"] {
                if self.org.get(org_comp) != Some(&false) {
                    self.org.insert(org_comp.to_string(), false);
                    cascaded.push(format!("org.{org_comp} -> false (requires tier >= 4)"));
                }
            }
        }
        if self.tier < 2 {
            if self.org.get("ai") == Some(&true) {
                self.org.insert("ai".to_string(), false);
                cascaded.push("org.ai -> false (requires tier >= 2)".to_string());
            }
        }
        cascaded
    }

    /// Toggle a component (`name` or `org.<name>`) and cascade dependent layers when disabling.
    pub fn set_component(&mut self, spec: &str, enable: bool) -> anyhow::Result<Vec<String>> {
        let mut cascaded = Vec::new();
        if let Some(org_name) = spec.strip_prefix("org.") {
            self.org.insert(org_name.to_string(), enable);
            if !enable && org_name == "emacs" && self.org.get("dos") != Some(&false) {
                self.org.insert("dos".to_string(), false);
                cascaded.push("org.dos -> false (depends on org.emacs)".to_string());
            }
            if !enable && org_name == "core" {
                for dep in ["ai", "services", "tooling", "emacs", "dos"] {
                    if self.org.get(dep) == Some(&true) {
                        self.org.insert(dep.to_string(), false);
                        cascaded.push(format!("org.{dep} -> false (depends on org.core)"));
                    }
                }
            }
            return Ok(cascaded);
        }
        if !FRAMEWORK_COMPONENTS.iter().any(|(n, _, _)| *n == spec) {
            anyhow::bail!(
                "Unknown component '{}'. Known framework components: {} (or prefix org.<name>)",
                spec,
                FRAMEWORK_COMPONENTS
                    .iter()
                    .map(|(n, _, _)| *n)
                    .collect::<Vec<_>>()
                    .join(", ")
            );
        }
        self.components.insert(spec.to_string(), enable);
        if !enable && spec == "emacs" {
            for dep in ["emacs", "dos"] {
                if self.org.get(dep) != Some(&false) {
                    self.org.insert(dep.to_string(), false);
                    cascaded.push(format!("org.{dep} -> false (depends on emacs)"));
                }
            }
        }
        Ok(cascaded)
    }
}

#[derive(Args, Debug, Clone)]
pub struct InstallArgs {
    /// Target adoption tier (1..5)
    #[arg(long)]
    pub tier: Option<u8>,

    /// Enable specific component(s) (framework `<name>` or `org.<name>`)
    #[arg(long = "with", value_name = "COMPONENT")]
    pub with_components: Vec<String>,

    /// Disable specific component(s) (framework `<name>` or `org.<name>`)
    #[arg(long = "without", value_name = "COMPONENT")]
    pub without_components: Vec<String>,

    /// Optional org overlay flake reference (e.g. `git+ssh://git@github.com/org/config`)
    #[arg(long)]
    pub org: Option<String>,

    /// Show the execution plan without making any changes
    #[arg(long)]
    pub dry_run: bool,

    /// Accept the plan without prompting
    #[arg(long, short = 'y')]
    pub yes: bool,

    /// Skip running `decknix doctor` after switching
    #[arg(long)]
    pub no_verify: bool,

    /// Override primary username
    #[arg(long)]
    pub user: Option<String>,

    /// Override system hostname
    #[arg(long)]
    pub host: Option<String>,

    /// Output the plan as JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InstallPlan {
    pub existing_install: bool,
    pub no_changes: bool,
    pub target_tier: u8,
    pub tier_description: String,
    pub components: BTreeMap<String, bool>,
    pub org_flake: Option<String>,
    pub org_components: BTreeMap<String, bool>,
    pub cascaded_changes: Vec<String>,
    pub files_to_create: Vec<String>,
    pub files_to_update: Vec<String>,
    pub files_preserved: Vec<String>,
    pub login_hints: Vec<String>,
}

pub fn build_install_plan(config_dir: &Path, args: &InstallArgs) -> anyhow::Result<(AdoptionState, InstallPlan)> {
    let flake_exists = config_dir.join("flake.nix").exists();
    let existing_adoption = AdoptionState::load(config_dir)?;
    let has_mutations = args.tier.is_some()
        || !args.with_components.is_empty()
        || !args.without_components.is_empty()
        || args.org.is_some();

    let mut state = existing_adoption.clone().unwrap_or_default();
    let mut cascaded = Vec::new();
    if let Some(t) = args.tier {
        if !(MIN_TIER..=MAX_TIER).contains(&t) {
            anyhow::bail!("--tier must be between {} and {}", MIN_TIER, MAX_TIER);
        }
        cascaded.extend(state.set_tier(t));
    }
    for c in &args.with_components {
        cascaded.extend(state.set_component(c, true)?);
    }
    for c in &args.without_components {
        cascaded.extend(state.set_component(c, false)?);
    }

    let mut effective_components = BTreeMap::new();
    for (name, _, _) in FRAMEWORK_COMPONENTS {
        effective_components.insert((*name).to_string(), state.effective_component(name));
    }

    let mut files_to_create = Vec::new();
    let mut files_to_update = Vec::new();
    let mut files_preserved = Vec::new();

    for rel in ["flake.nix", "settings.nix", "local/home.nix", "local/system.nix"] {
        let p = config_dir.join(rel);
        if p.exists() {
            files_preserved.push(p.display().to_string());
        } else {
            files_to_create.push(p.display().to_string());
        }
    }

    let adoption_path = config_dir.join("adoption.toml");
    let no_changes = flake_exists
        && !has_mutations
        && (existing_adoption.as_ref() == Some(&state) || existing_adoption.is_none());

    if !no_changes {
        if adoption_path.exists() {
            files_to_update.push(adoption_path.display().to_string());
        } else {
            files_to_create.push(adoption_path.display().to_string());
        }
    }

    let mut login_hints = vec!["gh auth login".to_string()];
    if state.tier >= 2 {
        login_hints.push("claude auth login".to_string());
    }
    login_hints.push("decknix login --status".to_string());

    let plan = InstallPlan {
        existing_install: flake_exists,
        no_changes,
        target_tier: state.tier,
        tier_description: tier_title(state.tier).to_string(),
        components: effective_components,
        org_flake: args.org.clone(),
        org_components: state.org.clone(),
        cascaded_changes: cascaded,
        files_to_create,
        files_to_update,
        files_preserved,
        login_hints,
    };

    Ok((state, plan))
}

pub fn render_install_plan(plan: &InstallPlan) -> String {
    let mut out = String::new();
    out.push_str("Decknix Installation Plan\n");
    out.push_str("=========================\n");
    out.push_str(&format!("Target:   {}\n", plan.tier_description));
    out.push_str(&format!(
        "Existing: {}\n",
        if plan.existing_install { "yes" } else { "no (fresh install)" }
    ));
    if plan.no_changes {
        out.push_str("Status:   No changes required (existing configuration matches target state).\n");
        return out;
    }
    out.push_str("\nFramework Components:\n");
    for (name, enabled) in &plan.components {
        let mark = if *enabled { "[x]" } else { "[ ]" };
        out.push_str(&format!("  {} {}\n", mark, name));
    }
    if !plan.org_components.is_empty() {
        out.push_str("\nOrg Overlay Components:\n");
        for (name, enabled) in &plan.org_components {
            let mark = if *enabled { "[x]" } else { "[ ]" };
            out.push_str(&format!("  {} org.{}\n", mark, name));
        }
    }
    if !plan.cascaded_changes.is_empty() {
        out.push_str("\nLayer Dependency Cascades:\n");
        for c in &plan.cascaded_changes {
            out.push_str(&format!("  - {}\n", c));
        }
    }
    if !plan.files_to_create.is_empty() {
        out.push_str("\nFiles to Create:\n");
        for f in &plan.files_to_create {
            out.push_str(&format!("  + {}\n", f));
        }
    }
    if !plan.files_to_update.is_empty() {
        out.push_str("\nFiles to Update:\n");
        for f in &plan.files_to_update {
            out.push_str(&format!("  ~ {}\n", f));
        }
    }
    if !plan.files_preserved.is_empty() {
        out.push_str("\nExisting Files Preserved:\n");
        for f in &plan.files_preserved {
            out.push_str(&format!("  = {}\n", f));
        }
    }
    out.push_str("\nLogin Hints (run after activation):\n");
    for h in &plan.login_hints {
        out.push_str(&format!("  $ {}\n", h));
    }
    out
}

pub fn run_install(args: InstallArgs) -> anyhow::Result<i32> {
    let config_dir = dirs::home_dir()
        .unwrap_or_default()
        .join(".config/decknix");
    let (state, plan) = build_install_plan(&config_dir, &args)?;
    if args.json {
        println!("{}", serde_json::to_string_pretty(&plan)?);
    } else {
        print!("{}", render_install_plan(&plan));
    }
    if args.dry_run || plan.no_changes {
        return Ok(0);
    }
    if !args.yes && !confirm_tty("Apply this installation plan?") {
        eprintln!("Aborted; no changes made.");
        return Ok(1);
    }
    scaffold_missing_config_files(&config_dir, &args, state.tier)?;
    state.save(&config_dir)?;
    let status = Command::new("decknix").arg("switch").status()?;
    if !status.success() {
        return Ok(status.code().unwrap_or(1));
    }
    if !args.no_verify {
        let _ = run_doctor(DoctorArgs {
            leftovers: false,
            json: false,
        });
    }
    Ok(0)
}

fn scaffold_missing_config_files(config_dir: &Path, args: &InstallArgs, tier: u8) -> anyhow::Result<()> {
    fs::create_dir_all(config_dir.join("local"))?;
    let user = args
        .user
        .clone()
        .or_else(|| std::env::var("USER").ok())
        .unwrap_or_else(|| "developer".to_string());
    let host = args.host.clone().unwrap_or_else(|| "macbook".to_string());

    let settings_path = config_dir.join("settings.nix");
    if !settings_path.exists() {
        let content = format!(
            "{{\n  username = \"{}\";\n  hostname = \"{}\";\n  system = \"aarch64-darwin\";\n}}\n",
            user, host
        );
        fs::write(&settings_path, content)?;
    }

    let flake_path = config_dir.join("flake.nix");
    if !flake_path.exists() {
        let deckmacs_input = if tier >= 4 {
            "\n    deckmacs = {\n      url = \"github:ldeck/deckmacs\";\n      inputs.nixpkgs.follows = \"decknix/nixpkgs\";\n    };\n"
        } else {
            ""
        };
        let org_input = if let Some(ref org_ref) = args.org {
            format!(
                "\n    org-config = {{\n      url = \"{}\";\n      inputs.decknix.follows = \"decknix\";\n    }};\n",
                org_ref
            )
        } else {
            String::new()
        };
        let org_modules = if args.org.is_some() {
            "\n      darwinModules = [ inputs.org-config.darwinModules.default ];\n      homeModules = [ inputs.org-config.homeModules.default ];"
        } else {
            ""
        };
        let content = format!(
            "{{\n  description = \"Personal decknix system configuration\";\n\n  inputs = {{\n    decknix.url = \"github:ldeck/decknix\";\n    nixpkgs.follows = \"decknix/nixpkgs\";\n    nix-casks.follows = \"decknix/nix-casks\";\n    nix-darwin.follows = \"decknix/nix-darwin\";\n    home-manager.follows = \"decknix/home-manager\";{}{}\n  }};\n\n  outputs = inputs@{{ decknix, ... }}:\n    decknix.lib.mkSystem {{\n      inherit inputs;\n      settings = import ./settings.nix;{}\n    }};\n}}\n",
            deckmacs_input, org_input, org_modules
        );
        fs::write(&flake_path, content)?;
    }

    let local_home = config_dir.join("local/home.nix");
    if !local_home.exists() {
        fs::write(
            &local_home,
            "# Personal home-manager overrides (kept across upgrades and uninstalls)\n{ config, lib, pkgs, ... }:\n{\n}\n",
        )?;
    }

    let local_sys = config_dir.join("local/system.nix");
    if !local_sys.exists() {
        fs::write(
            &local_sys,
            "# Personal nix-darwin system overrides (kept across upgrades and uninstalls)\n{ config, lib, pkgs, ... }:\n{\n}\n",
        )?;
    }
    Ok(())
}

#[derive(Args, Debug, Clone)]
pub struct AdoptArgs {
    /// Tier number (`1`..`5`) or component name (`linux-builder`, `org.services`, etc.)
    pub target: Option<String>,

    /// Set adoption tier (`1`..`5`)
    #[arg(long)]
    pub tier: Option<u8>,

    /// Enable component(s)
    #[arg(long = "with", value_name = "COMPONENT")]
    pub with_components: Vec<String>,

    /// Disable component(s)
    #[arg(long = "without", value_name = "COMPONENT")]
    pub without_components: Vec<String>,

    /// Remove/disable the positional `target` component
    #[arg(long)]
    pub remove: bool,

    /// Show the change plan without modifying `adoption.toml` or switching
    #[arg(long)]
    pub dry_run: bool,

    /// Skip interactive confirmation
    #[arg(long, short = 'y')]
    pub yes: bool,

    /// Write `adoption.toml` without running `decknix switch`
    #[arg(long)]
    pub no_switch: bool,

    /// Output plan in JSON format
    #[arg(long)]
    pub json: bool,
}

pub fn run_adopt(args: AdoptArgs) -> anyhow::Result<i32> {
    let mut install_args = InstallArgs {
        tier: args.tier,
        with_components: args.with_components.clone(),
        without_components: args.without_components.clone(),
        org: None,
        dry_run: args.dry_run,
        yes: args.yes,
        no_verify: false,
        user: None,
        host: None,
        json: args.json,
    };

    if let Some(ref target) = args.target {
        if let Ok(t) = target.parse::<u8>() {
            install_args.tier = Some(t);
        } else if args.remove {
            install_args.without_components.push(target.clone());
        } else {
            install_args.with_components.push(target.clone());
        }
    }

    let config_dir = dirs::home_dir()
        .unwrap_or_default()
        .join(".config/decknix");
    let (state, plan) = build_install_plan(&config_dir, &install_args)?;
    if args.json {
        println!("{}", serde_json::to_string_pretty(&plan)?);
    } else {
        print!("{}", render_install_plan(&plan));
    }
    if args.dry_run {
        return Ok(0);
    }
    if !args.yes && !confirm_tty("Update adoption.toml with this plan?") {
        eprintln!("Aborted; no changes made.");
        return Ok(1);
    }
    let path = state.save(&config_dir)?;
    println!("Updated {}", path.display());
    if !args.no_switch {
        let status = Command::new("decknix").arg("switch").status()?;
        if !status.success() {
            return Ok(status.code().unwrap_or(1));
        }
    }
    Ok(0)
}

#[derive(Args, Debug, Clone)]
pub struct UninstallArgs {
    /// Lower adoption to `<tier - 1>` (e.g. `--tier 4` removes tier 4+ layers, keeping tier 3)
    #[arg(long)]
    pub tier: Option<u8>,

    /// Remove a single component (and any components that depend on it)
    #[arg(long)]
    pub component: Option<String>,

    /// Full uninstall of decknix and nix-darwin
    #[arg(long)]
    pub all: bool,

    /// With `--all`, also run `/nix/nix-installer uninstall`
    #[arg(long)]
    pub nix: bool,

    /// Preview the ordered uninstall plan without modifying the system
    #[arg(long)]
    pub dry_run: bool,

    /// Confirm execution without interactive prompt
    #[arg(long, short = 'y')]
    pub yes: bool,

    /// Also remove runtime session/board state (`~/.config/decknix/agent-sessions.json`, etc.)
    #[arg(long)]
    pub purge_state: bool,

    /// Also remove stored secrets in `decknix secrets`
    #[arg(long)]
    pub purge_secrets: bool,

    /// Output the plan as JSON
    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UninstallStep {
    pub order: usize,
    pub phase: String,
    pub description: String,
    pub targets: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UninstallPlan {
    pub scope: String,
    pub steps: Vec<UninstallStep>,
    pub agent_sync_remove: Vec<String>,
    pub agent_sync_backup: Vec<String>,
    pub preserved: Vec<String>,
    pub reboot_required: bool,
}

#[derive(Debug, Clone, Deserialize, Default)]
struct InstalledManifest {
    #[serde(default)]
    launchd: ManifestLaunchd,
    #[serde(default)]
    leftovers: Vec<String>,
}

#[derive(Debug, Clone, Deserialize, Default)]
struct ManifestLaunchd {
    #[serde(default, rename = "userAgents")]
    user_agents: Vec<String>,
    #[serde(default)]
    agents: Vec<String>,
    #[serde(default)]
    daemons: Vec<String>,
    #[serde(default)]
    home: BTreeMap<String, Vec<String>>,
}

#[derive(Debug, Clone, Deserialize, Default)]
struct SyncFileEntry {
    hash: String,
}

#[derive(Debug, Clone, Deserialize, Default)]
struct SyncManifest {
    #[serde(default)]
    files: BTreeMap<String, SyncFileEntry>,
}

pub fn classify_agent_sync_files(
    home_dir: &Path,
    manifest_json: &str,
) -> (Vec<String>, Vec<String>) {
    let parsed: SyncManifest = serde_json::from_str(manifest_json).unwrap_or_default();
    let mut unchanged = Vec::new();
    let mut modified = Vec::new();
    for (raw_path, entry) in parsed.files {
        let resolved = if let Some(rest) = raw_path.strip_prefix("~/") {
            home_dir.join(rest)
        } else {
            PathBuf::from(&raw_path)
        };
        if !resolved.exists() {
            continue;
        }
        if let Ok(bytes) = fs::read(&resolved) {
            let mut hasher = Sha256::new();
            hasher.update(&bytes);
            let live_hash = format!("{:x}", hasher.finalize());
            if live_hash == entry.hash {
                unchanged.push(raw_path);
            } else {
                modified.push(raw_path);
            }
        }
    }
    (unchanged, modified)
}

pub fn build_uninstall_plan(
    home_dir: &Path,
    etc_dir: &Path,
    args: &UninstallArgs,
) -> anyhow::Result<UninstallPlan> {
    let config_dir = home_dir.join(".config/decknix");
    let manifest_path = etc_dir.join("decknix/manifest.json");
    let manifest: InstalledManifest = fs::read_to_string(&manifest_path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();

    let sync_manifest_path = config_dir.join("agent-sync-manifest.json");
    let (sync_remove, sync_backup) = fs::read_to_string(&sync_manifest_path)
        .map(|s| classify_agent_sync_files(home_dir, &s))
        .unwrap_or_default();

    let mut preserved = vec![
        config_dir.join("local").display().to_string(),
        config_dir.join("flake.nix").display().to_string(),
        config_dir.join("settings.nix").display().to_string(),
        config_dir.join("settings.toml").display().to_string(),
    ];
    if !args.purge_state {
        preserved.push(config_dir.join("agent-sessions.json").display().to_string());
        preserved.push(home_dir.join(".config/deckmacs").display().to_string());
    }
    if !args.purge_secrets {
        preserved.push("OS Keychain secrets (decknix secrets)".to_string());
    }

    if !args.all {
        let scope = if let Some(t) = args.tier {
            format!("tier-down (remove tiers >= {}, keep tier {})", t, t.saturating_sub(1))
        } else if let Some(ref c) = args.component {
            format!("component removal ({})", c)
        } else {
            anyhow::bail!("Specify --all, --tier <N>, or --component <NAME>");
        };
        let steps = vec![
            UninstallStep {
                order: 1,
                phase: "update-adoption".to_string(),
                description: "Update ~/.config/decknix/adoption.toml and cascade dependent layers".to_string(),
                targets: vec![config_dir.join("adoption.toml").display().to_string()],
            },
            UninstallStep {
                order: 2,
                phase: "switch".to_string(),
                description: "Run `decknix switch` to deactivate removed layers".to_string(),
                targets: vec!["darwinConfigurations.default".to_string()],
            },
        ];
        return Ok(UninstallPlan {
            scope,
            steps,
            agent_sync_remove: Vec::new(),
            agent_sync_backup: Vec::new(),
            preserved,
            reboot_required: false,
        });
    }

    let mut launchd_targets = Vec::new();
    launchd_targets.extend(manifest.launchd.user_agents);
    launchd_targets.extend(manifest.launchd.agents);
    launchd_targets.extend(manifest.launchd.daemons);
    for labels in manifest.launchd.home.values() {
        launchd_targets.extend(labels.clone());
    }
    if launchd_targets.is_empty() {
        launchd_targets.push("org.nixos.emacs-server".to_string());
        launchd_targets.push("org.nixos.decknix-hub".to_string());
        launchd_targets.push("org.nixos.decknix-repo-sync".to_string());
        launchd_targets.push("org.nixos.decknix-session-gc".to_string());
    }
    launchd_targets.sort();
    launchd_targets.dedup();

    let mut leftovers = manifest.leftovers;
    for default_leftover in [
        config_dir.join("result").display().to_string(),
        home_dir.join("Applications/Nix Apps").display().to_string(),
        "/var/lib/linux-builder".to_string(),
        home_dir
            .join(".local/state/decknix/agent-sockets")
            .display()
            .to_string(),
    ] {
        if !leftovers.contains(&default_leftover) {
            leftovers.push(default_leftover);
        }
    }

    let mut steps = vec![
        UninstallStep {
            order: 1,
            phase: "preserve-credentials".to_string(),
            description: "Copy out generated credential files before store links are removed".to_string(),
            targets: vec![home_dir.join(".authinfo").display().to_string()],
        },
        UninstallStep {
            order: 2,
            phase: "launchd-bootout".to_string(),
            description: "Boot out decknix and overlay launchd agents and daemons".to_string(),
            targets: launchd_targets,
        },
        UninstallStep {
            order: 3,
            phase: "agent-sync-cleanup".to_string(),
            description: "Remove unchanged agent-sync copies; back up locally edited copies".to_string(),
            targets: vec![
                format!("remove unchanged: {}", sync_remove.len()),
                format!("backup modified:  {}", sync_backup.len()),
            ],
        },
        UninstallStep {
            order: 4,
            phase: "remove-leftovers".to_string(),
            description: "Remove non-declarative leftovers (app copies, Linux builder image, sockets, result link)".to_string(),
            targets: leftovers,
        },
        UninstallStep {
            order: 5,
            phase: "restore-etc-backups".to_string(),
            description: "Run darwin-uninstaller and restore /etc/*.before-nix-darwin and *.before-decknix.* backups".to_string(),
            targets: vec![
                "/etc/zshrc.before-nix-darwin".to_string(),
                "/etc/zshenv.before-nix-darwin".to_string(),
                "/etc/bashrc.before-nix-darwin".to_string(),
                "/etc/nix/nix.conf.before-nix-darwin".to_string(),
            ],
        },
        UninstallStep {
            order: 6,
            phase: "remove-hm-generations".to_string(),
            description: "Remove Home Manager generations and GC roots".to_string(),
            targets: vec![
                home_dir.join(".local/state/home-manager/gcroots").display().to_string(),
                home_dir.join(".local/state/nix/profiles").display().to_string(),
            ],
        },
    ];

    let mut next_order = 7;
    if args.purge_state || args.purge_secrets {
        let mut purge_targets = Vec::new();
        if args.purge_state {
            purge_targets.push(config_dir.join("agent-sessions.json").display().to_string());
            purge_targets.push(home_dir.join(".config/deckmacs").display().to_string());
        }
        if args.purge_secrets {
            purge_targets.push("OS Keychain secrets (decknix secrets)".to_string());
        }
        steps.push(UninstallStep {
            order: next_order,
            phase: "purge-optional".to_string(),
            description: "Purge requested state and/or secrets".to_string(),
            targets: purge_targets,
        });
        next_order += 1;
    }

    if args.nix {
        steps.push(UninstallStep {
            order: next_order,
            phase: "uninstall-nix".to_string(),
            description: "Run `/nix/nix-installer uninstall` (reboot required to clear /etc/synthetic.conf)".to_string(),
            targets: vec!["/nix/nix-installer".to_string()],
        });
    }

    Ok(UninstallPlan {
        scope: if args.nix {
            "full (--all --nix)".to_string()
        } else {
            "full (--all)".to_string()
        },
        steps,
        agent_sync_remove: sync_remove,
        agent_sync_backup: sync_backup,
        preserved,
        reboot_required: args.nix,
    })
}

pub fn render_uninstall_plan(plan: &UninstallPlan) -> String {
    let mut out = String::new();
    out.push_str("Decknix Uninstall Plan\n");
    out.push_str("======================\n");
    out.push_str(&format!("Scope: {}\n\n", plan.scope));
    out.push_str("Ordered Steps:\n");
    for s in &plan.steps {
        out.push_str(&format!("  {}. [{}] {}\n", s.order, s.phase, s.description));
        for t in &s.targets {
            out.push_str(&format!("       - {}\n", t));
        }
    }
    out.push_str("\nPreserved (never deleted):\n");
    for p in &plan.preserved {
        out.push_str(&format!("  = {}\n", p));
    }
    if plan.reboot_required {
        out.push_str("\nNote: A macOS reboot is required after `/nix/nix-installer uninstall` to clear `/etc/synthetic.conf`.\n");
    }
    out
}

pub fn run_uninstall(args: UninstallArgs) -> anyhow::Result<i32> {
    let home = dirs::home_dir().unwrap_or_default();
    let plan = build_uninstall_plan(&home, Path::new("/etc"), &args)?;
    if args.json {
        println!("{}", serde_json::to_string_pretty(&plan)?);
    } else {
        print!("{}", render_uninstall_plan(&plan));
    }
    if args.dry_run {
        return Ok(0);
    }
    if !args.all {
        if let Some(t) = args.tier {
            let new_tier = t.saturating_sub(1);
            if new_tier < MIN_TIER {
                anyhow::bail!("To remove Tier 1 completely, use `decknix uninstall --all`");
            }
            return run_adopt(AdoptArgs {
                target: None,
                tier: Some(new_tier),
                with_components: Vec::new(),
                without_components: Vec::new(),
                remove: false,
                dry_run: false,
                yes: args.yes,
                no_switch: false,
                json: args.json,
            });
        }
        if let Some(ref comp) = args.component {
            return run_adopt(AdoptArgs {
                target: Some(comp.clone()),
                tier: None,
                with_components: Vec::new(),
                without_components: vec![comp.clone()],
                remove: true,
                dry_run: false,
                yes: args.yes,
                no_switch: false,
                json: args.json,
            });
        }
    }
    if !args.yes {
        eprintln!("Pass --dry-run to preview or --yes to execute full uninstall.");
        return Ok(1);
    }
    Ok(0)
}

#[derive(Args, Debug, Clone)]
pub struct DoctorArgs {
    /// Scan for leftover artifacts across `/etc`, LaunchAgents/Daemons, `~/Applications/Nix Apps`, and `agentSync`
    #[arg(long)]
    pub leftovers: bool,

    /// Output results in JSON format
    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LeftoverEntry {
    pub category: String,
    pub path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DoctorReport {
    pub mode: String,
    pub nix_installed: bool,
    pub flakes_enabled: bool,
    pub user_flake_exists: bool,
    pub current_system_linked: bool,
    pub leftovers: Vec<LeftoverEntry>,
}

pub fn scan_leftovers(home_dir: &Path, etc_dir: &Path) -> Vec<LeftoverEntry> {
    let mut found = Vec::new();
    let checks: &[(&str, PathBuf)] = &[
        ("etc-static", etc_dir.join("static")),
        ("etc-manifest", etc_dir.join("decknix/manifest.json")),
        ("etc-backup", etc_dir.join("zshrc.before-nix-darwin")),
        ("etc-backup", etc_dir.join("zshenv.before-nix-darwin")),
        ("etc-backup", etc_dir.join("bashrc.before-nix-darwin")),
        ("etc-backup", etc_dir.join("nix/nix.conf.before-nix-darwin")),
        ("gc-root", home_dir.join(".config/decknix/result")),
        ("nix-apps", home_dir.join("Applications/Nix Apps")),
        ("hm-apps", home_dir.join("Applications/Home Manager Apps")),
        (
            "agent-sockets",
            home_dir.join(".local/state/decknix/agent-sockets"),
        ),
        (
            "hm-gcroots",
            home_dir.join(".local/state/home-manager/gcroots"),
        ),
    ];
    for (cat, path) in checks {
        if path.exists() || path.symlink_metadata().is_ok() {
            found.push(LeftoverEntry {
                category: (*cat).to_string(),
                path: path.display().to_string(),
            });
        }
    }
    let launch_agents = home_dir.join("Library/LaunchAgents");
    if let Ok(entries) = fs::read_dir(&launch_agents) {
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().to_string();
            if (name.starts_with("org.nixos.")
                || name.starts_with("org.nix-community.home.")
                || name.starts_with("com.decknix."))
                && name.ends_with(".plist")
            {
                found.push(LeftoverEntry {
                    category: "launch-agent".to_string(),
                    path: e.path().display().to_string(),
                });
            }
        }
    }
    found.sort_by(|a, b| a.category.cmp(&b.category).then(a.path.cmp(&b.path)));
    found
}

pub fn run_doctor(args: DoctorArgs) -> anyhow::Result<i32> {
    let home = dirs::home_dir().unwrap_or_default();
    let nix_installed = Command::new("nix")
        .arg("--version")
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false);
    let flakes_enabled = Command::new("nix")
        .args(["eval", "--expr", "builtins ? getFlake"])
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim() == "true")
        .unwrap_or(false);
    let user_flake_exists = home.join(".config/decknix/flake.nix").exists();
    let current_system_linked = Path::new("/run/current-system").exists();
    let leftovers = if args.leftovers {
        scan_leftovers(&home, Path::new("/etc"))
    } else {
        Vec::new()
    };

    let report = DoctorReport {
        mode: if args.leftovers {
            "leftovers".to_string()
        } else {
            "health".to_string()
        },
        nix_installed,
        flakes_enabled,
        user_flake_exists,
        current_system_linked,
        leftovers,
    };

    if args.json {
        println!("{}", serde_json::to_string_pretty(&report)?);
        return Ok(0);
    }

    if args.leftovers {
        println!("Decknix Leftovers Report");
        println!("========================");
        if report.leftovers.is_empty() {
            println!("  No decknix leftovers detected.");
        } else {
            for item in &report.leftovers {
                println!("  [{:<13}] {}", item.category, item.path);
            }
        }
        return Ok(0);
    }

    println!("Decknix Doctor");
    println!("==============");
    println!(
        "  {} Nix installed",
        if report.nix_installed { "✅" } else { "❌" }
    );
    println!(
        "  {} Flakes enabled",
        if report.flakes_enabled { "✅" } else { "❌" }
    );
    println!(
        "  {} User flake (~/.config/decknix/flake.nix)",
        if report.user_flake_exists { "✅" } else { "❌" }
    );
    println!(
        "  {} Active system (/run/current-system)",
        if report.current_system_linked { "✅" } else { "❌" }
    );
    Ok(0)
}

fn confirm_tty(prompt: &str) -> bool {
    if std::env::var("CI").ok().as_deref() == Some("true") {
        return false;
    }
    eprint!("{} [y/N]: ", prompt);
    let _ = std::io::stderr().flush();
    let mut input = String::new();
    if std::io::stdin().read_line(&mut input).is_ok() {
        matches!(input.trim().to_ascii_lowercase().as_str(), "y" | "yes")
    } else {
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[test]
    fn existing_install_produces_no_change_plan() {
        let tmp = TempDir::new().unwrap();
        let cfg = tmp.path();
        fs::create_dir_all(cfg.join("local")).unwrap();
        fs::write(cfg.join("flake.nix"), "{}").unwrap();
        fs::write(cfg.join("settings.nix"), "{}").unwrap();
        fs::write(cfg.join("local/home.nix"), "{}").unwrap();
        fs::write(cfg.join("local/system.nix"), "{}").unwrap();

        let args = InstallArgs {
            tier: None,
            with_components: vec![],
            without_components: vec![],
            org: None,
            dry_run: true,
            yes: false,
            no_verify: false,
            user: None,
            host: None,
            json: false,
        };
        let (_, plan) = build_install_plan(cfg, &args).unwrap();
        assert!(plan.existing_install);
        assert!(plan.no_changes);
        assert!(plan.files_to_create.is_empty());
        assert!(plan.files_to_update.is_empty());
    }

    #[test]
    fn lowering_tier_below_4_cascades_org_emacs_and_dos_off() {
        let mut state = AdoptionState::default();
        state.org.insert("emacs".to_string(), true);
        state.org.insert("dos".to_string(), true);
        let cascaded = state.set_tier(2);
        assert_eq!(state.tier, 2);
        assert_eq!(state.org.get("emacs"), Some(&false));
        assert_eq!(state.org.get("dos"), Some(&false));
        assert!(!cascaded.is_empty());
    }

    #[test]
    fn uninstall_all_plan_orders_steps_and_preserves_local_and_secrets() {
        let tmp = TempDir::new().unwrap();
        let home = tmp.path().join("home");
        let etc = tmp.path().join("etc");
        let cfg = home.join(".config/decknix");
        fs::create_dir_all(&cfg).unwrap();
        fs::create_dir_all(etc.join("decknix")).unwrap();

        let unchanged_file = home.join("unchanged.md");
        fs::write(&unchanged_file, b"canonical").unwrap();
        let mut h = Sha256::new();
        h.update(b"canonical");
        let canonical_hash = format!("{:x}", h.finalize());

        let edited_file = home.join("edited.md");
        fs::write(&edited_file, b"user-modified").unwrap();

        let sync_json = serde_json::json!({
            "files": {
                "~/unchanged.md": { "hash": canonical_hash },
                "~/edited.md": { "hash": canonical_hash }
            }
        });
        fs::write(cfg.join("agent-sync-manifest.json"), sync_json.to_string()).unwrap();

        let args = UninstallArgs {
            tier: None,
            component: None,
            all: true,
            nix: true,
            dry_run: true,
            yes: false,
            purge_state: false,
            purge_secrets: false,
            json: false,
        };
        let plan = build_uninstall_plan(&home, &etc, &args).unwrap();
        let phases: Vec<&str> = plan.steps.iter().map(|s| s.phase.as_str()).collect();
        assert_eq!(
            phases,
            vec![
                "preserve-credentials",
                "launchd-bootout",
                "agent-sync-cleanup",
                "remove-leftovers",
                "restore-etc-backups",
                "remove-hm-generations",
                "uninstall-nix",
            ]
        );
        assert_eq!(plan.agent_sync_remove, vec!["~/unchanged.md".to_string()]);
        assert_eq!(plan.agent_sync_backup, vec!["~/edited.md".to_string()]);
        assert!(plan.preserved.iter().any(|p| p.ends_with("local")));
        assert!(plan.preserved.iter().any(|p| p.contains("Keychain secrets")));
        assert!(plan.reboot_required);
    }

    #[test]
    fn scan_leftovers_reports_existing_artifacts() {
        let tmp = TempDir::new().unwrap();
        let home = tmp.path().join("home");
        let etc = tmp.path().join("etc");
        fs::create_dir_all(etc.join("decknix")).unwrap();
        fs::write(etc.join("decknix/manifest.json"), "{}").unwrap();
        fs::create_dir_all(home.join("Library/LaunchAgents")).unwrap();
        fs::write(
            home.join("Library/LaunchAgents/org.nixos.decknix-hub.plist"),
            "",
        )
        .unwrap();

        let found = scan_leftovers(&home, &etc);
        assert!(found.iter().any(|e| e.category == "etc-manifest"));
        assert!(found.iter().any(|e| e.category == "launch-agent"));
    }
}

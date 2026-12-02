use clap::{Args, Subcommand};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::fs;
use std::path::Path;
use std::process::Command;

#[derive(Subcommand, Debug, Clone)]
pub enum BrewAction {
    /// Read-only audit of Homebrew leaves and casks (classifies duplicate, migratable, keep)
    Audit(BrewAuditArgs),
}

#[derive(Args, Debug, Clone)]
pub struct BrewAuditArgs {
    /// Output the audit report in JSON format
    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "lowercase")]
pub enum BrewDisposition {
    Duplicate,
    Migratable,
    Keep,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct BrewItemReport {
    pub name: String,
    pub kind: String, // "formula" | "cask"
    pub disposition: BrewDisposition,
    pub nix_equivalent: Option<String>,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct BrewAuditReport {
    pub brew_found: bool,
    pub items: Vec<BrewItemReport>,
    pub suggested_uninstall_cmd: Option<String>,
}

/// Curated mapping of common Homebrew formulae/casks to their decknix option or nixpkgs/nix-casks attr.
const CURATED_FORMULAE: &[(&str, &str, &str)] = &[
    ("git", "git", "programs.git.enable = true (Tier 1 default)"),
    ("gh", "gh", "pkgs.gh (Tier 1 default)"),
    ("jq", "jq", "pkgs.jq (Tier 1 default)"),
    ("yq", "yq", "pkgs.yq-go (Tier 1 default)"),
    ("ripgrep", "rg", "pkgs.ripgrep (Tier 1 default)"),
    ("curl", "curl", "pkgs.curl (Tier 1 default)"),
    ("wget", "wget", "pkgs.wget (Tier 1 default)"),
    ("tree", "tree", "pkgs.tree (Tier 1 default)"),
    ("git-delta", "delta", "programs.delta.enable = true (Tier 1 default)"),
    ("starship", "starship", "programs.starship.enable = true (Tier 1 default)"),
    ("direnv", "direnv", "programs.direnv.enable = true (Tier 1 default)"),
    ("skim", "sk", "pkgs.skim (Tier 1 default)"),
    ("vim", "vim", "decknix.editors.vim.profile = \"standard\""),
    ("emacs", "emacs", "decknix.editors.emacs.flavour = \"deckmacs\""),
    ("ast-grep", "sg", "pkgs.ast-grep"),
    ("fd", "fd", "pkgs.fd"),
    ("bat", "bat", "pkgs.bat"),
    ("fzf", "fzf", "pkgs.fzf"),
    ("htop", "htop", "pkgs.htop"),
    ("tmux", "tmux", "pkgs.tmux"),
    ("neovim", "nvim", "pkgs.neovim"),
    ("go", "go", "pkgs.go (enabled by deckmacs languages.go)"),
    ("rust", "rustc", "pkgs.rustc + pkgs.cargo (enabled by deckmacs languages.rust)"),
    ("node", "node", "pkgs.nodejs"),
    ("python@3.12", "python3", "pkgs.python3"),
    ("python@3.13", "python3", "pkgs.python3"),
    ("openjdk", "java", "pkgs.jdk21"),
    ("openjdk@17", "java", "pkgs.jdk17"),
    ("openjdk@21", "java", "pkgs.jdk21"),
    ("gradle", "gradle", "pkgs.gradle"),
    ("maven", "mvn", "pkgs.maven"),
    ("kubectl", "kubectl", "pkgs.kubectl"),
    ("kubernetes-cli", "kubectl", "pkgs.kubectl"),
    ("helm", "helm", "pkgs.kubernetes-helm"),
    ("k9s", "k9s", "pkgs.k9s"),
    ("terraform", "terraform", "pkgs.terraform"),
    ("opentofu", "tofu", "pkgs.opentofu"),
    ("pandoc", "pandoc", "pkgs.pandoc"),
    ("graphviz", "dot", "pkgs.graphviz"),
    ("plantuml", "plantuml", "pkgs.plantuml"),
    ("d2", "d2", "pkgs.d2"),
    ("mermaid-cli", "mmdc", "pkgs.mermaid-cli"),
];

const CURATED_CASKS: &[(&str, &str, &str)] = &[
    ("aerospace", "AeroSpace.app", "decknix.wm.aerospace.enable = true"),
    ("hammerspoon", "Hammerspoon.app", "decknix.wm.hammerspoon.enable = true"),
    ("omniwm", "OmniWM.app", "decknix.wm.omniwm.enable = true"),
    ("eloston-chromium", "Chromium.app", "decknix.apps.ungoogledChromium.enable = true"),
    ("ungoogled-chromium", "Chromium.app", "decknix.apps.ungoogledChromium.enable = true"),
    ("claude-code", "claude", "decknix.ai.claude.enable = true"),
    ("font-jetbrains-mono-nerd-font", "JetBrainsMono", "decknix.adoption.components.fonts.enable = true"),
    ("firefox", "Firefox.app", "nix-casks.firefox"),
    ("slack", "Slack.app", "nix-casks.slack"),
    ("1password-cli", "op", "pkgs._1password-cli"),
    ("google-cloud-sdk", "gcloud", "pkgs.google-cloud-sdk"),
];

pub fn classify_brew_inventory(
    leaves: &[String],
    casks: &[String],
    active_nix_bins: &BTreeSet<String>,
    active_nix_apps: &BTreeSet<String>,
) -> BrewAuditReport {
    let mut items = Vec::new();
    let mut duplicates = Vec::new();

    for formula in leaves {
        let f = formula.trim();
        if f.is_empty() {
            continue;
        }
        let short = f.rsplit('/').next().unwrap_or(f);
        if let Some((_, bin_name, nix_opt)) = CURATED_FORMULAE
            .iter()
            .find(|(name, _, _)| *name == short || *name == f)
        {
            if active_nix_bins.contains(*bin_name) || active_nix_bins.contains(short) {
                duplicates.push(f.to_string());
                items.push(BrewItemReport {
                    name: f.to_string(),
                    kind: "formula".to_string(),
                    disposition: BrewDisposition::Duplicate,
                    nix_equivalent: Some((*nix_opt).to_string()),
                    reason: format!("Already active in Nix profile (`{}`)", bin_name),
                });
            } else {
                items.push(BrewItemReport {
                    name: f.to_string(),
                    kind: "formula".to_string(),
                    disposition: BrewDisposition::Migratable,
                    nix_equivalent: Some((*nix_opt).to_string()),
                    reason: "Available in decknix / nixpkgs".to_string(),
                });
            }
        } else if active_nix_bins.contains(short) {
            duplicates.push(f.to_string());
            items.push(BrewItemReport {
                name: f.to_string(),
                kind: "formula".to_string(),
                disposition: BrewDisposition::Duplicate,
                nix_equivalent: Some(format!("pkgs.{}", short)),
                reason: format!("Binary `{}` already in Nix profile", short),
            });
        } else {
            items.push(BrewItemReport {
                name: f.to_string(),
                kind: "formula".to_string(),
                disposition: BrewDisposition::Keep,
                nix_equivalent: None,
                reason: "No curated decknix override; safe to keep in Homebrew".to_string(),
            });
        }
    }

    for cask in casks {
        let c = cask.trim();
        if c.is_empty() {
            continue;
        }
        if let Some((_, app_or_bin, nix_opt)) = CURATED_CASKS.iter().find(|(name, _, _)| *name == c)
        {
            if active_nix_apps.contains(*app_or_bin) || active_nix_bins.contains(*app_or_bin) {
                duplicates.push(c.to_string());
                items.push(BrewItemReport {
                    name: c.to_string(),
                    kind: "cask".to_string(),
                    disposition: BrewDisposition::Duplicate,
                    nix_equivalent: Some((*nix_opt).to_string()),
                    reason: format!("Already installed via Nix (`{}`)", app_or_bin),
                });
            } else {
                items.push(BrewItemReport {
                    name: c.to_string(),
                    kind: "cask".to_string(),
                    disposition: BrewDisposition::Migratable,
                    nix_equivalent: Some((*nix_opt).to_string()),
                    reason: "Available via decknix module or nix-casks".to_string(),
                });
            }
        } else {
            items.push(BrewItemReport {
                name: c.to_string(),
                kind: "cask".to_string(),
                disposition: BrewDisposition::Keep,
                nix_equivalent: None,
                reason: "Keep in Homebrew (macOS vendor cask)".to_string(),
            });
        }
    }

    let suggested_uninstall_cmd = if duplicates.is_empty() {
        None
    } else {
        Some(format!("brew uninstall {}", duplicates.join(" ")))
    };

    BrewAuditReport {
        brew_found: true,
        items,
        suggested_uninstall_cmd,
    }
}

fn discover_active_nix_bins_and_apps() -> (BTreeSet<String>, BTreeSet<String>) {
    let mut bins = BTreeSet::new();
    let mut apps = BTreeSet::new();
    let home = dirs::home_dir().unwrap_or_default();
    for bin_dir in [
        home.join(".nix-profile/bin"),
        Path::new("/run/current-system/sw/bin").to_path_buf(),
    ] {
        if let Ok(entries) = fs::read_dir(bin_dir) {
            for e in entries.flatten() {
                bins.insert(e.file_name().to_string_lossy().to_string());
            }
        }
    }
    for app_dir in [
        home.join("Applications/Nix Apps"),
        home.join("Applications/Home Manager Apps"),
    ] {
        if let Ok(entries) = fs::read_dir(app_dir) {
            for e in entries.flatten() {
                apps.insert(e.file_name().to_string_lossy().to_string());
            }
        }
    }
    (bins, apps)
}

pub fn audit_with_brew_bin(
    brew_bin: &Path,
    active_bins: &BTreeSet<String>,
    active_apps: &BTreeSet<String>,
) -> anyhow::Result<BrewAuditReport> {
    if !brew_bin.exists() {
        return Ok(BrewAuditReport {
            brew_found: false,
            items: Vec::new(),
            suggested_uninstall_cmd: None,
        });
    }
    let leaves_out = Command::new(brew_bin).arg("leaves").output()?;
    let casks_out = Command::new(brew_bin).args(["list", "--cask", "-1"]).output()?;

    let leaves: Vec<String> = String::from_utf8_lossy(&leaves_out.stdout)
        .lines()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    let casks: Vec<String> = String::from_utf8_lossy(&casks_out.stdout)
        .lines()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    Ok(classify_brew_inventory(&leaves, &casks, active_bins, active_apps))
}

pub fn render_brew_audit(report: &BrewAuditReport) -> String {
    let mut out = String::new();
    out.push_str("Decknix Homebrew Audit (read-only)\n");
    out.push_str("==================================\n");
    if !report.brew_found {
        out.push_str("  No Homebrew installation detected on PATH; 0 leaves, 0 casks.\n");
        return out;
    }
    if report.items.is_empty() {
        out.push_str("  Homebrew is installed, but 0 leaves and 0 casks were found.\n");
        return out;
    }
    out.push_str(&format!(
        "  {:<24} {:<8} {:<12} {}\n",
        "PACKAGE", "KIND", "STATUS", "NIX EQUIVALENT / NOTE"
    ));
    out.push_str(&format!(
        "  {:<24} {:<8} {:<12} {}\n",
        "------------------------", "--------", "------------", "------------------------------"
    ));
    for item in &report.items {
        let status = match item.disposition {
            BrewDisposition::Duplicate => "duplicate",
            BrewDisposition::Migratable => "migratable",
            BrewDisposition::Keep => "keep",
        };
        let note = item
            .nix_equivalent
            .as_deref()
            .unwrap_or(item.reason.as_str());
        out.push_str(&format!(
            "  {:<24} {:<8} {:<12} {}\n",
            item.name, item.kind, status, note
        ));
    }
    if let Some(ref cmd) = report.suggested_uninstall_cmd {
        out.push_str("\nSuggested cleanup (not run automatically):\n");
        out.push_str(&format!("  $ {}\n", cmd));
    }
    out
}

pub fn run(action: BrewAction) -> anyhow::Result<i32> {
    match action {
        BrewAction::Audit(args) => {
            let brew_bin = std::env::var_os("DECKNIX_BREW_BIN")
                .map(std::path::PathBuf::from)
                .or_else(|| {
                    Command::new("which")
                        .arg("brew")
                        .output()
                        .ok()
                        .filter(|o| o.status.success())
                        .map(|o| {
                            std::path::PathBuf::from(
                                String::from_utf8_lossy(&o.stdout).trim().to_string(),
                            )
                        })
                })
                .unwrap_or_else(|| std::path::PathBuf::from("/opt/homebrew/bin/brew"));
            let (bins, apps) = discover_active_nix_bins_and_apps();
            let report = audit_with_brew_bin(&brew_bin, &bins, &apps)?;
            if args.json {
                println!("{}", serde_json::to_string_pretty(&report)?);
            } else {
                print!("{}", render_brew_audit(&report));
            }
            Ok(0)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use tempfile::TempDir;

    #[test]
    fn fixture_classification_is_stable() {
        let leaves = vec![
            "ripgrep".to_string(),
            "jq".to_string(),
            "opentofu".to_string(),
            "custom-internal-tap/tool".to_string(),
        ];
        let casks = vec![
            "aerospace".to_string(),
            "hammerspoon".to_string(),
            "zoom".to_string(),
        ];
        let active_bins: BTreeSet<String> =
            ["rg", "jq"].into_iter().map(String::from).collect();
        let active_apps: BTreeSet<String> =
            ["AeroSpace.app"].into_iter().map(String::from).collect();

        let report = classify_brew_inventory(&leaves, &casks, &active_bins, &active_apps);
        assert!(report.brew_found);
        assert_eq!(report.items.len(), 7);

        let by_name: std::collections::BTreeMap<&str, &BrewItemReport> =
            report.items.iter().map(|i| (i.name.as_str(), i)).collect();
        assert_eq!(by_name["ripgrep"].disposition, BrewDisposition::Duplicate);
        assert_eq!(by_name["jq"].disposition, BrewDisposition::Duplicate);
        assert_eq!(by_name["opentofu"].disposition, BrewDisposition::Migratable);
        assert_eq!(
            by_name["custom-internal-tap/tool"].disposition,
            BrewDisposition::Keep
        );
        assert_eq!(by_name["aerospace"].disposition, BrewDisposition::Duplicate);
        assert_eq!(
            by_name["hammerspoon"].disposition,
            BrewDisposition::Migratable
        );
        assert_eq!(by_name["zoom"].disposition, BrewDisposition::Keep);
        assert_eq!(
            report.suggested_uninstall_cmd.as_deref(),
            Some("brew uninstall ripgrep jq aerospace")
        );
    }

    #[test]
    fn stubbed_brew_never_runs_mutating_commands() {
        let tmp = TempDir::new().unwrap();
        let log_file = tmp.path().join("brew-calls.log");
        let brew_script = tmp.path().join("brew");
        let script = format!(
            "#!/usr/bin/env bash\necho \"$*\" >> \"{}\"\nif [ \"$1\" = \"leaves\" ]; then\n  echo \"ripgrep\"\n  echo \"htop\"\nelif [ \"$1\" = \"list\" ]; then\n  echo \"aerospace\"\nelse\n  echo \"FORBIDDEN: $*\" >&2\n  exit 99\nfi\n",
            log_file.display()
        );
        fs::write(&brew_script, script).unwrap();
        let mut perms = fs::metadata(&brew_script).unwrap().permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&brew_script, perms).unwrap();

        let bins: BTreeSet<String> = ["rg"].into_iter().map(String::from).collect();
        let apps: BTreeSet<String> = BTreeSet::new();
        let report = audit_with_brew_bin(&brew_script, &bins, &apps).unwrap();
        assert_eq!(report.items.len(), 3);

        let logged = fs::read_to_string(&log_file).unwrap();
        let lines: Vec<&str> = logged.lines().collect();
        assert_eq!(lines, vec!["leaves", "list --cask -1"]);
    }
}

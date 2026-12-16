//! `decknix login`: check status of and perform logins across core and org tools (#171).
//!
//! Reads `~/.config/decknix/logins.json` (generated from `decknix.cli.logins`,
//! where core modules and each org overlay flake register their own entries).

use clap::Args;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

#[derive(Args, Debug, Clone)]
pub struct LoginArgs {
    /// Specific login target(s) to check or authenticate (e.g. `gcloud`, `kargo-au`).
    /// When omitted (and neither --expired nor --all is given), shows status for all targets.
    pub targets: Vec<String>,

    /// Check login status only without running interactive login commands
    #[arg(long, short = 's')]
    pub status: bool,

    /// Run interactive login for all currently expired / signed-out targets
    #[arg(long, short = 'e')]
    pub expired: bool,

    /// Run interactive login for all matching targets
    #[arg(long, short = 'a')]
    pub all: bool,

    /// Filter targets by organisation name (e.g. `core` or `example-org`)
    #[arg(long)]
    pub org: Option<String>,

    /// Output status in JSON format
    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct LoginSpec {
    #[serde(default = "default_org")]
    pub org: String,
    pub description: String,
    pub check: String,
    pub login: String,
}

fn default_org() -> String {
    "core".to_string()
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct LoginStatus {
    pub name: String,
    pub org: String,
    pub description: String,
    pub ok: bool,
    pub login: String,
}

pub fn default_logins_path() -> PathBuf {
    if let Ok(p) = std::env::var("DECKNIX_LOGINS_FILE") {
        return PathBuf::from(p);
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
    Path::new(&home).join(".config/decknix/logins.json")
}

pub fn parse_logins_json(text: &str) -> Result<BTreeMap<String, LoginSpec>, String> {
    serde_json::from_str(text).map_err(|e| format!("failed to parse logins.json: {e}"))
}

pub fn load_logins(path: &Path) -> Result<BTreeMap<String, LoginSpec>, String> {
    if !path.exists() {
        return Ok(BTreeMap::new());
    }
    let text = fs::read_to_string(path)
        .map_err(|e| format!("failed to read {}: {e}", path.display()))?;
    parse_logins_json(&text)
}

pub fn filter_logins(
    all: &BTreeMap<String, LoginSpec>,
    org_filter: Option<&str>,
    targets: &[String],
) -> Result<Vec<(String, LoginSpec)>, String> {
    for t in targets {
        if !all.contains_key(t) {
            let known: Vec<&str> = all.keys().map(|s| s.as_str()).collect();
            return Err(format!(
                "unknown login target '{}'. Known targets: {}",
                t,
                if known.is_empty() {
                    "(none)".to_string()
                } else {
                    known.join(", ")
                }
            ));
        }
    }
    let mut out: Vec<(String, LoginSpec)> = all
        .iter()
        .filter(|(name, spec)| {
            let org_ok = org_filter
                .map(|o| spec.org.eq_ignore_ascii_case(o))
                .unwrap_or(true);
            let target_ok = targets.is_empty() || targets.iter().any(|t| t == *name);
            org_ok && target_ok
        })
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();

    // Sort `core` first, then by org name, then by target name.
    out.sort_by(|(na, sa), (nb, sb)| {
        let oa = if sa.org == "core" { "" } else { sa.org.as_str() };
        let ob = if sb.org == "core" { "" } else { sb.org.as_str() };
        oa.cmp(ob).then_with(|| na.cmp(nb))
    });
    Ok(out)
}

pub fn run_check_cmd(cmd: &str) -> bool {
    let Ok(mut child) = Command::new("/bin/sh")
        .args(["-c", cmd])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return status.success(),
            Ok(None) => {
                if std::time::Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return false;
                }
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
            Err(_) => return false,
        }
    }
}

pub fn check_all(entries: &[(String, LoginSpec)]) -> Vec<LoginStatus> {
    std::thread::scope(|s| {
        let handles: Vec<_> = entries
            .iter()
            .map(|(name, spec)| {
                let name = name.clone();
                let spec = spec.clone();
                s.spawn(move || {
                    let ok = run_check_cmd(&spec.check);
                    LoginStatus {
                        name,
                        org: spec.org,
                        description: spec.description,
                        ok,
                        login: spec.login,
                    }
                })
            })
            .collect();
        handles
            .into_iter()
            .map(|h| h.join().expect("check thread panicked"))
            .collect()
    })
}

pub fn run(args: &LoginArgs) -> i32 {
    let path = default_logins_path();
    let all_logins = match load_logins(&path) {
        Ok(m) => m,
        Err(e) => {
            eprintln!("decknix login: {e}");
            return 1;
        }
    };

    if all_logins.is_empty() {
        if args.json {
            println!("[]");
        } else {
            println!(
                "No logins configured in {} (run `decknix switch` to generate logins.json).",
                path.display()
            );
        }
        return 0;
    }

    let entries = match filter_logins(&all_logins, args.org.as_deref(), &args.targets) {
        Ok(e) => e,
        Err(e) => {
            eprintln!("decknix login: {e}");
            return 1;
        }
    };

    let status_only = args.status || (args.targets.is_empty() && !args.expired && !args.all);
    let statuses = check_all(&entries);

    if status_only {
        if args.json {
            println!(
                "{}",
                serde_json::to_string_pretty(&statuses).unwrap_or_else(|_| "[]".into())
            );
        } else {
            let mut current_org = String::new();
            for st in &statuses {
                if st.org != current_org {
                    if !current_org.is_empty() {
                        println!();
                    }
                    println!("ORG: {}", st.org);
                    current_org = st.org.clone();
                }
                if st.ok {
                    println!("  \x1b[32m✓\x1b[0m {:<14} {}", st.name, st.description);
                } else {
                    println!(
                        "  \x1b[31m✗\x1b[0m {:<14} {}  (run: decknix login {})",
                        st.name, st.description, st.name
                    );
                }
            }
        }
        return if statuses.iter().all(|s| s.ok) { 0 } else { 1 };
    }

    let to_login: Vec<&LoginStatus> = statuses
        .iter()
        .filter(|st| {
            if args.expired {
                !st.ok
            } else {
                args.all || !args.targets.is_empty()
            }
        })
        .collect();

    if to_login.is_empty() {
        println!("All matching logins are already authenticated.");
        return 0;
    }

    let mut failed = 0;
    let mut refresh_hub = false;
    for st in to_login {
        println!(
            "==> Logging in to {} ({}: {})...",
            st.name, st.org, st.description
        );
        let interactive_ok = Command::new("/bin/sh")
            .args(["-c", &st.login])
            .stdin(Stdio::inherit())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit())
            .status()
            .map(|s| s.success())
            .unwrap_or(false);

        let spec = &all_logins[&st.name];
        let verified = interactive_ok && run_check_cmd(&spec.check);
        if verified {
            println!("  \x1b[32m✓\x1b[0m {} authenticated", st.name);
            if matches!(
                st.name.as_str(),
                "kargo" | "gh" | "atlassian" | "gcloud" | "gdrive" | "claude" | "codex" | "pi-codex" | "vertex"
            ) {
                refresh_hub = true;
            }
        } else {
            eprintln!("  \x1b[31m✗\x1b[0m {} login failed or did not verify", st.name);
            failed += 1;
        }
    }

    if refresh_hub {
        let uid = unsafe { libc::getuid() };
        let label = format!("gui/{uid}/org.nixos.decknix-hub");
        let loaded = Command::new("launchctl")
            .args(["print", &label])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if loaded {
            let _ = Command::new("launchctl")
                .args(["kickstart", "-k", &label])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
            println!("  ↻ Triggered fresh decknix-hub poll (org.nixos.decknix-hub)");
        }
    }

    if failed == 0 { 0 } else { 1 }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_json() -> &'static str {
        r#"{
            "gh": {
                "org": "core",
                "description": "GitHub CLI",
                "check": "true",
                "login": "gh auth login"
            },
            "gcloud": {
                "org": "example-org",
                "description": "Google Cloud SDK",
                "check": "false",
                "login": "gcloud auth login"
            }
        }"#
    }

    #[test]
    fn parses_and_sorts_core_before_org() {
        let map = parse_logins_json(sample_json()).unwrap();
        let filtered = filter_logins(&map, None, &[]).unwrap();
        assert_eq!(filtered.len(), 2);
        assert_eq!(filtered[0].0, "gh");
        assert_eq!(filtered[1].0, "gcloud");
    }

    #[test]
    fn filters_by_org_and_rejects_unknown_target() {
        let map = parse_logins_json(sample_json()).unwrap();
        let org_only = filter_logins(&map, Some("example-org"), &[]).unwrap();
        assert_eq!(org_only.len(), 1);
        assert_eq!(org_only[0].0, "gcloud");

        let err = filter_logins(&map, None, &["nonexistent".to_string()]).unwrap_err();
        assert!(err.contains("unknown login target 'nonexistent'"));
    }

    #[test]
    fn check_all_evaluates_shell_commands() {
        let map = parse_logins_json(sample_json()).unwrap();
        let entries = filter_logins(&map, None, &[]).unwrap();
        let statuses = check_all(&entries);
        assert_eq!(statuses.len(), 2);
        assert!(statuses[0].ok);
        assert!(!statuses[1].ok);
    }
}

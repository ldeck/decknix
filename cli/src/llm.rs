//! `decknix llm`: continuous local LLM distillation, secret-scrubbed corpus
//! harvesting, shadow evaluation tracking, and confidence feed generation
//! (`~/.config/decknix/hub/llm-confidence.json`).
//!
//! See `docs/specs/decknix-local-llm/spec.md`.

use clap::{Args, Subcommand};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const DEFAULT_BASE_MODEL: &str = "mlx-community/Qwen3-8B-4bit";
pub const DEFAULT_ENDPOINT: &str = "http://127.0.0.1:11480";
pub const DEFAULT_PORT: u16 = 11480;
pub const DEFAULT_CONFIDENCE_THRESHOLD: f64 = 95.0;
pub const DEFAULT_MIN_SAMPLES: usize = 30;
pub const ROLLING_WINDOW_SAMPLES: usize = 50;

#[derive(Subcommand, Debug, Clone)]
pub enum LlmAction {
    /// Harvest secret-scrubbed training pairs from PR reviews, dispatch receipts, and transcripts
    Harvest(HarvestArgs),
    /// Train a local MLX LoRA adapter on Apple Silicon from harvested datasets
    Train(TrainArgs),
    /// Serve the base model (and active LoRA adapter if trained) via OpenAI-compatible mlx_lm.server
    Serve(ServeArgs),
    /// Run a shadow evaluation batch against the live local server over valid.jsonl
    ShadowEval(ShadowEvalArgs),
    /// Show local LLM server health, corpus counts, and per-task shadow confidence
    Status(StatusArgs),
    /// Record a shadow evaluation or local offload result and refresh llm-confidence.json
    EvalRecord(EvalRecordArgs),
}

#[derive(Args, Debug, Clone)]
pub struct TrainArgs {
    /// Hugging Face MLX base model to fine-tune
    #[arg(long, default_value = DEFAULT_BASE_MODEL)]
    pub model: String,

    /// Number of LoRA training iterations
    #[arg(long, default_value_t = 400)]
    pub iters: u32,

    /// Training batch size
    #[arg(long, default_value_t = 2)]
    pub batch_size: u32,

    /// Number of transformer layers to apply LoRA adapters to
    #[arg(long, default_value_t = 8)]
    pub num_layers: u32,

    /// Skip running `harvest` before training
    #[arg(long)]
    pub no_harvest: bool,

    /// Print the training command without executing it
    #[arg(long)]
    pub dry_run: bool,
}

#[derive(Args, Debug, Clone)]
pub struct ServeArgs {
    /// Hugging Face MLX base model to serve
    #[arg(long, default_value = DEFAULT_BASE_MODEL)]
    pub model: String,

    /// Bind host (default: 127.0.0.1)
    #[arg(long, default_value = "127.0.0.1")]
    pub host: String,

    /// Bind port (default: 11480)
    #[arg(long, default_value_t = DEFAULT_PORT)]
    pub port: u16,

    /// Print the server command without executing it
    #[arg(long)]
    pub dry_run: bool,
}

#[derive(Args, Debug, Clone)]
pub struct ShadowEvalArgs {
    /// Maximum number of validation examples to evaluate
    #[arg(long, default_value_t = 20)]
    pub limit: usize,

    /// Filter to a single task (e.g. turn-classifier)
    #[arg(long)]
    pub task: Option<String>,

    /// Output JSON summary
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct HarvestArgs {
    /// Only scan transcripts modified within the last N days (default: 30)
    #[arg(long, default_value_t = 30)]
    pub since_days: u64,

    /// Maximum number of recent transcript files per provider to scan
    #[arg(long, default_value_t = 80)]
    pub max_transcripts: usize,

    /// Output JSON summary
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct StatusArgs {
    /// Output JSON summary
    #[arg(long)]
    pub json: bool,
}

#[derive(Args, Debug, Clone)]
pub struct EvalRecordArgs {
    /// Task name (e.g. turn-classifier, pr-review, shepherd-triage, shipper-gate)
    #[arg(long)]
    pub task: String,

    /// Whether the local LLM decision agreed with the frontier teacher / human
    #[arg(long)]
    pub agree: bool,

    /// Estimated cloud tokens saved / offloaded on this evaluation
    #[arg(long, default_value_t = 0)]
    pub tokens: u64,

    /// Frontier teacher model compared against (e.g. claude-opus-5-5, gemini-4-neon)
    #[arg(long, default_value = "frontier")]
    pub teacher: String,

    /// Active local adapter version (e.g. decknix-llm-v20261204)
    #[arg(long)]
    pub adapter: Option<String>,

    /// Output JSON summary
    #[arg(long)]
    pub json: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChatMessage {
    pub role: String,
    pub content: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrainingExample {
    pub task: String,
    pub source: String,
    pub teacher: String,
    pub weight: f64,
    pub messages: Vec<ChatMessage>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EvalRecord {
    pub ts: i64,
    pub task: String,
    pub teacher: String,
    pub adapter: String,
    pub agree: bool,
    pub tokens_saved: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct CorpusStats {
    pub total_examples: usize,
    pub train_examples: usize,
    pub valid_examples: usize,
    pub by_source: BTreeMap<String, usize>,
    pub by_teacher: BTreeMap<String, usize>,
    pub secrets_redacted: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TaskConfidence {
    pub name: String,
    pub mode: String,
    pub samples: usize,
    pub agreements: usize,
    pub confidence_pct: Option<f64>,
    pub threshold_pct: f64,
    pub min_samples: usize,
    pub examples: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LlmConfidenceFeed {
    pub version: u32,
    pub updated: String,
    pub base_model: String,
    pub adapter: String,
    pub endpoint: String,
    pub server_online: bool,
    pub corpus: CorpusStats,
    pub tokens_offloaded_24h: u64,
    pub tokens_offloaded_7d: u64,
    pub tasks: Vec<TaskConfidence>,
}

// ── Secret Scrubbing ───────────────────────────────────────────────────

fn secret_patterns() -> &'static Vec<(&'static str, Regex)> {
    static PATTERNS: OnceLock<Vec<(&'static str, Regex)>> = OnceLock::new();
    PATTERNS.get_or_init(|| {
        vec![
            ("GITHUB_TOKEN", Regex::new(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]{20,}\b").unwrap()),
            ("GITHUB_PAT", Regex::new(r"\bgithub_pat_[A-Za-z0-9_]{20,}\b").unwrap()),
            ("SLACK_TOKEN", Regex::new(r"\bxox[pboa]-[A-Za-z0-9-]{10,}\b").unwrap()),
            ("ANTHROPIC_KEY", Regex::new(r"\bsk-ant-[A-Za-z0-9_-]{16,}\b").unwrap()),
            ("OPENAI_KEY", Regex::new(r"\bsk-(?:proj-)?[A-Za-z0-9_-]{24,}\b").unwrap()),
            ("GOOGLE_API_KEY", Regex::new(r"\bAIza[0-9A-Za-z_-]{30,}\b").unwrap()),
            ("ATLASSIAN_TOKEN", Regex::new(r"\bATATT[0-9A-Za-z_=-]{20,}\b").unwrap()),
            ("BEARER_TOKEN", Regex::new(r"(?i)Bearer\s+[A-Za-z0-9._~+/=-]{20,}").unwrap()),
            (
                "PRIVATE_KEY",
                Regex::new(r"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----")
                    .unwrap(),
            ),
        ]
    })
}

/// Scrub credential/token patterns from `input`. Returns `(scrubbed, redaction_count)`.
pub fn scrub_secrets(input: &str) -> (String, usize) {
    let mut out = input.to_string();
    let mut count = 0usize;
    for (label, re) in secret_patterns() {
        let hits = re.find_iter(&out).count();
        if hits > 0 {
            count += hits;
            out = re.replace_all(&out, format!("[REDACTED:{label}]")).into_owned();
        }
    }
    (out, count)
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        let mut t: String = s.chars().take(max_chars).collect();
        t.push_str("...");
        t
    }
}

// ── Harvesting (Pure over directory roots) ─────────────────────────────

fn walk_files_matching(dir: &Path, suffix: &str, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let p = entry.path();
        if p.is_dir() {
            walk_files_matching(&p, suffix, out);
        } else if p
            .file_name()
            .and_then(|n| n.to_str())
            .map(|n| n.ends_with(suffix))
            .unwrap_or(false)
        {
            out.push(p);
        }
    }
}

/// Harvest structured PR review examples (`ctx.json` + `plan.json`).
pub fn harvest_pr_reviews(reviews_dir: &Path) -> (Vec<TrainingExample>, usize) {
    let mut plan_files = Vec::new();
    walk_files_matching(reviews_dir, "plan.json", &mut plan_files);
    plan_files.sort();

    let mut examples = Vec::new();
    let mut redacted = 0usize;

    for plan_path in plan_files {
        let Some(parent) = plan_path.parent() else {
            continue;
        };
        let ctx_path = parent.join("ctx.json");
        let Ok(plan_raw) = fs::read_to_string(&plan_path) else {
            continue;
        };
        let Ok(plan_val) = serde_json::from_str::<Value>(&plan_raw) else {
            continue;
        };
        let ctx_val: Value = fs::read_to_string(&ctx_path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or(Value::Null);

        let verdict = plan_val.get("verdict").and_then(Value::as_str).unwrap_or("");
        if verdict.is_empty() {
            continue;
        }
        let fast_path = ctx_val
            .get("fast_path")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let task = if fast_path { "bot-pr-review" } else { "pr-review" };

        let pr_summary = json!({
            "pr": ctx_val.get("pr").unwrap_or(&Value::Null),
            "summary": ctx_val.get("summary").unwrap_or(&Value::Null),
            "ci": ctx_val.get("ci").unwrap_or(&Value::Null),
            "files": ctx_val.get("files").unwrap_or(&Value::Null),
            "bot_threads": ctx_val.get("bot_threads").unwrap_or(&Value::Null),
            "fast_path": fast_path,
        });
        let user_raw = truncate_chars(&pr_summary.to_string(), 6000);
        let asst_raw = truncate_chars(&plan_val.to_string(), 3000);
        let (user_clean, r1) = scrub_secrets(&user_raw);
        let (asst_clean, r2) = scrub_secrets(&asst_raw);
        redacted += r1 + r2;

        examples.push(TrainingExample {
            task: task.to_string(),
            source: "pr_reviews".to_string(),
            teacher: "claude-opus-5-5".to_string(),
            weight: 1.5,
            messages: vec![
                ChatMessage {
                    role: "system".to_string(),
                    content: "You are a code review planner. Given PR context JSON, emit a review plan JSON with verdict, body, inline_comments, and bot_reactions.".to_string(),
                },
                ChatMessage {
                    role: "user".to_string(),
                    content: user_clean,
                },
                ChatMessage {
                    role: "assistant".to_string(),
                    content: asst_clean,
                },
            ],
        });
    }

    (examples, redacted)
}

/// Classify a closing agent tail into structured turn-signal JSON for distillation.
pub fn classify_turn_tail(tail: &str) -> Value {
    let lower = tail.to_ascii_lowercase();
    let has_choose = tail.contains("CHOOSE ONE")
        || lower.contains("reply with the number")
        || lower.contains("ready to submit?");
    let has_question = tail.trim_end().ends_with('?')
        || lower.contains("do you want")
        || lower.contains("would you like")
        || lower.contains("shall we");
    let has_error = lower.contains("econnrefused")
        || lower.contains("enotfound")
        || lower.contains("api error:")
        || lower.contains("permission denied");
    let state = if has_error {
        "netfail"
    } else if has_choose || has_question {
        "asking"
    } else {
        "done"
    };
    json!({
        "state": state,
        "has_decision_block": has_choose,
        "needs_human": has_choose || has_question || has_error,
    })
}

/// Harvest turn-classification examples from coordinator <-> lane dispatch receipts.
pub fn harvest_dispatch_receipts(receipts_dir: &Path) -> (Vec<TrainingExample>, usize) {
    let mut files = Vec::new();
    walk_files_matching(receipts_dir, ".answered.json", &mut files);
    files.sort();

    let mut examples = Vec::new();
    let mut redacted = 0usize;

    for path in files {
        let Ok(raw) = fs::read_to_string(&path) else {
            continue;
        };
        let Ok(val) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        let tail = val.get("tail").and_then(Value::as_str).unwrap_or("").trim();
        if tail.len() < 24 {
            continue;
        }
        let label = classify_turn_tail(tail);
        let (clean_tail, r) = scrub_secrets(&truncate_chars(tail, 2000));
        redacted += r;

        examples.push(TrainingExample {
            task: "turn-classifier".to_string(),
            source: "dispatch_receipts".to_string(),
            teacher: "claude-sonnet-5-5".to_string(),
            weight: 1.0,
            messages: vec![
                ChatMessage {
                    role: "system".to_string(),
                    content: "Classify the closing agent turn into compact JSON with fields state (asking|done|netfail), has_decision_block (bool), and needs_human (bool).".to_string(),
                },
                ChatMessage {
                    role: "user".to_string(),
                    content: clean_tail,
                },
                ChatMessage {
                    role: "assistant".to_string(),
                    content: label.to_string(),
                },
            ],
        });
    }

    (examples, redacted)
}

fn teacher_weight(model: &str) -> f64 {
    let m = model.to_ascii_lowercase();
    if m.contains("opus-5-5") || m.contains("gemini-4-neon") || m.contains("gemini-4-carbon") {
        1.5
    } else if m.contains("sonnet-5-5")
        || m.contains("gpt-6")
        || m.contains("gpt-5.6")
        || m.contains("gemini-4-hydrogen")
    {
        1.2
    } else {
        0.9
    }
}

fn extract_text_content(content: &Value) -> String {
    match content {
        Value::String(s) => s.clone(),
        Value::Array(arr) => {
            let mut parts = Vec::new();
            for item in arr {
                if item.get("type").and_then(Value::as_str) == Some("text") {
                    if let Some(t) = item.get("text").and_then(Value::as_str) {
                        parts.push(t);
                    }
                }
            }
            parts.join("\n")
        }
        _ => String::new(),
    }
}

fn read_transcript_file(path: &Path) -> Option<String> {
    if path.extension().and_then(|e| e.to_str()) == Some("zst") {
        let f = fs::File::open(path).ok()?;
        let mut decoder = zstd::stream::read::Decoder::new(f).ok()?;
        let mut out = String::new();
        std::io::Read::read_to_string(&mut decoder, &mut out).ok()?;
        Some(out)
    } else {
        fs::read_to_string(path).ok()
    }
}

fn collect_transcript_files(dir: &Path, cutoff: SystemTime, is_pi: bool, out: &mut Vec<(SystemTime, PathBuf, bool)>) {
    if !dir.exists() {
        return;
    }
    let mut found = Vec::new();
    walk_files_matching(dir, ".jsonl", &mut found);
    walk_files_matching(dir, ".jsonl.zst", &mut found);
    for p in found {
        if let Ok(mt) = fs::metadata(&p).and_then(|m| m.modified()) {
            if mt >= cutoff {
                out.push((mt, p, is_pi));
            }
        }
    }
}

/// Harvest recent user->assistant decision pairs from Claude & Pi JSONL/ZST transcripts
/// (both live session directories and `decknix session gc` archives).
pub fn harvest_transcripts(
    claude_dir: &Path,
    pi_dir: &Path,
    since_days: u64,
    max_files: usize,
) -> (Vec<TrainingExample>, usize) {
    let archive_root = dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join(".local/state/decknix/session-archive");
    harvest_transcripts_with_archive(
        claude_dir,
        pi_dir,
        Some(&archive_root),
        since_days,
        max_files,
    )
}

pub fn harvest_transcripts_with_archive(
    claude_dir: &Path,
    pi_dir: &Path,
    archive_root: Option<&Path>,
    since_days: u64,
    max_files: usize,
) -> (Vec<TrainingExample>, usize) {
    let cutoff = SystemTime::now()
        .checked_sub(Duration::from_secs(since_days * 86400))
        .unwrap_or(UNIX_EPOCH);
    let archive_cutoff = SystemTime::now()
        .checked_sub(Duration::from_secs(since_days.max(90) * 86400))
        .unwrap_or(UNIX_EPOCH);

    let mut claude_files: Vec<(SystemTime, PathBuf, bool)> = Vec::new();
    let mut pi_files: Vec<(SystemTime, PathBuf, bool)> = Vec::new();
    collect_transcript_files(claude_dir, cutoff, false, &mut claude_files);
    collect_transcript_files(pi_dir, cutoff, true, &mut pi_files);
    if let Some(arch) = archive_root {
        collect_transcript_files(&arch.join("pi"), archive_cutoff, true, &mut pi_files);
        collect_transcript_files(&arch.join("claude"), cutoff, false, &mut claude_files);
    }
    claude_files.sort_by(|a, b| b.0.cmp(&a.0));
    claude_files.truncate(max_files);
    pi_files.sort_by(|a, b| b.0.cmp(&a.0));
    pi_files.truncate(max_files);
    let mut jsonl_files = Vec::with_capacity(claude_files.len() + pi_files.len());
    jsonl_files.append(&mut claude_files);
    jsonl_files.append(&mut pi_files);

    let mut examples = Vec::new();
    let mut redacted = 0usize;

    for (_, path, is_pi) in jsonl_files {
        let Some(raw) = read_transcript_file(&path) else {
            continue;
        };
        let mut last_user: Option<String> = None;
        let mut per_model: BTreeMap<String, Vec<TrainingExample>> = BTreeMap::new();

        for line in raw.lines() {
            let Ok(obj) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            let msg = if is_pi {
                if obj.get("type").and_then(Value::as_str) != Some("message") {
                    continue;
                }
                obj.get("message")
            } else {
                let t = obj.get("type").and_then(Value::as_str).unwrap_or("");
                if t != "user" && t != "assistant" {
                    continue;
                }
                obj.get("message")
            };
            let Some(msg) = msg else { continue };
            let role = msg.get("role").and_then(Value::as_str).unwrap_or("");
            let text = extract_text_content(msg.get("content").unwrap_or(&Value::Null))
                .trim()
                .to_string();
            if text.len() < 24 {
                continue;
            }
            if role == "user" {
                last_user = Some(truncate_chars(&text, 2000));
            } else if role == "assistant" {
                let Some(u) = last_user.take() else { continue };
                let model = msg
                    .get("model")
                    .and_then(Value::as_str)
                    .unwrap_or("unknown");
                if model == "<synthetic>" {
                    continue;
                }
                let lower_u = u.to_ascii_lowercase();
                let task = if lower_u.contains("copilot")
                    || lower_u.contains("augment")
                    || lower_u.contains("thread")
                    || lower_u.contains("review comment")
                {
                    "shepherd-triage"
                } else if lower_u.contains("kargo")
                    || lower_u.contains("merge")
                    || lower_u.contains("ship")
                {
                    "shipper-gate"
                } else {
                    "turn-classifier"
                };
                let (clean_u, r1) = scrub_secrets(&u);
                let (clean_a, r2) = scrub_secrets(&truncate_chars(&text, 2500));
                redacted += r1 + r2;

                let ex = TrainingExample {
                    task: task.to_string(),
                    source: if is_pi {
                        "pi_transcripts".to_string()
                    } else {
                        "claude_transcripts".to_string()
                    },
                    teacher: model.to_string(),
                    weight: teacher_weight(model),
                    messages: vec![
                        ChatMessage {
                            role: "system".to_string(),
                            content: format!("Task: {task}. Respond concisely following workspace operational standards."),
                        },
                        ChatMessage {
                            role: "user".to_string(),
                            content: clean_u,
                        },
                        ChatMessage {
                            role: "assistant".to_string(),
                            content: clean_a,
                        },
                    ],
                };
                per_model.entry(model.to_string()).or_default().push(ex);
            }
        }

        // Take up to the 12 most recent turns per distinct model in the file
        // (capped at 32 per file) so long-lived sessions don't starve newer
        // models such as gemini-4-neon or gpt-6-sol behind older head turns.
        let mut added_for_file = 0usize;
        for (_model, mut list) in per_model {
            let take = list.len().min(12);
            let start = list.len() - take;
            for ex in list.drain(start..) {
                if added_for_file >= 32 {
                    break;
                }
                examples.push(ex);
                added_for_file += 1;
            }
        }
    }

    (examples, redacted)
}

// ── Evaluation & Confidence Aggregation (Pure) ─────────────────────────

pub fn load_evals(evals_path: &Path) -> Vec<EvalRecord> {
    let Ok(raw) = fs::read_to_string(evals_path) else {
        return Vec::new();
    };
    raw.lines()
        .filter_map(|line| serde_json::from_str::<EvalRecord>(line).ok())
        .collect()
}

pub fn append_eval(evals_path: &Path, rec: &EvalRecord) -> anyhow::Result<()> {
    if let Some(p) = evals_path.parent() {
        fs::create_dir_all(p)?;
    }
    let mut f = OpenOptions::new()
        .create(true)
        .append(true)
        .open(evals_path)?;
    writeln!(f, "{}", serde_json::to_string(rec)?)?;
    Ok(())
}

pub fn compute_confidence_feed(
    corpus: CorpusStats,
    task_example_counts: &BTreeMap<String, usize>,
    evals: &[EvalRecord],
    endpoint: &str,
    server_online: bool,
    now_epoch: i64,
) -> LlmConfidenceFeed {
    let day_ago = now_epoch - 86_400;
    let week_ago = now_epoch - 7 * 86_400;
    let mut tok24 = 0u64;
    let mut tok7 = 0u64;
    let mut evals_by_task: BTreeMap<String, Vec<&EvalRecord>> = BTreeMap::new();
    let mut latest_adapter: Option<String> = None;

    for e in evals {
        if e.ts >= day_ago {
            tok24 = tok24.saturating_add(e.tokens_saved);
        }
        if e.ts >= week_ago {
            tok7 = tok7.saturating_add(e.tokens_saved);
        }
        if !e.adapter.is_empty() {
            latest_adapter = Some(e.adapter.clone());
        }
        evals_by_task.entry(e.task.clone()).or_default().push(e);
    }

    let mut all_tasks: BTreeMap<String, usize> = BTreeMap::new();
    for canonical in ["turn-classifier", "bot-pr-review", "pr-review", "shepherd-triage", "shipper-gate"] {
        all_tasks.insert(canonical.to_string(), 0);
    }
    for (k, v) in task_example_counts {
        *all_tasks.entry(k.clone()).or_insert(0) += *v;
    }
    for k in evals_by_task.keys() {
        all_tasks.entry(k.clone()).or_insert(0);
    }

    let mut tasks = Vec::new();
    for (name, examples) in all_tasks {
        let list = evals_by_task.get(&name).map(|v| v.as_slice()).unwrap_or(&[]);
        let window_start = list.len().saturating_sub(ROLLING_WINDOW_SAMPLES);
        let window = &list[window_start..];
        let samples = window.len();
        let agreements = window.iter().filter(|e| e.agree).count();
        let confidence_pct = if samples > 0 {
            Some(((agreements as f64) * 1000.0 / (samples as f64)).round() / 10.0)
        } else {
            None
        };
        let mode = match confidence_pct {
            Some(pct) if samples >= DEFAULT_MIN_SAMPLES && pct >= DEFAULT_CONFIDENCE_THRESHOLD => {
                "ready".to_string()
            }
            _ => "shadow".to_string(),
        };
        tasks.push(TaskConfidence {
            name,
            mode,
            samples,
            agreements,
            confidence_pct,
            threshold_pct: DEFAULT_CONFIDENCE_THRESHOLD,
            min_samples: DEFAULT_MIN_SAMPLES,
            examples,
        });
    }

    let dt = chrono::DateTime::<chrono::Utc>::from_timestamp(now_epoch, 0)
        .unwrap_or_else(chrono::Utc::now);

    LlmConfidenceFeed {
        version: 1,
        updated: dt.to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
        base_model: DEFAULT_BASE_MODEL.to_string(),
        adapter: latest_adapter.unwrap_or_else(|| "none (base)".to_string()),
        endpoint: endpoint.to_string(),
        server_online,
        corpus,
        tokens_offloaded_24h: tok24,
        tokens_offloaded_7d: tok7,
        tasks,
    }
}

pub fn write_datasets(
    datasets_dir: &Path,
    examples: &[TrainingExample],
) -> anyhow::Result<(usize, usize)> {
    fs::create_dir_all(datasets_dir)?;
    let train_path = datasets_dir.join("train.jsonl");
    let valid_path = datasets_dir.join("valid.jsonl");
    let train_tmp = datasets_dir.join("train.jsonl.tmp");
    let valid_tmp = datasets_dir.join("valid.jsonl.tmp");

    let mut train_out = String::new();
    let mut valid_out = String::new();
    let mut train_n = 0usize;
    let mut valid_n = 0usize;

    for (idx, ex) in examples.iter().enumerate() {
        let line = serde_json::to_string(ex)?;
        // Deterministic 10% validation split (every 10th example)
        if idx % 10 == 9 {
            valid_out.push_str(&line);
            valid_out.push('\n');
            valid_n += 1;
        } else {
            train_out.push_str(&line);
            train_out.push('\n');
            train_n += 1;
        }
    }

    fs::write(&train_tmp, train_out)?;
    fs::write(&valid_tmp, valid_out)?;
    fs::rename(&train_tmp, &train_path)?;
    fs::rename(&valid_tmp, &valid_path)?;
    Ok((train_n, valid_n))
}

pub fn write_confidence_feed(hub_dir: &Path, feed: &LlmConfidenceFeed) -> anyhow::Result<PathBuf> {
    fs::create_dir_all(hub_dir)?;
    let path = hub_dir.join("llm-confidence.json");
    let tmp = hub_dir.join("llm-confidence.json.tmp");
    fs::write(&tmp, serde_json::to_string_pretty(feed)?)?;
    fs::rename(&tmp, &path)?;
    Ok(path)
}

fn check_local_server(endpoint: &str) -> bool {
    let host_port = endpoint
        .trim_start_matches("http://")
        .trim_start_matches("https://")
        .split('/')
        .next()
        .unwrap_or("127.0.0.1:11480");
    let Ok(addr) = host_port.parse::<SocketAddr>() else {
        return false;
    };
    TcpStream::connect_timeout(&addr, Duration::from_millis(150)).is_ok()
}

fn now_epoch() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn default_paths() -> (PathBuf, PathBuf, PathBuf, PathBuf, PathBuf) {
    let home = dirs::home_dir().unwrap_or_default();
    let hub_dir = home.join(".config/decknix/hub");
    let state_root = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".local/state"))
        .join("decknix");
    let llm_dir = state_root.join("llm");
    let claude_dir = home.join(".claude/projects");
    let pi_dir = home.join(".pi/agent/sessions");
    (hub_dir, state_root, llm_dir, claude_dir, pi_dir)
}

fn print_status(feed: &LlmConfidenceFeed) {
    println!(
        "decknix-llm  {}  [{}]",
        feed.base_model,
        if feed.server_online { "ONLINE" } else { "offline" }
    );
    println!("  endpoint:  {}", feed.endpoint);
    println!("  adapter:   {}", feed.adapter);
    println!(
        "  corpus:    {} total ({} train / {} valid, {} secrets redacted)",
        feed.corpus.total_examples,
        feed.corpus.train_examples,
        feed.corpus.valid_examples,
        feed.corpus.secrets_redacted
    );
    if !feed.corpus.by_teacher.is_empty() {
        let teachers: Vec<String> = feed
            .corpus
            .by_teacher
            .iter()
            .map(|(k, v)| format!("{k}:{v}"))
            .collect();
        println!("  teachers:  {}", teachers.join("  "));
    }
    println!(
        "  offloaded: 24h {} tok  |  7d {} tok",
        feed.tokens_offloaded_24h, feed.tokens_offloaded_7d
    );
    println!("  tasks:");
    for t in &feed.tasks {
        let conf = match t.confidence_pct {
            Some(p) => format!("{p:.1}% ({}/{})", t.agreements, t.samples),
            None => format!("0/{} shadow", t.min_samples),
        };
        println!(
            "    {:<16} {:<8} {:>5} ex   {}",
            t.name, t.mode, t.examples, conf
        );
    }
}

fn llm_venv_dir() -> PathBuf {
    let home = dirs::home_dir().unwrap_or_default();
    home.join(".local/share/decknix/llm-venv")
}

/// Resolve the active adapter name from `<llm_dir>/adapters/current` symlink, if trained.
pub fn active_adapter_name(llm_dir: &Path) -> Option<String> {
    let cur = llm_dir.join("adapters/current");
    if !cur.join("adapters.safetensors").exists() && !cur.exists() {
        return None;
    }
    let resolved = fs::read_link(&cur).unwrap_or(cur);
    resolved
        .file_name()
        .and_then(|n| n.to_str())
        .map(String::from)
}

/// Build arguments for `mlx_lm.lora` training. Pure.
pub fn build_train_args(
    model: &str,
    datasets_dir: &Path,
    adapter_out: &Path,
    iters: u32,
    batch_size: u32,
    num_layers: u32,
) -> Vec<String> {
    vec![
        "-m".to_string(),
        "mlx_lm".to_string(),
        "lora".to_string(),
        "--model".to_string(),
        model.to_string(),
        "--train".to_string(),
        "--data".to_string(),
        datasets_dir.to_string_lossy().into_owned(),
        "--adapter-path".to_string(),
        adapter_out.to_string_lossy().into_owned(),
        "--iters".to_string(),
        iters.to_string(),
        "--batch-size".to_string(),
        batch_size.to_string(),
        "--num-layers".to_string(),
        num_layers.to_string(),
        "--grad-checkpoint".to_string(),
    ]
}

/// Build arguments for `mlx_lm server`. Pure.
pub fn build_serve_args(
    model: &str,
    host: &str,
    port: u16,
    adapter_dir: Option<&Path>,
) -> Vec<String> {
    let mut args = vec![
        "-m".to_string(),
        "mlx_lm".to_string(),
        "server".to_string(),
        "--model".to_string(),
        model.to_string(),
        "--host".to_string(),
        host.to_string(),
        "--port".to_string(),
        port.to_string(),
    ];
    if let Some(ad) = adapter_dir {
        if ad.join("adapters.safetensors").exists() {
            args.push("--adapter-path".to_string());
            args.push(ad.to_string_lossy().into_owned());
        }
    }
    args
}

fn ensure_mlx_venv(venv_dir: &Path) -> anyhow::Result<PathBuf> {
    let py = venv_dir.join("bin/python");
    let check_ok = py.exists()
        && std::process::Command::new(&py)
            .args(["-c", "import mlx_lm"])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
    if check_ok {
        return Ok(py);
    }
    if let Some(parent) = venv_dir.parent() {
        fs::create_dir_all(parent)?;
    }
    eprintln!(
        "decknix llm: bootstrapping isolated mlx-lm environment at {}...",
        venv_dir.display()
    );
    let mk = std::process::Command::new("uv")
        .args(["venv", &venv_dir.to_string_lossy()])
        .status()?;
    if !mk.success() {
        anyhow::bail!("uv venv failed creating {}", venv_dir.display());
    }
    let inst = std::process::Command::new("uv")
        .args([
            "pip",
            "install",
            "--python",
            &py.to_string_lossy(),
            "mlx-lm",
        ])
        .status()?;
    if !inst.success() {
        anyhow::bail!("uv pip install mlx-lm failed");
    }
    Ok(py)
}

fn update_current_adapter_symlink(adapters_dir: &Path, version_name: &str) -> anyhow::Result<()> {
    let link_path = adapters_dir.join("current");
    let tmp_link = adapters_dir.join("current.tmp");
    let _ = fs::remove_file(&tmp_link);
    #[cfg(unix)]
    std::os::unix::fs::symlink(version_name, &tmp_link)?;
    fs::rename(&tmp_link, &link_path)?;
    Ok(())
}

fn restart_local_llm_agent_if_loaded() {
    let uid = unsafe { libc::getuid() };
    let label = format!("gui/{uid}/org.nixos.decknix-local-llm");
    let loaded = std::process::Command::new("launchctl")
        .args(["print", &label])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    if loaded {
        let _ = std::process::Command::new("launchctl")
            .args(["kickstart", "-k", &label])
            .status();
    }
}

/// Select up to `limit` validation examples round-robin across every task
/// so a single `shadow-eval --limit N` pass scores all tasks evenly rather
/// than starving smaller buckets behind `turn-classifier` or `pr-review`.
pub fn select_balanced_eval_examples(
    raw_jsonl: &str,
    task_filter: Option<&str>,
    limit: usize,
) -> Vec<TrainingExample> {
    let mut by_task: BTreeMap<String, std::collections::VecDeque<TrainingExample>> = BTreeMap::new();
    for line in raw_jsonl.lines() {
        let Ok(ex) = serde_json::from_str::<TrainingExample>(line) else {
            continue;
        };
        if ex.messages.len() < 3 {
            continue;
        }
        if let Some(tf) = task_filter {
            if ex.task != tf {
                continue;
            }
        }
        by_task.entry(ex.task.clone()).or_default().push_back(ex);
    }
    let mut out = Vec::with_capacity(limit);
    while out.len() < limit {
        let mut progressed = false;
        for q in by_task.values_mut() {
            if out.len() >= limit {
                break;
            }
            if let Some(ex) = q.pop_front() {
                out.push(ex);
                progressed = true;
            }
        }
        if !progressed {
            break;
        }
    }
    out
}

pub fn run(action: LlmAction) -> anyhow::Result<i32> {
    let (hub_dir, state_root, llm_dir, claude_dir, pi_dir) = default_paths();
    let endpoint = std::env::var("LLAMA_BASE_URL").unwrap_or_else(|_| DEFAULT_ENDPOINT.to_string());
    let server_online = check_local_server(&endpoint);
    let evals_path = llm_dir.join("evals.jsonl");
    let now = now_epoch();

    match action {
        LlmAction::Harvest(args) => {
            let (mut rev_ex, r1) = harvest_pr_reviews(&state_root.join("reviews"));
            let (mut rec_ex, r2) =
                harvest_dispatch_receipts(&state_root.join("agent-dispatch/receipts"));
            let (mut tr_ex, r3) =
                harvest_transcripts(&claude_dir, &pi_dir, args.since_days, args.max_transcripts);

            let mut all = Vec::with_capacity(rev_ex.len() + rec_ex.len() + tr_ex.len());
            all.append(&mut rev_ex);
            all.append(&mut rec_ex);
            all.append(&mut tr_ex);

            let (train_n, valid_n) = write_datasets(&llm_dir.join("datasets"), &all)?;

            let mut by_source = BTreeMap::new();
            let mut by_teacher = BTreeMap::new();
            let mut by_task = BTreeMap::new();
            for ex in &all {
                *by_source.entry(ex.source.clone()).or_insert(0) += 1;
                *by_teacher.entry(ex.teacher.clone()).or_insert(0) += 1;
                *by_task.entry(ex.task.clone()).or_insert(0) += 1;
            }
            let corpus = CorpusStats {
                total_examples: all.len(),
                train_examples: train_n,
                valid_examples: valid_n,
                by_source,
                by_teacher,
                secrets_redacted: r1 + r2 + r3,
            };

            let evals = load_evals(&evals_path);
            let mut feed =
                compute_confidence_feed(corpus, &by_task, &evals, &endpoint, server_online, now);
            if let Some(ad) = active_adapter_name(&llm_dir) {
                feed.adapter = ad;
            }
            write_confidence_feed(&hub_dir, &feed)?;

            if args.json {
                println!("{}", serde_json::to_string_pretty(&feed)?);
            } else {
                print_status(&feed);
            }
            Ok(0)
        }
        LlmAction::Train(args) => {
            if !args.no_harvest && !args.dry_run {
                let _ = run(LlmAction::Harvest(HarvestArgs {
                    since_days: 30,
                    max_transcripts: 80,
                    json: false,
                }))?;
            }
            let datasets_dir = llm_dir.join("datasets");
            let adapters_dir = llm_dir.join("adapters");
            let dt = chrono::DateTime::<chrono::Utc>::from_timestamp(now, 0)
                .unwrap_or_else(chrono::Utc::now);
            let ver = format!("decknix-llm-v{}", dt.format("%Y%m%d-%H%M"));
            let out_dir = adapters_dir.join(&ver);
            let train_args = build_train_args(
                &args.model,
                &datasets_dir,
                &out_dir,
                args.iters,
                args.batch_size,
                args.num_layers,
            );
            if args.dry_run {
                println!("python {}", train_args.join(" "));
                return Ok(0);
            }
            if !datasets_dir.join("train.jsonl").exists() {
                anyhow::bail!("no train.jsonl found; run `decknix llm harvest` first");
            }
            fs::create_dir_all(&out_dir)?;
            let py = ensure_mlx_venv(&llm_venv_dir())?;
            eprintln!("decknix llm: training adapter {ver} on {}...", args.model);
            let status = std::process::Command::new(&py)
                .args(&train_args)
                .status()?;
            if !status.success() {
                anyhow::bail!("mlx_lm.lora exited with {:?}", status.code());
            }
            update_current_adapter_symlink(&adapters_dir, &ver)?;
            restart_local_llm_agent_if_loaded();

            if let Some(mut feed) = fs::read_to_string(hub_dir.join("llm-confidence.json"))
                .ok()
                .and_then(|s| serde_json::from_str::<LlmConfidenceFeed>(&s).ok())
            {
                feed.adapter = ver.clone();
                feed.base_model = args.model;
                write_confidence_feed(&hub_dir, &feed)?;
            }
            println!("decknix llm: trained and activated adapter {ver}");
            Ok(0)
        }
        LlmAction::Serve(args) => {
            let cur_adapter = llm_dir.join("adapters/current");
            let serve_args =
                build_serve_args(&args.model, &args.host, args.port, Some(&cur_adapter));
            if args.dry_run {
                println!("python {}", serve_args.join(" "));
                return Ok(0);
            }
            let py = ensure_mlx_venv(&llm_venv_dir())?;
            eprintln!(
                "decknix llm: serving {} on http://{}:{}/v1",
                args.model, args.host, args.port
            );
            #[cfg(unix)]
            {
                use std::os::unix::process::CommandExt;
                let err = std::process::Command::new(&py).args(&serve_args).exec();
                return Err(err.into());
            }
            #[cfg(not(unix))]
            {
                let status = std::process::Command::new(&py).args(&serve_args).status()?;
                Ok(status.code().unwrap_or(1))
            }
        }
        LlmAction::ShadowEval(args) => {
            if !server_online {
                eprintln!(
                    "decknix llm: local server at {} is offline. Start it with: launchctl kickstart -k gui/$(id -u)/org.nixos.decknix-local-llm (or `decknix llm serve`)",
                    endpoint
                );
                return Ok(1);
            }
            let valid_path = llm_dir.join("datasets/valid.jsonl");
            let raw = fs::read_to_string(&valid_path)
                .map_err(|_| anyhow::anyhow!("missing {}; run `decknix llm harvest` first", valid_path.display()))?;
            let adapter = active_adapter_name(&llm_dir).unwrap_or_else(|| "none (base)".to_string());
            let mut ran = 0usize;
            let mut agreed = 0usize;
            let selected = select_balanced_eval_examples(&raw, args.task.as_deref(), args.limit);

            for ex in selected {
                let sys_content = format!("{} /no_think", ex.messages[0].content);
                let payload = json!({
                    "model": DEFAULT_BASE_MODEL,
                    "temperature": 0.0,
                    "max_tokens": 512,
                    "chat_template_kwargs": { "enable_thinking": false },
                    "messages": [
                        {"role": ex.messages[0].role, "content": sys_content},
                        {"role": ex.messages[1].role, "content": ex.messages[1].content}
                    ]
                });
                let url = format!("{}/v1/chat/completions", endpoint.trim_end_matches('/'));
                let out = std::process::Command::new("curl")
                    .args([
                        "-sS",
                        "--max-time",
                        "45",
                        "-H",
                        "Content-Type: application/json",
                        "-d",
                        &payload.to_string(),
                        &url,
                    ])
                    .output();
                let Ok(out) = out else { continue };
                if !out.status.success() {
                    continue;
                }
                let Ok(resp) = serde_json::from_slice::<Value>(&out.stdout) else {
                    continue;
                };
                let got_raw = resp
                    .pointer("/choices/0/message/content")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let got = strip_think_tags(got_raw);
                let expected = ex.messages[2].content.trim();
                let is_agree = compare_shadow_outputs(&got, expected);
                let est_tokens = (ex.messages[1].content.len() + ex.messages[2].content.len()) as u64 / 4;
                append_eval(
                    &evals_path,
                    &EvalRecord {
                        ts: now,
                        task: ex.task,
                        teacher: ex.teacher,
                        adapter: adapter.clone(),
                        agree: is_agree,
                        tokens_saved: est_tokens,
                    },
                )?;
                ran += 1;
                if is_agree {
                    agreed += 1;
                }
            }
            let prev: Option<LlmConfidenceFeed> = fs::read_to_string(hub_dir.join("llm-confidence.json"))
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok());
            let corpus = prev.as_ref().map(|p| p.corpus.clone()).unwrap_or_default();
            let mut by_task = BTreeMap::new();
            if let Some(p) = prev {
                for t in p.tasks {
                    by_task.insert(t.name, t.examples);
                }
            }
            let evals = load_evals(&evals_path);
            let mut feed =
                compute_confidence_feed(corpus, &by_task, &evals, &endpoint, server_online, now);
            feed.adapter = adapter;
            write_confidence_feed(&hub_dir, &feed)?;

            if args.json {
                println!("{}", serde_json::to_string_pretty(&feed)?);
            } else {
                println!("Shadow eval completed: {agreed}/{ran} agreed.");
                print_status(&feed);
            }
            Ok(0)
        }
        LlmAction::EvalRecord(args) => {
            let rec = EvalRecord {
                ts: now,
                task: args.task,
                teacher: args.teacher,
                adapter: args.adapter.unwrap_or_else(|| "none (base)".to_string()),
                agree: args.agree,
                tokens_saved: args.tokens,
            };
            append_eval(&evals_path, &rec)?;

            let prev: Option<LlmConfidenceFeed> = fs::read_to_string(hub_dir.join("llm-confidence.json"))
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok());
            let corpus = prev.as_ref().map(|p| p.corpus.clone()).unwrap_or_default();
            let mut by_task = BTreeMap::new();
            if let Some(p) = prev {
                for t in p.tasks {
                    by_task.insert(t.name, t.examples);
                }
            }
            let evals = load_evals(&evals_path);
            let feed =
                compute_confidence_feed(corpus, &by_task, &evals, &endpoint, server_online, now);
            write_confidence_feed(&hub_dir, &feed)?;

            if args.json {
                println!("{}", serde_json::to_string_pretty(&feed)?);
            } else {
                print_status(&feed);
            }
            Ok(0)
        }
        LlmAction::Status(args) => {
            let existing: Option<LlmConfidenceFeed> =
                fs::read_to_string(hub_dir.join("llm-confidence.json"))
                    .ok()
                    .and_then(|s| serde_json::from_str(&s).ok());
            let mut feed = existing.unwrap_or_else(|| {
                let evals = load_evals(&evals_path);
                compute_confidence_feed(
                    CorpusStats::default(),
                    &BTreeMap::new(),
                    &evals,
                    &endpoint,
                    server_online,
                    now,
                )
            });
            feed.server_online = server_online;
            if args.json {
                println!("{}", serde_json::to_string_pretty(&feed)?);
            } else {
                print_status(&feed);
            }
            Ok(0)
        }
    }
}

/// Map a router rule ID to its `decknix-llm` shadow-evaluation task bucket.
pub fn task_for_router_rule(rule_id: &str) -> &'static str {
    match rule_id {
        "pr.merge_ready"
        | "kargo.dev_stg_reverify"
        | "kargo.prd_ready"
        | "kargo.stage_failed"
        | "kargo.build_failed" => "shipper-gate",
        "pr.changes_requested"
        | "pr.approved_with_comments"
        | "pr.approval_dismissed" => "shepherd-triage",
        "lane.blocked_turn" => "turn-classifier",
        _ => "shepherd-triage",
    }
}

/// Strip Qwen3 `<think>...</think>` blocks and markdown code fences from a model reply.
pub fn strip_think_tags(s: &str) -> String {
    let mut out = s.trim().to_string();
    while let Some(start) = out.find("<think>") {
        if let Some(end) = out[start..].find("</think>") {
            out.replace_range(start..start + end + "</think>".len(), "");
        } else {
            out.truncate(start);
            break;
        }
    }
    let trimmed = out.trim();
    if trimmed.starts_with("```") {
        trimmed
            .lines()
            .skip(1)
            .take_while(|l| !l.trim_start().starts_with("```"))
            .collect::<Vec<_>>()
            .join("\n")
            .trim()
            .to_string()
    } else {
        trimmed.to_string()
    }
}

pub fn extract_json_value(s: &str) -> Option<Value> {
    if let Ok(v) = serde_json::from_str::<Value>(s.trim()) {
        return Some(v);
    }
    let start = s.find('{')?;
    let end = s.rfind('}')?;
    if end > start {
        serde_json::from_str::<Value>(&s[start..=end]).ok()
    } else {
        None
    }
}

fn extract_json_str_field(s: &str, key: &str) -> Option<String> {
    if let Some(v) = extract_json_value(s) {
        if let Some(val) = v.get(key).and_then(Value::as_str) {
            return Some(val.trim().to_string());
        }
    }
    let pat = format!(r#""{}"\s*:\s*"([^"]+)""#, regex::escape(key));
    let re = Regex::new(&pat).ok()?;
    re.captures(s)
        .and_then(|c| c.get(1))
        .map(|m| m.as_str().trim().to_string())
}

/// Coarse operational intent class for free-form assistant turns (such as
/// `shepherd-triage` and `shipper-gate` prose responses) so shadow evaluation
/// measures decision agreement rather than impossible byte-for-byte prose equality.
fn classify_operational_intent(text: &str) -> Option<&'static str> {
    let lower = text.to_ascii_lowercase();
    let has_any = |needles: &[&str]| needles.iter().any(|n| lower.contains(n));
    if has_any(&[
        "do not merge",
        "don't merge",
        "hold",
        "freeze",
        "blocked",
        "blocking",
        "conflict",
        "failing",
        "failed",
        "cannot ship",
        "not ready",
        "abort",
    ]) {
        return Some("block");
    }
    if has_any(&[
        "merge",
        "ship",
        "promote",
        "deploy",
        "ready to merge",
        "landing",
    ]) {
        return Some("ship");
    }
    if has_any(&[
        "fix",
        "squash",
        "reply",
        "resolve",
        "rebase",
        "nit",
        "thread",
        "push",
        "address",
    ]) {
        return Some("fix");
    }
    if has_any(&[
        "approve",
        "lgtm",
        "transition",
        "assign",
        "close",
        "done",
        "verified",
    ]) {
        return Some("approve");
    }
    if has_any(&[
        "investigate",
        "check",
        "verify",
        "confirm",
        "escalate",
        "choose one",
        "defer",
        "wait",
    ]) {
        return Some("investigate");
    }
    None
}

fn content_word_jaccard(a: &str, b: &str) -> f64 {
    let words = |s: &str| -> std::collections::HashSet<String> {
        s.split(|c: char| !c.is_alphanumeric())
            .filter(|w| w.len() >= 4)
            .map(|w| w.to_ascii_lowercase())
            .collect()
    };
    let sa = words(a);
    let sb = words(b);
    if sa.is_empty() || sb.is_empty() {
        return 0.0;
    }
    let inter = sa.intersection(&sb).count();
    let union = sa.union(&sb).count();
    inter as f64 / union.max(1) as f64
}

pub fn compare_shadow_outputs(got: &str, expected: &str) -> bool {
    let clean_got = strip_think_tags(got);
    if let Ok(e) = serde_json::from_str::<Value>(expected) {
        for field in ["state", "verdict", "role"] {
            if let Some(ev) = e.get(field).and_then(Value::as_str) {
                return extract_json_str_field(&clean_got, field)
                    .map(|gv| gv.eq_ignore_ascii_case(ev))
                    .unwrap_or(false);
            }
        }
        if let Some(g) = extract_json_value(&clean_got) {
            return g == e;
        }
        return false;
    }
    if clean_got.trim().eq_ignore_ascii_case(expected.trim()) {
        return true;
    }
    if let (Some(gi), Some(ei)) = (
        classify_operational_intent(&clean_got),
        classify_operational_intent(expected),
    ) {
        return gi == ei;
    }
    content_word_jaccard(&clean_got, expected) >= 0.25
}

/// Compare a local model's raw response against the expected router role.
/// Accepts JSON (`{"role": "shipper"}`), `<think>`-prefixed or fenced JSON, or a plain role word.
pub fn evaluate_router_shadow_response(got: &str, expected_role: &str) -> bool {
    let candidate = strip_think_tags(got);
    if let Some(v) = extract_json_value(&candidate) {
        if let Some(role) = v.get("role").and_then(Value::as_str) {
            return role.trim().eq_ignore_ascii_case(expected_role);
        }
    }
    candidate
        .trim()
        .trim_matches(|c: char| c == '"' || c == '\'' || c == '.')
        .eq_ignore_ascii_case(expected_role)
}

/// Non-blocking shadow evaluation of a single routed event against the live
/// local MLX server (`127.0.0.1:11480`). Returns `None` immediately when the
/// server is offline so dormant hosts pay zero latency.
pub fn shadow_eval_router_event(
    rule_id: &str,
    subject: &str,
    intended_role: &str,
    message: &str,
    now: i64,
) -> Option<bool> {
    let endpoint = std::env::var("DECKNIX_LLM_ENDPOINT")
        .unwrap_or_else(|_| DEFAULT_ENDPOINT.to_string());
    if !check_local_server(&endpoint) {
        return None;
    }
    let (_, _, _, llm_dir, hub_dir) = default_paths();
    let evals_path = llm_dir.join("evals.jsonl");
    let adapter = active_adapter_name(&llm_dir).unwrap_or_else(|| "none (base)".to_string());
    let task = task_for_router_rule(rule_id);
    let (clean_msg, _) = scrub_secrets(&truncate_chars(message, 600));

    let payload = json!({
        "model": DEFAULT_BASE_MODEL,
        "temperature": 0.0,
        "max_tokens": 48,
        "chat_template_kwargs": { "enable_thinking": false },
        "messages": [
            {
                "role": "system",
                "content": "You route software delivery events to one lane role: shipper, shepherd, builder, verifier, or coordinator. Respond ONLY with compact JSON: {\"role\":\"<role>\"}. /no_think"
            },
            {
                "role": "user",
                "content": format!("rule={}\nsubject={}\nsummary={}", rule_id, subject, clean_msg)
            }
        ]
    });
    let url = format!("{}/v1/chat/completions", endpoint.trim_end_matches('/'));
    let out = std::process::Command::new("curl")
        .args([
            "-sS",
            "--max-time",
            "8",
            "-H",
            "Content-Type: application/json",
            "-d",
            &payload.to_string(),
            &url,
        ])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let resp: Value = serde_json::from_slice(&out.stdout).ok()?;
    let got = resp
        .pointer("/choices/0/message/content")
        .and_then(Value::as_str)?;
    let agree = evaluate_router_shadow_response(got, intended_role);
    let est_tokens = ((clean_msg.len() + 180) as u64) / 4;

    let _ = append_eval(
        &evals_path,
        &EvalRecord {
            ts: now,
            task: task.to_string(),
            teacher: "router-rule".to_string(),
            adapter,
            agree,
            tokens_saved: est_tokens,
        },
    );

    let prev: Option<LlmConfidenceFeed> = fs::read_to_string(hub_dir.join("llm-confidence.json"))
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok());
    let corpus = prev.as_ref().map(|p| p.corpus.clone()).unwrap_or_default();
    let mut by_task = BTreeMap::new();
    if let Some(p) = prev {
        for t in p.tasks {
            by_task.insert(t.name, t.examples);
        }
    }
    let evals = load_evals(&evals_path);
    let feed = compute_confidence_feed(corpus, &by_task, &evals, &endpoint, true, now);
    let _ = write_confidence_feed(&hub_dir, &feed);
    Some(agree)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn secret_scrubber_redacts_tokens_and_keys() {
        let raw = "Authorization: Bearer abcdefghijklmnopqrstuvwx123456 and ghp_1234567890abcdefghij123456 and xoxp-1234567890-abcdef";
        let (clean, n) = scrub_secrets(raw);
        assert_eq!(n, 3);
        assert!(!clean.contains("ghp_12345"));
        assert!(!clean.contains("xoxp-12345"));
        assert!(!clean.contains("abcdefghijklmnopqrstuvwx"));
        assert!(clean.contains("[REDACTED:GITHUB_TOKEN]"));
        assert!(clean.contains("[REDACTED:SLACK_TOKEN]"));
        assert!(clean.contains("[REDACTED:BEARER_TOKEN]"));
    }

    #[test]
    fn harvest_reviews_and_receipts_and_promote_confidence() {
        let tmp = tempdir().unwrap();

        // Fixture PR review pair
        let pr_dir = tmp.path().join("reviews/acme/widgets/42");
        fs::create_dir_all(&pr_dir).unwrap();
        fs::write(
            pr_dir.join("ctx.json"),
            json!({"fast_path": true, "pr": {"number": 42, "title": "Bump deps"}, "summary": "safe"}).to_string(),
        )
        .unwrap();
        fs::write(
            pr_dir.join("plan.json"),
            json!({"verdict": "APPROVE", "body": "LGTM."}).to_string(),
        )
        .unwrap();

        // Fixture dispatch receipt
        let r_dir = tmp.path().join("receipts");
        fs::create_dir_all(&r_dir).unwrap();
        fs::write(
            r_dir.join("r1.answered.json"),
            json!({"tail": "Tests green.\n\nCHOOSE ONE\n1. merge\n2. hold\nReply with the number."}).to_string(),
        )
        .unwrap();

        let (rev_ex, _) = harvest_pr_reviews(&tmp.path().join("reviews"));
        let (rec_ex, _) = harvest_dispatch_receipts(&r_dir);
        assert_eq!(rev_ex.len(), 1);
        assert_eq!(rev_ex[0].task, "bot-pr-review");
        assert_eq!(rec_ex.len(), 1);
        assert_eq!(rec_ex[0].task, "turn-classifier");
        assert!(rec_ex[0].messages[2].content.contains("\"has_decision_block\":true"));

        // 30/30 agreeing evals promote `turn-classifier` from shadow -> ready
        let now = 1_800_000_000;
        let evals: Vec<EvalRecord> = (0..30)
            .map(|i| EvalRecord {
                ts: now - i * 60,
                task: "turn-classifier".to_string(),
                teacher: "gemini-4-neon".to_string(),
                adapter: "decknix-llm-v20261204".to_string(),
                agree: true,
                tokens_saved: 1500,
            })
            .collect();
        let mut by_task = BTreeMap::new();
        by_task.insert("turn-classifier".to_string(), 1);
        let feed = compute_confidence_feed(
            CorpusStats {
                total_examples: 2,
                train_examples: 2,
                valid_examples: 0,
                ..Default::default()
            },
            &by_task,
            &evals,
            DEFAULT_ENDPOINT,
            true,
            now,
        );
        let tc = feed.tasks.iter().find(|t| t.name == "turn-classifier").unwrap();
        assert_eq!(tc.mode, "ready");
        assert_eq!(tc.confidence_pct, Some(100.0));
        assert_eq!(feed.tokens_offloaded_24h, 45_000);
        assert_eq!(feed.adapter, "decknix-llm-v20261204");

        let written = write_confidence_feed(tmp.path(), &feed).unwrap();
        assert!(written.exists());
    }

    #[test]
    fn train_and_serve_args_wire_mlx_and_adapter() {
        let tmp = tempdir().unwrap();
        let ds = tmp.path().join("datasets");
        let ad = tmp.path().join("adapters/current");
        let t_args = build_train_args(DEFAULT_BASE_MODEL, &ds, &ad, 400, 2, 8);
        assert!(t_args.contains(&"mlx_lm".to_string()));
        assert!(t_args.contains(&"lora".to_string()));
        assert!(t_args.contains(&"--grad-checkpoint".to_string()));

        // Without adapters.safetensors, serve omits --adapter-path
        let s_base = build_serve_args(DEFAULT_BASE_MODEL, "127.0.0.1", 11480, Some(&ad));
        assert!(s_base.contains(&"mlx_lm".to_string()));
        assert!(s_base.contains(&"server".to_string()));
        assert!(!s_base.contains(&"--adapter-path".to_string()));

        // With adapters.safetensors present, serve includes --adapter-path
        fs::create_dir_all(&ad).unwrap();
        fs::write(ad.join("adapters.safetensors"), b"ok").unwrap();
        let s_tuned = build_serve_args(DEFAULT_BASE_MODEL, "127.0.0.1", 11480, Some(&ad));
        assert!(s_tuned.contains(&"--adapter-path".to_string()));
    }

    #[test]
    fn router_shadow_eval_mapping_and_response_parser() {
        assert_eq!(task_for_router_rule("pr.merge_ready"), "shipper-gate");
        assert_eq!(task_for_router_rule("kargo.build_failed"), "shipper-gate");
        assert_eq!(task_for_router_rule("pr.changes_requested"), "shepherd-triage");
        assert_eq!(task_for_router_rule("lane.blocked_turn"), "turn-classifier");

        assert!(evaluate_router_shadow_response(r#"{"role":"shipper"}"#, "shipper"));
        assert!(!evaluate_router_shadow_response(r#"{"role":"shepherd"}"#, "shipper"));
        assert!(evaluate_router_shadow_response("```json\n{\"role\": \"shepherd\"}\n```", "shepherd"));
        assert!(evaluate_router_shadow_response("Sure: {\"role\": \"coordinator\"}", "coordinator"));
        assert!(evaluate_router_shadow_response("shipper.", "shipper"));
    }

    #[test]
    fn harvest_transcripts_reads_archived_zst_codex_and_samples_newer_models() {
        let tmp = tempdir().unwrap();
        let claude_dir = tmp.path().join("claude");
        let pi_dir = tmp.path().join("pi");
        let arch_pi = tmp.path().join("archive/pi");
        fs::create_dir_all(&claude_dir).unwrap();
        fs::create_dir_all(&pi_dir).unwrap();
        fs::create_dir_all(&arch_pi).unwrap();

        // Live Pi session with 6 old argon turns followed by 2 newer neon turns
        let mut live_lines = String::new();
        for i in 0..6 {
            live_lines.push_str(&format!(
                "{}\n{}\n",
                json!({"type":"message","message":{"role":"user","content":format!("Old request number {} about merging PR cleanly", i)}}),
                json!({"type":"message","message":{"role":"assistant","model":"gemini-4-argon","content":format!("Old assistant response {} verified and ready to proceed.", i)}}),
            ));
        }
        for i in 0..2 {
            live_lines.push_str(&format!(
                "{}\n{}\n",
                json!({"type":"message","message":{"role":"user","content":format!("New neon request {} about copilot review comment", i)}}),
                json!({"type":"message","message":{"role":"assistant","model":"gemini-4-neon","content":format!("New neon assistant answer {} addressing review feedback cleanly.", i)}}),
            ));
        }
        fs::write(pi_dir.join("live.jsonl"), live_lines).unwrap();

        // Archived .jsonl.zst Pi session containing gpt-6-sol Codex turns
        let codex_raw = format!(
            "{}\n{}\n",
            json!({"type":"message","message":{"role":"user","content":"Check kargo promotion readiness and merge status for widgets"}}),
            json!({"type":"message","message":{"role":"assistant","model":"gpt-6-sol","content":"Verified kargo stages are healthy and ready for promotion gate."}}),
        );
        let zst_path = arch_pi.join("codex-session.jsonl.zst");
        let mut enc = zstd::stream::write::Encoder::new(fs::File::create(&zst_path).unwrap(), 3).unwrap();
        std::io::Write::write_all(&mut enc, codex_raw.as_bytes()).unwrap();
        enc.finish().unwrap();

        let (examples, _) = harvest_transcripts_with_archive(
            &claude_dir,
            &pi_dir,
            Some(&tmp.path().join("archive")),
            30,
            20,
        );
        assert!(examples.iter().any(|e| e.teacher == "gemini-4-neon"));
        assert!(examples.iter().any(|e| e.teacher == "gpt-6-sol"));
        assert!(examples.iter().any(|e| e.teacher == "gemini-4-argon"));
    }

    #[test]
    fn balanced_eval_sampler_covers_every_task_round_robin() {
        let mk = |task: &str, i: usize| {
            serde_json::to_string(&TrainingExample {
                task: task.into(),
                source: "test".into(),
                teacher: "opus".into(),
                weight: 1.0,
                messages: vec![
                    ChatMessage { role: "system".into(), content: "sys".into() },
                    ChatMessage { role: "user".into(), content: format!("u{}", i) },
                    ChatMessage { role: "assistant".into(), content: format!("a{}", i) },
                ],
            })
            .unwrap()
        };
        // 10 pr-review followed by 2 shepherd-triage and 2 shipper-gate
        let mut lines = Vec::new();
        for i in 0..10 {
            lines.push(mk("pr-review", i));
        }
        for i in 0..2 {
            lines.push(mk("shepherd-triage", i));
            lines.push(mk("shipper-gate", i));
        }
        let raw = lines.join("\n");
        let picked = select_balanced_eval_examples(&raw, None, 6);
        assert_eq!(picked.len(), 6);
        let pr_n = picked.iter().filter(|e| e.task == "pr-review").count();
        let sh_n = picked.iter().filter(|e| e.task == "shepherd-triage").count();
        let sp_n = picked.iter().filter(|e| e.task == "shipper-gate").count();
        assert_eq!((pr_n, sh_n, sp_n), (2, 2, 2));
    }

    #[test]
    fn compare_shadow_outputs_scores_prose_intent_without_loosening_json() {
        // Strict JSON tasks stay strict on verdict/state/role
        assert!(compare_shadow_outputs(
            "<think>ok</think>{\"verdict\":\"APPROVE\"}",
            "{\"verdict\":\"approve\"}"
        ));
        assert!(!compare_shadow_outputs(
            "{\"verdict\":\"REQUEST_CHANGES\"}",
            "{\"verdict\":\"APPROVE\"}"
        ));
        // Prose shepherd-triage / shipper-gate turns match on operational intent
        assert!(compare_shadow_outputs(
            "Hold merge — CI check is failing on head SHA.",
            "Do not merge yet: build failed."
        ));
        assert!(compare_shadow_outputs(
            "All checks green; ready to merge and ship.",
            "Looks clean, let's merge and deploy to dev."
        ));
        assert!(!compare_shadow_outputs(
            "Ready to merge and ship now.",
            "Hold and block — live incident in #incident-broadcast-only."
        ));
    }
}

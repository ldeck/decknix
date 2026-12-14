//! `decknix session` — workspace/tag-aware find, create, and resume for coding
//! agents, from a terminal.
//!
//! Sessions and tags stay consistent with agent-shell (Emacs) because we share
//! its contracts:
//!
//!   * The tag/workspace/model store `~/.config/decknix/agent-sessions.json`.
//!     A "conversation" groups session UUIDs under a *conv-key* with `tags`,
//!     `sessions`, `model`, `workspace`, `lastAccessed`. This store is
//!     provider-agnostic.
//!   * conv-key = first 16 lowercase hex chars of `sha256(first 200 chars of the
//!     first user message)`. The *hash* is shared; the *first-message* string is
//!     extracted per provider (each has its own session format), mirroring the
//!     `:session-jq-filter` in agent-shell.nix. A root `_canonicalKeyVersion`
//!     guards the algorithm.
//!
//! Providers are pluggable via the [`Provider`] trait + [`registry`]: `claude`,
//! `auggie` and `pi`. The ACP agents with no on-disk sessions to read
//! (gemini/opencode/goose/qwen) are intentionally omitted.

use anyhow::{anyhow, bail, Context, Result};
use clap::Subcommand;
use regex::Regex;
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use crate::session_archive;
use crate::session_lifecycle;
use crate::session_lookup;
use crate::session_msg;

/// conv-key canonicalisation length — matches `decknix--agent-conv-key-canonical-length`.
const CONV_KEY_CANONICAL_LEN: usize = 200;
/// conv-key algorithm version we implement — matches `decknix--agent-tags-canonical-key-version`.
const CONV_KEY_VERSION: i64 = 1;
/// Bounded prefix we read from an auggie session file (its chatHistory[0] fields
/// — first message + workspace — live in the first few KB even of a 200MB file).
const AUGGIE_PREFIX_BYTES: usize = 1 << 20; // 1 MiB
/// Newest-first cap on how many auggie files a single `list` inspects (auggie
/// has thousands of multi-MB files). Mirrors Emacs's `-session-cache-max-files`.
const AUGGIE_SCAN_CAP: usize = 400;
/// Sentinel prefix auggie uses for system/warning request messages (⚠, U+26A0);
/// its jq filter skips these when picking the first user message.
const AUGGIE_WARN_PREFIX: char = '\u{26a0}';

#[derive(Subcommand)]
pub enum SessionAction {
    /// List sessions in a workspace (default: current directory)
    #[command(alias = "ls")]
    List {
        /// Which agent(s): claude, auggie, pi, or all
        #[arg(long, default_value = "all")]
        agent: String,
        /// Workspace to list (default: current directory, or every workspace
        /// when --tag or --grep is given)
        #[arg(long)]
        workspace: Option<String>,
        /// List across every workspace instead of just one
        #[arg(long)]
        all: bool,
        /// Only sessions carrying this tag (repeatable or comma-separated; all
        /// must match; case, `#`, separators and leading zeros are ignored)
        #[arg(long = "tag")]
        tags: Vec<String>,
        /// Only sessions whose transcript matches this regex
        #[arg(long)]
        grep: Option<String>,
        /// Only sessions touched within this window (e.g. 7d, 12h, 30m)
        #[arg(long)]
        since: Option<String>,
        /// Cap the number of rows
        #[arg(long)]
        limit: Option<usize>,
        /// Show only archived sessions (from the compressed archive index)
        #[arg(long)]
        archived: bool,
        /// Include archived sessions alongside active ones
        #[arg(long)]
        include_archived: bool,
        /// Emit JSON instead of aligned columns
        #[arg(long)]
        json: bool,
        /// List the sessions live in Emacs right now, with their state
        /// (working, background, asking, idle, ...), from the exported state files
        #[arg(long)]
        live: bool,
    },
    /// Find sessions by tag(s), buffer name, id or id prefix, or workspace;
    /// live first. Lists every match; on a miss, the closest sessions
    Find {
        /// Tags (`lane-04,PLAT-1342`, `lane-04/PLAT-1342`, or several words, all
        /// must match), a buffer name, an id or 6+ char id prefix, or a path
        #[arg(required = true)]
        query: Vec<String>,
        /// Live sessions only (exit 22 when only saved sessions match)
        #[arg(long, conflicts_with = "all")]
        live: bool,
        /// Live and saved sessions together (default: saved only when no live one matches)
        #[arg(long)]
        all: bool,
        /// Print only the full id of the single match (exit 21 when ambiguous)
        #[arg(long)]
        id: bool,
        /// Emit JSON
        #[arg(long)]
        json: bool,
    },
    /// Show what a live session is doing: state, busy time, last activity,
    /// current tool, closing text, queue
    Status {
        /// Session id, id prefix, buffer name, or tag(s) only one live session carries
        target: String,
        /// Emit JSON
        #[arg(long)]
        json: bool,
    },
    /// Send a message to a live session (delivered by the Emacs dispatch receiver)
    Send {
        /// Session id, id prefix, buffer name, or tag(s) only one live session carries
        target: String,
        /// The message text
        #[arg(long, short = 'm')]
        message: Option<String>,
        /// Read the message from a file
        #[arg(long)]
        message_file: Option<String>,
        /// Read the message from stdin
        #[arg(long)]
        stdin: bool,
        /// idle: deliver when the session's turn ends (default); now: only if
        /// idle, else print its state and exit 13; interrupt: cancel its turn
        /// first (needs --reason, subject to the interrupt policy)
        #[arg(long, default_value = "idle")]
        when: String,
        /// Expiry (e.g. 30m, 24h, 7d). Defaults: idle 24h, interrupt 1h, now 60s
        #[arg(long)]
        ttl: Option<String>,
        /// Sender session id (default: $DECKNIX_SESSION_ID or $CLAUDE_CODE_SESSION_ID)
        #[arg(long)]
        from: Option<String>,
        /// Why; shown in the receiving session's transcript (required for interrupt)
        #[arg(long)]
        reason: Option<String>,
        /// Engine room tier to switch the target lane to before sending (e.g. flagship/v12, workhorse/v8, fast/v6, vertex, codex, utility/v4, local)
        #[arg(long)]
        engine: Option<String>,
        /// Model to switch the target lane to before sending (overrides --engine)
        #[arg(long)]
        model: Option<String>,
        /// Leave notices in the sender's inbox on delivered, answered and failure
        #[arg(long)]
        notify: bool,
        /// Wait up to this many seconds for delivery (or a refusal)
        #[arg(long, value_name = "SECS")]
        wait_receipt: Option<u64>,
        /// Queue even when the receiver looks off (it refuses requests older than
        /// its arming) or the full id names no live session
        #[arg(long)]
        force: bool,
        /// Emit JSON
        #[arg(long)]
        json: bool,
    },
    /// Start a lane in Emacs in the background, or report the live session
    /// already carrying these tags, or resume the saved one (idempotent)
    Spawn {
        /// Workspace directory the session starts in (must exist)
        #[arg(long)]
        workspace: String,
        /// Tags the lane carries (comma-separated or repeated); all must match
        /// for an existing session to count as this lane
        #[arg(long = "tag", required = true)]
        tags: Vec<String>,
        /// Engine room tier (flagship/v12, workhorse/v8, fast/v6, vertex, vertex-fast, utility/v4, codex, codex-fast, local)
        #[arg(long)]
        engine: Option<String>,
        /// Which agent: claude, auggie or pi (defaults to --engine's agent, else claude)
        #[arg(long)]
        agent: Option<String>,
        /// Buffer name (default: the tags joined with `/`)
        #[arg(long)]
        name: Option<String>,
        /// Model the session starts on (defaults to --engine's model)
        #[arg(long)]
        model: Option<String>,
        /// Permission/session mode (e.g. Claude `auto` or `bypassPermissions`)
        #[arg(long)]
        mode: Option<String>,
        /// Thinking level for Pi sessions (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`)
        #[arg(long)]
        thinking: Option<String>,
        /// Read the brief (the first message) from a file
        #[arg(long)]
        brief_file: Option<String>,
        /// Read the brief from stdin
        #[arg(long)]
        stdin: bool,
        /// Write the request even while the receiver is off; it runs after
        /// `decknix session dispatch on --release-queued`
        #[arg(long)]
        queue: bool,
        /// Start a fresh session even when a saved one carries the tags
        #[arg(long)]
        no_resume: bool,
        /// Seconds to wait for the session id (0: print the request id and return)
        #[arg(long, default_value_t = 180, value_name = "SECS")]
        wait: u64,
        /// Request expiry (e.g. 30m, 1h, max 24h)
        #[arg(long, default_value = "1h")]
        ttl: String,
        /// Sender session id (default: $DECKNIX_SESSION_ID or $CLAUDE_CODE_SESSION_ID)
        #[arg(long)]
        from: Option<String>,
        /// Emit JSON
        #[arg(long)]
        json: bool,
        /// The brief (everything after `--`)
        #[arg(last = true)]
        brief: Vec<String>,
    },
    /// Quit one live lane once it is idle; its saved record stays, so a later
    /// spawn with the same tags resumes it
    Retire {
        /// Full session id, buffer name, or the exact tags only it carries
        target: String,
        /// Why; recorded with the request
        #[arg(long)]
        reason: Option<String>,
        /// Do not wait for the turn to end (unsent typed input still refuses)
        #[arg(long)]
        force: bool,
        /// Seconds to wait for the outcome
        #[arg(long, default_value_t = 60, value_name = "SECS")]
        wait: u64,
        /// Emit JSON
        #[arg(long)]
        json: bool,
    },
    /// Inspect or switch the Emacs dispatch receiver
    Dispatch {
        #[command(subcommand)]
        action: session_lifecycle::DispatchAction,
    },
    /// Show a sent message's receipt chain (queued, delivered, answered, or why not)
    Message {
        /// Message id printed by `send`
        id: String,
        /// Emit JSON
        #[arg(long)]
        json: bool,
    },
    /// Block until messages are delivered or answered (run it in the background)
    Watch {
        /// Message ids printed by `send`
        ids: Vec<String>,
        /// delivered or answered
        #[arg(long, default_value = "answered")]
        until: String,
        /// Give up after this long (e.g. 30m, 2h)
        #[arg(long, default_value = "2h")]
        timeout: String,
        /// Emit JSON lines
        #[arg(long)]
        json: bool,
    },
    /// Notices about messages this session sent with --notify
    Inbox {
        /// Whose inbox (default: $DECKNIX_SESSION_ID or $CLAUDE_CODE_SESSION_ID)
        #[arg(long)]
        session: Option<String>,
        /// Emit JSON
        #[arg(long)]
        json: bool,
        /// Remove the notices shown
        #[arg(long)]
        clear: bool,
    },
    /// Archive matching sessions: compress + index, then remove the original
    Archive {
        /// Which agent(s): claude, auggie, pi, or all
        #[arg(long, default_value = "all")]
        agent: String,
        /// Only sessions older than this (e.g. 4w, 3mo, 30d). Default: [session].archive_after
        #[arg(long)]
        older_than: Option<String>,
        /// Only sessions larger than this (e.g. 50M, 500k)
        #[arg(long)]
        larger_than: Option<String>,
        /// Only sessions carrying this tag (repeatable; all must match)
        #[arg(long = "tag")]
        tags: Vec<String>,
        /// Only sessions in this workspace
        #[arg(long)]
        workspace: Option<String>,
        /// Ingest session files from this directory instead of the agent's live dir
        #[arg(long)]
        from: Option<String>,
        /// Show what would be archived without doing it
        #[arg(long)]
        dry_run: bool,
        /// Emit JSON
        #[arg(long)]
        json: bool,
    },
    /// Restore an archived session (decompress back to its original location)
    Restore {
        /// Session id or unique prefix
        id: String,
        /// Which agent(s) to search: claude, auggie, pi, or all
        #[arg(long, default_value = "all")]
        agent: String,
        /// Emit the restored session as JSON (id, provider, restoredPath,
        /// workspace, tags) so callers (e.g. the Emacs picker) can act on it.
        #[arg(long)]
        json: bool,
    },
    /// Apply the retention policy: archive stale sessions, trash very old archives
    Gc {
        /// Show the plan without changing anything
        #[arg(long)]
        dry_run: bool,
        /// Emit JSON
        #[arg(long)]
        json: bool,
    },
    /// Resume a session (exec into the agent by default)
    Resume {
        /// Session id or unique prefix; else tag(s) or a buffer name only one session carries
        id: Option<String>,
        /// Which agent(s) to resolve within: claude, auggie, pi, or all
        #[arg(long, default_value = "all")]
        agent: String,
        /// Resume the latest session carrying this tag (repeatable; all must match)
        #[arg(long = "tag")]
        tags: Vec<String>,
        /// Resume the most recently touched session in scope
        #[arg(long)]
        last: bool,
        /// Workspace to resolve within (default: current directory)
        #[arg(long)]
        workspace: Option<String>,
        /// Resolve across every workspace
        #[arg(long)]
        all: bool,
        /// Print the resolved command instead of exec-ing it
        #[arg(long, short = 'n')]
        print: bool,
    },
    /// Start a new session (exec into the agent by default)
    New {
        /// Which agent: claude, auggie or pi
        #[arg(long, default_value = "claude")]
        agent: String,
        /// Pre-tag the conversation (requires an initial prompt to key it)
        #[arg(long = "tag")]
        tags: Vec<String>,
        /// Workspace to start in (default: current directory)
        #[arg(long)]
        workspace: Option<String>,
        /// Per-conversation model override
        #[arg(long)]
        model: Option<String>,
        /// Thinking level for Pi sessions (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`)
        #[arg(long)]
        thinking: Option<String>,
        /// Print the resolved command instead of exec-ing it
        #[arg(long, short = 'n')]
        print: bool,
        /// Initial prompt (everything after `--`)
        #[arg(last = true)]
        prompt: Vec<String>,
    },
    /// Add or remove tags on a session's conversation
    Tag {
        /// Session id or unique prefix; else tag(s) or a buffer name only one session carries
        id: String,
        /// Which agent(s) to resolve within: claude, auggie, pi, or all
        #[arg(long, default_value = "all")]
        agent: String,
        /// Tag to add (repeatable)
        #[arg(long = "add")]
        add: Vec<String>,
        /// Tag to remove (repeatable)
        #[arg(long = "remove")]
        remove: Vec<String>,
    },
    /// Link a GitHub PR to a session's conversation, as the sidebar's
    /// "linked PRs" (idempotent: an existing link of that PR is kept)
    LinkPr {
        /// Session id or unique prefix; else tag(s) or a buffer name only one session carries
        session: String,
        /// The PR URL (https://github.com/OWNER/REPO/pull/N)
        url: String,
        /// Which agent(s) to resolve within: claude, auggie, pi, or all
        #[arg(long, default_value = "all")]
        agent: String,
        /// Provenance recorded on the link: auto, hook or manual
        #[arg(long, default_value = "auto")]
        added: String,
    },
    /// List every tag with its session count, live count and sessions;
    /// spellings that differ only in case or separators are grouped
    Tags {
        /// Only tags carried by live sessions
        #[arg(long)]
        live: bool,
        /// Emit JSON instead of aligned columns
        #[arg(long)]
        json: bool,
    },
    /// List available engine rooms (capability/cost tiers) and live quota status
    Engines {
        /// Emit JSON
        #[arg(long)]
        json: bool,
    },
}

pub fn run(action: SessionAction) -> Result<()> {
    let paths = Paths::resolve()?;
    match action {
        SessionAction::List { live: true, json, tags, .. } => exit_with(session_msg::cmd_list_live(&tags, json)),
        SessionAction::List { agent, workspace, all, tags, grep, since, limit, archived, include_archived, json, live: false } => {
            cmd_list(&paths, &agent, workspace, all, tags, grep, since, limit, archived, include_archived, json)
        }
        SessionAction::Find { query, live, all, id, json } => exit_with(session_lookup::cmd_find(query, live, all, id, json)),
        SessionAction::Status { target, json } => exit_with(session_msg::cmd_status(&target, json)),
        SessionAction::Send { target, message, message_file, stdin, when, ttl, from, reason, engine, model, notify, wait_receipt, force, json } => {
            exit_with(session_msg::cmd_send(&target, message, message_file, stdin, &when, ttl, from, reason, engine, model, notify, wait_receipt, force, json))
        }
        SessionAction::Spawn {
            workspace, tags, engine, agent, name, model, mode, thinking, brief_file, stdin, queue, no_resume, wait, ttl, from, json, brief,
        } => exit_with(session_lifecycle::cmd_spawn(
            &workspace, tags, agent, engine, name, model, mode, thinking, brief_file, stdin, brief, queue, no_resume, wait, &ttl, from, json,
        )),
        SessionAction::Retire { target, reason, force, wait, json } => {
            exit_with(session_lifecycle::cmd_retire(&target, reason, force, wait, json))
        }
        SessionAction::Dispatch { action } => exit_with(session_lifecycle::cmd_dispatch(action)),
        SessionAction::Message { id, json } => exit_with(session_msg::cmd_message(&id, json)),
        SessionAction::Watch { ids, until, timeout, json } => exit_with(session_msg::cmd_watch(ids, &until, &timeout, json)),
        SessionAction::Inbox { session, json, clear } => exit_with(session_msg::cmd_inbox(session, json, clear)),
        SessionAction::Archive { agent, older_than, larger_than, tags, workspace, from, dry_run, json } => {
            cmd_archive(&paths, &agent, older_than, larger_than, tags, workspace, from, dry_run, json)
        }
        SessionAction::Restore { id, agent, json } => cmd_restore(&agent, &id, json),
        SessionAction::Gc { dry_run, json } => cmd_gc(&paths, dry_run, json),
        SessionAction::Resume { id, agent, tags, last, workspace, all, print } => {
            cmd_resume(&paths, &agent, id, tags, last, workspace, all, print)
        }
        SessionAction::New { agent, tags, workspace, model, thinking, print, prompt } => {
            cmd_new(&paths, &agent, tags, workspace, model, thinking, print, prompt)
        }
        SessionAction::Tag { id, agent, add, remove } => cmd_tag(&paths, &agent, id, add, remove),
        SessionAction::LinkPr { session, url, agent, added } => cmd_link_pr(&paths, &agent, &session, &url, &added),
        SessionAction::Tags { live, json } => exit_with(session_lookup::cmd_tags(live, json)),
        SessionAction::Engines { json } => exit_with(session_lifecycle::cmd_engines(json)),
    }
}

/// Turn a messaging command's exit code into the process exit status.
fn exit_with(code: Result<i32>) -> Result<()> {
    match code? {
        0 => Ok(()),
        n => std::process::exit(n),
    }
}

// ---------------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------------

struct Paths {
    store: PathBuf,
}

impl Paths {
    fn resolve() -> Result<Self> {
        let home = dirs::home_dir().ok_or_else(|| anyhow!("cannot determine home directory"))?;
        Ok(Paths { store: home.join(".config/decknix/agent-sessions.json") })
    }
}

fn home() -> PathBuf {
    dirs::home_dir().unwrap_or_default()
}

// ---------------------------------------------------------------------------
// conv-key (shared hash; per-provider message extraction)
// ---------------------------------------------------------------------------

/// Derive the raw conversation key from a first-message string. `None` for an
/// empty message. First 200 Unicode chars → first 16 hex of the SHA-256 digest.
fn conv_key(first_message: &str) -> Option<String> {
    if first_message.is_empty() {
        return None;
    }
    let canonical: String = first_message.chars().take(CONV_KEY_CANONICAL_LEN).collect();
    let digest = Sha256::digest(canonical.as_bytes());
    let hex: String = digest.iter().map(|b| format!("{:02x}", b)).collect();
    Some(hex[..16].to_string())
}

/// Encode an absolute workspace path the way Claude Code names its project
/// directory: strip a trailing slash, then replace every non-alphanumeric char
/// with `-` (1:1, no collapsing).
fn slug(workspace: &str) -> String {
    let trimmed = workspace.strip_suffix('/').unwrap_or(workspace);
    trimmed
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

// ---------------------------------------------------------------------------
// Store (agent-sessions.json) — load / mutate / atomic save
// ---------------------------------------------------------------------------

pub(crate) fn load_store(path: &Path) -> Result<Value> {
    match fs::read_to_string(path) {
        Ok(s) if s.trim().is_empty() => Ok(json!({})),
        Ok(s) => serde_json::from_str(&s).with_context(|| format!("parsing {}", path.display())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(json!({})),
        Err(e) => Err(e).with_context(|| format!("reading {}", path.display())),
    }
}

/// Atomic write (temp + rename) with 0600, preserving every untouched key.
fn save_store(path: &Path, value: &Value) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir).ok();
    }
    let body = serde_json::to_string_pretty(value)?;
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, body).with_context(|| format!("writing {}", tmp.display()))?;
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600)).ok();
    fs::rename(&tmp, path).with_context(|| format!("renaming into {}", path.display()))?;
    Ok(())
}

fn conversations(store: &Value) -> Option<&Map<String, Value>> {
    store.get("conversations").and_then(Value::as_object)
}

fn conversations_mut(store: &mut Value) -> &mut Map<String, Value> {
    let obj = store.as_object_mut().expect("store is a JSON object");
    obj.entry("conversations")
        .or_insert_with(|| json!({}))
        .as_object_mut()
        .expect("conversations is a JSON object")
}

/// Follow `mergedInto` redirects to the canonical conv-key (cap 5 hops).
fn resolve_merged(convs: &Map<String, Value>, key: &str) -> String {
    let mut key = key.to_string();
    for _ in 0..5 {
        match convs.get(&key).and_then(|e| e.get("mergedInto")).and_then(Value::as_str) {
            Some(target) => key = target.to_string(),
            None => break,
        }
    }
    key
}

fn conv_key_writes_ok(store: &Value) -> bool {
    match store.get("_canonicalKeyVersion") {
        None => true,
        Some(v) => v.as_i64() == Some(CONV_KEY_VERSION),
    }
}

fn entry_tags(entry: &Value) -> Vec<String> {
    entry
        .get("tags")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
        .unwrap_or_default()
}

/// What the store records about one session id, merged over every
/// conversation entry that lists it.
#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct StoreSession {
    pub tags: Vec<String>,
    pub review_prs: Vec<String>,
    pub workspace: Option<String>,
    /// Newest `lastAccessed` of the listing entries, RFC 3339.
    pub last_accessed: Option<String>,
}

fn push_unique(into: &mut Vec<String>, items: &[String]) {
    for t in items {
        if !into.contains(t) {
            into.push(t.clone());
        }
    }
}

fn str_array(entry: &Value, key: &str) -> Vec<String> {
    entry
        .get(key)
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
        .unwrap_or_default()
}

/// `session-id -> StoreSession`, the UNION over every entry listing the id.
///
/// One session accretes several conversation entries (a resume primer or a
/// re-hashed first message mints a new key), and the tags often sit on only
/// one of them. Emacs unions them (`decknix--agent-tags-resolve`); keeping
/// whichever entry came last made the CLI report such a session untagged, so
/// `--tag` lookups missed sessions the sidebar showed with that tag.
pub(crate) fn session_index(store: &Value) -> std::collections::HashMap<String, StoreSession> {
    let mut idx: std::collections::HashMap<String, StoreSession> = std::collections::HashMap::new();
    let Some(convs) = conversations(store) else { return idx };
    for entry in convs.values() {
        let Some(sessions) = entry.get("sessions").and_then(Value::as_array) else { continue };
        let tags = entry_tags(entry);
        let prs = str_array(entry, "reviewPr");
        let ws = entry.get("workspace").and_then(Value::as_str).filter(|w| !w.is_empty());
        let at = entry.get("lastAccessed").and_then(Value::as_str);
        for sid in sessions.iter().filter_map(Value::as_str) {
            let s = idx.entry(sid.to_string()).or_default();
            push_unique(&mut s.tags, &tags);
            push_unique(&mut s.review_prs, &prs);
            let newer = match (at, s.last_accessed.as_deref()) {
                (Some(a), Some(b)) => a > b,
                (Some(_), None) => true,
                _ => false,
            };
            if newer {
                s.last_accessed = at.map(str::to_string);
                if ws.is_some() {
                    s.workspace = ws.map(str::to_string);
                }
            }
            if s.workspace.is_none() {
                s.workspace = ws.map(str::to_string);
            }
        }
    }
    idx
}

/// `session-id -> tags` (unioned across sibling entries, see [`session_index`]).
pub(crate) fn session_tag_index(store: &Value) -> Map<String, Value> {
    session_index(store).into_iter().map(|(k, s)| (k, json!(s.tags))).collect()
}

/// Per-conversation model recorded for a session-id, if any.
fn store_model_for(store: &Value, sid: &str) -> Option<String> {
    conversations(store)?.values().find_map(|e| {
        let has = e
            .get("sessions")
            .and_then(Value::as_array)
            .map(|a| a.iter().any(|s| s.as_str() == Some(sid)))
            .unwrap_or(false);
        if has {
            e.get("model").and_then(Value::as_str).map(str::to_string)
        } else {
            None
        }
    })
}

// ---------------------------------------------------------------------------
// SessionMeta + Provider trait + registry
// ---------------------------------------------------------------------------

pub struct SessionMeta {
    id: String,
    provider: &'static str,
    workspace: Option<PathBuf>,
    first_message: String,
    mtime: SystemTime,
    path: PathBuf,
}

struct LaunchPlan {
    program: String,
    args: Vec<String>,
    cwd: PathBuf,
    /// Some when we pre-assigned the session id (so `new` can pre-tag it).
    session_id: Option<String>,
}

trait Provider {
    fn id(&self) -> &'static str;
    /// List sessions, scoped to `workspace` (None = every workspace).
    /// Returns (rows, truncated) — `truncated` is true when a scan cap dropped files.
    fn list(&self, workspace: Option<&Path>) -> (Vec<SessionMeta>, bool);
    /// (id, path) for every session file — filenames only, no content parse.
    fn session_files(&self) -> Vec<(String, PathBuf)>;
    /// Build the full meta for a single session file.
    fn meta_for(&self, id: &str, path: &Path) -> SessionMeta;
    /// The first-message string used for conv-key derivation (provider jq semantics).
    fn conv_key_message(&self, path: &Path) -> Option<String>;
    /// True when the session's content (best-effort) matches `re`.
    fn grep(&self, path: &Path, re: &Regex) -> bool;
    /// Command to resume `meta`.
    fn resume_cmd(&self, meta: &SessionMeta, model: Option<&str>) -> LaunchPlan;
    /// Command to start a new session in `workspace`.
    fn new_cmd(&self, workspace: &Path, model: Option<&str>, prompt: Option<&str>) -> LaunchPlan;
}

fn registry() -> Vec<Box<dyn Provider>> {
    vec![Box::new(ClaudeProvider), Box::new(AuggieProvider), Box::new(PiProvider)]
}

/// Resolve `--agent` to the providers it selects. "all" → every provider.
fn select_providers(agent: &str) -> Result<Vec<Box<dyn Provider>>> {
    let all = registry();
    if agent == "all" {
        return Ok(all);
    }
    let picked: Vec<Box<dyn Provider>> = all.into_iter().filter(|p| p.id() == agent).collect();
    if picked.is_empty() {
        bail!("unknown --agent '{}' (known: claude, auggie, pi, all)", agent);
    }
    Ok(picked)
}

fn one_provider(agent: &str) -> Result<Box<dyn Provider>> {
    registry()
        .into_iter()
        .find(|p| p.id() == agent)
        .ok_or_else(|| anyhow!("--agent must be a specific agent (claude, auggie or pi), got '{}'", agent))
}

// ---------------------------------------------------------------------------
// Claude provider
// ---------------------------------------------------------------------------

struct ClaudeProvider;

fn claude_projects() -> PathBuf {
    home().join(".claude/projects")
}

/// Readable first-user-message for display: first `type=="user"` text that is
/// non-empty and not a `<`-prefixed tool/command envelope; array parts joined.
fn claude_first_message_display(path: &Path) -> Option<String> {
    let content = fs::read_to_string(path).ok()?;
    for line in content.lines() {
        let v: Value = match serde_json::from_str(line) {
            Ok(v) => v,
            Err(_) => continue,
        };
        if v.get("type").and_then(Value::as_str) != Some("user") {
            continue;
        }
        let msg = v.get("message");
        let text = match msg.and_then(|m| m.get("content")).or(msg) {
            Some(Value::String(s)) => s.clone(),
            Some(Value::Array(parts)) => parts
                .iter()
                .filter(|p| p.get("type").and_then(Value::as_str) == Some("text"))
                .filter_map(|p| p.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join(" "),
            _ => continue,
        };
        let trimmed = text.trim();
        if !trimmed.is_empty() && !trimmed.starts_with('<') {
            return Some(trimmed.to_string());
        }
    }
    None
}

/// First-user-message EXACTLY as agent-shell's claude jq derives it (the first
/// non-empty user text block in document order — array → first `text` block,
/// NOT joined; string → the string — with NO `<`-skip, no trim). Used for conv-key.
fn claude_first_message_for_key(path: &Path) -> Option<String> {
    let content = fs::read_to_string(path).ok()?;
    for line in content.lines() {
        let v: Value = match serde_json::from_str(line) {
            Ok(v) => v,
            Err(_) => continue,
        };
        if v.get("type").and_then(Value::as_str) != Some("user") {
            continue;
        }
        match v.get("message").and_then(|m| m.get("content")) {
            Some(Value::String(s)) if !s.is_empty() => return Some(s.clone()),
            Some(Value::Array(parts)) => {
                for p in parts {
                    if p.get("type").and_then(Value::as_str) == Some("text") {
                        if let Some(t) = p.get("text").and_then(Value::as_str) {
                            if !t.is_empty() {
                                return Some(t.to_string());
                            }
                        }
                    }
                }
            }
            _ => {}
        }
    }
    None
}

/// Launch cwd a claude transcript recorded (its `cwd` field).
fn claude_cwd(path: &Path) -> Option<PathBuf> {
    let content = fs::read_to_string(path).ok()?;
    for line in content.lines() {
        if let Ok(v) = serde_json::from_str::<Value>(line) {
            if let Some(cwd) = v.get("cwd").and_then(Value::as_str) {
                return Some(PathBuf::from(cwd));
            }
        }
    }
    None
}

fn mtime_of(path: &Path) -> SystemTime {
    fs::metadata(path).and_then(|m| m.modified()).unwrap_or(SystemTime::UNIX_EPOCH)
}

impl Provider for ClaudeProvider {
    fn id(&self) -> &'static str {
        "claude"
    }

    fn list(&self, workspace: Option<&Path>) -> (Vec<SessionMeta>, bool) {
        let projects = claude_projects();
        // Directories to scan: one slug dir when scoped, else every project dir.
        let dirs: Vec<PathBuf> = match workspace {
            Some(ws) => vec![projects.join(slug(&ws.to_string_lossy()))],
            None => fs::read_dir(&projects)
                .into_iter()
                .flatten()
                .flatten()
                .map(|e| e.path())
                .filter(|p| p.is_dir())
                .collect(),
        };
        let mut rows = Vec::new();
        for dir in dirs {
            for (id, path) in jsonl_files(&dir) {
                rows.push(self.meta_for(&id, &path));
            }
        }
        (rows, false)
    }

    fn session_files(&self) -> Vec<(String, PathBuf)> {
        let projects = claude_projects();
        let mut out = Vec::new();
        if let Ok(dirs) = fs::read_dir(&projects) {
            for d in dirs.flatten() {
                if d.path().is_dir() {
                    out.extend(jsonl_files(&d.path()));
                }
            }
        }
        out
    }

    fn meta_for(&self, id: &str, path: &Path) -> SessionMeta {
        SessionMeta {
            id: id.to_string(),
            provider: "claude",
            workspace: claude_cwd(path),
            first_message: claude_first_message_display(path).unwrap_or_else(|| "(no prompt)".into()),
            mtime: mtime_of(path),
            path: path.to_path_buf(),
        }
    }

    fn conv_key_message(&self, path: &Path) -> Option<String> {
        claude_first_message_for_key(path)
    }

    fn grep(&self, path: &Path, re: &Regex) -> bool {
        fs::read_to_string(path).map(|s| re.is_match(&s)).unwrap_or(false)
    }

    fn resume_cmd(&self, meta: &SessionMeta, _model: Option<&str>) -> LaunchPlan {
        // claude replays model over ACP; the terminal CLI uses its own default.
        LaunchPlan {
            program: "claude".into(),
            args: vec!["--resume".into(), meta.id.clone()],
            cwd: meta.workspace.clone().unwrap_or_else(|| std::env::current_dir().unwrap_or_default()),
            session_id: None,
        }
    }

    fn new_cmd(&self, workspace: &Path, model: Option<&str>, prompt: Option<&str>) -> LaunchPlan {
        let uuid = new_uuid_v4().unwrap_or_default();
        let mut args = vec!["--session-id".into(), uuid.clone()];
        if let Some(m) = model {
            args.push("--model".into());
            args.push(m.into());
        }
        if let Some(p) = prompt {
            if !p.is_empty() {
                args.push(p.into());
            }
        }
        LaunchPlan { program: "claude".into(), args, cwd: workspace.to_path_buf(), session_id: Some(uuid) }
    }
}

/// (stem, path) for every `*.jsonl` in a directory.
fn jsonl_files(dir: &Path) -> Vec<(String, PathBuf)> {
    let mut out = Vec::new();
    if let Ok(entries) = fs::read_dir(dir) {
        for e in entries.flatten() {
            let path = e.path();
            if path.extension().and_then(|x| x.to_str()) == Some("jsonl") {
                if let Some(stem) = path.file_stem().and_then(|s| s.to_str()) {
                    out.push((stem.to_string(), path));
                }
            }
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Auggie provider (bounded prefix parsing of large session files)
// ---------------------------------------------------------------------------

struct AuggieProvider;

fn auggie_dir() -> PathBuf {
    home().join(".augment/sessions")
}

/// Read up to `n` bytes from the start of a file.
fn read_prefix(path: &Path, n: usize) -> Option<Vec<u8>> {
    let mut f = fs::File::open(path).ok()?;
    let mut buf = vec![0u8; n];
    let mut filled = 0;
    while filled < n {
        match f.read(&mut buf[filled..]) {
            Ok(0) => break,
            Ok(k) => filled += k,
            Err(_) => break,
        }
    }
    buf.truncate(filled);
    Some(buf)
}

/// Decode a JSON string literal starting at `b[start] == '"'`; returns the
/// decoded value and the index just past the closing quote. `None` if the quote
/// is unterminated within the buffer (a truncated prefix).
fn parse_json_string(b: &[u8], start: usize) -> Option<(String, usize)> {
    let mut i = start + 1;
    let mut out: Vec<u8> = Vec::new();
    while i < b.len() {
        match b[i] {
            b'"' => return Some((String::from_utf8_lossy(&out).into_owned(), i + 1)),
            b'\\' => {
                i += 1;
                if i >= b.len() {
                    return None;
                }
                match b[i] {
                    b'"' => out.push(b'"'),
                    b'\\' => out.push(b'\\'),
                    b'/' => out.push(b'/'),
                    b'n' => out.push(b'\n'),
                    b't' => out.push(b'\t'),
                    b'r' => out.push(b'\r'),
                    b'b' => out.push(0x08),
                    b'f' => out.push(0x0C),
                    b'u' => {
                        if i + 4 >= b.len() {
                            return None;
                        }
                        let hex = std::str::from_utf8(&b[i + 1..i + 5]).ok()?;
                        if let Some(ch) = u32::from_str_radix(hex, 16).ok().and_then(char::from_u32) {
                            let mut tmp = [0u8; 4];
                            out.extend_from_slice(ch.encode_utf8(&mut tmp).as_bytes());
                        }
                        i += 4;
                    }
                    _ => return None,
                }
                i += 1;
            }
            c => {
                out.push(c);
                i += 1;
            }
        }
    }
    None
}

/// Every JSON string value that follows a `"key":` in `buf`, in order. Used to
/// pull `request_message` / workspace fields out of a bounded prefix.
fn json_string_values_after(buf: &[u8], key: &str) -> Vec<String> {
    let needle = format!("\"{}\"", key);
    let nb = needle.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i + nb.len() <= buf.len() {
        if &buf[i..i + nb.len()] == nb {
            let mut j = i + nb.len();
            while j < buf.len() && (buf[j] as char).is_whitespace() {
                j += 1;
            }
            if j < buf.len() && buf[j] == b':' {
                j += 1;
                while j < buf.len() && (buf[j] as char).is_whitespace() {
                    j += 1;
                }
                if j < buf.len() && buf[j] == b'"' {
                    if let Some((s, end)) = parse_json_string(buf, j) {
                        out.push(s);
                        i = end;
                        continue;
                    }
                }
            }
            i = j;
        } else {
            i += 1;
        }
    }
    out
}

/// First-user-message EXACTLY as agent-shell's auggie jq derives it: the first
/// `chatHistory[].exchange.request_message` that is non-null, non-empty, and not
/// `⚠`-prefixed. Read from a bounded prefix.
fn auggie_first_message(path: &Path) -> Option<String> {
    let buf = read_prefix(path, AUGGIE_PREFIX_BYTES)?;
    json_string_values_after(&buf, "request_message")
        .into_iter()
        .find(|s| !s.is_empty() && !s.starts_with(AUGGIE_WARN_PREFIX))
}

/// Workspace an auggie session recorded, from its first exchange's IDE state.
/// Prefers the concrete cwd, then repository/folder roots.
fn auggie_workspace(path: &Path) -> Option<PathBuf> {
    let buf = read_prefix(path, AUGGIE_PREFIX_BYTES)?;
    for key in ["current_working_directory", "repository_root", "folder_root"] {
        if let Some(p) = json_string_values_after(&buf, key).into_iter().find(|s| s.starts_with('/')) {
            return Some(PathBuf::from(p));
        }
    }
    None
}

/// (stem, path, mtime) for auggie session files, newest first.
fn auggie_files_sorted() -> Vec<(String, PathBuf, SystemTime)> {
    let mut files: Vec<(String, PathBuf, SystemTime)> = Vec::new();
    if let Ok(entries) = fs::read_dir(auggie_dir()) {
        for e in entries.flatten() {
            let path = e.path();
            if path.extension().and_then(|x| x.to_str()) == Some("json") {
                if let Some(stem) = path.file_stem().and_then(|s| s.to_str()) {
                    let mtime = e.metadata().and_then(|m| m.modified()).unwrap_or(SystemTime::UNIX_EPOCH);
                    files.push((stem.to_string(), path, mtime));
                }
            }
        }
    }
    files.sort_by(|a, b| b.2.cmp(&a.2));
    files
}

impl Provider for AuggieProvider {
    fn id(&self) -> &'static str {
        "auggie"
    }

    fn list(&self, workspace: Option<&Path>) -> (Vec<SessionMeta>, bool) {
        let files = auggie_files_sorted();
        let truncated = files.len() > AUGGIE_SCAN_CAP;
        let want = workspace.map(canonical);
        let mut rows = Vec::new();
        for (id, path, mtime) in files.into_iter().take(AUGGIE_SCAN_CAP) {
            let ws = auggie_workspace(&path);
            if let Some(target) = &want {
                if ws.as_ref().map(|w| canonical(w)) != Some(target.clone()) {
                    continue;
                }
            }
            let first = auggie_first_message(&path).unwrap_or_else(|| "(no prompt)".into());
            rows.push(SessionMeta {
                id,
                provider: "auggie",
                workspace: ws,
                first_message: first,
                mtime,
                path,
            });
        }
        (rows, truncated)
    }

    fn session_files(&self) -> Vec<(String, PathBuf)> {
        auggie_files_sorted().into_iter().map(|(id, p, _)| (id, p)).collect()
    }

    fn meta_for(&self, id: &str, path: &Path) -> SessionMeta {
        SessionMeta {
            id: id.to_string(),
            provider: "auggie",
            workspace: auggie_workspace(path),
            first_message: auggie_first_message(path).unwrap_or_else(|| "(no prompt)".into()),
            mtime: mtime_of(path),
            path: path.to_path_buf(),
        }
    }

    fn conv_key_message(&self, path: &Path) -> Option<String> {
        auggie_first_message(path)
    }

    fn grep(&self, path: &Path, re: &Regex) -> bool {
        // Best-effort: auggie files can be hundreds of MB, so search the prefix.
        read_prefix(path, AUGGIE_PREFIX_BYTES)
            .map(|b| re.is_match(&String::from_utf8_lossy(&b)))
            .unwrap_or(false)
    }

    fn resume_cmd(&self, meta: &SessionMeta, model: Option<&str>) -> LaunchPlan {
        let cwd = meta.workspace.clone().unwrap_or_else(|| std::env::current_dir().unwrap_or_default());
        let mut args = vec!["--resume".into(), meta.id.clone()];
        // auggie pins the model on the command line on resume.
        if let Some(m) = model {
            args.push("--model".into());
            args.push(m.into());
        }
        args.push("--workspace-root".into());
        args.push(cwd.to_string_lossy().into_owned());
        LaunchPlan { program: "auggie".into(), args, cwd, session_id: None }
    }

    fn new_cmd(&self, workspace: &Path, model: Option<&str>, prompt: Option<&str>) -> LaunchPlan {
        // auggie has no --session-id, so we cannot pre-assign/pre-tag an id.
        let mut args =
            vec!["--workspace-root".into(), workspace.to_string_lossy().into_owned()];
        if let Some(m) = model {
            args.push("--model".into());
            args.push(m.into());
        }
        if let Some(p) = prompt {
            if !p.is_empty() {
                args.push(p.into());
            }
        }
        LaunchPlan { program: "auggie".into(), args, cwd: workspace.to_path_buf(), session_id: None }
    }
}

// ---------------------------------------------------------------------------
// Pi provider
// ---------------------------------------------------------------------------

/// pi keeps `~/.pi/agent/sessions/<slug>/<timestamp>_<uuid>.jsonl`. Its
/// sessions carry tags in the shared store like any other, but `list` and
/// `resume` only knew claude and auggie, so a pi coordinator was invisible
/// to `--tag` lookups that found its claude peers.
struct PiProvider;

fn pi_files() -> Vec<(String, PathBuf)> {
    arch_providers()
        .into_iter()
        .filter(|ap| ap.id == "pi")
        .flat_map(|ap| arch_enumerate(&ap, None))
        .map(|f| (f.id, f.path))
        .collect()
}

impl Provider for PiProvider {
    fn id(&self) -> &'static str {
        "pi"
    }

    fn list(&self, workspace: Option<&Path>) -> (Vec<SessionMeta>, bool) {
        let want = workspace.map(canonical);
        let rows = pi_files()
            .into_iter()
            .map(|(id, path)| self.meta_for(&id, &path))
            .filter(|m| match &want {
                None => true,
                Some(w) => m.workspace.as_deref().map(canonical).as_ref() == Some(w),
            })
            .collect();
        (rows, false)
    }

    fn session_files(&self) -> Vec<(String, PathBuf)> {
        pi_files()
    }

    fn meta_for(&self, id: &str, path: &Path) -> SessionMeta {
        SessionMeta {
            id: id.to_string(),
            provider: "pi",
            workspace: pi_cwd(path),
            first_message: pi_first_message(path).unwrap_or_else(|| "(no prompt)".into()),
            mtime: mtime_of(path),
            path: path.to_path_buf(),
        }
    }

    fn conv_key_message(&self, path: &Path) -> Option<String> {
        pi_first_message(path)
    }

    fn grep(&self, path: &Path, re: &Regex) -> bool {
        fs::read_to_string(path).map(|s| re.is_match(&s)).unwrap_or(false)
    }

    fn resume_cmd(&self, meta: &SessionMeta, model: Option<&str>) -> LaunchPlan {
        let mut args = vec!["--session".into(), meta.path.to_string_lossy().into_owned()];
        if let Some(m) = model {
            args.push("--model".into());
            args.push(m.into());
        }
        LaunchPlan {
            program: "pi".into(),
            args,
            cwd: meta.workspace.clone().unwrap_or_else(|| std::env::current_dir().unwrap_or_default()),
            session_id: None,
        }
    }

    fn new_cmd(&self, workspace: &Path, model: Option<&str>, prompt: Option<&str>) -> LaunchPlan {
        let mut args = Vec::new();
        if let Some(m) = model {
            args.push("--model".into());
            args.push(m.into());
        }
        if let Some(p) = prompt.filter(|p| !p.is_empty()) {
            args.push(p.into());
        }
        LaunchPlan { program: "pi".into(), args, cwd: workspace.to_path_buf(), session_id: None }
    }
}

fn canonical(p: &Path) -> PathBuf {
    p.canonicalize().unwrap_or_else(|_| p.to_path_buf())
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

fn resolve_workspace(workspace: &Option<String>) -> Result<PathBuf> {
    let raw = match workspace {
        Some(w) => {
            if let Some(rest) = w.strip_prefix("~/") {
                home().join(rest)
            } else {
                PathBuf::from(w)
            }
        }
        None => std::env::current_dir()?,
    };
    Ok(canonical(&raw))
}

fn now_iso() -> String {
    chrono::Utc::now().format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string()
}

fn fmt_mtime(t: SystemTime) -> String {
    let utc: chrono::DateTime<chrono::Utc> = t.into();
    utc.with_timezone(&chrono::Local).format("%Y-%m-%d %H:%M").to_string()
}

fn short(id: &str) -> &str {
    id.get(..8).unwrap_or(id)
}

fn tags_for(idx: &Map<String, Value>, id: &str) -> Vec<String> {
    idx.get(id)
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
        .unwrap_or_default()
}

/// Parse an ISO-8601/RFC-3339 timestamp to `SystemTime` (epoch on failure).
fn iso_to_systemtime(s: &str) -> SystemTime {
    chrono::DateTime::parse_from_rfc3339(s)
        .map(|dt| dt.into())
        .unwrap_or(SystemTime::UNIX_EPOCH)
}

/// A unified display row for active + archived sessions.
struct Row {
    id: String,
    agent: String,
    workspace: Option<String>,
    first_message: String,
    mtime: SystemTime,
    tags: Vec<String>,
    archived: bool,
    /// active-only: for content grep.
    path: Option<PathBuf>,
    provider: Option<&'static str>,
}

/// Metas for only the sessions whose tags match, filtering on filenames and
/// the store before reading any transcript: a full `list --all` parses every
/// transcript and was timing out agent shells.
fn tagged_metas(p: &dyn Provider, idx: &Map<String, Value>, tags: &[String], ws: Option<&Path>) -> Vec<SessionMeta> {
    let want = ws.map(canonical);
    p.session_files()
        .into_iter()
        .filter(|(id, _)| session_lookup::tags_match(tags, &tags_for(idx, id)))
        .map(|(id, path)| p.meta_for(&id, &path))
        .filter(|m| match &want {
            None => true,
            Some(w) => m.workspace.as_deref().map(canonical).as_ref() == Some(w),
        })
        .collect()
}

#[allow(clippy::too_many_arguments)]
fn cmd_list(
    paths: &Paths,
    agent: &str,
    workspace: Option<String>,
    all: bool,
    tags: Vec<String>,
    grep: Option<String>,
    since: Option<String>,
    limit: Option<usize>,
    archived: bool,
    include_archived: bool,
    json: bool,
) -> Result<()> {
    let store = load_store(&paths.store)?;
    let idx = session_tag_index(&store);
    let re = match &grep {
        Some(p) => Some(Regex::new(p).map_err(|e| anyhow!("invalid --grep {:?}: {}", p, e))?),
        None => None,
    };
    let min_since = match &since {
        Some(s) => Some(crate::parse_duration(s)?),
        None => None,
    };
    let now = SystemTime::now();

    // Active providers: lenient filter (unknown/archive-only agents like pi just
    // contribute no active rows rather than erroring).
    let providers: Vec<Box<dyn Provider>> = if archived {
        Vec::new()
    } else {
        registry().into_iter().filter(|p| agent == "all" || p.id() == agent).collect()
    };

    let mut rows: Vec<Row> = Vec::new();

    // -- active --
    if !archived {
        // A tag or content search names a session, not a directory: scoping
        // it to the cwd silently missed sessions in worktrees and siblings.
        let everywhere = all || (workspace.is_none() && (!tags.is_empty() || grep.is_some()));
        let ws = if everywhere { None } else { Some(resolve_workspace(&workspace)?) };
        for p in &providers {
            let (r, truncated) = if tags.is_empty() {
                p.list(ws.as_deref())
            } else {
                (tagged_metas(p.as_ref(), &idx, &tags, ws.as_deref()), false)
            };
            if truncated {
                eprintln!(
                    "note: {} has more than {} sessions; showing the newest {} (use --workspace to narrow)",
                    p.id(), AUGGIE_SCAN_CAP, AUGGIE_SCAN_CAP
                );
            }
            for m in r {
                rows.push(Row {
                    tags: tags_for(&idx, &m.id),
                    id: m.id,
                    agent: m.provider.to_string(),
                    workspace: m.workspace.map(|w| w.to_string_lossy().into_owned()),
                    first_message: m.first_message,
                    mtime: m.mtime,
                    archived: false,
                    path: Some(m.path),
                    provider: Some(m.provider),
                });
            }
        }
    }

    // -- archived (from the index; no decompression) --
    if archived || include_archived {
        let root = session_archive::archive_root();
        let entries = if agent == "all" {
            session_archive::read_all_indexes(&root)
        } else {
            session_archive::read_index(&root, agent)
        };
        for e in entries {
            rows.push(Row {
                id: e.id,
                agent: e.provider,
                workspace: e.workspace,
                first_message: e.first_message.unwrap_or_else(|| "(no prompt)".into()),
                mtime: iso_to_systemtime(&e.modified),
                tags: e.tags,
                archived: true,
                path: None,
                provider: None,
            });
        }
    }

    rows.retain(|r| {
        if !tags.is_empty() && !session_lookup::tags_match(&tags, &r.tags) {
            return false;
        }
        if let Some(re) = &re {
            let hit = if r.archived {
                // archived files are compressed; best-effort match on the first message.
                re.is_match(&r.first_message)
            } else {
                match (r.provider, &r.path) {
                    (Some(pid), Some(path)) => providers
                        .iter()
                        .find(|p| p.id() == pid)
                        .map(|p| p.grep(path, re))
                        .unwrap_or(false),
                    _ => false,
                }
            };
            if !hit {
                return false;
            }
        }
        if let Some(min) = min_since {
            if now.duration_since(r.mtime).map(|d| d > min).unwrap_or(true) {
                return false;
            }
        }
        true
    });
    rows.sort_by(|a, b| b.mtime.cmp(&a.mtime));
    if let Some(n) = limit {
        rows.truncate(n);
    }

    if json {
        let arr: Vec<Value> = rows
            .iter()
            .map(|r| {
                json!({
                    "id": r.id,
                    "agent": r.agent,
                    "archived": r.archived,
                    "workspace": r.workspace,
                    "tags": r.tags,
                    "firstMessage": r.first_message,
                    "lastModified": fmt_mtime(r.mtime),
                })
            })
            .collect();
        println!("{}", serde_json::to_string_pretty(&arr)?);
        return Ok(());
    }

    if rows.is_empty() {
        eprintln!("No sessions found.");
        return Ok(());
    }
    for r in &rows {
        let glyph = if r.archived {
            "z"
        } else {
            match r.agent.as_str() {
                "claude" => "C",
                "auggie" => "A",
                "pi" => "P",
                _ => "?",
            }
        };
        let tagstr = if r.tags.is_empty() { String::new() } else { format!("[{}] ", r.tags.join(",")) };
        let prompt: String = r.first_message.chars().take(64).collect::<String>().replace('\n', " ");
        println!(
            "{} {}  {}  {}{}",
            crate::styled_str(glyph, &[crate::Style::Dim]),
            crate::styled_str(&fmt_mtime(r.mtime), &[crate::Style::Dim]),
            crate::styled_str(short(&r.id), &[crate::Style::Cyan]),
            crate::styled_str(&tagstr, &[crate::Style::Yellow]),
            prompt,
        );
    }
    Ok(())
}

/// A located session file (by filename) plus which provider owns it.
struct Located {
    provider_id: &'static str,
    id: String,
    path: PathBuf,
}

/// Resolve an id/prefix to exactly one session across the selected providers,
/// matching filenames only (cheap).
fn locate_id(providers: &[Box<dyn Provider>], id: &str) -> Result<Located> {
    let mut exact: Vec<Located> = Vec::new();
    let mut prefix: Vec<Located> = Vec::new();
    for p in providers {
        for (sid, path) in p.session_files() {
            if sid == id {
                exact.push(Located { provider_id: p.id(), id: sid, path });
            } else if sid.starts_with(id) {
                prefix.push(Located { provider_id: p.id(), id: sid, path });
            }
        }
    }
    if exact.len() == 1 {
        return Ok(exact.pop().unwrap());
    }
    match prefix.len() {
        1 => Ok(prefix.pop().unwrap()),
        0 => bail!("no session matches id/prefix '{}'", id),
        _ => {
            let mut msg = format!("ambiguous id/prefix '{}' matches {} sessions:\n", id, prefix.len());
            for l in prefix.iter().take(12) {
                msg.push_str(&format!("  [{}] {}\n", l.provider_id, l.id));
            }
            bail!(msg)
        }
    }
}

/// [`locate_id`], falling back to the shared resolver (tags, buffer name)
/// when TARGET is not an id or id prefix of any transcript.
fn locate_or_resolve(providers: &[Box<dyn Provider>], target: &str) -> Result<Located> {
    match locate_id(providers, target) {
        Ok(l) => Ok(l),
        Err(e) if looks_like_uuid(target) => Err(e),
        Err(e) if target.len() >= 6 && target.bytes().all(|c| c.is_ascii_hexdigit() || c == b'-') => Err(e),
        Err(_) => locate_id(providers, &session_lookup::resolve_saved_id(target)?),
    }
}

#[allow(clippy::too_many_arguments)]
fn cmd_resume(
    paths: &Paths,
    agent: &str,
    id: Option<String>,
    tags: Vec<String>,
    last: bool,
    workspace: Option<String>,
    all: bool,
    print: bool,
) -> Result<()> {
    let store = load_store(&paths.store)?;
    let providers = select_providers(agent)?;

    let (provider, meta) = if let Some(id) = &id {
        let loc = locate_or_resolve(&providers, id)?;
        let p = providers.iter().find(|p| p.id() == loc.provider_id).unwrap();
        (p, p.meta_for(&loc.id, &loc.path))
    } else if !tags.is_empty() || last {
        // Scan the selected providers in scope and pick the newest match.
        let idx = session_tag_index(&store);
        let ws = if all { None } else { Some(resolve_workspace(&workspace)?) };
        let mut best: Option<(&Box<dyn Provider>, SessionMeta)> = None;
        for p in &providers {
            let (rows, _) = p.list(ws.as_deref());
            for m in rows {
                if !tags.is_empty() {
                    if !session_lookup::tags_match(&tags, &tags_for(&idx, &m.id)) {
                        continue;
                    }
                }
                let newer = best.as_ref().map(|(_, b)| m.mtime > b.mtime).unwrap_or(true);
                if newer {
                    best = Some((p, m));
                }
            }
        }
        let (p, m) = best.ok_or_else(|| anyhow!("no session matches the given tag(s) in scope"))?;
        (p, m)
    } else {
        bail!("specify a session id, --tag <t>, or --last");
    };

    let model = store_model_for(&store, &meta.id);
    let plan = provider.resume_cmd(&meta, model.as_deref());
    dispatch(plan, print)
}

fn cmd_new(
    paths: &Paths,
    agent: &str,
    tags: Vec<String>,
    workspace: Option<String>,
    model: Option<String>,
    thinking: Option<String>,
    print: bool,
    prompt: Vec<String>,
) -> Result<()> {
    if let Some(why) = thinking.as_deref().and_then(session_lifecycle::spawn_thinking_refusal) {
        bail!(why);
    }
    let provider = one_provider(agent)?;
    let ws = resolve_workspace(&workspace)?;
    let prompt_str = prompt.join(" ");
    let prompt_opt = if prompt_str.is_empty() { None } else { Some(prompt_str.as_str()) };
    let mut plan = provider.new_cmd(&ws, model.as_deref(), prompt_opt);
    if agent == "pi" {
        if let Some(ref th) = thinking {
            // Insert `--thinking <level>` before the positional prompt (if any)
            let insert_at = if prompt_opt.is_some() && !plan.args.is_empty() {
                plan.args.len() - 1
            } else {
                plan.args.len()
            };
            plan.args.insert(insert_at, th.clone());
            plan.args.insert(insert_at, "--thinking".into());
        }
    }

    // Pre-tag only when the provider gave us a session id AND we have a prompt to key.
    if !tags.is_empty() {
        match (&plan.session_id, prompt_opt) {
            (Some(uuid), Some(p)) => {
                let mut store = load_store(&paths.store)?;
                if !conv_key_writes_ok(&store) {
                    eprintln!("note: store _canonicalKeyVersion differs from this decknix; starting untagged (update decknix).");
                } else if let Some(key) = conv_key(p) {
                    upsert_conversation(&mut store, &key, uuid, &tags, &model, &ws.to_string_lossy());
                    save_store(&paths.store, &store)?;
                }
            }
            _ => {
                eprintln!(
                    "note: {} can't pre-tag this session (needs a pre-assignable id + an initial prompt).\n      after the first message, run: decknix session tag <id> --add {}",
                    provider.id(),
                    tags.join(" --add ")
                );
            }
        }
    }
    dispatch(plan, print)
}

fn upsert_conversation(
    store: &mut Value,
    key: &str,
    uuid: &str,
    tags: &[String],
    model: &Option<String>,
    workspace: &str,
) {
    let convs = conversations_mut(store);
    let canonical = {
        let snapshot = convs.clone();
        resolve_merged(&snapshot, key)
    };
    let entry = convs.entry(canonical).or_insert_with(|| json!({})).as_object_mut().unwrap();

    let mut merged: Vec<String> = entry
        .get("tags")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    for t in tags {
        if !merged.iter().any(|x| x == t) {
            merged.push(t.clone());
        }
    }
    entry.insert("tags".into(), json!(merged));

    let mut sessions: Vec<String> = entry
        .get("sessions")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    if !sessions.iter().any(|s| s == uuid) {
        sessions.push(uuid.to_string());
    }
    entry.insert("sessions".into(), json!(sessions));

    if let Some(m) = model {
        entry.insert("model".into(), json!(m));
    }
    let ws = if workspace.ends_with('/') { workspace.to_string() } else { format!("{}/", workspace) };
    entry.insert("workspace".into(), json!(ws));
    entry.insert("lastAccessed".into(), json!(now_iso()));
}

fn cmd_tag(paths: &Paths, agent: &str, id: String, add: Vec<String>, remove: Vec<String>) -> Result<()> {
    if add.is_empty() && remove.is_empty() {
        bail!("nothing to do: pass --add <tag> and/or --remove <tag>");
    }
    let mut store = load_store(&paths.store)?;
    let providers = select_providers(agent)?;

    let (full_id, provider_id, path) = match locate_or_resolve(&providers, &id) {
        Ok(l) => (l.id, Some(l.provider_id), Some(l.path)),
        Err(_) if looks_like_uuid(&id) => (id.clone(), None, None),
        Err(e) => return Err(e),
    };

    let owning_key = conversations(&store).and_then(|convs| {
        convs.iter().find_map(|(k, e)| {
            let has = e
                .get("sessions")
                .and_then(Value::as_array)
                .map(|a| a.iter().any(|s| s.as_str() == Some(full_id.as_str())))
                .unwrap_or(false);
            if has { Some(k.clone()) } else { None }
        })
    });

    let key = match owning_key {
        Some(k) => k,
        None => mint_conv_key(&store, &providers, provider_id, path, &full_id)?,
    };

    {
        let convs = conversations_mut(&mut store);
        let entry = convs.entry(key.clone()).or_insert_with(|| json!({})).as_object_mut().unwrap();
        let mut tags: Vec<String> = entry
            .get("tags")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
            .unwrap_or_default();
        for t in &add {
            if !tags.iter().any(|x| x == t) {
                tags.push(t.clone());
            }
        }
        tags.retain(|t| !remove.iter().any(|r| r == t));
        entry.insert("tags".into(), json!(tags));

        let mut sessions: Vec<String> = entry
            .get("sessions")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
            .unwrap_or_default();
        if !sessions.iter().any(|s| s == &full_id) {
            sessions.push(full_id.clone());
            entry.insert("sessions".into(), json!(sessions));
        }
    }

    save_store(&paths.store, &store)?;
    let final_tags = conversations(&store).and_then(|c| c.get(&key)).map(entry_tags).unwrap_or_default();
    println!("{}  tags: [{}]", short(&full_id), final_tags.join(","));
    Ok(())
}

/// The conversation key a session with no entry yet would be filed under,
/// derived from its transcript's first user message as Emacs derives it.
fn mint_conv_key(
    store: &Value,
    providers: &[Box<dyn Provider>],
    provider_id: Option<&str>,
    path: Option<PathBuf>,
    full_id: &str,
) -> Result<String> {
    if !conv_key_writes_ok(store) {
        bail!("store _canonicalKeyVersion differs from this decknix; cannot mint a new conversation entry (update decknix)");
    }
    let path = path.ok_or_else(|| anyhow!("session '{}' has no transcript to derive a conversation key from", full_id))?;
    let provider = providers
        .iter()
        .find(|p| Some(p.id()) == provider_id)
        .ok_or_else(|| anyhow!("could not determine the agent that owns '{}'", full_id))?;
    let first = provider
        .conv_key_message(&path)
        .ok_or_else(|| anyhow!("cannot read a first user message for '{}'", full_id))?;
    let key = conv_key(&first).ok_or_else(|| anyhow!("empty first message; cannot key conversation"))?;
    let convs = conversations(store).cloned().unwrap_or_default();
    Ok(resolve_merged(&convs, &key))
}

// ---------------------------------------------------------------------------
// link-pr
// ---------------------------------------------------------------------------

/// `(owner, repo, number)` of a GitHub PR URL; any trailing path (`/files`)
/// or query is ignored.
fn parse_pr_url(url: &str) -> Option<(String, String, u64)> {
    let re = Regex::new(r"^https?://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/pull/([0-9]+)(?:[/?#].*)?$").ok()?;
    let c = re.captures(url.trim())?;
    Some((c[1].to_string(), c[2].to_string(), c[3].parse().ok()?))
}

/// The conversation entry Emacs files SESSION-ID under, mirroring
/// `decknix--agent-conv-key-scan-for-session-id`: of the entries listing
/// it, one carrying metadata (broker key, tags, model, mode), most recently
/// accessed first; else the first by key. A session accretes several
/// entries (a resume primer mints a new key), and a link on the entry the
/// sidebar does not read is invisible.
fn owning_conv_key(store: &Value, session_id: &str) -> Option<String> {
    let convs = conversations(store)?;
    let mut listing: Vec<(&String, &Value)> = convs
        .iter()
        .filter(|(_, e)| {
            e.get("sessions")
                .and_then(Value::as_array)
                .map(|a| a.iter().any(|s| s.as_str() == Some(session_id)))
                .unwrap_or(false)
        })
        .collect();
    listing.sort_by(|a, b| a.0.cmp(b.0));
    let has_meta = |e: &Value| {
        ["brokerKey", "tags", "model", "mode"].iter().any(|k| match e.get(*k) {
            None | Some(Value::Null) => false,
            Some(Value::Array(a)) => !a.is_empty(),
            Some(Value::String(s)) => !s.is_empty(),
            Some(_) => true,
        })
    };
    let last = |e: &Value| e.get("lastAccessed").and_then(Value::as_str).unwrap_or("").to_string();
    listing
        .iter()
        .filter(|(_, e)| has_meta(e))
        .max_by(|a, b| last(a.1).cmp(&last(b.1)).then_with(|| b.0.cmp(a.0)))
        .or_else(|| listing.first())
        .map(|(k, _)| (*k).clone())
}

/// Add a PR link to conversation KEY (listing SESSION-ID), the same record
/// `decknix--agent-link-pr` writes. False, and nothing changed, when the PR
/// is already linked there in any form, so a manual link is never replaced.
fn link_pr_in_store(store: &mut Value, key: &str, session_id: &str, url: &str, added: &str, linked_at: &str) -> bool {
    let Some((owner, repo, number)) = parse_pr_url(url) else { return false };
    let same_pr = |rec: &Value| {
        rec.get("type").and_then(Value::as_str) != Some("repo")
            && rec
                .get("url")
                .and_then(Value::as_str)
                .and_then(parse_pr_url)
                .map(|(o, r, n)| o.eq_ignore_ascii_case(&owner) && r.eq_ignore_ascii_case(&repo) && n == number)
                .unwrap_or(false)
    };
    let convs = conversations_mut(store);
    let entry = convs.entry(key.to_string()).or_insert_with(|| json!({}));
    let Some(entry) = entry.as_object_mut() else { return false };
    let links = entry.entry("linked_prs").or_insert_with(|| json!([]));
    if !links.is_array() {
        *links = json!([]);
    }
    let links = links.as_array_mut().unwrap();
    if links.iter().any(same_pr) {
        return false;
    }
    links.push(json!({
        "url": format!("https://github.com/{}/{}/pull/{}", owner, repo, number),
        "type": "authored",
        "added": added,
        "linked_at": linked_at,
    }));
    let sessions = entry.entry("sessions").or_insert_with(|| json!([]));
    if let Some(a) = sessions.as_array_mut() {
        if !a.iter().any(|s| s.as_str() == Some(session_id)) {
            a.push(json!(session_id));
        }
    }
    true
}

fn cmd_link_pr(paths: &Paths, agent: &str, session: &str, url: &str, added: &str) -> Result<()> {
    if !matches!(added, "auto" | "hook" | "manual") {
        bail!("--added must be auto, hook or manual (got '{}')", added);
    }
    if parse_pr_url(url).is_none() {
        bail!("not a GitHub PR URL: {}", url);
    }
    let mut store = load_store(&paths.store)?;
    let providers = select_providers(agent)?;
    // A session the store knows is linkable without its transcript: the
    // hook passes a full id, and a tag resolves to one through the store.
    let (full_id, provider_id, path) = match locate_or_resolve(&providers, session) {
        Ok(l) => (l.id, Some(l.provider_id), Some(l.path)),
        Err(_) if looks_like_uuid(session) => (session.to_string(), None, None),
        Err(e) => match session_lookup::resolve_saved_id(session) {
            Ok(id) if looks_like_uuid(&id) => (id, None, None),
            _ => return Err(e),
        },
    };
    let key = match owning_conv_key(&store, &full_id) {
        Some(k) => k,
        None => mint_conv_key(&store, &providers, provider_id, path, &full_id)?,
    };
    let now = chrono::Utc::now().format("%Y-%m-%dT%H:%M:%SZ").to_string();
    if link_pr_in_store(&mut store, &key, &full_id, url, added, &now) {
        save_store(&paths.store, &store)?;
        println!("{}  linked {}", short(&full_id), url);
    } else {
        println!("{}  already linked {}", short(&full_id), url);
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Launch (exec or print)
// ---------------------------------------------------------------------------

fn dispatch(plan: LaunchPlan, print: bool) -> Result<()> {
    if print {
        let args: Vec<String> = plan.args.iter().map(|a| shell_quote(a)).collect();
        println!("cd {} && {} {}", shell_quote(&plan.cwd.to_string_lossy()), plan.program, args.join(" "));
        return Ok(());
    }
    use std::os::unix::process::CommandExt;
    let err = std::process::Command::new(&plan.program).current_dir(&plan.cwd).args(&plan.args).exec();
    Err(anyhow!("failed to exec {}: {}", plan.program, err))
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

pub(crate) fn looks_like_uuid(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 36
        && b.iter().enumerate().all(|(i, &c)| match i {
            8 | 13 | 18 | 23 => c == b'-',
            _ => c.is_ascii_hexdigit(),
        })
}

pub(crate) fn new_uuid_v4() -> Result<String> {
    let mut b = [0u8; 16];
    fs::File::open("/dev/urandom")?.read_exact(&mut b)?;
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    Ok(format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
    ))
}

fn shell_quote(s: &str) -> String {
    if !s.is_empty() && s.chars().all(|c| c.is_ascii_alphanumeric() || "-_./=:".contains(c)) {
        s.to_string()
    } else {
        format!("'{}'", s.replace('\'', "'\\''"))
    }
}

// ---------------------------------------------------------------------------
// Session lifecycle: archive / restore / gc
// ---------------------------------------------------------------------------

/// A provider as seen by the archive lifecycle (file-based, format-agnostic).
struct ArchProvider {
    id: &'static str,
    root: PathBuf,     // sessions root
    ext: &'static str, // session file extension (no dot)
    nested: bool,      // claude and pi nest transcripts under <slug>/; auggie is flat
}

fn arch_providers() -> Vec<ArchProvider> {
    let h = home();
    vec![
        ArchProvider { id: "claude", root: h.join(".claude/projects"), ext: "jsonl", nested: true },
        ArchProvider { id: "auggie", root: h.join(".augment/sessions"), ext: "json", nested: false },
        // pi writes `~/.pi/agent/sessions/<slug>/<timestamp>_<uuid>.jsonl` --
        // per-cwd like claude, not flat, and jsonl not json.  This pointed at
        // `~/.pi/sessions` (flat, json), a path pi has never written: the
        // directory does not exist, so `arch_enumerate' found nothing and
        // every pi session stayed invisible to both archive and gc.
        ArchProvider { id: "pi", root: h.join(".pi/agent/sessions"), ext: "jsonl", nested: true },
    ]
}

/// Session id for a transcript file stem.
///
/// claude and auggie name a file for its session id, so the stem IS the id.
/// pi prefixes an ISO timestamp (`2026-08-17T00-23-23-578Z_<uuid>`) to keep
/// its per-cwd directories sorted; the id is what follows the first `_`.
/// Splitting on the FIRST underscore (not the last) is deliberate: neither
/// the timestamp nor a uuid contains one, so this stays correct even if pi
/// lengthens the prefix.
fn arch_session_id(provider: &str, stem: &str) -> String {
    match provider {
        "pi" => stem.split_once('_').map(|(_, id)| id).unwrap_or(stem).to_string(),
        _ => stem.to_string(),
    }
}

/// First user message of a pi transcript, as pi's `:session-jq-filter`
/// derives it: the first non-empty user message, with an array content's
/// text blocks JOINED by a space.  Claude's key path takes only the first
/// block -- the two providers genuinely differ, so this is not shareable.
fn pi_first_message(path: &Path) -> Option<String> {
    let content = fs::read_to_string(path).ok()?;
    for line in content.lines() {
        let v: Value = match serde_json::from_str(line) {
            Ok(v) => v,
            Err(_) => continue,
        };
        if v.get("type").and_then(Value::as_str) != Some("message") {
            continue;
        }
        let msg = match v.get("message") {
            Some(m) => m,
            None => continue,
        };
        if msg.get("role").and_then(Value::as_str) != Some("user") {
            continue;
        }
        let text = match msg.get("content") {
            Some(Value::String(s)) => s.clone(),
            Some(Value::Array(parts)) => parts
                .iter()
                .filter(|p| p.get("type").and_then(Value::as_str) == Some("text"))
                .filter_map(|p| p.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join(" "),
            _ => continue,
        };
        if !text.is_empty() {
            return Some(text);
        }
    }
    None
}

/// Launch cwd a pi transcript recorded, from its opening `session` record.
fn pi_cwd(path: &Path) -> Option<PathBuf> {
    let content = fs::read_to_string(path).ok()?;
    for line in content.lines() {
        if let Ok(v) = serde_json::from_str::<Value>(line) {
            if v.get("type").and_then(Value::as_str) == Some("session") {
                if let Some(cwd) = v.get("cwd").and_then(Value::as_str) {
                    return Some(PathBuf::from(cwd));
                }
            }
        }
    }
    None
}

fn select_arch_providers(agent: &str) -> Result<Vec<ArchProvider>> {
    let all = arch_providers();
    if agent == "all" {
        return Ok(all);
    }
    let picked: Vec<ArchProvider> = all.into_iter().filter(|p| p.id == agent).collect();
    if picked.is_empty() {
        bail!("unknown --agent '{}' (known: claude, auggie, pi, all)", agent);
    }
    Ok(picked)
}

/// A live session file eligible for archiving.
struct ActiveFile {
    id: String,
    path: PathBuf,
    rel: String, // path relative to the provider root (the restore target)
    mtime: SystemTime,
    size: u64,
}

/// Enumerate session files for `ap`, optionally from an override dir (`from`,
/// treated as flat) instead of the live provider root.
fn arch_enumerate(ap: &ArchProvider, from: Option<&Path>) -> Vec<ActiveFile> {
    let mut out = Vec::new();
    let base = from.unwrap_or(&ap.root);
    let flat = from.is_some() || !ap.nested;
    let dirs: Vec<PathBuf> = if flat {
        vec![base.to_path_buf()]
    } else {
        fs::read_dir(base).into_iter().flatten().flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect()
    };
    for dir in dirs {
        let entries = match fs::read_dir(&dir) {
            Ok(e) => e,
            Err(_) => continue,
        };
        for e in entries.flatten() {
            let path = e.path();
            if path.extension().and_then(|x| x.to_str()) != Some(ap.ext) {
                continue;
            }
            let stem = match path.file_stem().and_then(|s| s.to_str()) {
                Some(s) => s.to_string(),
                None => continue,
            };
            // pi's filename carries a sort prefix; `rel' below must keep the
            // full stem (it is the restore target) while `id' is the bare
            // session id users type at `restore' / `resume'.
            let id = arch_session_id(ap.id, &stem);
            let md = match e.metadata() {
                Ok(m) => m,
                Err(_) => continue,
            };
            // Built from `stem', not `id': the restore target must be the
            // file's real name, which for pi still carries its sort prefix.
            let rel = if flat {
                format!("{}.{}", stem, ap.ext)
            } else {
                path.strip_prefix(base).map(|p| p.to_string_lossy().into_owned()).unwrap_or_else(|_| format!("{}.{}", stem, ap.ext))
            };
            out.push(ActiveFile { id, path, rel, mtime: md.modified().unwrap_or(SystemTime::UNIX_EPOCH), size: md.len() });
        }
    }
    out
}

/// Every on-disk transcript of every agent (claude, auggie and pi), by
/// filename only: `(session id, agent, mtime, path)`. Cheap enough to run
/// per lookup, and the one place pi ids are visible outside archive/gc.
pub(crate) fn transcript_index() -> Vec<(String, &'static str, SystemTime, PathBuf)> {
    arch_providers()
        .iter()
        .flat_map(|ap| arch_enumerate(ap, None).into_iter().map(move |f| (f.id, ap.id, f.mtime, f.path)))
        .collect()
}

/// Recorded launch directory of a transcript, per agent.
pub(crate) fn transcript_workspace(agent: &str, path: &Path) -> Option<String> {
    arch_workspace(agent, path)
}

fn arch_first_message(provider: &str, path: &Path) -> Option<String> {
    match provider {
        "claude" => claude_first_message_display(path),
        "auggie" => auggie_first_message(path),
        "pi" => pi_first_message(path),
        _ => None,
    }
}

fn arch_workspace(provider: &str, path: &Path) -> Option<String> {
    let ws = match provider {
        "claude" => claude_cwd(path),
        "auggie" => auggie_workspace(path),
        "pi" => pi_cwd(path),
        _ => None,
    };
    ws.map(|p| p.to_string_lossy().into_owned())
}

fn iso_of(t: SystemTime) -> String {
    let dt: chrono::DateTime<chrono::Utc> = t.into();
    dt.format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string()
}

struct SessionConfig {
    archive_after: std::time::Duration,
    trash_after: std::time::Duration,
    compression_level: i32,
    /// How long a DEAD broker's log is kept before gc removes it.
    broker_log_after: std::time::Duration,
}

fn session_config() -> SessionConfig {
    let mut cfg = SessionConfig {
        archive_after: std::time::Duration::from_secs(4 * 7 * 24 * 3600), // 4w
        trash_after: std::time::Duration::from_secs(90 * 24 * 3600),      // ~3mo
        // 12 balances ratio (~5-7x on session JSON) against speed; the weekly gc
        // archives small batches, so this is plenty. Raise via settings.toml for
        // maximum ratio at the cost of a slower run.
        compression_level: 12,
        // A week.  Short, because once a broker exits nothing reads its log:
        // replay, status and association backfill all require a LIVE broker.
        // The window exists only so a session that ended an hour ago can
        // still be inspected.
        broker_log_after: std::time::Duration::from_secs(7 * 24 * 3600),
    };
    let path = home().join(".config/decknix/settings.toml");
    if let Ok(s) = fs::read_to_string(&path) {
        if let Ok(v) = s.parse::<toml::Value>() {
            if let Some(sec) = v.get("session").and_then(|x| x.as_table()) {
                if let Some(d) = sec.get("archive_after").and_then(|x| x.as_str()).and_then(|s| crate::parse_duration(s).ok()) {
                    cfg.archive_after = d;
                }
                if let Some(d) = sec.get("trash_after").and_then(|x| x.as_str()).and_then(|s| crate::parse_duration(s).ok()) {
                    cfg.trash_after = d;
                }
                if let Some(l) = sec.get("compression_level").and_then(|x| x.as_integer()) {
                    cfg.compression_level = l as i32;
                }
                if let Some(d) = sec.get("broker_log_after").and_then(|x| x.as_str()).and_then(|s| crate::parse_duration(s).ok()) {
                    cfg.broker_log_after = d;
                }
            }
        }
    }
    cfg
}

/// Parse a size like `50M`, `500k`, `2G`, `1024` (bytes) into bytes.
fn parse_size(s: &str) -> Result<u64> {
    let s = s.trim().to_lowercase();
    let (num, mult) = if let Some(n) = s.strip_suffix('g') {
        (n, 1u64 << 30)
    } else if let Some(n) = s.strip_suffix('m') {
        (n, 1u64 << 20)
    } else if let Some(n) = s.strip_suffix('k') {
        (n, 1u64 << 10)
    } else if let Some(n) = s.strip_suffix('b') {
        (n, 1u64)
    } else {
        (s.as_str(), 1u64)
    };
    Ok((num.trim().parse::<f64>()? * mult as f64) as u64)
}

fn resolve_dir(s: &str) -> PathBuf {
    if let Some(rest) = s.strip_prefix("~/") {
        home().join(rest)
    } else {
        PathBuf::from(s)
    }
}

fn archive_one(
    root: &Path,
    ap: &ArchProvider,
    af: &ActiveFile,
    idx: &Map<String, Value>,
    level: i32,
    dry_run: bool,
) -> Result<session_archive::ArchiveEntry> {
    let mut entry = session_archive::ArchiveEntry {
        id: af.id.clone(),
        provider: ap.id.to_string(),
        orig_rel_path: af.rel.clone(),
        workspace: arch_workspace(ap.id, &af.path),
        first_message: arch_first_message(ap.id, &af.path),
        tags: tags_for(idx, &af.id),
        created: None,
        modified: iso_of(af.mtime),
        archived_at: now_iso(),
        orig_size: af.size,
        compressed_size: 0,
    };
    if !dry_run {
        let dst = session_archive::compressed_path(root, ap.id, &af.id, ap.ext);
        let (_orig, comp) = session_archive::compress_file(&af.path, &dst, level)?;
        entry.compressed_size = comp;
        session_archive::append_entry(root, ap.id, &entry)?;
        fs::remove_file(&af.path).with_context(|| format!("removing archived original {}", af.path.display()))?;
    }
    Ok(entry)
}

#[allow(clippy::too_many_arguments)]
fn cmd_archive(
    paths: &Paths,
    agent: &str,
    older_than: Option<String>,
    larger_than: Option<String>,
    tags: Vec<String>,
    workspace: Option<String>,
    from: Option<String>,
    dry_run: bool,
    json: bool,
) -> Result<()> {
    let store = load_store(&paths.store)?;
    let idx = session_tag_index(&store);
    let cfg = session_config();
    let root = session_archive::archive_root();
    let providers = select_arch_providers(agent)?;
    let from_dir = from.as_deref().map(resolve_dir);
    if from_dir.is_some() && providers.len() > 1 {
        bail!("--from requires a single --agent (which format the files are)");
    }
    // Manual archive still defaults to stale-only (archive_after) for safety.
    let min_age = match &older_than {
        Some(s) => Some(crate::parse_duration(s)?),
        None => Some(cfg.archive_after),
    };
    let min_size = match &larger_than {
        Some(s) => Some(parse_size(s)?),
        None => None,
    };
    let ws_filter = match &workspace {
        Some(_) => Some(resolve_workspace(&workspace)?),
        None => None,
    };
    let now = SystemTime::now();

    let mut count = 0usize;
    let mut saved: u64 = 0;
    for ap in &providers {
        for af in arch_enumerate(ap, from_dir.as_deref()) {
            if let Some(min) = min_age {
                if now.duration_since(af.mtime).map(|d| d < min).unwrap_or(true) {
                    continue;
                }
            }
            if let Some(sz) = min_size {
                if af.size < sz {
                    continue;
                }
            }
            if !tags.is_empty() {
                if !session_lookup::tags_match(&tags, &tags_for(&idx, &af.id)) {
                    continue;
                }
            }
            if let Some(wf) = &ws_filter {
                let w = arch_workspace(ap.id, &af.path).map(|s| canonical(Path::new(&s)));
                if w.as_deref() != Some(wf.as_path()) {
                    continue;
                }
            }
            let e = archive_one(&root, ap, &af, &idx, cfg.compression_level, dry_run)?;
            count += 1;
            saved += af.size;
            if !json {
                let verb = if dry_run { "would archive" } else { "archived" };
                let msg: String = e.first_message.clone().unwrap_or_default().chars().take(48).collect::<String>().replace('\n', " ");
                println!("  {} [{}] {}  {}KB  {}", verb, ap.id, short(&e.id), af.size / 1024, msg);
            }
        }
    }
    if json {
        println!("{}", serde_json::to_string(&json!({"archived": count, "bytesFreed": saved, "dryRun": dry_run}))?);
    } else {
        eprintln!("{} {} session(s), {}MB{}", if dry_run { "would archive" } else { "archived" }, count, saved / 1_048_576, if dry_run { " (dry-run)" } else { "" });
    }
    Ok(())
}

fn cmd_restore(agent: &str, id: &str, json: bool) -> Result<()> {
    let root = session_archive::archive_root();
    let providers = select_arch_providers(agent)?;
    let mut cands: Vec<session_archive::ArchiveEntry> = Vec::new();
    for ap in &providers {
        for e in session_archive::read_index(&root, ap.id) {
            if e.id == id || e.id.starts_with(id) {
                cands.push(e);
            }
        }
    }
    let exact: Vec<_> = cands.iter().filter(|e| e.id == id).cloned().collect();
    let entry = if exact.len() == 1 {
        exact.into_iter().next().unwrap()
    } else {
        match cands.len() {
            1 => cands.into_iter().next().unwrap(),
            0 => bail!("no archived session matches '{}'", id),
            _ => {
                let mut msg = format!("ambiguous '{}' matches {} archived sessions:\n", id, cands.len());
                for e in cands.iter().take(12) {
                    msg.push_str(&format!("  [{}] {}\n", e.provider, e.id));
                }
                bail!(msg)
            }
        }
    };
    let ap = arch_providers().into_iter().find(|p| p.id == entry.provider).ok_or_else(|| anyhow!("unknown provider '{}' in archive", entry.provider))?;
    let zst = session_archive::compressed_path(&root, &entry.provider, &entry.id, ap.ext);
    let dst = ap.root.join(&entry.orig_rel_path);
    session_archive::decompress_file(&zst, &dst)?;
    let kept: Vec<_> = session_archive::read_index(&root, &entry.provider).into_iter().filter(|e| e.id != entry.id).collect();
    session_archive::write_index(&root, &entry.provider, &kept)?;
    let _ = fs::remove_file(&zst);
    if json {
        let out = serde_json::json!({
            "id": entry.id,
            "provider": entry.provider,
            "restoredPath": dst.to_string_lossy(),
            "workspace": entry.workspace,
            "tags": entry.tags,
        });
        println!("{}", serde_json::to_string(&out)?);
    } else {
        println!("restored [{}] {} -> {}", entry.provider, short(&entry.id), dst.display());
    }
    Ok(())
}

fn cmd_gc(paths: &Paths, dry_run: bool, json: bool) -> Result<()> {
    let store = load_store(&paths.store)?;
    let idx = session_tag_index(&store);
    let cfg = session_config();
    let root = session_archive::archive_root();
    let now = SystemTime::now();
    let mut n_archived = 0usize;
    let mut n_trashed = 0usize;

    // 1. archive active sessions inactive longer than archive_after.
    for ap in arch_providers() {
        for af in arch_enumerate(&ap, None) {
            if now.duration_since(af.mtime).map(|d| d >= cfg.archive_after).unwrap_or(false) {
                let e = archive_one(&root, &ap, &af, &idx, cfg.compression_level, dry_run)?;
                n_archived += 1;
                if !json {
                    println!("  {} archive [{}] {}", if dry_run { "would" } else { "did" }, ap.id, short(&e.id));
                }
            }
        }
    }

    // 2. trash archived sessions inactive longer than trash_after (recoverable).
    let trash_base = home().join(".Trash/decknix-sessions");
    for ap in arch_providers() {
        let entries = session_archive::read_index(&root, ap.id);
        let mut keep = Vec::new();
        for e in entries {
            let too_old = now.duration_since(iso_to_systemtime(&e.modified)).map(|d| d >= cfg.trash_after).unwrap_or(false);
            if too_old {
                n_trashed += 1;
                if !json {
                    println!("  {} trash [{}] {}", if dry_run { "would" } else { "did" }, ap.id, short(&e.id));
                }
                if !dry_run {
                    let zst = session_archive::compressed_path(&root, ap.id, &e.id, ap.ext);
                    let dstdir = trash_base.join(ap.id);
                    let _ = fs::create_dir_all(&dstdir);
                    if let Some(name) = zst.file_name() {
                        let _ = fs::rename(&zst, dstdir.join(name));
                    }
                }
            } else {
                keep.push(e);
            }
        }
        if !dry_run {
            session_archive::write_index(&root, ap.id, &keep)?;
        }
    }

    // 3. broker runtime files whose broker is gone.
    let (n_logs, bytes) = gc_broker_logs(cfg.broker_log_after, dry_run, json)?;

    if json {
        println!("{}", serde_json::to_string(&json!({
            "archived": n_archived, "trashed": n_trashed,
            "brokerLogs": n_logs, "brokerBytes": bytes,
            "dryRun": dry_run
        }))?);
    } else {
        eprintln!("gc: {} archived, {} trashed, {} broker logs ({:.1} MB){}",
                  n_archived, n_trashed, n_logs,
                  bytes as f64 / 1_048_576.0,
                  if dry_run { " (dry-run)" } else { "" });
    }
    Ok(())
}

/// Where the broker keeps sockets, pidfiles and ACP logs.
///
/// A STATE dir, not `~/.config/decknix': that is the system flake's source
/// tree, which nix copies on every switch, and a live unix socket there
/// aborts the build.  Must stay in step with the Emacs side.
fn broker_dir() -> PathBuf {
    std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home().join(".local/state"))
        .join("decknix/agent-sockets")
}

/// Workspaces that have a LIVE agent session, i.e. a running broker.
///
/// `agent-sessions.json' records every conversation ever started, so
/// "has a conversation in this directory" meant "was ever worked in": the
/// four review worktrees of merged PRs read as having an open session
/// weeks after their reviews ended.
pub fn live_workspaces() -> std::collections::HashSet<PathBuf> {
    let mut out = std::collections::HashSet::new();
    let Ok(text) = fs::read_to_string(home().join(".config/decknix/agent-sessions.json")) else {
        return out;
    };
    let Ok(json) = serde_json::from_str::<serde_json::Value>(&text) else { return out };
    let Some(convs) = json.get("conversations").and_then(|c| c.as_object()) else { return out };
    let dir = broker_dir();
    for conv in convs.values() {
        let Some(key) = conv.get("brokerKey").and_then(|v| v.as_str()) else { continue };
        if broker_alive(&dir.join(format!("{key}.sock.pid"))) {
            out.extend(conversation_dirs(conv));
        }
    }
    out
}

/// Every directory a conversation works in: its workspace, plus the
/// additional roots it was started with.  A review session starts in the
/// workspace root and works on its PR worktree as an additional root, so
/// a prune that only checked `workspace` would remove the worktree from
/// under a live review.
fn conversation_dirs(conv: &serde_json::Value) -> Vec<PathBuf> {
    let workspace = conv.get("workspace").and_then(|v| v.as_str());
    let roots = conv
        .get("additionalRoots")
        .and_then(|v| v.as_array())
        .into_iter()
        .flatten()
        .filter_map(|v| v.as_str());
    workspace
        .into_iter()
        .chain(roots)
        .filter(|d| !d.is_empty())
        .map(|d| PathBuf::from(d.trim_end_matches('/')))
        .collect()
}

/// Is the broker recorded in PIDFILE still running?
fn broker_alive(pidfile: &Path) -> bool {
    fs::read_to_string(pidfile)
        .ok()
        .and_then(|s| s.trim().parse::<i32>().ok())
        .map(|pid| pid > 0 && unsafe { libc::kill(pid, 0) } == 0)
        .unwrap_or(false)
}

/// Remove broker logs, pidfiles and sockets left behind by dead brokers.
///
/// Nothing pruned these, and they are append-only records of whole agent
/// sessions: measured at 1.2 GB across 331 files, of which 589.8 MB in 299
/// files belonged to brokers that had exited.  One single LIVE log had
/// reached 207 MB, which is what made three separate whole-file reads in the
/// Emacs layer catastrophic rather than merely wasteful.
///
/// Only DEAD brokers are touched.  A live broker's log is still being
/// appended to and is read on reattach (replay, status, association
/// backfill); truncating it under the writer would corrupt the very history
/// the session needs.  Capping those belongs in the broker itself, which
/// owns the file descriptor.
///
/// Retention is measured from the log's mtime, so a session that ended
/// recently stays readable for as long as the window allows.
fn gc_broker_logs(after: std::time::Duration, dry_run: bool, quiet: bool) -> Result<(usize, u64)> {
    let dir = broker_dir();
    if !dir.is_dir() {
        return Ok((0, 0));
    }
    let now = SystemTime::now();
    let mut n = 0usize;
    let mut bytes = 0u64;

    let entries = match fs::read_dir(&dir) {
        Ok(e) => e,
        Err(_) => return Ok((0, 0)),
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("log") {
            continue;
        }
        let key = match path.file_stem().and_then(|s| s.to_str()) {
            Some(k) => k.to_string(),
            None => continue,
        };
        let pidfile = dir.join(format!("{key}.sock.pid"));
        if broker_alive(&pidfile) {
            continue;
        }
        let meta = match fs::metadata(&path) {
            Ok(m) => m,
            Err(_) => continue,
        };
        let old_enough = meta
            .modified()
            .ok()
            .and_then(|m| now.duration_since(m).ok())
            .map(|age| age >= after)
            .unwrap_or(false);
        if !old_enough {
            continue;
        }
        n += 1;
        bytes += meta.len();
        if !quiet {
            // The whole key: `short' truncates to its first eight characters,
            // which for a broker key is the shared `s-2026MM' prefix and
            // identifies nothing.
            println!("  {} prune broker {} ({:.1} MB)",
                     if dry_run { "would" } else { "did" },
                     key, meta.len() as f64 / 1_048_576.0);
        }
        if !dry_run {
            let _ = fs::remove_file(&path);
            let _ = fs::remove_file(&pidfile);
            let _ = fs::remove_file(dir.join(format!("{key}.sock")));
        }
    }
    Ok((n, bytes))
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slug_replaces_non_alnum_and_strips_trailing_slash() {
        assert_eq!(slug("/Users/ldeck/Code/examplecloud"), "-Users-ldeck-Code-examplecloud");
        assert_eq!(slug("/Users/ldeck/Code/examplecloud/"), "-Users-ldeck-Code-examplecloud");
        assert_eq!(slug("/a/.b_c"), "-a--b-c");
    }

    #[test]
    fn parse_pr_url_takes_owner_repo_number_and_ignores_a_tail() {
        assert_eq!(parse_pr_url("https://github.com/o/r/pull/12"), Some(("o".into(), "r".into(), 12)));
        assert_eq!(parse_pr_url("https://github.com/o/r.x/pull/12/files"), Some(("o".into(), "r.x".into(), 12)));
        assert_eq!(parse_pr_url("https://github.com/o/r/pull/new/branch"), None);
        assert_eq!(parse_pr_url("https://github.com/o/r"), None);
    }

    fn store_with(entries: Value) -> Value {
        json!({ "conversations": entries })
    }

    fn links(store: &Value, key: &str) -> Vec<Value> {
        store["conversations"][key]["linked_prs"].as_array().cloned().unwrap_or_default()
    }

    #[test]
    fn link_pr_adds_the_record_emacs_writes() {
        let mut store = store_with(json!({ "k": { "sessions": ["s"], "tags": ["lane"] } }));
        assert!(link_pr_in_store(&mut store, "k", "s", "https://github.com/o/r/pull/9", "hook", "2026-11-18T00:00:00Z"));
        assert_eq!(
            links(&store, "k"),
            vec![json!({ "url": "https://github.com/o/r/pull/9", "type": "authored", "added": "hook", "linked_at": "2026-11-18T00:00:00Z" })]
        );
        assert_eq!(store["conversations"]["k"]["tags"], json!(["lane"]));
    }

    #[test]
    fn link_pr_is_idempotent() {
        let mut store = store_with(json!({ "k": { "sessions": ["s"] } }));
        assert!(link_pr_in_store(&mut store, "k", "s", "https://github.com/o/r/pull/9", "auto", "t1"));
        assert!(!link_pr_in_store(&mut store, "k", "s", "https://github.com/o/r/pull/9", "auto", "t2"));
        assert_eq!(links(&store, "k").len(), 1);
    }

    #[test]
    fn link_pr_leaves_a_manual_link_of_the_same_pr_alone() {
        let manual = json!({ "url": "https://github.com/O/R/pull/9/files", "type": "authored", "added": "manual" });
        let mut store = store_with(json!({ "k": { "sessions": ["s"], "linked_prs": [manual.clone()] } }));
        assert!(!link_pr_in_store(&mut store, "k", "s", "https://github.com/o/r/pull/9", "hook", "t"));
        assert_eq!(links(&store, "k"), vec![manual]);
    }

    #[test]
    fn link_pr_is_not_blocked_by_a_repo_link() {
        let repo = json!({ "url": "https://github.com/o/r", "type": "repo", "branch": "main" });
        let mut store = store_with(json!({ "k": { "sessions": ["s"], "linked_prs": [repo] } }));
        assert!(link_pr_in_store(&mut store, "k", "s", "https://github.com/o/r/pull/9", "auto", "t"));
        assert_eq!(links(&store, "k").len(), 2);
    }

    #[test]
    fn link_pr_into_a_new_entry_lists_the_session() {
        let mut store = json!({});
        assert!(link_pr_in_store(&mut store, "k", "s", "https://github.com/o/r/pull/9", "auto", "t"));
        assert_eq!(store["conversations"]["k"]["sessions"], json!(["s"]));
    }

    #[test]
    fn owning_conv_key_prefers_the_recent_entry_with_metadata() {
        let store = store_with(json!({
            "a-bare": { "sessions": ["s"] },
            "b-old": { "sessions": ["s"], "tags": ["x"], "lastAccessed": "2026-11-01T00:00:00Z" },
            "c-new": { "sessions": ["s"], "brokerKey": "s-1", "lastAccessed": "2026-11-17T00:00:00Z" },
            "d-other": { "sessions": ["t"], "tags": ["y"], "lastAccessed": "2026-11-18T00:00:00Z" }
        }));
        assert_eq!(owning_conv_key(&store, "s").as_deref(), Some("c-new"));
        let bare = store_with(json!({ "b": { "sessions": ["s"] }, "a": { "sessions": ["s"], "tags": [] } }));
        assert_eq!(owning_conv_key(&bare, "s").as_deref(), Some("a"));
        assert_eq!(owning_conv_key(&bare, "nope"), None);
    }

    #[test]
    fn conv_key_known_answer() {
        assert_eq!(conv_key("abc").unwrap(), "ba7816bf8f01cfea");
    }

    #[test]
    fn conv_key_empty_is_none() {
        assert_eq!(conv_key(""), None);
    }

    #[test]
    fn conv_key_truncates_at_200_chars() {
        let s200: String = std::iter::repeat('a').take(200).collect();
        let s250: String = std::iter::repeat('a').take(250).collect();
        assert_eq!(conv_key(&s200), conv_key(&s250));
        let s199: String = std::iter::repeat('a').take(199).collect();
        assert_ne!(conv_key(&s199), conv_key(&s200));
    }

    #[test]
    fn conversation_dirs_include_additional_roots() {
        let conv = json!({"workspace": "/ws/", "additionalRoots": ["/ws/repo-worktrees/pr-7/"]});
        assert_eq!(
            conversation_dirs(&conv),
            vec![PathBuf::from("/ws"), PathBuf::from("/ws/repo-worktrees/pr-7")]
        );
        assert_eq!(conversation_dirs(&json!({"workspace": "/ws"})), vec![PathBuf::from("/ws")]);
        assert!(conversation_dirs(&json!({"tags": []})).is_empty());
    }

    #[test]
    fn store_roundtrip_preserves_unknown_fields() {
        let store = json!({
            "_canonicalKeyVersion": 1,
            "bookmarks": {"sid": {"label": "x"}},
            "conversations": {"abc123def4567890": {"tags": ["decknix"], "model": "sonnet", "mode": "auto"}}
        });
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("agent-sessions.json");
        save_store(&path, &store).unwrap();
        let back = load_store(&path).unwrap();
        assert_eq!(back["bookmarks"]["sid"]["label"], json!("x"));
        assert_eq!(back["conversations"]["abc123def4567890"]["mode"], json!("auto"));
    }

    #[test]
    fn resolve_merged_follows_redirect() {
        let store = json!({"conversations": {
            "aaaaaaaaaaaaaaaa": {"mergedInto": "bbbbbbbbbbbbbbbb"},
            "bbbbbbbbbbbbbbbb": {"tags": ["real"]}
        }});
        let convs = conversations(&store).unwrap();
        assert_eq!(resolve_merged(convs, "aaaaaaaaaaaaaaaa"), "bbbbbbbbbbbbbbbb");
    }

    #[test]
    fn session_index_unions_sibling_entries() {
        let sid = "091edb0a-0cc7-45b1-b73f-5823e97a77c4";
        let store = json!({"conversations": {
            "aaaaaaaaaaaaaaaa": {"sessions": [sid], "tags": null, "lastAccessed": "2026-07-19T00:00:00.000Z", "workspace": "/new"},
            "bbbbbbbbbbbbbbbb": {"sessions": [sid, "other"], "tags": ["lane-04", "PLAT-1342"], "reviewPr": ["repo#7"],
                                 "lastAccessed": "2026-07-17T00:00:00.000Z", "workspace": "/old"},
            "cccccccccccccccc": {"sessions": [sid], "tags": ["PLAT-1342", "us"]},
        }});
        let idx = session_index(&store);
        let s = &idx[sid];
        assert_eq!(s.tags.len(), 3, "{:?}", s.tags);
        for t in ["lane-04", "PLAT-1342", "us"] {
            assert!(s.tags.iter().any(|x| x == t), "missing {} in {:?}", t, s.tags);
        }
        assert_eq!(s.review_prs, vec!["repo#7"]);
        assert_eq!(s.workspace.as_deref(), Some("/new"), "workspace of the newest entry");
        assert_eq!(s.last_accessed.as_deref(), Some("2026-07-19T00:00:00.000Z"));
        assert_eq!(session_tag_index(&store)["other"], json!(["lane-04", "PLAT-1342"]));
    }

    #[test]
    fn conv_key_writes_gated_by_version() {
        assert!(conv_key_writes_ok(&json!({"_canonicalKeyVersion": 1})));
        assert!(conv_key_writes_ok(&json!({})));
        assert!(!conv_key_writes_ok(&json!({"_canonicalKeyVersion": 2})));
    }

    #[test]
    fn claude_first_message_for_key_matches_emacs_semantics() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.jsonl");
        let body = [
            r#"{"type":"queue-operation"}"#,
            r#"{"type":"user","message":{"content":[{"type":"text","text":"<cmd>foo</cmd>"},{"type":"text","text":"second"}]}}"#,
        ]
        .join("\n");
        fs::write(&path, body).unwrap();
        // key path keeps the '<' wrapper and takes only the FIRST text block
        assert_eq!(claude_first_message_for_key(&path).unwrap(), "<cmd>foo</cmd>");
        // display path skips '<' wrappers
        assert_eq!(claude_first_message_display(&path), None);
    }

    #[test]
    fn parse_json_string_handles_escapes_and_utf8() {
        let raw = r#""a\"b\n⚠ é end" trailing"#.as_bytes();
        let (s, end) = parse_json_string(raw, 0).unwrap();
        assert_eq!(s, "a\"b\n\u{26a0} \u{e9} end");
        assert_eq!(raw[end], b' ');
    }

    #[test]
    fn parse_json_string_none_when_truncated() {
        let raw = br#""unterminated prefix"#;
        assert!(parse_json_string(raw, 0).is_none());
    }

    #[test]
    fn auggie_first_message_skips_warning_prefix_and_reads_prefix() {
        // Mimic an auggie file whose first request_message is a ⚠ system note.
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.json");
        let body = format!(
            r#"{{"chatHistory":[{{"exchange":{{"request_message":"{}system"}}}},{{"exchange":{{"request_message":"real first prompt"}}}}]}}"#,
            AUGGIE_WARN_PREFIX
        );
        fs::write(&path, body).unwrap();
        assert_eq!(auggie_first_message(&path).unwrap(), "real first prompt");
    }

    #[test]
    fn auggie_workspace_prefers_cwd_then_roots() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.json");
        let body = r#"{"chatHistory":[{"exchange":{"request_nodes":[{"ide_state_node":{"workspace_folders":[{"repository_root":"/Users/x/repo"}],"current_terminal":{"current_working_directory":"/Users/x/repo/sub"}}}]}}]}"#;
        fs::write(&path, body).unwrap();
        assert_eq!(auggie_workspace(&path), Some(PathBuf::from("/Users/x/repo/sub")));
    }

    #[test]
    fn auggie_conv_key_message_matches_hash_of_first_prompt() {
        // conv-key(first prompt) must equal sha256(first 200)[:16].
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.json");
        fs::write(&path, r#"{"chatHistory":[{"exchange":{"request_message":"abc"}}]}"#).unwrap();
        let msg = auggie_first_message(&path).unwrap();
        assert_eq!(conv_key(&msg).unwrap(), "ba7816bf8f01cfea");
    }

    #[test]
    fn looks_like_uuid_validates_shape() {
        assert!(looks_like_uuid("d946df26-6eb1-4813-89c3-ef7984f9ba39"));
        assert!(!looks_like_uuid("d946df26"));
    }

    #[test]
    fn shell_quote_escapes_spaces_and_quotes() {
        assert_eq!(shell_quote("/Users/x/repo"), "/Users/x/repo");
        assert_eq!(shell_quote("has space"), "'has space'");
        assert_eq!(shell_quote("it's"), "'it'\\''s'");
    }

    #[test]
    fn parse_size_units() {
        assert_eq!(parse_size("1024").unwrap(), 1024);
        assert_eq!(parse_size("1k").unwrap(), 1024);
        assert_eq!(parse_size("2M").unwrap(), 2 * 1024 * 1024);
        assert_eq!(parse_size("1G").unwrap(), 1024 * 1024 * 1024);
        assert_eq!(parse_size("50m").unwrap(), 50 * 1024 * 1024);
    }

    #[test]
    fn iso_roundtrips_through_systemtime() {
        let t = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(1_700_000_000);
        let iso = iso_of(t);
        let back = iso_to_systemtime(&iso);
        // second-precision agreement is enough (iso_of keeps ms)
        let a = t.duration_since(SystemTime::UNIX_EPOCH).unwrap().as_secs();
        let b = back.duration_since(SystemTime::UNIX_EPOCH).unwrap().as_secs();
        assert_eq!(a, b);
    }

    #[test]
    fn arch_enumerate_flat_provider_yields_id_rel_size() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("aaaa.json"), b"{}").unwrap();
        fs::write(dir.path().join("bbbb.json"), b"{\"x\":1}").unwrap();
        fs::write(dir.path().join("ignore.txt"), b"nope").unwrap();
        let ap = ArchProvider { id: "auggie", root: dir.path().to_path_buf(), ext: "json", nested: false };
        let mut files = arch_enumerate(&ap, None);
        files.sort_by(|a, b| a.id.cmp(&b.id));
        assert_eq!(files.len(), 2);
        assert_eq!(files[0].id, "aaaa");
        assert_eq!(files[0].rel, "aaaa.json");
        assert_eq!(files[1].size, 7);
    }

    #[test]
    fn arch_enumerate_nested_provider_keeps_slug_in_rel() {
        let dir = tempfile::tempdir().unwrap();
        let slug = dir.path().join("-Users-x-repo");
        fs::create_dir_all(&slug).unwrap();
        fs::write(slug.join("cccc.jsonl"), b"{}").unwrap();
        let ap = ArchProvider { id: "claude", root: dir.path().to_path_buf(), ext: "jsonl", nested: true };
        let files = arch_enumerate(&ap, None);
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].id, "cccc");
        assert_eq!(files[0].rel, "-Users-x-repo/cccc.jsonl");
    }

    #[test]
    fn arch_providers_point_pi_at_its_real_per_cwd_root() {
        // Regression: pi was pointed at a flat `~/.pi/sessions` (json) that it
        // has never written, so every pi session was invisible to archive/gc.
        let pi = arch_providers().into_iter().find(|p| p.id == "pi").unwrap();
        assert!(pi.root.ends_with(".pi/agent/sessions"), "root was {:?}", pi.root);
        assert_eq!(pi.ext, "jsonl");
        assert!(pi.nested, "pi nests transcripts under a per-cwd slug dir");
    }

    #[test]
    fn arch_session_id_strips_pi_timestamp_prefix() {
        assert_eq!(
            arch_session_id("pi", "2026-08-17T00-23-23-578Z_01a00d1a-02ba-78c4-84ed-19c59be08f03"),
            "01a00d1a-02ba-78c4-84ed-19c59be08f03"
        );
        // Other providers name the file for the id itself.
        assert_eq!(arch_session_id("claude", "cccc-dddd"), "cccc-dddd");
        assert_eq!(arch_session_id("auggie", "dead"), "dead");
        // A pi stem without a prefix degrades to the whole stem.
        assert_eq!(arch_session_id("pi", "bare-uuid"), "bare-uuid");
    }

    #[test]
    fn arch_enumerate_pi_reports_bare_id_but_full_rel() {
        // `id' is what a user types at restore/resume; `rel' must stay the
        // real filename or the restore would write to the wrong path.
        let dir = tempfile::tempdir().unwrap();
        let slug = dir.path().join("--Users-x-repo--");
        fs::create_dir_all(&slug).unwrap();
        let name = "2026-08-17T00-23-23-578Z_01a00d1a-02ba-78c4-84ed-19c59be08f03.jsonl";
        fs::write(slug.join(name), b"{}").unwrap();
        let ap = ArchProvider {
            id: "pi",
            root: dir.path().to_path_buf(),
            ext: "jsonl",
            nested: true,
        };
        let files = arch_enumerate(&ap, None);
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].id, "01a00d1a-02ba-78c4-84ed-19c59be08f03");
        assert_eq!(files[0].rel, format!("--Users-x-repo--/{}", name));
    }

    #[test]
    fn pi_first_message_joins_text_blocks_and_reads_cwd() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("s.jsonl");
        fs::write(
            &p,
            concat!(
                "{\"type\":\"session\",\"id\":\"x\",\"cwd\":\"/Users/x/repo\"}\n",
                "{\"type\":\"model_change\",\"modelId\":\"gemini\"}\n",
                "{\"type\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":\"ignored\"}}\n",
                "{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":",
                "[{\"type\":\"text\",\"text\":\"hello\"},{\"type\":\"text\",\"text\":\"world\"}]}}\n",
            ),
        )
        .unwrap();
        // Joined with a space, matching pi's session-jq-filter (claude's key
        // path would take only the first block).
        assert_eq!(pi_first_message(&p).as_deref(), Some("hello world"));
        assert_eq!(pi_cwd(&p), Some(PathBuf::from("/Users/x/repo")));
        assert_eq!(arch_first_message("pi", &p).as_deref(), Some("hello world"));
        assert_eq!(arch_workspace("pi", &p).as_deref(), Some("/Users/x/repo"));
    }

    #[test]
    fn archive_then_restore_roundtrip_via_lifecycle() {
        // active file -> archive_one -> restore path yields identical bytes.
        let store_root = tempfile::tempdir().unwrap();
        let sess = tempfile::tempdir().unwrap();
        let payload = b"{\"type\":\"user\",\"message\":{\"content\":\"hi\"}}";
        fs::write(sess.path().join("dead.json"), payload).unwrap();
        let ap = ArchProvider { id: "auggie", root: sess.path().to_path_buf(), ext: "json", nested: false };
        let af = arch_enumerate(&ap, None).into_iter().next().unwrap();
        let idx = Map::new();
        let entry = archive_one(store_root.path(), &ap, &af, &idx, 19, false).unwrap();
        assert!(!sess.path().join("dead.json").exists(), "original removed after archive");
        assert!(entry.compressed_size > 0);
        // restore via primitives (cmd_restore uses real home; test the store path here)
        let zst = session_archive::compressed_path(store_root.path(), "auggie", "dead", "json");
        let dst = sess.path().join(&entry.orig_rel_path);
        session_archive::decompress_file(&zst, &dst).unwrap();
        assert_eq!(fs::read(&dst).unwrap(), payload);
    }

    #[test]
    fn registry_has_claude_and_auggie() {
        let ids: Vec<&str> = registry().iter().map(|p| p.id()).collect();
        assert!(ids.contains(&"claude"));
        assert!(ids.contains(&"auggie"));
        assert!(select_providers("all").unwrap().len() >= 2);
        assert_eq!(select_providers("auggie").unwrap().len(), 1);
        assert!(select_providers("bogus").is_err());
    }

    #[test]
    fn contract_constants_match_rust_session_implementation() {
        let raw = include_str!("../decknix-contract.json");
        let v: serde_json::Value = serde_json::from_str(raw).expect("valid contract JSON");
        let ver = v["contractVersion"].as_str().expect("contractVersion string");
        assert!(
            ver.starts_with("1."),
            "expected contractVersion 1.x, got {}",
            ver
        );
        assert_eq!(
            v["constants"]["convKeyCanonicalLength"].as_u64(),
            Some(CONV_KEY_CANONICAL_LEN as u64)
        );
        assert_eq!(
            v["constants"]["canonicalKeyVersion"].as_i64(),
            Some(CONV_KEY_VERSION)
        );
        assert_eq!(
            v["constants"]["auggieScanCap"].as_u64(),
            Some(AUGGIE_SCAN_CAP as u64)
        );
        assert_eq!(
            v["paths"]["agentSessions"].as_str(),
            Some("~/.config/decknix/agent-sessions.json")
        );
    }
}

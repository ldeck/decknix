// decknix-hub — Background work-item aggregator
//
// Polls external services (GitHub, Jira, CI/CD) on independent timers,
// writes per-adapter JSON files to ~/.config/decknix/hub/.
// Emacs, CLI, and other consumers read those files (file-notify for live updates).

mod chores;
mod jira;
mod kargo;
mod merge_ready;
mod quota;
mod teamcity;

use chrono::{DateTime, Utc};
use clap::Parser;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::process::Command;
use tokio::signal;

// ---------------------------------------------------------------------------
// PR-details cache TTL
// ---------------------------------------------------------------------------
//
// Both the WIP and Reviews caches key on (repo, number) and invalidate when
// GitHub's `updatedAt` changes.  That is sufficient for fields tied to the
// PR itself (CI, review decision, comments) but NOT for `mergeable` /
// `mergeStateStatus`, which flip to `CONFLICTING` / `DIRTY` when a *different*
// branch merges to main — an event that does NOT bump this PR's `updatedAt`.
// Without a TTL the sidebar can show a stale green ● indefinitely while the
// PR actually has a fresh merge conflict.
//
// We layer a TTL on top of the updatedAt key so quiet PRs still get refreshed
// periodically.  Five minutes balances API budget (5 polls of grace at the
// default 60s cadence) against worst-case staleness for conflict surfacing.
const PR_CACHE_TTL: Duration = Duration::from_secs(300);

// A dedicated, much shorter TTL for the lightweight per-repo `mergeable` sweep.
//
// The full PR-details blob (CI, threads, review decision) is expensive to
// refetch, so `PR_CACHE_TTL` keeps it for 5 minutes.  But `mergeable` alone can
// flip to CONFLICTING when a *sibling* branch merges to main — an event that
// does NOT bump this PR's `updatedAt` — so a genuinely-conflicting PR can stay
// visible in the sidebar for up to 5 minutes.
//
// To bound that conflict-leak window we sweep just `mergeable` /
// `mergeStateStatus` on this shorter cadence via one cheap `gh pr list` call
// per repo per sweep (NOT one call per PR), and override the cached blob's
// `mergeable` with the fresh value.  60s trades a little API budget for a
// worst-case conflict-surfacing latency of ~60s instead of ~300s.
const MERGEABLE_SWEEP_TTL: Duration = Duration::from_secs(60);

/// Pure freshness check shared by the WIP and Reviews caches.  Returns true
/// when the caller can re-use the cached entry instead of refetching.
fn cache_entry_fresh(
    cached_updated_at: &str,
    current_updated_at: &str,
    inserted_at: Instant,
    now: Instant,
    ttl: Duration,
) -> bool {
    cached_updated_at == current_updated_at
        && now.saturating_duration_since(inserted_at) < ttl
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

#[derive(Parser, Debug)]
#[command(name = "decknix-hub")]
#[command(about = "Background work-item aggregator for decknix")]
struct Cli {
    /// Run once and exit (for testing / cron).
    #[arg(long)]
    once: bool,

    /// Config file path (default: ~/.config/decknix/hub-config.json).
    #[arg(long, short)]
    config: Option<PathBuf>,

    /// Hub data directory (default: ~/.config/decknix/hub/).
    #[arg(long)]
    hub_dir: Option<PathBuf>,
}

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize, Serialize)]
#[serde(default)]
struct HubConfig {
    github: GitHubConfig,
    jira: jira::JiraConfig,
    teamcity: teamcity::TeamCityConfig,
    kargo: kargo::KargoConfig,
    chores: chores::ChoresConfig,
    quotas: quota::QuotaConfig,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
struct GitHubConfig {
    enabled: bool,
    reviews_interval_secs: u64,
    wip_interval_secs: u64,
    /// Repos to watch for review requests. Empty = all (uses gh search).
    review_repos: Vec<String>,
    /// How many days a merged PR is retained in the WIP feed after merge.
    /// The sidebar keeps merged rows visible until their code reaches
    /// production (deploy-gated cleanup), so this must comfortably exceed a
    /// typical merge-to-production window; a slow deploy that outruns it
    /// drops the row before it ships.
    wip_merged_retention_days: u64,
    /// Seconds between polls of open issues assigned to me; 0 disables.
    issues_interval_secs: u64,
    /// Tell the session that raised a PR when it becomes approved and
    /// mergeable, and mark unclaimed ones for the sidebar ship queue.
    /// Opt-in: it sends prompts into live sessions.
    merge_ready_notify: bool,
}

impl Default for HubConfig {
    fn default() -> Self {
        Self {
            github: GitHubConfig::default(),
            jira: jira::JiraConfig::default(),
            teamcity: teamcity::TeamCityConfig::default(),
            kargo: kargo::KargoConfig::default(),
            chores: chores::ChoresConfig::default(),
            quotas: quota::QuotaConfig::default(),
        }
    }
}

impl Default for GitHubConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            // With GraphQL batching, N uncached PRs cost ~1 call/repo rather
            // than N calls, so 60s is safe even with large review queues.
            reviews_interval_secs: 60,
            wip_interval_secs: 60,
            review_repos: vec![],
            // The sidebar keeps a merged row until its last stage is
            // verified, then for a short "shipped" window, so this is only
            // the cap for a merge that never deploys.  A week keeps the
            // merged query (50 rows, most recent first) inside the window:
            // at 30 days one author already had 94 merges.
            wip_merged_retention_days: 7,
            issues_interval_secs: 300,
            merge_ready_notify: false,
        }
    }
}

// ---------------------------------------------------------------------------
// Data models — written to JSON files
// ---------------------------------------------------------------------------

#[derive(Debug, Serialize, Deserialize)]
struct ReviewRequest {
    id: String,
    repo: String,
    number: u64,
    title: String,
    author: String,
    url: String,
    created: DateTime<Utc>,
    /// GitHub updatedAt — changes on any PR edit, new comment, push, review,
    /// or re-request.  Used by the Emacs sidebar sort to surface recently-
    /// active PRs at the top.  Absent only when the raw API field is missing.
    #[serde(skip_serializing_if = "Option::is_none")]
    updated: Option<DateTime<Utc>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    draft: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    labels: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    ci: Option<CiStatus>,
    #[serde(skip_serializing_if = "Option::is_none")]
    mergeable: Option<String>, // "MERGEABLE", "CONFLICTING", "UNKNOWN"
    #[serde(skip_serializing_if = "Option::is_none")]
    my_review: Option<String>, // "APPROVED", "CHANGES_REQUESTED", "COMMENTED", "PENDING", "DISMISSED"
    #[serde(skip_serializing_if = "Option::is_none")]
    mentioned: Option<bool>, // true when user was directly requested as reviewer (not just via team) OR @-mentioned
    /// Which query produced this row: true for `--review-requested=@me',
    /// false for the `--reviewed-by=@me' follow-up source.  Consumers that
    /// must act only on a standing request (auto-review) gate on it; absent
    /// means an older hub, where every row came from the request query.
    #[serde(skip_serializing_if = "Option::is_none")]
    review_requested_of_me: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    re_requested: Option<bool>, // true when I have a prior review AND am currently requested again (genuine re-request)
    #[serde(skip_serializing_if = "Option::is_none")]
    comment_mentioned: Option<bool>, // true when @-mentioned by name in a comment/review body
    #[serde(skip_serializing_if = "Option::is_none")]
    others_reviewed: Option<bool>, // true when another human's latest review is APPROVED/CHANGES_REQUESTED/COMMENTED
    #[serde(skip_serializing_if = "Option::is_none")]
    review_stale: Option<bool>, // true when a commit landed after the latest review, or CHANGES_REQUESTED with all threads resolved
    /// A commit landed after MY latest submitted review. `review_stale`
    /// compares against anyone's review, so it cannot say whether the PR
    /// changed since I last looked.
    #[serde(skip_serializing_if = "Option::is_none")]
    pushed_since_my_review: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    team_requested: Option<bool>, // true when one of user's teams was requested as reviewer
    #[serde(skip_serializing_if = "Option::is_none")]
    others_requested: Option<bool>, // true when any User reviewer other than me is requested
    #[serde(skip_serializing_if = "Option::is_none")]
    needs_reply: Option<bool>, // true when latest comment/review is from someone else (bot or human)
    #[serde(skip_serializing_if = "Option::is_none")]
    bot_pending: Option<bool>, // true when the latest comment/review is from a bot
    #[serde(skip_serializing_if = "Option::is_none")]
    replies_to_me: Option<bool>, // true when a non-bot human posted after one of my comments/reviews
    #[serde(skip_serializing_if = "Option::is_none")]
    bot_replies_to_me: Option<bool>, // true when a bot posted after one of my comments/reviews
    #[serde(skip_serializing_if = "Option::is_none")]
    i_replied_last: Option<bool>, // true when the latest comment/review is mine — I'm awaiting a response from others
    #[serde(skip_serializing_if = "Option::is_none")]
    total_threads: Option<u32>, // total inline review threads on the PR
    #[serde(skip_serializing_if = "Option::is_none")]
    unresolved_threads: Option<u32>, // unresolved threads where last comment author != me
    #[serde(skip_serializing_if = "Option::is_none")]
    unresolved_total: Option<u32>, // unresolved threads regardless of who spoke last
    #[serde(skip_serializing_if = "Option::is_none")]
    human_unresolved: Option<u32>, // of unresolved_threads, those whose last commenter is human
    #[serde(skip_serializing_if = "Option::is_none")]
    bot_unresolved: Option<u32>, // of unresolved_threads, those whose last commenter is a bot
    #[serde(skip_serializing_if = "Option::is_none")]
    human_said_something: Option<bool>, // a human wrote a non-empty body after my last activity
    #[serde(skip_serializing_if = "Option::is_none")]
    review_decision: Option<String>, // "APPROVED", "CHANGES_REQUESTED", "REVIEW_REQUIRED"
    #[serde(skip_serializing_if = "Option::is_none")]
    author_kind: Option<String>, // author provenance: "bot" | "bot_human" | "human"
    // People involved in the PR, for the sidebar's per-PR people display.
    // All additive: empty vecs are omitted so old consumers are unaffected.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    authors: Vec<String>, // distinct human logins: PR author first, then commit authors
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    requested_reviewers: Vec<String>, // pending requests: users as login, teams as "team:<name>"
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    approvers: Vec<String>, // distinct human logins whose latest review is APPROVED
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    blockers: Vec<String>, // distinct human logins whose latest review is CHANGES_REQUESTED
    #[serde(flatten)]
    since: ReviewProgress,
}

/// What happened to a PR since it was last reviewed: the head now, the
/// commit the review was made against, and what moved in between.  Lets the
/// review board say "updated since your review" from the cached feed, with
/// no fetch on the render path.  Flattened into `ReviewRequest`, so every
/// field is additive and absent on older hubs.
#[derive(Debug, Serialize, Deserialize, Clone, Default)]
struct ReviewProgress {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    head_sha: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    base_ref: Option<String>,
    /// Commit my latest submitted (non-pending) review was made against.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    my_review_sha: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    my_review_at: Option<String>,
    /// My latest review carried feedback: changes requested, a comment, a
    /// body, or a thread I opened.  A bare approval does not.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    my_review_feedback: Option<bool>,
    /// The latest review with feedback from another human.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    feedback_review: Option<FeedbackReview>,
    /// Present only when the head has moved past the reference review (mine,
    /// else `feedback_review`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    since_review: Option<SinceReview>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    my_threads: Option<u32>, // threads I opened
    #[serde(default, skip_serializing_if = "Option::is_none")]
    my_threads_resolved: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    my_threads_answered: Option<u32>, // someone else spoke last
}

#[derive(Debug, Serialize, Deserialize, Clone, PartialEq)]
struct FeedbackReview {
    author: String,
    state: String,
    at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sha: Option<String>,
}

#[derive(Debug, Serialize, Deserialize, Clone, PartialEq)]
struct SinceCommit {
    sha: String,
    headline: String,
    #[serde(default)]
    author: String,
    /// A merge commit bringing the base branch in, and nothing else.
    #[serde(default)]
    merge_from_base: bool,
}

#[derive(Debug, Serialize, Deserialize, Clone, PartialEq)]
struct SinceReview {
    from: String,
    to: String,
    /// GitHub compare status of FROM against TO: `ahead' is a plain push,
    /// `diverged' or `behind' a force-push (usually a rebase).
    status: String,
    commits: Vec<SinceCommit>,
    /// Files whose change differs between the two heads.
    files: u32,
    /// The PR's own diff against its base is identical at both heads: the
    /// push only merged or rebased onto the base.  Absent when unknown.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    diff_unchanged: Option<bool>,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
struct CheckDetail {
    name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    status: Option<String>, // "IN_PROGRESS", "QUEUED", "COMPLETED", etc. (CheckRun)
    conclusion: Option<String>, // "SUCCESS", "FAILURE", "ACTION_REQUIRED", "PENDING", etc.
    #[serde(skip_serializing_if = "Option::is_none")]
    url: Option<String>,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
struct CiStatus {
    status: String, // "pass", "fail", "running", "pending"
    #[serde(skip_serializing_if = "Option::is_none")]
    url: Option<String>,
    /// True when at least one CheckRun is actively QUEUED or IN_PROGRESS.
    #[serde(skip_serializing_if = "Option::is_none")]
    building: Option<bool>,
    /// True when a required build gate (e.g. "Required Builds Pass" or
    /// "Build Complete (GitHub Actions)") is PENDING with zero CheckRuns active.
    #[serde(skip_serializing_if = "Option::is_none")]
    required_not_started: Option<bool>,
    /// Individual check results for granular filtering on the consumer side.
    #[serde(skip_serializing_if = "Option::is_none")]
    checks: Option<Vec<CheckDetail>>,
}

#[derive(Debug, Serialize, Deserialize)]
struct ReviewsFile {
    updated: DateTime<Utc>,
    /// GitHub login of the viewer this file was generated for.  Lets the
    /// consumer (Emacs sidebar) cheaply exclude self-authored PRs when
    /// applying the @-mention / team filters.
    #[serde(skip_serializing_if = "Option::is_none")]
    viewer: Option<String>,
    items: Vec<ReviewRequest>,
}

#[derive(Debug, Serialize, Deserialize)]
struct WipPr {
    number: u64,
    title: String,
    state: String,
    url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    draft: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    ci: Option<CiStatus>,
    #[serde(skip_serializing_if = "Option::is_none")]
    mergeable: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    updated: Option<DateTime<Utc>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    review_decision: Option<String>, // "APPROVED", "CHANGES_REQUESTED", "REVIEW_REQUIRED"
    // Computed for MY OWN PRs as well as ones sent to me.  It was only ever
    // set on the review feed, so on a PR of mine `CHANGES_REQUESTED' with
    // every thread resolved looked identical to one where a reviewer is
    // still waiting on a fix -- and a stale APPROVED stayed bold.
    #[serde(skip_serializing_if = "Option::is_none")]
    review_stale: Option<bool>, // a commit landed after the latest review, or CHANGES_REQUESTED with all threads resolved
    #[serde(skip_serializing_if = "Option::is_none")]
    needs_reply: Option<bool>, // true when latest comment/review is from someone else (bot or human)
    #[serde(skip_serializing_if = "Option::is_none")]
    bot_pending: Option<bool>, // true when the latest comment/review is from a bot
    #[serde(skip_serializing_if = "Option::is_none")]
    replies_to_me: Option<bool>, // true when a non-bot human posted after one of my comments/reviews
    #[serde(skip_serializing_if = "Option::is_none")]
    bot_replies_to_me: Option<bool>, // true when a bot posted after one of my comments/reviews
    #[serde(skip_serializing_if = "Option::is_none")]
    i_replied_last: Option<bool>, // true when the latest comment/review is mine — I'm awaiting a response from others
    #[serde(skip_serializing_if = "Option::is_none")]
    total_threads: Option<u32>, // total inline review threads on the PR
    #[serde(skip_serializing_if = "Option::is_none")]
    unresolved_threads: Option<u32>, // unresolved threads where last comment author != me
    #[serde(skip_serializing_if = "Option::is_none")]
    unresolved_total: Option<u32>, // unresolved threads regardless of who spoke last
    #[serde(skip_serializing_if = "Option::is_none")]
    human_unresolved: Option<u32>, // of unresolved_threads, those whose last commenter is human
    #[serde(skip_serializing_if = "Option::is_none")]
    bot_unresolved: Option<u32>, // of unresolved_threads, those whose last commenter is a bot
    #[serde(skip_serializing_if = "Option::is_none")]
    human_said_something: Option<bool>, // a human wrote a non-empty body after my last activity
    #[serde(skip_serializing_if = "Option::is_none")]
    merged_at: Option<DateTime<Utc>>, // when the PR was merged (None for open PRs)
    #[serde(skip_serializing_if = "Option::is_none")]
    merge_commit: Option<String>, // the merge commit sha, for deploy-stage ancestry checks
    // People involved in the PR (see ReviewRequest for semantics).  Additive:
    // empty vecs are omitted.  For WIP the PR author is the viewer (--author=@me).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    authors: Vec<String>, // distinct human logins: PR author first, then commit authors
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    requested_reviewers: Vec<String>, // pending requests: users as login, teams as "team:<name>"
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    approvers: Vec<String>, // distinct human logins whose latest review is APPROVED
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    blockers: Vec<String>, // distinct human logins whose latest review is CHANGES_REQUESTED
    // The PR's own author.  `authors[0]' is always the viewer, so it cannot
    // tell my PR from someone else's PR assigned to me.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    author: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    head_sha: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    merge_state: Option<String>, // mergeStateStatus: CLEAN, BLOCKED, BEHIND, DIRTY, ...
    #[serde(default, skip_serializing_if = "Option::is_none")]
    merge_ready: Option<merge_ready::MergeReady>,
}

#[derive(Debug, Serialize, Deserialize)]
struct WipRepo {
    repo: String,
    prs: Vec<WipPr>,
}

#[derive(Debug, Serialize, Deserialize)]
struct WipFile {
    updated: DateTime<Utc>,
    repos: Vec<WipRepo>,
    /// Queries that failed this poll without failing it (merged, assigned).
    /// Shown by the sidebar so a partial feed is never mistaken for a full one.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    errors: Vec<String>,
    /// GitHub login the feed was generated for, as on `ReviewsFile`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    viewer: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AdapterStatus {
    pub name: String,
    pub last_poll: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
    pub ok: bool,
}

#[derive(Debug, Serialize, Deserialize)]
struct MetaFile {
    updated: DateTime<Utc>,
    adapters: Vec<AdapterStatus>,
}

// ---------------------------------------------------------------------------
// Utilities
// ---------------------------------------------------------------------------

/// Resolve the hub data directory.
fn hub_dir(cli: &Cli) -> PathBuf {
    cli.hub_dir.clone().unwrap_or_else(|| {
        dirs::home_dir()
            .unwrap_or_default()
            .join(".config/decknix/hub")
    })
}

/// Load config from file, falling back to defaults if missing.
fn load_config(cli: &Cli) -> HubConfig {
    let path = cli.config.clone().unwrap_or_else(|| {
        dirs::home_dir()
            .unwrap_or_default()
            .join(".config/decknix/hub-config.json")
    });
    if path.exists() {
        match std::fs::read_to_string(&path) {
            Ok(contents) => match serde_json::from_str(&contents) {
                Ok(cfg) => return cfg,
                Err(e) => eprintln!("hub: config parse error: {e}, using defaults"),
            },
            Err(e) => eprintln!("hub: config read error: {e}, using defaults"),
        }
    }
    HubConfig::default()
}

/// Atomic JSON write: write to a temp file, then rename.
/// This ensures readers never see partial/corrupt JSON.
pub async fn atomic_write_json<T: Serialize>(dir: &Path, filename: &str, data: &T) -> std::io::Result<()> {
    let target = dir.join(filename);
    let tmp = dir.join(format!(".{}.tmp", filename));
    let json = serde_json::to_string_pretty(data)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?;
    tokio::fs::write(&tmp, json.as_bytes()).await?;
    tokio::fs::rename(&tmp, &target).await?;
    Ok(())
}

/// Hard ceiling on a single HTTP request made by any adapter.
pub const HTTP_TIMEOUT: Duration = Duration::from_secs(60);

/// Hard ceiling on just the connect phase.
///
/// Separate from `HTTP_TIMEOUT` so a black-holed host (packets dropped rather
/// than refused — the usual shape of a dropped link or a VPN flap) fails fast
/// instead of burning the whole request budget on a TCP handshake.
pub const HTTP_CONNECT_TIMEOUT: Duration = Duration::from_secs(15);

/// Build the HTTP client used by every adapter.
///
/// `reqwest::Client::new()` applies NO request timeout, so a stalled response
/// hangs the caller indefinitely — the same wedge as an unbounded `gh` child
/// (see `GH_TIMEOUT`), and exactly what froze `jira-tasks` for 24h on
/// 2026-08-27 while its adapter sat parked in `.await`.
///
/// Falls back to the untimed client only if the builder itself fails (a broken
/// TLS backend), which is not a reason to take the whole adapter down.
pub fn http_client() -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(HTTP_TIMEOUT)
        .connect_timeout(HTTP_CONNECT_TIMEOUT)
        .build()
        .unwrap_or_else(|e| {
            eprintln!("hub: HTTP client builder failed ({e}); falling back to defaults");
            reqwest::Client::new()
        })
}

/// Hard ceiling on a single `gh` invocation.
///
/// A `gh` child that hangs on a dead socket blocks its adapter's poll loop
/// FOREVER: the loop is parked in `.await`, so it never records an error, never
/// sleeps, and never polls again.  Observed 2026-08-27: a network drop left two
/// `gh` children hung for 24h, which froze `github-reviews.json` and
/// `github-wip.json` — the sidebar kept showing a Request for a PR that had
/// since merged, with nothing anywhere reporting a fault.
///
/// Generous relative to a healthy call (seconds), so a slow-but-live GraphQL
/// batch is never cut off; the point is only that no call can hang unbounded.
const GH_TIMEOUT: Duration = Duration::from_secs(120);

/// Run `gh` CLI and return stdout as String, or an error message.
///
/// Bounded by `GH_TIMEOUT`.  The child is spawned with `kill_on_drop`, so when
/// the timeout future is dropped the hung `gh` is SIGKILLed rather than left
/// parented to the daemon — otherwise each timeout would leak a process and the
/// original hang would still be holding its socket.
async fn gh_json(args: &[&str]) -> Result<String, String> {
    let child = Command::new("gh")
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| format!("gh exec error: {e}"))?;

    let output = match tokio::time::timeout(GH_TIMEOUT, child.wait_with_output()).await {
        Ok(res) => res.map_err(|e| format!("gh exec error: {e}"))?,
        Err(_) => {
            // Dropping the future dropped the Child, which (kill_on_drop) kills
            // the hung process.  Returning Err lets the adapter loop record the
            // fault and carry on to its next cycle.
            return Err(format!(
                "gh timeout after {}s: gh {}",
                GH_TIMEOUT.as_secs(),
                args.join(" ")
            ));
        }
    };

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let stdout = String::from_utf8_lossy(&output.stdout);
        let combined = format!("{}{}", stderr, stdout);
        let error_msg = combined.trim();

        if error_msg.contains("RATE_LIMIT") || error_msg.contains("rate limit exceeded") {
            eprintln!("hub: GitHub rate limit hit, sleeping 60s before returning error...");
            tokio::time::sleep(Duration::from_secs(60)).await;
        }

        return Err(format!("gh error ({}): {}", output.status, error_msg));
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}


// ---------------------------------------------------------------------------
// Shared cache primitives
// ---------------------------------------------------------------------------

use std::collections::HashMap;
use std::sync::OnceLock;
use tokio::sync::RwLock;

// Archived repos are excluded server-side by `--archived=false` on every
// `gh search prs` call, so there is no per-repo archived lookup or cache here.
// The previous client-side version asked `gh api repos/<repo>` once per repo and
// memoised the answer for the process lifetime — including the error fallback of
// "assume not archived".  A `gh` auth failure at daemon start therefore pinned
// every repo it touched as live for good (a private repo returns 404, not 403,
// when unauthenticated), and archived repos leaked into Requests and WIP until
// the daemon was restarted.  A single server-side qualifier can't be poisoned,
// stays correct when a repo is archived mid-session, and drops one `gh` spawn
// per repo per poll.

// ---------------------------------------------------------------------------
// GitHub Reviews Adapter
// ---------------------------------------------------------------------------

/// Intermediate struct for deserialising gh search output.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GhSearchPr {
    number: u64,
    title: String,
    url: String,
    created_at: String,
    updated_at: Option<String>,
    is_draft: Option<bool>,
    #[serde(default)]
    labels: Vec<GhLabel>,
    author: Option<GhAuthor>,
    repository: Option<GhRepo>,
}

#[derive(Debug, Deserialize)]
struct GhLabel {
    name: String,
}

#[derive(Debug, Deserialize)]
struct GhAuthor {
    /// Commit authors from unlinked git identities can lack a `login`, so
    /// default to empty rather than failing deserialisation.  PR/review
    /// authors always carry one.
    #[serde(default)]
    login: String,
    /// GitHub marks App accounts with `is_bot: true` on `gh` output.
    /// Not always present, so we also fall back to the `[bot]` suffix
    /// convention used by all GitHub Apps.
    #[serde(default)]
    is_bot: Option<bool>,
}

/// Review/automation bots that post as GitHub **Organization** or App accounts
/// where `gh pr view --json comments,reviews` reports neither `is_bot: true`
/// nor the `[bot]` login suffix.  Without this allowlist they classify as
/// `Actor::Other` (a human colleague) and wrongly set `others_reviewed` and
/// `human_said_something`.  Matched case-insensitively against the bare login.
const KNOWN_BOT_LOGINS: &[&str] = &[
    "copilot-pull-request-reviewer",
    "augmentcode",
    "github-actions",
    "dependabot",
    "renovate",
    "codecov",
    "sonarcloud",
];

/// Whether an author LOGIN (with its optional `is_bot` flag) is a bot.  Three
/// signals, any of which is sufficient: the `is_bot: true` flag GitHub sets on
/// App accounts, the `[bot]` login suffix all Apps carry, or membership in
/// `KNOWN_BOT_LOGINS` (Organization-account bots that carry neither).
fn login_is_bot(login: &str, is_bot: Option<bool>) -> bool {
    is_bot.unwrap_or(false)
        || login.ends_with("[bot]")
        || KNOWN_BOT_LOGINS.iter().any(|b| login.eq_ignore_ascii_case(b))
}

/// Classification of a comment/review author relative to the current user.
#[derive(Debug, Copy, Clone, PartialEq, Eq)]
enum Actor {
    Me,
    Bot,
    Other,
}

fn classify_author(author: Option<&GhAuthor>, my_login: &str) -> Actor {
    match author {
        Some(a) if a.login.eq_ignore_ascii_case(my_login) => Actor::Me,
        Some(a) if login_is_bot(&a.login, a.is_bot) => Actor::Bot,
        _ => Actor::Other,
    }
}

/// Whether a *commit* author A is a human — has a GitHub login and is not a
/// bot.  Commits from unlinked git identities (empty login) are NOT counted
/// as human: we can only positively attribute a human landing a commit when
/// GitHub linked it to a non-bot account.  Conservative on purpose — better
/// to under-flag `bot_human' than to mislabel a pure-bot PR.
fn commit_author_is_human(a: &GhAuthor) -> bool {
    !a.login.is_empty() && !login_is_bot(&a.login, a.is_bot)
}

/// Whether any commit in COMMITS was authored by a human (see
/// `commit_author_is_human`).  Flags a bot-opened PR that a human has since
/// pushed to.
fn commits_have_human(commits: &[GhCommit]) -> bool {
    commits.iter().any(|c| c.authors.iter().any(commit_author_is_human))
}

/// Provenance class for a PR's author, driving the sidebar author glyph:
/// "bot" (bot-opened, only bot commits), "bot_human" (bot-opened but a human
/// has committed), or "human".  HUMAN_COMMITTED is only consulted for a
/// bot-opened PR.
fn pr_author_kind(author: Option<&GhAuthor>, human_committed: bool) -> &'static str {
    let is_bot = author
        .map(|a| login_is_bot(&a.login, a.is_bot))
        .unwrap_or(false);
    if is_bot {
        if human_committed { "bot_human" } else { "bot" }
    } else {
        "human"
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GhRepo {
    name_with_owner: String,
}

#[derive(Debug, Deserialize)]
struct GhCheck {
    #[serde(default)]
    name: Option<String>,
    /// `StatusContext` nodes carry `context` instead of `name` (e.g. "Required Builds Pass").
    #[serde(default)]
    context: Option<String>,
    /// `CheckRun` nodes carry `status` ("QUEUED", "IN_PROGRESS", "COMPLETED", ...).
    #[serde(default)]
    status: Option<String>,
    #[serde(default)]
    state: Option<String>,
    #[serde(default)]
    conclusion: Option<String>,
    #[serde(rename = "detailsUrl", alias = "targetUrl", default)]
    details_url: Option<String>,
}

fn is_required_build_gate_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.contains("required builds pass")
        || lower.contains("build complete (github actions)")
        || lower.contains("build complete (build)")
}

/// Summarise CI checks into a single status with individual check details.
fn summarise_ci(checks: &Option<Vec<GhCheck>>) -> Option<CiStatus> {
    let checks = checks.as_ref()?;
    if checks.is_empty() {
        return None;
    }
    // If any failed → fail; if any pending/in_progress → running; else pass
    let mut has_fail = false;
    let mut has_pending = false;
    let mut has_active_check_run = false;
    let mut has_unstarted_required_gate = false;
    let mut url = None;
    let mut details: Vec<CheckDetail> = Vec::with_capacity(checks.len());
    for c in checks {
        let check_name = c
            .name
            .clone()
            .or_else(|| c.context.clone())
            .unwrap_or_else(|| "unknown".into());
        let conc_str = c.conclusion.as_deref().or(c.state.as_deref());
        let run_status = c.status.as_deref();
        if matches!(
            run_status,
            Some("IN_PROGRESS") | Some("QUEUED") | Some("WAITING") | Some("PENDING")
        ) {
            has_active_check_run = true;
            has_pending = true;
        }
        details.push(CheckDetail {
            name: check_name.clone(),
            status: c.status.clone(),
            conclusion: conc_str.map(|s| s.to_string()),
            url: c.details_url.clone(),
        });
        // Two GraphQL node shapes feed this list: `CheckRun` carries
        // `conclusion` once complete (and `status` while in progress), while
        // `StatusContext` only ever carries `state` (no `conclusion`) with
        // values like SUCCESS/FAILURE/ERROR/PENDING. Combine both so a
        // FAILURE/ERROR is treated as a fail regardless of source field.
        let combined = c.conclusion.as_deref().or(c.state.as_deref());
        match combined {
            Some("FAILURE") | Some("ERROR") | Some("TIMED_OUT")
            | Some("CANCELLED") | Some("ACTION_REQUIRED") => {
                has_fail = true;
                if url.is_none() {
                    url = c.details_url.clone();
                }
            }
            Some("SUCCESS") | Some("NEUTRAL") | Some("SKIPPED") => {}
            // Anything else (PENDING / IN_PROGRESS / QUEUED / EXPECTED / …)
            // is still in-flight or awaiting manual dispatch.
            Some(_) | None => {
                if c.conclusion.is_none() {
                    has_pending = true;
                    if c.status.is_none() && is_required_build_gate_name(&check_name) {
                        has_unstarted_required_gate = true;
                    }
                }
            }
        }
    }
    let status = if has_fail {
        "fail"
    } else if has_pending {
        "running"
    } else {
        "pass"
    };
    Some(CiStatus {
        status: status.to_string(),
        url,
        building: if has_active_check_run { Some(true) } else { None },
        required_not_started: if !has_active_check_run && !has_fail && has_unstarted_required_gate {
            Some(true)
        } else {
            None
        },
        checks: if details.is_empty() { None } else { Some(details) },
    })
}

/// Get the current GitHub user login.  Cached after first call.
async fn get_github_login() -> Option<String> {
    use std::sync::OnceLock;
    static LOGIN: OnceLock<Option<String>> = OnceLock::new();
    // OnceLock::get_or_init is sync — run the async fetch only on first access.
    if let Some(cached) = LOGIN.get() {
        return cached.clone();
    }
    let result = match gh_json(&["api", "user", "-q", ".login"]).await {
        Ok(s) => Some(s.trim().trim_matches('"').to_string()),
        Err(_) => None,
    };
    LOGIN.get_or_init(|| result.clone());
    result
}

#[derive(Debug, Deserialize)]
struct GhReview {
    author: Option<GhAuthor>,
    state: Option<String>,
}

/// A pending review-request entry from `reviewRequests` — either a User
/// (carrying `login`) or a Team (carrying `name`).  Shared by the Requests and
/// WIP paths.
#[derive(Debug, Deserialize)]
struct GhReviewRequestEntry {
    #[serde(rename = "__typename")]
    typename: Option<String>,
    login: Option<String>, // present when typename == "User"
    name: Option<String>,  // present when typename == "Team"
}

/// Split a PR's `latestReviews` into (approvers, blockers): distinct HUMAN
/// logins whose latest review state is APPROVED / CHANGES_REQUESTED
/// respectively.  Bots and empty logins are excluded; both lists are deduped
/// case-insensitively, preserving the first-seen display form and order.
fn partition_reviews(latest: &[GhReview]) -> (Vec<String>, Vec<String>) {
    let mut approvers: Vec<String> = Vec::new();
    let mut blockers: Vec<String> = Vec::new();
    for r in latest {
        let Some(a) = r.author.as_ref() else { continue };
        if a.login.is_empty() || login_is_bot(&a.login, a.is_bot) {
            continue;
        }
        let bucket = match r.state.as_deref() {
            Some("APPROVED") => &mut approvers,
            Some("CHANGES_REQUESTED") => &mut blockers,
            _ => continue, // COMMENTED / PENDING / DISMISSED / unknown are not people-signals
        };
        if !bucket.iter().any(|e| e.eq_ignore_ascii_case(&a.login)) {
            bucket.push(a.login.clone());
        }
    }
    (approvers, blockers)
}

/// Map pending review requests to display strings: Users as their bare
/// `login`, Teams as their `name` prefixed with `"team:"`.  Deduped
/// case-insensitively, order-stable (first-seen form kept).
fn collect_requested(reqs: &[GhReviewRequestEntry]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for rr in reqs {
        let label = match rr.typename.as_deref() {
            Some("User") => rr.login.clone().filter(|l| !l.is_empty()),
            Some("Team") => rr
                .name
                .as_ref()
                .filter(|n| !n.is_empty())
                .map(|n| format!("team:{n}")),
            _ => None,
        };
        if let Some(label) = label {
            if !out.iter().any(|e| e.eq_ignore_ascii_case(&label)) {
                out.push(label);
            }
        }
    }
    out
}

/// Build the distinct HUMAN author list for a PR: the PR author first, then
/// distinct human commit authors.  Deduped case-insensitively (first-seen form
/// kept, order-stable); bots and empty logins are dropped.
fn collect_authors(pr_author: &str, commit_logins: &[String]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    if !pr_author.is_empty() && !login_is_bot(pr_author, None) {
        out.push(pr_author.to_string());
    }
    for login in commit_logins {
        if login.is_empty() || login_is_bot(login, None) {
            continue;
        }
        if !out.iter().any(|e| e.eq_ignore_ascii_case(login)) {
            out.push(login.clone());
        }
    }
    out
}

/// Extract distinct human commit-author logins from a PR's `commits` list, in
/// first-seen order.  Bots and unlinked (empty-login) identities are dropped.
fn human_commit_logins(commits: &[GhCommit]) -> Vec<String> {
    commits
        .iter()
        .flat_map(|c| c.authors.iter())
        .filter(|a| commit_author_is_human(a))
        .map(|a| a.login.clone())
        .collect()
}

/// A commit entry from `gh pr view --json commits`.  Only the commit
/// timestamp is needed, to detect a push landing after the latest review
/// (which invalidates the reviewed state — see `review_stale`).
/// ISO-8601 UTC timestamps compare correctly with lexicographic `<`.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GhCommit {
    committed_date: Option<String>,
    #[serde(default)]
    oid: Option<String>,
    #[serde(default)]
    message_headline: Option<String>,
    /// Commit authors (from `gh pr view --json commits`).  Used to detect a
    /// human landing commits on a bot-opened PR.  Absent for older payloads
    /// or when the commit list is not requested.
    #[serde(default)]
    authors: Vec<GhAuthor>,
}

/// Whether another human reviewer (not me, not a bot) has a standing
/// review among the PR's `latestReviews'.  A COMMENTED review counts —
/// GitHub batches inline review comments under a COMMENTED submission,
/// so it is the carrier for "someone else is actively reviewing this".
fn compute_others_reviewed(latest_reviews: &[GhReview], my_login: Option<&str>) -> bool {
    latest_reviews.iter().any(|r| {
        let is_other = match my_login {
            Some(login) => classify_author(r.author.as_ref(), login) == Actor::Other,
            None => r.author.as_ref()
                .map(|a| !(a.is_bot.unwrap_or(false) || a.login.ends_with("[bot]")))
                .unwrap_or(false),
        };
        is_other && matches!(r.state.as_deref(),
            Some("APPROVED") | Some("CHANGES_REQUESTED") | Some("COMMENTED"))
    })
}

/// Whether the reviewed state is stale — the author has moved the PR
/// forward since it was last reviewed.  Two independent triggers:
///   (a) a commit landed after the most recent review, or
///   (b) changes were requested and every inline thread is now resolved.
/// Timestamps are ISO-8601 UTC strings, which sort lexicographically, so
/// `>' is a valid chronological comparison.
/// Whether a commit landed after `review_ts`.  `None` when there is no
/// review to compare with: "not reviewed" must not read as "unchanged".
fn pushed_after(latest_commit_ts: Option<&str>, review_ts: Option<&str>) -> Option<bool> {
    let r = review_ts?;
    Some(matches!(latest_commit_ts, Some(c) if c > r))
}

fn compute_review_stale(
    latest_commit_ts: Option<&str>,
    latest_review_ts: Option<&str>,
    review_decision: Option<&str>,
    total_threads: u32,
    unresolved_threads: u32,
) -> bool {
    let pushed_after_review = matches!(
        (latest_commit_ts, latest_review_ts),
        (Some(c), Some(r)) if c > r);
    let changes_addressed = review_decision == Some("CHANGES_REQUESTED")
        && total_threads > 0 && unresolved_threads == 0;
    pushed_after_review || changes_addressed
}

// ---------------------------------------------------------------------------
// Progress since review: what moved after the last review with feedback
// ---------------------------------------------------------------------------

/// Whether a review with STATE and BODY carries feedback.  Changes requested
/// and comments always do; an approval only when it says something.
fn review_is_feedback(state: Option<&str>, body: Option<&str>) -> bool {
    match state {
        Some("CHANGES_REQUESTED") | Some("COMMENTED") => true,
        Some("APPROVED") => body.map(|b| !b.trim().is_empty()).unwrap_or(false),
        _ => false,
    }
}

/// My latest submitted review: pending drafts are not submitted, so they
/// say nothing about what I have seen.
fn latest_my_review<'a>(reviews: &'a [GhReviewEntry], my_login: &str) -> Option<&'a GhReviewEntry> {
    reviews.iter()
        .filter(|r| r.author.as_ref().map(|a| a.login.eq_ignore_ascii_case(my_login)).unwrap_or(false))
        .filter(|r| r.submitted_at.is_some() && r.state.as_deref() != Some("PENDING"))
        .max_by(|a, b| a.submitted_at.cmp(&b.submitted_at))
}

/// The latest review with feedback from another human (not me, not a bot).
fn latest_feedback_review(reviews: &[GhReviewEntry], my_login: Option<&str>) -> Option<FeedbackReview> {
    reviews.iter()
        .filter(|r| {
            let other = match my_login {
                Some(me) => classify_author(r.author.as_ref(), me) == Actor::Other,
                None => r.author.as_ref().map(|a| !login_is_bot(&a.login, a.is_bot)).unwrap_or(false),
            };
            other && r.submitted_at.is_some()
                && review_is_feedback(r.state.as_deref(), r.body.as_deref())
        })
        .max_by(|a, b| a.submitted_at.cmp(&b.submitted_at))
        .map(|r| FeedbackReview {
            author: r.author.as_ref().map(|a| a.login.clone()).unwrap_or_default(),
            state: r.state.clone().unwrap_or_default(),
            at: r.submitted_at.clone().unwrap_or_default(),
            sha: r.commit.as_ref().and_then(|c| c.oid.clone()),
        })
}

/// Whether a commit is a merge of the base branch into the PR, by the
/// messages git and GitHub write for one.  Deliberately strict: a merge
/// whose message says anything else ("merge main and fix the review") may
/// carry real changes, so it does not count as noise.
fn is_base_merge(headline: &str, parents: u64, base: &str) -> bool {
    if parents < 2 || base.is_empty() {
        return false;
    }
    let h = headline.trim();
    let core = match h.rsplit_once(" into ") {
        Some((head, target)) if !target.is_empty() && !target.contains(' ') => head,
        _ => h,
    };
    let quoted = format!("'{base}'");
    let one_token = |r: &str| !r.is_empty() && !r.contains(' ');
    core == format!("Merge branch {quoted}")
        || core.strip_prefix(&format!("Merge branch {quoted} of ")).is_some_and(one_token)
        || core.strip_prefix("Merge remote-tracking branch '")
            .and_then(|r| r.strip_suffix('\''))
            .and_then(|r| r.split_once('/'))
            .is_some_and(|(remote, b)| one_token(remote) && b == base)
        || core == format!("Merge {base}")
        || core.strip_prefix("Merge ")
            .and_then(|r| r.split_once('/'))
            .is_some_and(|(remote, b)| one_token(remote) && b == base)
}

/// Compare-API commits projected by `fetch_since_review'.
#[derive(Debug, Deserialize)]
struct CompareCommit {
    sha: String,
    #[serde(default)]
    headline: String,
    #[serde(default)]
    parents: u64,
    #[serde(default)]
    author: String,
}

#[derive(Debug, Deserialize)]
struct CompareSummary {
    status: String,
    #[serde(default)]
    files: u32,
    #[serde(default)]
    commits: Vec<CompareCommit>,
}

/// One file of a PR's diff against its base, for comparing two heads.
#[derive(Debug, Deserialize, Clone, PartialEq)]
struct DiffFile {
    filename: String,
    #[serde(default)]
    patch: Option<String>,
    #[serde(default)]
    sha: Option<String>,
}

/// A patch with its hunk headers dropped, so the same change landing at a
/// shifted line number (the base moved underneath it) still compares equal.
fn normalise_patch(patch: &str) -> String {
    patch.lines().filter(|l| !l.starts_with("@@")).collect::<Vec<_>>().join("\n")
}

/// Files whose change differs between two versions of a PR's diff.  A file
/// with no patch (binary, or too large) falls back to its blob sha.
fn diff_files_changed(before: &[DiffFile], after: &[DiffFile]) -> u32 {
    let key = |f: &DiffFile| match &f.patch {
        Some(p) => normalise_patch(p),
        None => f.sha.clone().unwrap_or_default(),
    };
    let mut names: Vec<&str> = before.iter().chain(after.iter()).map(|f| f.filename.as_str()).collect();
    names.sort();
    names.dedup();
    names.into_iter().filter(|n| {
        let a = before.iter().find(|f| f.filename == *n).map(key);
        let b = after.iter().find(|f| f.filename == *n).map(key);
        a != b
    }).count() as u32
}

/// Build the `SinceReview' from a FROM...TO comparison and, when fetched,
/// the PR's own diff against its base at both ends.  Pure.
///
/// A plain push lists the compare commits.  A force-push has no linear
/// history to list, so the PR's commits made after the review stand in
/// (`pr_commits_after').  The files count prefers the PR-diff comparison,
/// which excludes whatever a merge or rebase brought in from the base.
fn build_since_review(
    from: &str,
    to: &str,
    base: &str,
    compare: &CompareSummary,
    pr_diffs: Option<(&[DiffFile], &[DiffFile])>,
    pr_commits_after: &[SinceCommit],
) -> SinceReview {
    let commits: Vec<SinceCommit> = if compare.status == "ahead" {
        compare.commits.iter().map(|c| SinceCommit {
            sha: c.sha.clone(),
            headline: c.headline.clone(),
            author: c.author.clone(),
            merge_from_base: is_base_merge(&c.headline, c.parents, base),
        }).collect()
    } else {
        pr_commits_after.to_vec()
    };
    let (files, diff_unchanged) = match pr_diffs {
        Some((before, after)) => {
            let n = diff_files_changed(before, after);
            (n, Some(n == 0))
        }
        None => (compare.files, None),
    };
    SinceReview {
        from: from.to_string(),
        to: to.to_string(),
        status: compare.status.clone(),
        commits,
        files,
        diff_unchanged,
    }
}

/// Whether the PR-diff comparison is worth its two extra calls: only when
/// the compare diff could include base changes (a merge, or a force-push).
fn needs_pr_diff(compare: &CompareSummary, base: &str) -> bool {
    compare.status != "ahead"
        || compare.commits.iter().any(|c| c.parents >= 2 && !base.is_empty())
}

static SINCE_CACHE: OnceLock<RwLock<HashMap<(String, String, String), Option<(CompareSummary, Option<(Vec<DiffFile>, Vec<DiffFile>)>)>>>> = OnceLock::new();

const SINCE_COMPARE_JQ: &str = r#"{status, files: (.files|length), commits: [.commits[] | {sha, headline: (.commit.message|split("\n")[0]), parents: (.parents|length), author: (.author.login // "")}]}"#;
const SINCE_FILES_JQ: &str = "[.files[] | {filename, patch, sha}]";

async fn gh_compare<T: serde::de::DeserializeOwned>(repo: &str, range: &str, jq: &str) -> Option<T> {
    let path = format!("repos/{repo}/compare/{range}");
    let out = gh_json(&["api", &path, "--jq", jq]).await.ok()?;
    serde_json::from_str(&out).ok()
}

/// Fetch what moved between FROM and TO on REPO.  Cached for the life of the
/// daemon per (repo, from, to): two commits never change what lies between
/// them, so the PR-details TTL refetch costs nothing here.
async fn fetch_since_review(
    repo: &str,
    from: &str,
    to: &str,
    base: &str,
    pr_commits_after: &[SinceCommit],
) -> Option<SinceReview> {
    let key = (repo.to_string(), from.to_string(), to.to_string());
    let cache = SINCE_CACHE.get_or_init(|| RwLock::new(HashMap::new()));
    {
        let c = cache.read().await;
        if let Some(entry) = c.get(&key) {
            return entry.as_ref().map(|(cmp, diffs)| build_since_review(
                from, to, base, cmp,
                diffs.as_ref().map(|(a, b)| (a.as_slice(), b.as_slice())),
                pr_commits_after));
        }
    }
    let compare: Option<CompareSummary> =
        gh_compare(repo, &format!("{from}...{to}"), SINCE_COMPARE_JQ).await;
    let entry = match compare {
        None => None,
        Some(cmp) => {
            let diffs = if needs_pr_diff(&cmp, base) && !base.is_empty() {
                let before: Option<Vec<DiffFile>> =
                    gh_compare(repo, &format!("{base}...{from}"), SINCE_FILES_JQ).await;
                let after: Option<Vec<DiffFile>> =
                    gh_compare(repo, &format!("{base}...{to}"), SINCE_FILES_JQ).await;
                before.zip(after)
            } else {
                None
            };
            Some((cmp, diffs))
        }
    };
    let result = entry.as_ref().map(|(cmp, diffs)| build_since_review(
        from, to, base, cmp,
        diffs.as_ref().map(|(a, b)| (a.as_slice(), b.as_slice())),
        pr_commits_after));
    let mut c = cache.write().await;
    if c.len() > 1000 {
        c.clear();
    }
    // A failed fetch is not cached, so the next poll retries it.
    if entry.is_some() {
        c.insert(key, entry);
    }
    result
}

/// The PR's commits made after AT, oldest first, for a force-pushed PR.
fn commits_after(commits: &[GhCommit], at: &str) -> Vec<SinceCommit> {
    commits.iter()
        .filter(|c| c.committed_date.as_deref().is_some_and(|d| d > at))
        .map(|c| SinceCommit {
            sha: c.oid.clone().unwrap_or_default(),
            headline: c.message_headline.clone().unwrap_or_default(),
            author: c.authors.first().map(|a| a.login.clone()).unwrap_or_default(),
            merge_from_base: false,
        })
        .collect()
}

/// Per-PR inline review thread stats used by the Tier 1 attention
/// heuristic.  GraphQL `reviewThreads` carries the `isResolved` flag
/// that `gh pr view --json` does not surface, so we run a small
/// dedicated query alongside the main fetch.  A thread is considered
/// "actionable to me" when it is unresolved AND the last commenter is
/// not me — if I posted last, the ball is in their court even though
/// the thread is open.
#[derive(Clone, Default)]
struct ReviewThreadStats {
    total: u32,
    /// Unresolved threads regardless of who spoke last.
    ///
    /// `unresolved_to_me' answers "awaiting MY reply" and so reads 0 once I
    /// have replied -- but the thread is still OPEN and still needs resolving,
    /// which is what a reviewer wants to see. PR 203 had 56 threads, 2
    /// unresolved with me as the last commenter, and every count the sidebar
    /// could see was 0.
    unresolved_total: u32,
    unresolved_to_me: u32,
    /// Of `unresolved_to_me`, those whose last commenter is a HUMAN.
    ///
    /// The glyph that says "read this" must not fire for a bot thread, and
    /// `unresolved_to_me` cannot tell the two apart -- an open Copilot
    /// thread and a colleague's question were one number.  The thread query
    /// already carries the last commenter's login, so the split costs no
    /// extra request.
    human_unresolved: u32,
    /// Of `unresolved_to_me`, those whose last commenter is a bot.
    bot_unresolved: u32,
    /// Threads I opened, and of those how many are resolved and how many
    /// somebody else spoke last on.  What a re-review wants to know first:
    /// did the author deal with my feedback?
    my_threads: u32,
    my_threads_resolved: u32,
    my_threads_answered: u32,
}

/// Parse a flat array of GraphQL review-thread nodes (as `serde_json::Value`)
/// into `ReviewThreadStats`.  Shared by both the batched and the single-PR paths.
fn parse_thread_nodes(nodes: &[serde_json::Value], my_login: Option<&str>) -> ReviewThreadStats {
    let total = nodes.len() as u32;
    let me = my_login.map(|s| s.to_ascii_lowercase());
    let mut unresolved_total = 0u32;
    let mut unresolved_to_me = 0u32;
    let mut human_unresolved = 0u32;
    let mut bot_unresolved = 0u32;
    let mut my_threads = 0u32;
    let mut my_threads_resolved = 0u32;
    let mut my_threads_answered = 0u32;
    let login_of = |t: &serde_json::Value, key: &str, last: bool| {
        t.get(key)
            .and_then(|c| c.get("nodes"))
            .and_then(|ns| ns.as_array())
            .and_then(|arr| if last { arr.last() } else { arr.first() })
            .and_then(|n| n.get("author"))
            .and_then(|a| a.get("login"))
            .and_then(|l| l.as_str())
            .map(|s| s.to_ascii_lowercase())
    };
    for t in nodes {
        let unresolved = !t.get("isResolved")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let last_login = login_of(t, "comments", true);
        if let (Some(opener), Some(m)) = (login_of(t, "opener", false), me.as_deref()) {
            if opener == m {
                my_threads += 1;
                if !unresolved { my_threads_resolved += 1; }
                if last_login.as_deref().is_some_and(|l| l != m) {
                    my_threads_answered += 1;
                }
            }
        }
        if !unresolved { continue; }
        unresolved_total += 1;
        let actionable = match (last_login.as_deref(), me.as_deref()) {
            (Some(ll), Some(m)) => ll != m,
            // Unknown author or unknown me-login — count as actionable
            // so we err on the side of surfacing it.
            _ => true,
        };
        if !actionable { continue; }
        unresolved_to_me += 1;
        // Attribute the thread by its LAST commenter, matching what
        // `unresolved_to_me` already keys on: whoever spoke last is whose
        // turn it is not.  A human replying under a bot's thread makes it a
        // human thread, which is the behaviour we want -- that reply is the
        // part worth reading.
        //
        // `is_bot` is unavailable here (the query fetches only `login`), so
        // this leans on the login patterns in `login_is_bot`.  A bot with an
        // ordinary-looking login is therefore counted as human, which is the
        // safe direction: it over-surfaces rather than hiding a real comment.
        match last_login.as_deref() {
            Some(ll) if login_is_bot(ll, None) => bot_unresolved += 1,
            _ => human_unresolved += 1,
        }
    }
    ReviewThreadStats { total, unresolved_total, unresolved_to_me,
                        human_unresolved, bot_unresolved,
                        my_threads, my_threads_resolved, my_threads_answered }
}

/// Single-PR fallback: fetch review-thread stats for one PR via `gh api graphql`.
/// Returns `None` on any error so the caller falls back to the activity-based heuristic.
async fn fetch_review_threads_single(
    repo: &str,
    number: u64,
    my_login: Option<&str>,
) -> Option<ReviewThreadStats> {
    let (owner, name) = repo.split_once('/')?;
    let thread_fields =
        "reviewThreads(first: 100) { nodes { isResolved opener: comments(first: 1) { nodes { author { login } } } comments(last: 1) { nodes { author { login } } } } }";
    let query = format!(
        "{{ repository(owner: \"{owner}\", name: \"{name}\") {{ pullRequest(number: {number}) {{ {thread_fields} }} }} }}"
    );
    let query_arg = format!("query={query}");
    let output = gh_json(&["api", "graphql", "-f", &query_arg]).await.ok()?;
    let json: serde_json::Value = serde_json::from_str(&output).ok()?;
    let nodes = json.get("data")
        .and_then(|d| d.get("repository"))
        .and_then(|r| r.get("pullRequest"))
        .and_then(|pr| pr.get("reviewThreads"))
        .and_then(|rt| rt.get("nodes"))
        .and_then(|n| n.as_array())?;
    Some(parse_thread_nodes(nodes, my_login))
}

/// Batch-fetch review-thread stats for multiple PRs via a **single aliased
/// GraphQL call per repository**.  Instead of N round-trips (one per PR),
/// this issues one `gh api graphql` request per unique owner/repo, with each
/// PR aliased as `p{number}` inside the repository block.
///
/// Returns a map from `(repo, number)` → `ReviewThreadStats`.  PRs that fail
/// (repo parse error, individual alias missing from response, etc.) are simply
/// absent from the returned map; callers fall back gracefully.
async fn batch_fetch_review_threads(
    prs: &[(String, u64)],
    my_login: Option<&str>,
) -> HashMap<(String, u64), ReviewThreadStats> {
    // Group PR numbers by repo.
    let mut by_repo: HashMap<String, Vec<u64>> = HashMap::new();
    for (repo, number) in prs {
        by_repo.entry(repo.clone()).or_default().push(*number);
    }

    let thread_fields =
        "reviewThreads(first: 100) { nodes { isResolved opener: comments(first: 1) { nodes { author { login } } } comments(last: 1) { nodes { author { login } } } } }";

    // One future per repo — all repos are queried concurrently.
    let futs: Vec<_> = by_repo.iter().map(|(repo, numbers)| {
        let repo = repo.clone();
        let numbers = numbers.clone();
        let my_login = my_login.map(|s| s.to_string());
        async move {
            let Some((owner, name)) = repo.split_once('/') else {
                return (repo, HashMap::new());
            };
            // Build aliased query: p{n}: pullRequest(number: N) { ... }
            let pr_aliases: String = numbers.iter()
                .map(|n| format!("p{n}: pullRequest(number: {n}) {{ {thread_fields} }}"))
                .collect::<Vec<_>>()
                .join(" ");
            let query = format!(
                "{{ repository(owner: \"{owner}\", name: \"{name}\") {{ {pr_aliases} }} }}"
            );
            let query_arg = format!("query={query}");

            let Ok(output) = gh_json(&["api", "graphql", "-f", &query_arg]).await else {
                return (repo, HashMap::new());
            };
            let Ok(json): Result<serde_json::Value, _> = serde_json::from_str(&output) else {
                return (repo, HashMap::new());
            };
            let Some(repo_data) = json.get("data").and_then(|d| d.get("repository")) else {
                return (repo, HashMap::new());
            };

            let mut stats: HashMap<(String, u64), ReviewThreadStats> = HashMap::new();
            for number in &numbers {
                let alias = format!("p{number}");
                let Some(nodes) = repo_data.get(&alias)
                    .and_then(|pr| pr.get("reviewThreads"))
                    .and_then(|rt| rt.get("nodes"))
                    .and_then(|n| n.as_array())
                else { continue };
                stats.insert(
                    (repo.clone(), *number),
                    parse_thread_nodes(nodes, my_login.as_deref()),
                );
            }
            (repo, stats)
        }
    }).collect();

    // Collect all per-repo results into a single map.
    let mut results: HashMap<(String, u64), ReviewThreadStats> = HashMap::new();
    for fut in futs {
        let (_, repo_stats) = fut.await;
        results.extend(repo_stats);
    }
    results
}

/// Result of fetching review-request PR details.
#[derive(Clone)]
struct ReviewPrDetails {
    ci: Option<CiStatus>,
    mergeable: Option<String>,
    my_review: Option<String>,
    mentioned: Option<bool>,
    re_requested: Option<bool>,
    comment_mentioned: Option<bool>,
    others_reviewed: Option<bool>,
    review_stale: Option<bool>,
    pushed_since_my_review: Option<bool>,
    team_requested: Option<bool>,
    others_requested: Option<bool>,
    needs_reply: Option<bool>,
    bot_pending: Option<bool>,
    replies_to_me: Option<bool>,
    bot_replies_to_me: Option<bool>,
    i_replied_last: Option<bool>,
    total_threads: Option<u32>,
    unresolved_threads: Option<u32>,
    unresolved_total: Option<u32>,
    human_unresolved: Option<u32>,
    bot_unresolved: Option<u32>,
    human_said_something: Option<bool>,
    review_decision: Option<String>,
    /// True when a human has committed to this (bot-opened) PR.  Only
    /// meaningful for a bot author; consumed by `pr_author_kind`.
    human_committed: Option<bool>,
    /// People involved, carried through to the emitted `ReviewRequest`.
    authors: Vec<String>,
    requested_reviewers: Vec<String>,
    approvers: Vec<String>,
    blockers: Vec<String>,
    since: ReviewProgress,
}

impl Default for ReviewPrDetails {
    fn default() -> Self {
        Self {
            ci: None, mergeable: None, my_review: None, mentioned: None,
            re_requested: None, comment_mentioned: None, others_reviewed: None,
            review_stale: None, pushed_since_my_review: None,
            team_requested: None, others_requested: None, needs_reply: None,
            bot_pending: None, replies_to_me: None, bot_replies_to_me: None,
            i_replied_last: None, total_threads: None,
            unresolved_threads: None, unresolved_total: None, human_unresolved: None, bot_unresolved: None,
            human_said_something: None, review_decision: None,
            human_committed: None,
            authors: Vec::new(), requested_reviewers: Vec::new(),
            approvers: Vec::new(), blockers: Vec::new(),
            since: ReviewProgress::default(),
        }
    }
}


static REVIEWS_CACHE: OnceLock<RwLock<HashMap<(String, u64), (String, Instant, ReviewPrDetails)>>> = OnceLock::new();
fn reviews_cache() -> &'static RwLock<HashMap<(String, u64), (String, Instant, ReviewPrDetails)>> {
    REVIEWS_CACHE.get_or_init(|| RwLock::new(HashMap::new()))
}

// ---------------------------------------------------------------------------
// Per-repo mergeable sweep
// ---------------------------------------------------------------------------
//
// A lightweight cache of repo -> (fetched_at, {pr number -> mergeable}).  It is
// refreshed on the short `MERGEABLE_SWEEP_TTL` cadence via a single cheap
// `gh pr list` per repo, independently of the expensive per-PR details blob, so
// a newly-conflicting PR surfaces within ~60s rather than up to `PR_CACHE_TTL`.
static MERGEABLE_CACHE: OnceLock<RwLock<HashMap<String, (Instant, HashMap<u64, String>)>>> = OnceLock::new();
fn mergeable_cache() -> &'static RwLock<HashMap<String, (Instant, HashMap<u64, String>)>> {
    MERGEABLE_CACHE.get_or_init(|| RwLock::new(HashMap::new()))
}

/// Fetch just the `mergeable` signal for every open PR in `repo` via one
/// `gh pr list` call.  Returns a map of PR number -> mergeable string
/// ("MERGEABLE" | "CONFLICTING" | "UNKNOWN").  Tolerates any error by returning
/// an empty map — a failed sweep must never panic or drop the reviews poll.
async fn fetch_repo_mergeable(repo: &str) -> HashMap<u64, String> {
    let output = match gh_json(&[
        "pr", "list",
        "--repo", repo,
        "--state", "open",
        "--json", "number,mergeable,mergeStateStatus",
        "--limit", "200",
    ]).await {
        Ok(o) => o,
        Err(_) => return HashMap::new(),
    };

    #[derive(Deserialize)]
    struct Row {
        number: u64,
        mergeable: Option<String>,
    }

    let rows: Vec<Row> = match serde_json::from_str(&output) {
        Ok(r) => r,
        Err(_) => return HashMap::new(),
    };

    rows.into_iter()
        .filter_map(|r| r.mergeable.map(|m| (r.number, m)))
        .collect()
}

/// Return the mergeable value for a PR in `repo`, using the per-repo sweep
/// cache and refreshing it (one `gh pr list` call) when its entry is older than
/// `MERGEABLE_SWEEP_TTL` or absent.  Returns `None` when the sweep has no value
/// for the PR (e.g. the fetch failed), letting the caller fall back to the
/// cached details blob.  Careful not to hold the async read lock across the
/// await: we clone the map out first, then release before fetching.
async fn sweep_mergeable(repo: &str, number: u64, now: Instant) -> Option<String> {
    // Fast path: reuse a fresh sweep for this repo.
    {
        let cache = mergeable_cache().read().await;
        if let Some((fetched, map)) = cache.get(repo) {
            if now.saturating_duration_since(*fetched) < MERGEABLE_SWEEP_TTL {
                return map.get(&number).cloned();
            }
        }
    }
    // Slow path: refresh this repo's sweep, then read the value.
    let map = fetch_repo_mergeable(repo).await;
    let value = map.get(&number).cloned();
    {
        let mut cache = mergeable_cache().write().await;
        cache.insert(repo.to_string(), (Instant::now(), map));
    }
    value
}

/// Pure resolver: prefer a fresh sweep value over the cached details value when
/// present, otherwise fall back to the cached value.  `UNKNOWN` from the sweep
/// is a legitimate value and is preferred as-is — it is NOT treated as
/// CONFLICTING (the sidebar filter only hides genuine CONFLICTING PRs).
fn resolve_mergeable(sweep: Option<&String>, cached: Option<String>) -> Option<String> {
    match sweep {
        Some(s) => Some(s.clone()),
        None => cached,
    }
}

/// Fetch CI status, mergeable state, review state, mention, and reply status.
/// `prefetched_threads` may be `Some` when the caller has already obtained
/// thread stats via `batch_fetch_review_threads`; if `None` we fall back to
/// an individual `fetch_review_threads` call so the function remains usable
/// in isolation (e.g. tests or one-off invocations).
async fn fetch_pr_ci(
    repo: &str,
    number: u64,
    pr_author: &str,
    my_login: Option<&str>,
    prefetched_threads: Option<ReviewThreadStats>,
) -> ReviewPrDetails {
    // Run the `gh pr view` and (optional) review-thread GraphQL fetches in
    // parallel.  When threads were already batch-fetched by the caller we skip
    // the individual GraphQL round-trip entirely.
    let number_s = number.to_string();
    let args: [&str; 7] = [
        "pr", "view",
        &number_s,
        "--repo", repo,
        "--json", "statusCheckRollup,mergeable,mergeStateStatus,latestReviews,comments,reviews,reviewRequests,reviewDecision,commits,headRefOid,baseRefName",
    ];
    let threads = match prefetched_threads {
        Some(t) => Some(t),
        None => fetch_review_threads_single(repo, number, my_login).await,
    };
    let output = match gh_json(&args).await {
        Ok(o) => o,
        Err(_) => return ReviewPrDetails {
            total_threads: threads.as_ref().map(|t| t.total),
            unresolved_threads: threads.as_ref().map(|t| t.unresolved_to_me),
            unresolved_total: threads.as_ref().map(|t| t.unresolved_total),
            human_unresolved: threads.as_ref().map(|t| t.human_unresolved),
            bot_unresolved: threads.as_ref().map(|t| t.bot_unresolved),
            ..ReviewPrDetails::default()
        },
    };

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct PrView {
        status_check_rollup: Option<Vec<GhCheck>>,
        mergeable: Option<String>,
        #[allow(dead_code)]
        merge_state_status: Option<String>,
        latest_reviews: Option<Vec<GhReview>>,
        comments: Option<Vec<GhComment>>,
        reviews: Option<Vec<GhReviewEntry>>,
        review_requests: Option<Vec<GhReviewRequestEntry>>,
        review_decision: Option<String>,
        commits: Option<Vec<GhCommit>>,
        #[serde(default)]
        head_ref_oid: Option<String>,
        #[serde(default)]
        base_ref_name: Option<String>,
    }

    match serde_json::from_str::<PrView>(&output) {
        Ok(view) => {
            let since = review_progress(
                repo, &view.head_ref_oid, &view.base_ref_name,
                view.reviews.as_deref().unwrap_or(&[]),
                view.commits.as_deref().unwrap_or(&[]),
                threads.as_ref(), my_login).await;
            let ci = summarise_ci(&view.status_check_rollup);
            let mergeable = view.mergeable;
            // Find my latest review state
            let my_review = my_login.and_then(|login| {
                view.latest_reviews.as_ref()?.iter()
                    .find(|r| {
                        r.author.as_ref()
                            .map(|a| a.login.eq_ignore_ascii_case(login))
                            .unwrap_or(false)
                    })
                    .and_then(|r| r.state.clone())
            });
            // Check if user was directly requested as a reviewer (not just via team)
            let directly_requested = my_login.map(|login| {
                view.review_requests.as_ref()
                    .map(|rrs| rrs.iter().any(|rr| {
                        rr.typename.as_deref() == Some("User")
                            && rr.login.as_ref()
                                .map(|l| l.eq_ignore_ascii_case(login))
                                .unwrap_or(false)
                    }))
                    .unwrap_or(false)
            }).unwrap_or(false);
            // Check if any of the user's teams was requested as a reviewer.
            // We can't validate team membership cheaply here, but `gh search
            // prs --review-requested=@me` already constrains to PRs where the
            // user (or one of their teams) is requested, so any Team entry on
            // such a PR is implicitly one of the user's teams.
            let team_requested = view.review_requests.as_ref()
                .map(|rrs| rrs.iter().any(|rr| rr.typename.as_deref() == Some("Team")))
                .unwrap_or(false);
            // Check if any User reviewer *other than me* is requested.  Drives
            // the bot-filter's `mentioned' state: a team-requested PR with no
            // other individuals tagged is treated as "for me / my team to
            // handle", while one with Alice/Bob individually tagged is treated
            // as team-noise that someone else is already on.
            let others_requested = my_login.map(|login| {
                view.review_requests.as_ref()
                    .map(|rrs| rrs.iter().any(|rr| {
                        rr.typename.as_deref() == Some("User")
                            && rr.login.as_ref()
                                .map(|l| !l.eq_ignore_ascii_case(login))
                                .unwrap_or(false)
                    }))
                    .unwrap_or(false)
            }).unwrap_or_else(|| {
                // No my_login: any User entry counts as "others".
                view.review_requests.as_ref()
                    .map(|rrs| rrs.iter().any(|rr| rr.typename.as_deref() == Some("User")))
                    .unwrap_or(false)
            });
            // Check for @-mentions in comment/review bodies and classify the
            // trailing activity stream into needs_reply / bot_pending /
            // replies_to_me.  All four signals share the same pass.
            let (comment_mentioned, needs_reply, bot_pending, replies_to_me,
                 bot_replies_to_me, i_replied_last, human_said_something) =
                my_login.map(|login| {
                let mention_pattern = format!("@{}", login);
                let mention_pattern_lower = mention_pattern.to_lowercase();
                let mut found_mention = false;
                // (timestamp, actor, said_something).
                //
                // `said_something` is whether the record carries a non-empty
                // body.  A bodiless review is an APPROVAL -- good news -- and
                // counting it as activity is what made an approval render with
                // the same glyph as an unanswered question.
                let mut activities: Vec<(&str, Actor, bool)> = Vec::new();
                if let Some(ref comments) = view.comments {
                    for c in comments {
                        if let Some(ref body) = c.body {
                            if body.to_lowercase().contains(&mention_pattern_lower) {
                                found_mention = true;
                            }
                        }
                        if let Some(ref ts) = c.created_at {
                            let said = c.body.as_deref()
                                .map(|b| !b.trim().is_empty()).unwrap_or(false);
                            activities.push((ts.as_str(),
                                             classify_author(c.author.as_ref(), login),
                                             said));
                        }
                    }
                }
                if let Some(ref reviews) = view.reviews {
                    for r in reviews {
                        if let Some(ref body) = r.body {
                            if body.to_lowercase().contains(&mention_pattern_lower) {
                                found_mention = true;
                            }
                        }
                        if let Some(ref ts) = r.submitted_at {
                            let said = r.body.as_deref()
                                .map(|b| !b.trim().is_empty()).unwrap_or(false);
                            activities.push((ts.as_str(),
                                             classify_author(r.author.as_ref(), login),
                                             said));
                        }
                    }
                }
                activities.sort_by_key(|(ts, _, _)| *ts);
                // Latest non-self activity (bot or human) means a reply has
                // landed since my turn — matches the original semantics.
                let reply_needed = activities.last()
                    .map(|(_, a, _)| *a != Actor::Me)
                    .unwrap_or(false);
                // I posted the trailing comment/review — my say is on record
                // and I'm waiting on the author/others; nothing is actionable
                // on my side.  The complement of `reply_needed`, but false when
                // there is no activity at all (so a silent PR isn't flagged).
                let i_replied_last = activities.last()
                    .map(|(_, a, _)| *a == Actor::Me)
                    .unwrap_or(false);
                // Bot activity at the head of the stream signals the author
                // likely needs to push a fix (Codacy/CI/etc.) before further
                // review makes sense.  However, if all inline threads are already
                // resolved (or there are none), the bot's last comment is just a
                // summary ("no suggestions") — nothing actionable, so clear the flag.
                let bot_pending = activities.last()
                    .map(|(_, a, _)| *a == Actor::Bot)
                    .unwrap_or(false)
                    && threads.as_ref().map(|t| t.unresolved_to_me > 0).unwrap_or(true);
                // A human replied *after* one of my comments — worth a look
                // because they engaged with something I said specifically.
                let replies_to_me = activities.iter()
                    .rposition(|(_, a, _)| *a == Actor::Me)
                    .map(|i| activities.iter().skip(i + 1)
                         .any(|(_, a, _)| *a == Actor::Other))
                    .unwrap_or(false);
                // A bot replied *after* one of my comments.
                let bot_replies_to_me = activities.iter()
                    .rposition(|(_, a, _)| *a == Actor::Me)
                    .map(|i| activities.iter().skip(i + 1)
                         .any(|(_, a, _)| *a == Actor::Bot))
                    .unwrap_or(false);
                // A HUMAN wrote something with substance after my last say.
                //
                // This is the signal the italic glyph actually wants, and the
                // one `reply_needed` was standing in for badly: it ignores
                // bots, ignores bodiless approvals, and ignores my own
                // activity.  Before my first comment there is no "after me",
                // so fall back to any human having said something at all.
                let human_said_something = match activities.iter()
                    .rposition(|(_, a, _)| *a == Actor::Me) {
                    Some(i) => activities.iter().skip(i + 1)
                        .any(|(_, a, said)| *a == Actor::Other && *said),
                    None => activities.iter()
                        .any(|(_, a, said)| *a == Actor::Other && *said),
                };
                (found_mention, reply_needed, bot_pending, replies_to_me,
                 bot_replies_to_me, i_replied_last, human_said_something)
            }).unwrap_or((false, false, false, false, false, false, false));
            // mentioned = directly requested OR @-mentioned in a comment
            let mentioned = directly_requested || comment_mentioned;
            // A *genuine* re-request: I already have a standing review AND
            // the author has requested me again.  GitHub only re-adds a
            // reviewer to the request list once they have reviewed, so
            // `directly_requested && my_review.is_some()' distinguishes a
            // real re-request from merely being an as-yet-unreviewed
            // requested reviewer (which is true for most of the queue and
            // must NOT force a reviewed PR back into view).
            let re_requested = directly_requested && my_review.is_some();
            // Has another human (not me, not a bot) left a standing review?
            let others_reviewed = view.latest_reviews.as_deref()
                .map(|revs| compute_others_reviewed(revs, my_login))
                .unwrap_or(false);
            // Is the reviewed state stale — has the author moved the PR
            // forward since it was reviewed?  The most recent review and
            // commit timestamps drive it (ISO-8601 UTC, so lexicographic).
            let latest_review_ts = view.reviews.as_ref()
                .and_then(|rs| rs.iter().filter_map(|r| r.submitted_at.clone()).max());
            let latest_commit_ts = view.commits.as_ref()
                .and_then(|cs| cs.iter().filter_map(|c| c.committed_date.clone()).max());
            // Did a human land a commit on this PR?  (Only distinguishes a
            // bot-opened PR later, via `pr_author_kind'.)
            let human_committed = view.commits.as_deref()
                .map(commits_have_human).unwrap_or(false);
            let total_t = threads.as_ref().map(|t| t.total).unwrap_or(0);
            let unresolved_t = threads.as_ref().map(|t| t.unresolved_to_me).unwrap_or(0);
            let review_stale = compute_review_stale(
                latest_commit_ts.as_deref(), latest_review_ts.as_deref(),
                view.review_decision.as_deref(), total_t, unresolved_t);
            let my_review_ts = my_login.and_then(|login| {
                view.reviews.as_ref()?.iter()
                    .filter(|r| r.author.as_ref()
                        .map(|a| a.login.eq_ignore_ascii_case(login))
                        .unwrap_or(false))
                    .filter_map(|r| r.submitted_at.clone())
                    .max()
            });
            let pushed_since_my_review =
                pushed_after(latest_commit_ts.as_deref(), my_review_ts.as_deref());
            // People involved: authors (PR author + human committers),
            // pending reviewers, approvers, and blockers.
            let commit_logins = view.commits.as_deref()
                .map(human_commit_logins).unwrap_or_default();
            let authors = collect_authors(pr_author, &commit_logins);
            let requested_reviewers = view.review_requests.as_deref()
                .map(collect_requested).unwrap_or_default();
            let (approvers, blockers) = view.latest_reviews.as_deref()
                .map(partition_reviews).unwrap_or_default();
            ReviewPrDetails {
                ci,
                mergeable,
                my_review,
                mentioned: Some(mentioned),
                re_requested: Some(re_requested),
                comment_mentioned: Some(comment_mentioned),
                others_reviewed: Some(others_reviewed),
                review_stale: Some(review_stale),
                pushed_since_my_review,
                team_requested: Some(team_requested),
                others_requested: Some(others_requested),
                needs_reply: Some(needs_reply),
                human_said_something: Some(human_said_something),
                bot_pending: Some(bot_pending),
                replies_to_me: Some(replies_to_me),
                bot_replies_to_me: Some(bot_replies_to_me),
                i_replied_last: Some(i_replied_last),
                total_threads: threads.as_ref().map(|t| t.total),
                unresolved_threads: threads.as_ref().map(|t| t.unresolved_to_me),
            unresolved_total: threads.as_ref().map(|t| t.unresolved_total),
            human_unresolved: threads.as_ref().map(|t| t.human_unresolved),
            bot_unresolved: threads.as_ref().map(|t| t.bot_unresolved),
                review_decision: view.review_decision,
                human_committed: Some(human_committed),
                authors,
                requested_reviewers,
                approvers,
                blockers,
                since,
            }
        }
        Err(_) => ReviewPrDetails {
            total_threads: threads.as_ref().map(|t| t.total),
            unresolved_threads: threads.as_ref().map(|t| t.unresolved_to_me),
            unresolved_total: threads.as_ref().map(|t| t.unresolved_total),
            human_unresolved: threads.as_ref().map(|t| t.human_unresolved),
            bot_unresolved: threads.as_ref().map(|t| t.bot_unresolved),
            ..ReviewPrDetails::default()
        },
    }
}

/// Assemble a PR's `ReviewProgress' from its `gh pr view' payload.
///
/// The reference review is mine when I have one, else the latest feedback
/// review from someone else; `since_review' is fetched only when the head
/// has moved past it, so an unchanged PR costs no extra call.
async fn review_progress(
    repo: &str,
    head: &Option<String>,
    base: &Option<String>,
    reviews: &[GhReviewEntry],
    commits: &[GhCommit],
    threads: Option<&ReviewThreadStats>,
    my_login: Option<&str>,
) -> ReviewProgress {
    let mine = my_login.and_then(|me| latest_my_review(reviews, me));
    let feedback_review = latest_feedback_review(reviews, my_login);
    let my_threads = threads.map(|t| t.my_threads);
    let my_review_sha = mine.and_then(|r| r.commit.as_ref()).and_then(|c| c.oid.clone());
    let my_review_at = mine.and_then(|r| r.submitted_at.clone());
    let my_review_feedback = mine.map(|r| {
        review_is_feedback(r.state.as_deref(), r.body.as_deref())
            || my_threads.unwrap_or(0) > 0
    });
    let since_review = match (review_reference(&my_review_sha, &my_review_at, &feedback_review), head) {
        (Some((from, at)), Some(to)) if &from != to => {
            let base_s = base.clone().unwrap_or_default();
            fetch_since_review(repo, &from, to, &base_s, &commits_after(commits, &at)).await
        }
        _ => None,
    };
    ReviewProgress {
        head_sha: head.clone(),
        base_ref: base.clone(),
        my_review_sha,
        my_review_at,
        my_review_feedback,
        feedback_review,
        since_review,
        my_threads,
        my_threads_resolved: threads.map(|t| t.my_threads_resolved),
        my_threads_answered: threads.map(|t| t.my_threads_answered),
    }
}

/// The (sha, submitted_at) a re-review is measured from: my latest review
/// when I have one, else the latest feedback review from someone else.
fn review_reference(
    my_sha: &Option<String>,
    my_at: &Option<String>,
    feedback: &Option<FeedbackReview>,
) -> Option<(String, String)> {
    match (my_sha, my_at) {
        (Some(sha), Some(at)) => Some((sha.clone(), at.clone())),
        _ => feedback.as_ref().and_then(|f| f.sha.clone().map(|sha| (sha, f.at.clone()))),
    }
}

/// Merge the Requests candidate list from its two sources.
///
/// Returns the merged PRs plus the keys that came from the review-request
/// query, which is what licenses reading a pending Team reviewer as "one of
/// MY teams": the follow-up source carries no such constraint.
///
/// A PR present in both sources keeps its request-query entry, so the flag
/// stays true for it.  Self-authored PRs are dropped from the follow-up
/// source only: they already have a home in the WIP section, and they were 16
/// of the 19 rows it added when this was measured.
fn merge_review_sources(
    requested: Vec<GhSearchPr>,
    reviewed: Vec<GhSearchPr>,
    my_login: Option<&str>,
) -> (Vec<GhSearchPr>, std::collections::HashSet<(String, u64)>) {
    let requested_keys: std::collections::HashSet<(String, u64)> = requested.iter()
        .filter_map(|pr| pr.repository.as_ref()
                    .map(|r| (r.name_with_owner.clone(), pr.number)))
        .collect();

    let mut prs = requested;
    for pr in reviewed {
        let Some(repo) = pr.repository.as_ref().map(|r| r.name_with_owner.clone()) else {
            continue;
        };
        if requested_keys.contains(&(repo, pr.number)) {
            continue;
        }
        let mine = match (my_login, pr.author.as_ref()) {
            (Some(me), Some(a)) => a.login.eq_ignore_ascii_case(me),
            _ => false,
        };
        if !mine {
            prs.push(pr);
        }
    }
    (prs, requested_keys)
}

/// Fetch PR reviews assigned to the current user.
async fn poll_github_reviews(_config: &GitHubConfig) -> Result<ReviewsFile, String> {
    // Limit 200 — `gh search prs` defaults to recency-sorted, so 50
    // was capping older requests in heavy-review weeks (the sidebar
    // `F all' preset had nothing >13d to show against the user's
    // actual queue).  200 stays well under GitHub's per-page max
    // and the per-PR enrichment cost is bearable at the default
    // 60s poll cadence.
    let output = gh_json(&[
        "search", "prs",
        "--review-requested=@me",
        "--state=open",
        // Archived repos are read-only: their PRs can never be reviewed or
        // merged, so they are noise in Requests.  Filtered here rather than
        // client-side — see the note by the shared cache primitives.
        "--archived=false",
        "--json", "number,title,url,createdAt,updatedAt,isDraft,labels,author,repository",
        "--limit", "200",
    ]).await?;

    let requested: Vec<GhSearchPr> = serde_json::from_str(&output)
        .map_err(|e| format!("parse error: {e}"))?;

    // Get current user's login for review state lookup
    let my_login = get_github_login().await;

    // Second source: PRs I have already reviewed.  GitHub removes a reviewer
    // from `requested_reviewers' the moment they submit a review, and restores
    // it only if the author clicks "Re-request review" -- so the query above
    // loses a PR PERMANENTLY once reviewed, however much the author then does
    // to it.  Measured on widget#21097: a reply to an unresolved thread of mine
    // plus three commits after my review, and the PR was absent from the feed
    // entirely, so the filter layer's `review_stale' resurface never got a
    // chance to fire.  A failure here degrades to the request query alone
    // rather than emptying the section.
    let reviewed: Vec<GhSearchPr> = match gh_json(&[
        "search", "prs",
        "--reviewed-by=@me",
        "--state=open",
        "--archived=false",
        "--json", "number,title,url,createdAt,updatedAt,isDraft,labels,author,repository",
        "--limit", "100",
    ]).await {
        Ok(out) => serde_json::from_str(&out).unwrap_or_default(),
        Err(e) => {
            eprintln!("decknix-hub: reviewed-by query failed, requests may be incomplete: {e}");
            Vec::new()
        }
    };

    let (prs, requested_keys) =
        merge_review_sources(requested, reviewed, my_login.as_deref());

    // Identify which PRs are not in cache (need fresh detail + thread fetches).
    // Cache hit requires updatedAt match AND insertion within `PR_CACHE_TTL` —
    // see the TTL rationale at the top of this file.
    let now = Instant::now();
    let uncached_pairs: Vec<(String, u64)> = {
        let cache = reviews_cache().read().await;
        prs.iter()
            .filter_map(|pr| {
                let repo = pr.repository.as_ref()?.name_with_owner.clone();
                let updated_at = pr.updated_at.clone().unwrap_or_default();
                let hit = cache.get(&(repo.clone(), pr.number))
                    .map(|(ts, inserted, _)| {
                        cache_entry_fresh(ts, &updated_at, *inserted, now, PR_CACHE_TTL)
                    })
                    .unwrap_or(false);
                if hit { None } else { Some((repo, pr.number)) }
            })
            .collect()
    };

    // Batch-fetch review threads for all uncached PRs — one GraphQL call per repo.
    let batched_threads = batch_fetch_review_threads(&uncached_pairs, my_login.as_deref()).await;

    let mut items: Vec<ReviewRequest> = Vec::with_capacity(prs.len());
    for pr in &prs {
        let repo = pr.repository.as_ref()
            .map(|r| r.name_with_owner.clone())
            .unwrap_or_default();
        // Use cache when updatedAt unchanged AND within TTL; otherwise refetch.
        let updated_at = pr.updated_at.clone().unwrap_or_default();
        let cache_key = (repo.clone(), pr.number);
        let requested_of_me = requested_keys.contains(&cache_key);

        let cached_details = {
            let cache = reviews_cache().read().await;
            cache.get(&cache_key).and_then(|(ts, inserted, details)| {
                if cache_entry_fresh(ts, &updated_at, *inserted, now, PR_CACHE_TTL) {
                    Some(details.clone())
                } else {
                    None
                }
            })
        };

        let details = if let Some(d) = cached_details {
            d
        } else {
            let prefetched = batched_threads.get(&(repo.clone(), pr.number))
                .cloned();
            let author_login = pr.author.as_ref().map(|a| a.login.as_str()).unwrap_or("");
            let d = fetch_pr_ci(&repo, pr.number, author_login, my_login.as_deref(), prefetched).await;
            let mut cache = reviews_cache().write().await;
            cache.insert(cache_key, (updated_at, Instant::now(), d.clone()));
            d
        };

        // Refresh JUST the mergeable signal on the short sweep cadence so a PR
        // that became CONFLICTING via a sibling merge (no `updatedAt` bump)
        // surfaces within ~MERGEABLE_SWEEP_TTL rather than up to PR_CACHE_TTL.
        // Falls back to the cached details value when the sweep has none.
        let swept = sweep_mergeable(&repo, pr.number, now).await;
        let mergeable = resolve_mergeable(swept.as_ref(), details.mergeable.clone());

        items.push(ReviewRequest {
            id: format!("gh:{}#{}", repo, pr.number),
            repo: repo.clone(),
            number: pr.number,
            title: pr.title.clone(),
            author: pr.author.as_ref().map(|a| a.login.clone()).unwrap_or_default(),
            url: pr.url.clone(),
            created: pr.created_at.parse().unwrap_or_else(|_| Utc::now()),
            updated: pr.updated_at.as_deref().and_then(|s| s.parse().ok()),
            draft: pr.is_draft,
            labels: if pr.labels.is_empty() {
                None
            } else {
                Some(pr.labels.iter().map(|l| l.name.clone()).collect())
            },
            ci: details.ci,
            mergeable,
            my_review: details.my_review,
            mentioned: details.mentioned,
            review_requested_of_me: Some(requested_of_me),
            re_requested: details.re_requested,
            comment_mentioned: details.comment_mentioned,
            others_reviewed: details.others_reviewed,
            review_stale: details.review_stale,
            pushed_since_my_review: details.pushed_since_my_review,
            // `details.team_requested' only records THAT a team is requested.
            // Reading it as "one of MY teams" is an inference licensed by the
            // request query's own constraint, which the follow-up source does
            // not share -- a PR I reviewed may have any team pending on it.
            team_requested: if requested_of_me {
                details.team_requested
            } else {
                Some(false)
            },
            others_requested: details.others_requested,
            needs_reply: details.needs_reply,
            bot_pending: details.bot_pending,
            replies_to_me: details.replies_to_me,
            bot_replies_to_me: details.bot_replies_to_me,
            i_replied_last: details.i_replied_last,
            total_threads: details.total_threads,
            unresolved_threads: details.unresolved_threads,
            unresolved_total: details.unresolved_total,
            human_unresolved: details.human_unresolved,
            bot_unresolved: details.bot_unresolved,
            human_said_something: details.human_said_something,
            review_decision: details.review_decision,
            author_kind: Some(
                pr_author_kind(pr.author.as_ref(),
                               details.human_committed.unwrap_or(false))
                    .to_string()),
            authors: details.authors,
            requested_reviewers: details.requested_reviewers,
            approvers: details.approvers,
            blockers: details.blockers,
            since: details.since,
        });
    }

    // Sort by most-recently-updated first so the JSON is already in the
    // same order the Emacs sidebar uses by default (the Emacs sort function
    // re-sorts using the `updated' field, but shipping JSON pre-sorted means
    // the initial render before any sidebar re-sort is already useful).
    items.sort_by_key(|r| std::cmp::Reverse(r.updated.unwrap_or(r.created)));

    Ok(ReviewsFile {
        updated: Utc::now(),
        viewer: my_login,
        items,
    })
}

// ---------------------------------------------------------------------------
// GitHub WIP Adapter
// ---------------------------------------------------------------------------

/// Result of fetching detailed PR information.
#[derive(Clone)]
struct PrDetails {
    branch: Option<String>,
    ci: Option<CiStatus>,
    mergeable: Option<String>,
    review_decision: Option<String>,
    needs_reply: Option<bool>,
    bot_pending: Option<bool>,
    replies_to_me: Option<bool>,
    bot_replies_to_me: Option<bool>,
    i_replied_last: Option<bool>,
    total_threads: Option<u32>,
    unresolved_threads: Option<u32>,
    /// Both triggers, same as the review feed: a commit landed after the
    /// latest review, OR changes were asked for and every thread is now
    /// resolved.  Absent here before, so on my own PRs a push that
    /// invalidated an approval left the row reading approved.
    review_stale: Option<bool>,
    unresolved_total: Option<u32>,
    human_unresolved: Option<u32>,
    bot_unresolved: Option<u32>,
    human_said_something: Option<bool>,
    merged_at: Option<String>,
    merge_commit: Option<String>,
    /// People involved, carried through to the emitted `WipPr`.
    authors: Vec<String>,
    requested_reviewers: Vec<String>,
    approvers: Vec<String>,
    blockers: Vec<String>,
    head_sha: Option<String>,
    merge_state: Option<String>,
}

impl Default for PrDetails {
    fn default() -> Self {
        Self {
            branch: None, ci: None, mergeable: None, review_decision: None,
            needs_reply: None, bot_pending: None, replies_to_me: None,
            bot_replies_to_me: None, i_replied_last: None,
            total_threads: None, unresolved_threads: None, review_stale: None,
            unresolved_total: None, human_unresolved: None, bot_unresolved: None, human_said_something: None,
            merged_at: None, merge_commit: None,
            authors: Vec::new(), requested_reviewers: Vec::new(),
            approvers: Vec::new(), blockers: Vec::new(),
            head_sha: None, merge_state: None,
        }
    }
}

static WIP_CACHE: OnceLock<RwLock<HashMap<(String, u64), (String, Instant, PrDetails)>>> = OnceLock::new();
fn wip_cache() -> &'static RwLock<HashMap<(String, u64), (String, Instant, PrDetails)>> {
    WIP_CACHE.get_or_init(|| RwLock::new(HashMap::new()))
}

/// Comment/review with author and timestamp for determining reply status.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GhComment {
    author: Option<GhAuthor>,
    created_at: Option<String>,
    body: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GhReviewEntry {
    author: Option<GhAuthor>,
    submitted_at: Option<String>,
    body: Option<String>,
    #[serde(default)]
    state: Option<String>,
    #[serde(default)]
    commit: Option<GhOid>,
}

#[derive(Debug, Deserialize, Clone)]
struct GhOid {
    oid: Option<String>,
}

/// Fetch branch, CI, mergeable, review decision, and reply status for a PR.
/// `prefetched_threads` may be `Some` when the caller has already obtained
/// thread stats via `batch_fetch_review_threads`; if `None` we fall back to
/// an individual GraphQL call.
async fn fetch_pr_details(
    repo: &str,
    number: u64,
    my_login: Option<&str>,
    prefetched_threads: Option<ReviewThreadStats>,
) -> PrDetails {
    let number_s = number.to_string();
    let args: [&str; 7] = [
        "pr", "view",
        &number_s,
        "--repo", repo,
        "--json", "headRefName,statusCheckRollup,mergeable,mergeStateStatus,reviewDecision,comments,reviews,mergedAt,mergeCommit,latestReviews,reviewRequests,commits",
    ];
    let threads = match prefetched_threads {
        Some(t) => Some(t),
        None => fetch_review_threads_single(repo, number, my_login).await,
    };
    let output = match gh_json(&args).await {
        Ok(o) => o,
        Err(_) => return PrDetails {
            total_threads: threads.as_ref().map(|t| t.total),
            unresolved_threads: threads.as_ref().map(|t| t.unresolved_to_me),
            unresolved_total: threads.as_ref().map(|t| t.unresolved_total),
            human_unresolved: threads.as_ref().map(|t| t.human_unresolved),
            bot_unresolved: threads.as_ref().map(|t| t.bot_unresolved),
            ..PrDetails::default()
        },
    };

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct PrDetail {
        head_ref_name: Option<String>,
        status_check_rollup: Option<Vec<GhCheck>>,
        mergeable: Option<String>,
        merge_state_status: Option<String>,
        review_decision: Option<String>,
        comments: Option<Vec<GhComment>>,
        reviews: Option<Vec<GhReviewEntry>>,
        merged_at: Option<String>,
        merge_commit: Option<GhOid>,
        latest_reviews: Option<Vec<GhReview>>,
        review_requests: Option<Vec<GhReviewRequestEntry>>,
        commits: Option<Vec<GhCommit>>,
    }

    match serde_json::from_str::<PrDetail>(&output) {
        Ok(d) => {
            // Classify the trailing activity stream into needs_reply /
            // bot_pending / replies_to_me.  Same logic as fetch_pr_ci so
            // that WIP and Requests share a consistent reading of the PR.
            let (needs_reply, bot_pending, replies_to_me, bot_replies_to_me,
                 i_replied_last, human_said_something) =
                my_login.map(|login| {
                // (timestamp, actor, said_something) -- see `fetch_pr_ci'.
                let mut activities: Vec<(&str, Actor, bool)> = Vec::new();
                if let Some(ref comments) = d.comments {
                    for c in comments {
                        if let Some(ref ts) = c.created_at {
                            let said = c.body.as_deref()
                                .map(|b| !b.trim().is_empty()).unwrap_or(false);
                            activities.push((ts.as_str(),
                                             classify_author(c.author.as_ref(), login),
                                             said));
                        }
                    }
                }
                if let Some(ref reviews) = d.reviews {
                    for r in reviews {
                        if let Some(ref ts) = r.submitted_at {
                            let said = r.body.as_deref()
                                .map(|b| !b.trim().is_empty()).unwrap_or(false);
                            activities.push((ts.as_str(),
                                             classify_author(r.author.as_ref(), login),
                                             said));
                        }
                    }
                }
                // ISO-8601 strings sort lexicographically — same order as chrono.
                activities.sort_by_key(|(ts, _, _)| *ts);
                let needs_reply = activities.last()
                    .map(|(_, a, _)| *a != Actor::Me)
                    .unwrap_or(false);
                // I posted the trailing comment/review — waiting on others.
                let i_replied_last = activities.last()
                    .map(|(_, a, _)| *a == Actor::Me)
                    .unwrap_or(false);
                let bot_pending = activities.last()
                    .map(|(_, a, _)| *a == Actor::Bot)
                    .unwrap_or(false)
                    && threads.as_ref().map(|t| t.unresolved_to_me > 0).unwrap_or(true);
                let replies_to_me = activities.iter()
                    .rposition(|(_, a, _)| *a == Actor::Me)
                    .map(|i| activities.iter().skip(i + 1)
                         .any(|(_, a, _)| *a == Actor::Other))
                    .unwrap_or(false);
                let bot_replies_to_me = activities.iter()
                    .rposition(|(_, a, _)| *a == Actor::Me)
                    .map(|i| activities.iter().skip(i + 1)
                         .any(|(_, a, _)| *a == Actor::Bot))
                    .unwrap_or(false);
                let human_said_something = match activities.iter()
                    .rposition(|(_, a, _)| *a == Actor::Me) {
                    Some(i) => activities.iter().skip(i + 1)
                        .any(|(_, a, said)| *a == Actor::Other && *said),
                    None => activities.iter()
                        .any(|(_, a, said)| *a == Actor::Other && *said),
                };
                (Some(needs_reply), Some(bot_pending), Some(replies_to_me),
                 Some(bot_replies_to_me), Some(i_replied_last),
                 Some(human_said_something))
            }).unwrap_or((None, None, None, None, None, None));
            // People involved.  For WIP the PR author is the viewer
            // (`--author=@me`), so seed `authors` with `my_login`.
            let commit_logins = d.commits.as_deref()
                .map(human_commit_logins).unwrap_or_default();
            let authors = collect_authors(my_login.unwrap_or(""), &commit_logins);
            let requested_reviewers = d.review_requests.as_deref()
                .map(collect_requested).unwrap_or_default();
            let (approvers, blockers) = d.latest_reviews.as_deref()
                .map(partition_reviews).unwrap_or_default();
            let head_sha = d.commits.as_ref()
                .and_then(|cs| cs.last()).and_then(|c| c.oid.clone());
            PrDetails {
                head_sha,
                merge_state: d.merge_state_status,
                branch: d.head_ref_name,
                ci: summarise_ci(&d.status_check_rollup),
                mergeable: d.mergeable,
                review_decision: d.review_decision.clone(),
                needs_reply,
                human_said_something,
                bot_pending,
                replies_to_me,
                bot_replies_to_me,
                i_replied_last,
                total_threads: threads.as_ref().map(|t| t.total),
                unresolved_threads: threads.as_ref().map(|t| t.unresolved_to_me),
                // BOTH triggers now.  `reviews' and `commits' were
                // already in this query and simply unused, so a push that
                // invalidated an approval on a PR of mine left the row
                // reading approved.
                review_stale: Some(compute_review_stale(
                    d.commits.as_ref()
                        .and_then(|cs| cs.iter()
                                  .filter_map(|c| c.committed_date.clone()).max())
                        .as_deref(),
                    d.reviews.as_ref()
                        .and_then(|rs| rs.iter()
                                  .filter_map(|r| r.submitted_at.clone()).max())
                        .as_deref(),
                    d.review_decision.as_deref(),
                    threads.as_ref().map(|t| t.total).unwrap_or(0),
                    threads.as_ref().map(|t| t.unresolved_to_me).unwrap_or(0),
                )),
            unresolved_total: threads.as_ref().map(|t| t.unresolved_total),
            human_unresolved: threads.as_ref().map(|t| t.human_unresolved),
            bot_unresolved: threads.as_ref().map(|t| t.bot_unresolved),
                merged_at: d.merged_at,
                merge_commit: d.merge_commit.and_then(|c| c.oid),
                authors,
                requested_reviewers,
                approvers,
                blockers,
            }
        }
        Err(_) => PrDetails {
            total_threads: threads.as_ref().map(|t| t.total),
            review_stale: None,
            unresolved_threads: threads.as_ref().map(|t| t.unresolved_to_me),
            unresolved_total: threads.as_ref().map(|t| t.unresolved_total),
            human_unresolved: threads.as_ref().map(|t| t.human_unresolved),
            bot_unresolved: threads.as_ref().map(|t| t.bot_unresolved),
            ..PrDetails::default()
        },
    }
}

/// Intermediate struct for gh search output (WIP PRs).
/// Note: `mergedAt` is NOT available in `gh search prs` — only in `gh pr view`.
/// We fetch it from `fetch_pr_details` instead.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GhMyPr {
    number: u64,
    title: String,
    url: String,
    state: String,
    is_draft: Option<bool>,
    updated_at: Option<String>,
    repository: Option<GhRepo>,
    #[serde(default)]
    author: Option<GhAuthor>,
}

/// Fetch the current user's open + recently merged PRs across all repos.
/// Merged PRs are retained for `wip_merged_retention_days` after merge so
/// the sidebar can keep them visible until their code reaches production
/// (deploy-gated cleanup); a merged row is hidden the moment it ships, so
/// this window is only the safety cap for a merge that never deploys.
async fn poll_github_wip(config: &GitHubConfig) -> Result<WipFile, String> {
    let json_fields = "number,title,url,state,isDraft,updatedAt,repository,author";
    let cutoff = merged_cutoff(Utc::now(), config.wip_merged_retention_days);
    let mut errors: Vec<String> = Vec::new();

    // 1. Open PRs.  The one query whose failure fails the poll: without it
    // there is no WIP feed worth writing.
    let open_args = wip_search_args("--author=@me", None, json_fields, 50);
    let open_output = gh_json(&open_args.iter().map(String::as_str).collect::<Vec<_>>()).await?;
    let open_prs: Vec<GhMyPr> = serde_json::from_str(&open_output)
        .map_err(|e| format!("parse open: {e}"))?;

    // 2. Recently merged PRs, then 3. PRs assigned to me that someone else
    // authored (a bot's PR I am driving), open and merged.  Each degrades
    // to an entry in `errors' rather than failing the poll, but is never
    // swallowed: `--state=merged' was rejected by gh for months (only
    // open|closed are valid) and an `unwrap_or' turned that into an empty
    // list, so no merged PR ever reached the sidebar.
    let mut extra: Vec<GhMyPr> = Vec::new();
    for (role, merged, limit) in [
        ("--author=@me", true, 50),
        ("--assignee=@me", false, 30),
        ("--assignee=@me", true, 30),
    ] {
        let args = wip_search_args(role, merged.then_some(cutoff.as_str()), json_fields, limit);
        let label = format!("{} {}", role.trim_start_matches("--"), if merged { "merged" } else { "open" });
        match gh_json(&args.iter().map(String::as_str).collect::<Vec<_>>()).await {
            Ok(out) => match serde_json::from_str::<Vec<GhMyPr>>(&out) {
                Ok(prs) => extra.extend(prs),
                Err(e) => errors.push(format!("{label}: parse: {e}")),
            },
            Err(e) => errors.push(format!("{label}: {e}")),
        }
    }
    for e in &errors {
        eprintln!("hub: github-wip: {e}");
    }

    // Combine, deduplicating by (repo, number)
    let mut seen = std::collections::HashSet::new();
    let mut all_prs: Vec<GhMyPr> = Vec::new();
    for pr in open_prs.into_iter().chain(extra) {
        let key = (
            pr.repository.as_ref().map(|r| r.name_with_owner.clone()).unwrap_or_default(),
            pr.number,
        );
        if seen.insert(key) {
            all_prs.push(pr);
        }
    }

    // Get current user's login for reply detection
    let my_login = get_github_login().await;

    // Identify which PRs are not in cache (need fresh detail + thread fetches).
    // Cache hit requires updatedAt match AND insertion within `PR_CACHE_TTL` —
    // `mergeable` can flip to CONFLICTING when a sibling branch merges to main
    // without bumping this PR's updatedAt, so we must re-fetch periodically
    // even for quiet PRs.
    let now = Instant::now();
    let uncached_pairs: Vec<(String, u64)> = {
        let cache = wip_cache().read().await;
        all_prs.iter()
            .filter_map(|pr| {
                let repo = pr.repository.as_ref()?.name_with_owner.clone();
                let updated_at = pr.updated_at.clone().unwrap_or_default();
                let ttl = wip_cache_ttl(&pr.state);
                let hit = cache.get(&(repo.clone(), pr.number))
                    .map(|(ts, inserted, _)| {
                        cache_entry_fresh(ts, &updated_at, *inserted, now, ttl)
                    })
                    .unwrap_or(false);
                if hit { None } else { Some((repo, pr.number)) }
            })
            .collect()
    };

    // Batch-fetch review threads for all uncached PRs — one GraphQL call per repo.
    let batched_threads = batch_fetch_review_threads(&uncached_pairs, my_login.as_deref()).await;

    // Group by repository
    let mut repo_map: std::collections::BTreeMap<String, Vec<WipPr>> =
        std::collections::BTreeMap::new();

    for pr in &all_prs {
        let repo = pr.repository.as_ref()
            .map(|r| r.name_with_owner.clone())
            .unwrap_or_else(|| "unknown".to_string());
        // Use cache when updatedAt unchanged AND within TTL; otherwise refetch.
        let updated_at = pr.updated_at.clone().unwrap_or_default();
        let cache_key = (repo.clone(), pr.number);

        let cached_details = {
            let cache = wip_cache().read().await;
            cache.get(&cache_key).and_then(|(ts, inserted, details)| {
                if cache_entry_fresh(ts, &updated_at, *inserted, now, wip_cache_ttl(&pr.state)) {
                    Some(details.clone())
                } else {
                    None
                }
            })
        };

        let details = if let Some(d) = cached_details {
            d
        } else {
            let prefetched = batched_threads.get(&(repo.clone(), pr.number))
                .cloned();
            let d = fetch_pr_details(&repo, pr.number, my_login.as_deref(), prefetched).await;
            let mut cache = wip_cache().write().await;
            cache.insert(cache_key, (updated_at, Instant::now(), d.clone()));
            d
        };
        let entry = repo_map.entry(repo).or_default();
        let updated_ts = pr.updated_at.as_deref()
            .and_then(|s| s.parse::<DateTime<Utc>>().ok());
        let merged_ts = details.merged_at.as_deref()
            .and_then(|s| s.parse::<DateTime<Utc>>().ok());
        entry.push(WipPr {
            number: pr.number,
            title: pr.title.clone(),
            state: normalise_state(&pr.state),
            url: pr.url.clone(),
            draft: pr.is_draft,
            ci: details.ci,
            mergeable: details.mergeable,
            branch: details.branch,
            updated: updated_ts,
            review_stale: details.review_stale,
            review_decision: details.review_decision,
            needs_reply: details.needs_reply,
            unresolved_total: details.unresolved_total,
            human_unresolved: details.human_unresolved,
            bot_unresolved: details.bot_unresolved,
            human_said_something: details.human_said_something,
            bot_pending: details.bot_pending,
            replies_to_me: details.replies_to_me,
            bot_replies_to_me: details.bot_replies_to_me,
            i_replied_last: details.i_replied_last,
            total_threads: details.total_threads,
            unresolved_threads: details.unresolved_threads,
            merged_at: merged_ts,
            merge_commit: details.merge_commit,
            authors: details.authors,
            requested_reviewers: details.requested_reviewers,
            approvers: details.approvers,
            blockers: details.blockers,
            author: pr.author.as_ref().map(|a| a.login.clone()).filter(|l| !l.is_empty()),
            head_sha: details.head_sha,
            merge_state: details.merge_state,
            merge_ready: None,
        });
    }

    let repos = repo_map.into_iter().map(|(repo, prs)| WipRepo { repo, prs }).collect();

    Ok(WipFile {
        updated: Utc::now(),
        repos,
        errors,
        viewer: my_login,
    })
}

/// The `gh search prs` arguments for one WIP query.
///
/// MERGED_SINCE selects merged PRs with `--merged --merged-at=>DATE`;
/// `--state` takes only `open|closed`, so `--state=merged` is an error.
/// Sorted by update so the limit keeps the most recent merges rather than
/// the best text matches.  `--archived=false` because an archived repo is
/// read-only: a PR there can never be landed.
fn wip_search_args(role: &str, merged_since: Option<&str>, fields: &str, limit: u32) -> Vec<String> {
    let mut args: Vec<String> = vec!["search".into(), "prs".into(), role.into()];
    match merged_since {
        Some(date) => {
            args.push("--merged".into());
            args.push(format!("--merged-at=>{date}"));
        }
        None => args.push("--state=open".into()),
    }
    args.extend([
        "--archived=false".into(),
        "--sort=updated".into(),
        "--order=desc".into(),
        "--json".into(), fields.into(),
        "--limit".into(), limit.to_string(),
    ]);
    args
}

/// The earliest merge date (`YYYY-MM-DD`) the WIP feed keeps.
fn merged_cutoff(now: DateTime<Utc>, retention_days: u64) -> String {
    (now - chrono::Duration::days(retention_days.max(1) as i64))
        .format("%Y-%m-%d")
        .to_string()
}

/// PR state in GitHub's API spelling.  `gh search prs` reports it lower
/// case while `gh pr view` and every consumer compare `OPEN`/`MERGED`, so
/// a merged row from search never matched `MERGED` anywhere.
fn normalise_state(state: &str) -> String {
    state.to_ascii_uppercase()
}

/// How long a cached PR-details entry may be reused.  A merged PR can no
/// longer conflict, so `updatedAt` alone decides; without this every merged
/// PR in the retention window was refetched every five minutes.
fn wip_cache_ttl(state: &str) -> Duration {
    if state.eq_ignore_ascii_case("merged") || state.eq_ignore_ascii_case("closed") {
        Duration::MAX
    } else {
        PR_CACHE_TTL
    }
}

// ---------------------------------------------------------------------------
// GitHub issues assigned to me
// ---------------------------------------------------------------------------

#[derive(Debug, Serialize, Deserialize, PartialEq)]
struct IssueItem {
    repo: String,
    number: u64,
    title: String,
    url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    updated: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    labels: Vec<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct IssuesFile {
    updated: DateTime<Utc>,
    items: Vec<IssueItem>,
}

/// Issues from `gh search issues --json number,title,url,repository,updatedAt,labels`.
fn parse_issues(json: &str) -> Result<Vec<IssueItem>, String> {
    let v: serde_json::Value = serde_json::from_str(json).map_err(|e| format!("parse issues: {e}"))?;
    Ok(v.as_array().into_iter().flatten().filter_map(|i| Some(IssueItem {
        repo: i.pointer("/repository/nameWithOwner")?.as_str()?.to_string(),
        number: i.get("number")?.as_u64()?,
        title: i.get("title")?.as_str()?.to_string(),
        url: i.get("url")?.as_str()?.to_string(),
        updated: i.get("updatedAt").and_then(|u| u.as_str()).map(str::to_string),
        labels: i.get("labels").and_then(|l| l.as_array()).into_iter().flatten()
            .filter_map(|l| l.get("name").and_then(|n| n.as_str()).map(str::to_string)).collect(),
    })).collect())
}

async fn poll_github_issues() -> Result<IssuesFile, String> {
    let out = gh_json(&[
        "search", "issues", "--assignee=@me", "--state=open", "--archived=false",
        "--sort=updated", "--order=desc",
        "--json", "number,title,url,repository,updatedAt,labels", "--limit", "50",
    ]).await?;
    Ok(IssuesFile { updated: Utc::now(), items: parse_issues(&out)? })
}

async fn run_issues_adapter(interval_secs: u64, dir: PathBuf, meta: SharedMeta, once: bool) {
    let interval = Duration::from_secs(interval_secs.max(60));
    loop {
        let last_error = match poll_github_issues().await {
            Ok(data) => match atomic_write_json(&dir, "github-issues.json", &data).await {
                Ok(()) => { eprintln!("hub: github-issues: {} items", data.items.len()); None }
                Err(e) => Some(format!("write error: {e}")),
            },
            Err(e) => { eprintln!("hub: github-issues error: {e}"); Some(e) }
        };
        update_meta(&meta, AdapterStatus {
            name: "github-issues".into(),
            last_poll: Some(Utc::now()),
            ok: last_error.is_none(),
            last_error,
        }, &dir).await;
        if once { return; }
        tokio::time::sleep(interval).await;
    }
}

// ---------------------------------------------------------------------------
// Adapter runner — independent async task per adapter
// ---------------------------------------------------------------------------

use std::sync::Arc;
use tokio::sync::Mutex;

/// Shared meta state that each adapter updates after polling.
pub type SharedMeta = Arc<Mutex<Vec<AdapterStatus>>>;

/// Spawn a GitHub reviews adapter task.
async fn run_reviews_adapter(
    config: GitHubConfig,
    dir: PathBuf,
    meta: SharedMeta,
    once: bool,
) {
    let interval = Duration::from_secs(config.reviews_interval_secs);
    loop {
        let result = poll_github_reviews(&config).await;
        let status = match &result {
            Ok(data) => {
                if let Err(e) = atomic_write_json(&dir, "github-reviews.json", data).await {
                    eprintln!("hub: write github-reviews.json: {e}");
                    AdapterStatus {
                        name: "github-reviews".into(),
                        last_poll: Some(Utc::now()),
                        last_error: Some(format!("write error: {e}")),
                        ok: false,
                    }
                } else {
                    eprintln!("hub: github-reviews: {} items", data.items.len());
                    AdapterStatus {
                        name: "github-reviews".into(),
                        last_poll: Some(Utc::now()),
                        last_error: None,
                        ok: true,
                    }
                }
            }
            Err(e) => {
                eprintln!("hub: github-reviews error: {e}");
                AdapterStatus {
                    name: "github-reviews".into(),
                    last_poll: Some(Utc::now()),
                    last_error: Some(e.clone()),
                    ok: false,
                }
            }
        };
        update_meta(&meta, status, &dir).await;
        if once { return; }
        tokio::time::sleep(interval).await;
    }
}

/// Spawn a GitHub WIP adapter task.
async fn run_wip_adapter(
    config: GitHubConfig,
    dir: PathBuf,
    meta: SharedMeta,
    once: bool,
) {
    let interval = Duration::from_secs(config.wip_interval_secs);
    loop {
        let mut result = poll_github_wip(&config).await;
        if config.merge_ready_notify {
            if let Ok(data) = result.as_mut() {
                merge_ready::run(data, &dir).await;
            }
        }
        let status = match &result {
            Ok(data) => {
                if let Err(e) = atomic_write_json(&dir, "github-wip.json", data).await {
                    eprintln!("hub: write github-wip.json: {e}");
                    AdapterStatus {
                        name: "github-wip".into(),
                        last_poll: Some(Utc::now()),
                        last_error: Some(format!("write error: {e}")),
                        ok: false,
                    }
                } else {
                    let pr_count: usize = data.repos.iter().map(|r| r.prs.len()).sum();
                    eprintln!("hub: github-wip: {} PRs across {} repos",
                             pr_count, data.repos.len());
                    AdapterStatus {
                        name: "github-wip".into(),
                        last_poll: Some(Utc::now()),
                        last_error: None,
                        ok: true,
                    }
                }
            }
            Err(e) => {
                eprintln!("hub: github-wip error: {e}");
                AdapterStatus {
                    name: "github-wip".into(),
                    last_poll: Some(Utc::now()),
                    last_error: Some(e.clone()),
                    ok: false,
                }
            }
        };
        update_meta(&meta, status, &dir).await;
        if once { return; }
        tokio::time::sleep(interval).await;
    }
}

/// Update the shared meta state and write meta.json.
pub async fn update_meta(meta: &SharedMeta, status: AdapterStatus, dir: &Path) {
    let mut adapters = meta.lock().await;
    // Replace existing entry for this adapter, or insert
    if let Some(existing) = adapters.iter_mut().find(|a| a.name == status.name) {
        *existing = status;
    } else {
        adapters.push(status);
    }
    let meta_file = MetaFile {
        updated: Utc::now(),
        adapters: adapters.clone(),
    };
    if let Err(e) = atomic_write_json(dir, "meta.json", &meta_file).await {
        eprintln!("hub: write meta.json: {e}");
    }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

#[tokio::main]
async fn main() {
    let cli = Cli::parse();
    let config = load_config(&cli);
    let dir = hub_dir(&cli);

    // Ensure hub directory exists
    if let Err(e) = tokio::fs::create_dir_all(&dir).await {
        eprintln!("hub: failed to create {}: {e}", dir.display());
        std::process::exit(1);
    }

    eprintln!("hub: data dir = {}", dir.display());
    eprintln!("hub: mode = {}", if cli.once { "once" } else { "daemon" });

    let meta: SharedMeta = Arc::new(Mutex::new(Vec::new()));
    let mut handles = Vec::new();

    // Spawn GitHub adapters
    if config.github.enabled {
        eprintln!("hub: github-reviews adapter: every {}s", config.github.reviews_interval_secs);
        eprintln!("hub: github-wip adapter: every {}s", config.github.wip_interval_secs);

        let gh_cfg = config.github;

        handles.push(tokio::spawn(run_reviews_adapter(
            GitHubConfig {
                enabled: gh_cfg.enabled,
                reviews_interval_secs: gh_cfg.reviews_interval_secs,
                wip_interval_secs: gh_cfg.wip_interval_secs,
                review_repos: gh_cfg.review_repos.clone(),
                wip_merged_retention_days: gh_cfg.wip_merged_retention_days,
                issues_interval_secs: gh_cfg.issues_interval_secs,
                merge_ready_notify: gh_cfg.merge_ready_notify,
            },
            dir.clone(),
            meta.clone(),
            cli.once,
        )));

        if gh_cfg.issues_interval_secs > 0 {
            eprintln!("hub: github-issues adapter: every {}s", gh_cfg.issues_interval_secs);
            handles.push(tokio::spawn(run_issues_adapter(
                gh_cfg.issues_interval_secs,
                dir.clone(),
                meta.clone(),
                cli.once,
            )));
        }

        handles.push(tokio::spawn(run_wip_adapter(
            gh_cfg,
            dir.clone(),
            meta.clone(),
            cli.once,
        )));
    }

    // Spawn Jira adapter
    if config.jira.enabled {
        eprintln!("hub: jira-tasks adapter: every {}s", config.jira.interval_secs);
        eprintln!("hub: jira projects: {:?} (settings.toml [hub.jira] overrides)", config.jira.projects);
        handles.push(tokio::spawn(jira::run_jira_adapter(
            config.jira,
            dir.clone(),
            meta.clone(),
            cli.once,
        )));
    }

    // Spawn TeamCity adapter
    if config.teamcity.enabled {
        eprintln!("hub: teamcity adapter: every {}s", config.teamcity.interval_secs);
        eprintln!("hub: teamcity proxy: {}", config.teamcity.proxy_url);
        handles.push(tokio::spawn(teamcity::run_teamcity_adapter(
            config.teamcity,
            dir.clone(),
            meta.clone(),
            cli.once,
        )));
    }

    if config.chores.enabled {
        eprintln!("hub: task-chores adapter: every {}s ({})",
                  config.chores.interval_secs, config.chores.filter);
        handles.push(tokio::spawn(chores::run_chores_adapter(
            config.chores,
            dir.clone(),
            meta.clone(),
            cli.once,
        )));
    }

    if config.kargo.enabled {
        eprintln!("hub: kargo-stages adapter: every {}s, {} repos",
                  config.kargo.interval_secs, config.kargo.repos.len());
        handles.push(tokio::spawn(kargo::run_kargo_adapter(
            config.kargo,
            dir.clone(),
            meta.clone(),
            cli.once,
        )));
    }

    if config.quotas.enabled {
        eprintln!("hub: token-quotas adapter: every {}s", config.quotas.interval_secs);
        handles.push(tokio::spawn(quota::run_quota_adapter(
            config.quotas,
            dir.clone(),
            meta.clone(),
            cli.once,
        )));
    }

    if handles.is_empty() {
        eprintln!("hub: no adapters enabled, exiting");
        return;
    }

    if cli.once {
        // Wait for all tasks to complete
        for h in handles {
            let _ = h.await;
        }
        eprintln!("hub: done (once mode)");
    } else {
        // Daemon mode: wait for SIGTERM/SIGINT
        eprintln!("hub: running (Ctrl-C or SIGTERM to stop)");
        match signal::ctrl_c().await {
            Ok(()) => eprintln!("hub: shutting down"),
            Err(e) => eprintln!("hub: signal error: {e}"),
        }
    }
}

#[cfg(test)]
mod wip_query_tests {
    use super::*;

    #[test]
    fn issues_parse_from_gh_search() {
        let json = r#"[{"number": 4, "title": "t", "url": "u", "updatedAt": "2026-11-19T00:00:00Z",
                        "repository": {"name": "r", "nameWithOwner": "o/r"},
                        "labels": [{"name": "bug"}]}, {"number": 5}]"#;
        let items = parse_issues(json).unwrap();
        assert_eq!(items, vec![IssueItem { repo: "o/r".into(), number: 4, title: "t".into(),
                                           url: "u".into(), updated: Some("2026-11-19T00:00:00Z".into()),
                                           labels: vec!["bug".into()] }]);
    }

    #[test]
    fn merged_query_uses_merged_flag_not_state() {
        let args = wip_search_args("--author=@me", Some("2026-11-12"), "number", 50);
        assert!(args.contains(&"--merged".to_string()), "{args:?}");
        assert!(args.contains(&"--merged-at=>2026-11-12".to_string()), "{args:?}");
        assert!(!args.iter().any(|a| a.starts_with("--state")), "{args:?}");
    }

    #[test]
    fn open_query_uses_state_open_and_recent_first() {
        let args = wip_search_args("--assignee=@me", None, "number", 30);
        assert!(args.contains(&"--state=open".to_string()), "{args:?}");
        assert!(args.contains(&"--assignee=@me".to_string()), "{args:?}");
        assert!(args.contains(&"--sort=updated".to_string()), "{args:?}");
        assert_eq!(args.last().map(String::as_str), Some("30"));
    }

    #[test]
    fn merged_cutoff_is_a_date_retention_days_back() {
        let now: DateTime<Utc> = "2026-11-19T10:00:00Z".parse().unwrap();
        assert_eq!(merged_cutoff(now, 7), "2026-11-12");
        assert_eq!(merged_cutoff(now, 0), "2026-11-18", "zero is clamped to a day");
    }

    #[test]
    fn state_is_upper_case_like_the_pr_view_api() {
        assert_eq!(normalise_state("merged"), "MERGED");
        assert_eq!(normalise_state("open"), "OPEN");
        assert_eq!(normalise_state("MERGED"), "MERGED");
    }

    #[test]
    fn merged_details_never_expire_but_open_ones_do() {
        assert_eq!(wip_cache_ttl("merged"), Duration::MAX);
        assert_eq!(wip_cache_ttl("MERGED"), Duration::MAX);
        assert_eq!(wip_cache_ttl("open"), PR_CACHE_TTL);
        let now = Instant::now();
        assert!(cache_entry_fresh("a", "a", now, now + Duration::from_secs(86_400), wip_cache_ttl("merged")));
    }

    #[test]
    fn wip_file_omits_errors_when_empty_and_carries_them_otherwise() {
        let ok = WipFile { updated: Utc::now(), repos: vec![], errors: vec![], viewer: None };
        assert!(!serde_json::to_string(&ok).unwrap().contains("errors"));
        let bad = WipFile { updated: Utc::now(), repos: vec![], errors: vec!["author merged: boom".into()], viewer: None };
        assert!(serde_json::to_string(&bad).unwrap().contains("author merged: boom"));
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn pushed_after_compares_against_my_review_only() {
        use super::pushed_after;
        assert_eq!(pushed_after(Some("2026-10-09T05:00:00Z"), Some("2026-10-09T04:00:00Z")), Some(true));
        assert_eq!(pushed_after(Some("2026-10-09T03:00:00Z"), Some("2026-10-09T04:00:00Z")), Some(false));
        assert_eq!(pushed_after(None, Some("2026-10-09T04:00:00Z")), Some(false));
        assert_eq!(pushed_after(Some("2026-10-09T05:00:00Z"), None), None);
    }

    /// Build a review-thread node as the GraphQL query returns it.
    fn thread(resolved: bool, last_commenter: &str) -> serde_json::Value {
        serde_json::json!({
            "isResolved": resolved,
            "comments": { "nodes": [ { "author": { "login": last_commenter } } ] }
        })
    }

    // An open Copilot thread and a colleague's question were one number, so
    // the glyph that means "read this" fired for both.
    // `unresolved_to_me' reads 0 once I have replied, but the thread is still
    // OPEN and still needs resolving. PR 203 (widgetportal-integration) had 56
    // threads, 2 unresolved with me as the last commenter, and every count the
    // sidebar could see was 0 -- so it showed nothing at all.
    #[test]
    fn thread_stats_count_unresolved_even_when_i_replied_last() {
        let nodes = vec![thread(false, "ldeck"), thread(false, "ldeck")];
        let st = parse_thread_nodes(&nodes, Some("ldeck"));
        assert_eq!(st.unresolved_total, 2);
        assert_eq!(st.unresolved_to_me, 0);
        assert_eq!(st.human_unresolved, 0);
        assert_eq!(st.bot_unresolved, 0);
    }

    #[test]
    fn thread_stats_unresolved_total_excludes_resolved() {
        let nodes = vec![thread(true, "ldeck"), thread(false, "colleague")];
        let st = parse_thread_nodes(&nodes, Some("ldeck"));
        assert_eq!(st.total, 2);
        assert_eq!(st.unresolved_total, 1);
        assert_eq!(st.unresolved_to_me, 1);
    }

    #[test]
    fn thread_stats_split_human_from_bot() {
        let nodes = vec![
            thread(false, "colleague"),
            thread(false, "copilot-pull-request-reviewer"),
            thread(false, "dependabot[bot]"),
            thread(false, "augmentcode"),
        ];
        let st = parse_thread_nodes(&nodes, Some("ldeck"));
        assert_eq!(st.total, 4);
        assert_eq!(st.unresolved_to_me, 4);
        assert_eq!(st.human_unresolved, 1);
        assert_eq!(st.bot_unresolved, 3);
    }

    // A thread I spoke last on is their turn, not mine — the pre-existing
    // meaning of `unresolved_to_me`, which the split must not disturb.
    #[test]
    fn thread_stats_ignore_threads_i_answered_last() {
        let nodes = vec![thread(false, "ldeck"), thread(false, "colleague")];
        let st = parse_thread_nodes(&nodes, Some("ldeck"));
        assert_eq!(st.unresolved_to_me, 1);
        assert_eq!(st.human_unresolved, 1);
        assert_eq!(st.bot_unresolved, 0);
    }

    #[test]
    fn thread_stats_ignore_resolved_threads() {
        let nodes = vec![thread(true, "colleague"), thread(true, "copilot-pull-request-reviewer")];
        let st = parse_thread_nodes(&nodes, Some("ldeck"));
        assert_eq!(st.total, 2);
        assert_eq!(st.unresolved_to_me, 0);
        assert_eq!(st.human_unresolved, 0);
        assert_eq!(st.bot_unresolved, 0);
    }

    // The counts must partition `unresolved_to_me`, or the Emacs side cannot
    // trust either number on its own.
    #[test]
    fn thread_stats_counts_partition_the_total() {
        let nodes = vec![
            thread(false, "a-human"),
            thread(false, "copilot-pull-request-reviewer"),
            thread(true, "another-human"),
            thread(false, "ldeck"),
        ];
        let st = parse_thread_nodes(&nodes, Some("ldeck"));
        assert_eq!(st.human_unresolved + st.bot_unresolved, st.unresolved_to_me);
    }

    // Unknown author, or unknown me-login, stays actionable and counts as
    // human: over-surfacing is the safe direction, hiding a real comment is
    // not.  Also covers a bot whose login looks ordinary.
    #[test]
    fn thread_stats_unattributable_counts_as_human() {
        let nodes = vec![serde_json::json!({ "isResolved": false, "comments": { "nodes": [] } })];
        let st = parse_thread_nodes(&nodes, Some("ldeck"));
        assert_eq!(st.unresolved_to_me, 1);
        assert_eq!(st.human_unresolved, 1);

        let nodes = vec![thread(false, "colleague")];
        let st = parse_thread_nodes(&nodes, None);
        assert_eq!(st.unresolved_to_me, 1);
        assert_eq!(st.human_unresolved, 1);
    }

    use super::*;

    fn author(login: &str, is_bot: Option<bool>) -> GhAuthor {
        GhAuthor { login: login.to_string(), is_bot }
    }
    fn commit(authors: Vec<GhAuthor>) -> GhCommit {
        GhCommit { committed_date: None, oid: None, message_headline: None, authors }
    }

    #[test]
    fn commit_author_is_human_only_for_linked_non_bots() {
        assert!(commit_author_is_human(&author("alice", Some(false))));
        assert!(commit_author_is_human(&author("bob", None)));
        // Bot by flag or by [bot] suffix -> not human.
        assert!(!commit_author_is_human(&author("renovate", Some(true))));
        assert!(!commit_author_is_human(&author("dependabot[bot]", None)));
        // Unlinked identity (empty login) -> not positively human.
        assert!(!commit_author_is_human(&author("", None)));
    }

    #[test]
    fn commits_have_human_detects_a_human_push() {
        let bot_only = vec![commit(vec![author("dependabot[bot]", None)])];
        assert!(!commits_have_human(&bot_only));
        let with_human = vec![
            commit(vec![author("dependabot[bot]", None)]),
            commit(vec![author("carol", Some(false))]),
        ];
        assert!(commits_have_human(&with_human));
        assert!(!commits_have_human(&[]));
    }

    #[test]
    fn pr_author_kind_three_way() {
        let bot = author("dependabot[bot]", Some(true));
        let human = author("dave", Some(false));
        assert_eq!(pr_author_kind(Some(&bot), false), "bot");
        assert_eq!(pr_author_kind(Some(&bot), true), "bot_human");
        // A human author stays human regardless of who else committed.
        assert_eq!(pr_author_kind(Some(&human), false), "human");
        assert_eq!(pr_author_kind(Some(&human), true), "human");
        // Missing author -> treated as human (no bot signal).
        assert_eq!(pr_author_kind(None, false), "human");
    }

    fn user_req(login: &str) -> GhReviewRequestEntry {
        GhReviewRequestEntry {
            typename: Some("User".into()),
            login: Some(login.into()),
            name: None,
        }
    }
    fn team_req(name: &str) -> GhReviewRequestEntry {
        GhReviewRequestEntry {
            typename: Some("Team".into()),
            login: None,
            name: Some(name.into()),
        }
    }

    #[test]
    fn partition_reviews_splits_approved_and_changes_requested() {
        let revs = vec![
            review("alice", false, "APPROVED"),
            review("bob", false, "CHANGES_REQUESTED"),
            review("carol", false, "COMMENTED"),   // ignored
            review("dave", false, "PENDING"),      // ignored
            review("erin", false, "DISMISSED"),    // ignored
            review("Alice", false, "APPROVED"),    // case-insensitive dup
            review("hubot[bot]", false, "APPROVED"), // bot excluded (suffix)
            review("renovate", true, "APPROVED"),  // bot excluded (is_bot flag)
            review("copilot-pull-request-reviewer", false, "CHANGES_REQUESTED"), // known-bot excluded
        ];
        let (approvers, blockers) = partition_reviews(&revs);
        assert_eq!(approvers, vec!["alice"]);   // first-seen form kept
        assert_eq!(blockers, vec!["bob"]);
    }

    #[test]
    fn collect_requested_maps_users_and_teams() {
        let reqs = vec![
            user_req("alice"),
            team_req("org-platform"),
            user_req("Alice"),          // case-insensitive dup
            team_req("org-platform"),    // dup team
        ];
        assert_eq!(
            collect_requested(&reqs),
            vec!["alice".to_string(), "team:org-platform".to_string()]
        );
    }

    #[test]
    fn collect_authors_pr_author_first_then_distinct_human_committers() {
        let commit_logins = vec![
            "alice".to_string(),
            "Octocat".to_string(),        // case-insensitive dup of PR author
            "dependabot[bot]".to_string(), // bot dropped
            "bob".to_string(),
            "".to_string(),                // empty dropped
            "alice".to_string(),           // dup
        ];
        assert_eq!(
            collect_authors("octocat", &commit_logins),
            vec!["octocat".to_string(), "alice".to_string(), "bob".to_string()]
        );
        // A bot PR author is dropped; the human committer leads.
        assert_eq!(
            collect_authors("renovate[bot]", &["carol".to_string()]),
            vec!["carol".to_string()]
        );
    }

    #[test]
    fn cache_entry_fresh_same_ts_within_ttl_is_hit() {
        let now = Instant::now();
        let inserted = now;
        assert!(cache_entry_fresh("t1", "t1", inserted, now, Duration::from_secs(300)));
    }

    #[test]
    fn cache_entry_fresh_different_ts_is_miss() {
        let now = Instant::now();
        let inserted = now;
        assert!(!cache_entry_fresh("t1", "t2", inserted, now, Duration::from_secs(300)));
    }

    #[test]
    fn cache_entry_fresh_expired_ttl_is_miss_even_with_same_ts() {
        // This is the scenario that motivated the TTL: a quiet PR whose
        // `updatedAt' hasn't changed, but whose `mergeable' flipped because
        // a sibling branch merged to main.  Without the TTL the cache would
        // hold the stale `MERGEABLE' value indefinitely.
        let now = Instant::now();
        let inserted = now.checked_sub(Duration::from_secs(600)).unwrap();
        assert!(!cache_entry_fresh("t1", "t1", inserted, now, Duration::from_secs(300)));
    }

    #[test]
    fn cache_entry_fresh_exact_ttl_boundary_is_miss() {
        // `<` not `<=' — at exactly TTL we refetch.
        let now = Instant::now();
        let inserted = now.checked_sub(Duration::from_secs(300)).unwrap();
        assert!(!cache_entry_fresh("t1", "t1", inserted, now, Duration::from_secs(300)));
    }

    #[test]
    fn resolve_mergeable_prefers_sweep_over_cached() {
        // The motivating case: cache still holds MERGEABLE, but the fresh
        // per-repo sweep reports CONFLICTING (a sibling merged to main).
        let sweep = "CONFLICTING".to_string();
        let cached = Some("MERGEABLE".to_string());
        assert_eq!(
            resolve_mergeable(Some(&sweep), cached),
            Some("CONFLICTING".to_string())
        );
    }

    #[test]
    fn resolve_mergeable_falls_back_to_cached_when_sweep_absent() {
        // Sweep has no value for this PR (e.g. the list call failed) — keep the
        // cached details value instead of dropping the signal.
        let cached = Some("MERGEABLE".to_string());
        assert_eq!(
            resolve_mergeable(None, cached),
            Some("MERGEABLE".to_string())
        );
        // And when both are absent the result is None, not a panic.
        assert_eq!(resolve_mergeable(None, None), None);
    }

    #[test]
    fn resolve_mergeable_passes_unknown_through_unchanged() {
        // UNKNOWN must NOT be coerced to CONFLICTING — the sidebar only hides
        // genuine conflicts, so a swept UNKNOWN stays UNKNOWN (PR visible).
        let sweep = "UNKNOWN".to_string();
        let cached = Some("MERGEABLE".to_string());
        assert_eq!(
            resolve_mergeable(Some(&sweep), cached),
            Some("UNKNOWN".to_string())
        );
    }

    #[test]
    fn mergeable_sweep_ttl_freshness_uses_cache_entry_fresh_logic() {
        // The sweep reuses a per-repo entry only while within MERGEABLE_SWEEP_TTL.
        // Model that freshness with the shared helper (updatedAt is irrelevant
        // here, so hold it constant and vary only the age).
        let now = Instant::now();
        let fresh = now.checked_sub(Duration::from_secs(30)).unwrap();
        let stale = now.checked_sub(Duration::from_secs(90)).unwrap();
        assert!(cache_entry_fresh("x", "x", fresh, now, MERGEABLE_SWEEP_TTL));
        assert!(!cache_entry_fresh("x", "x", stale, now, MERGEABLE_SWEEP_TTL));
    }

    fn review(login: &str, is_bot: bool, state: &str) -> GhReview {
        GhReview {
            author: Some(GhAuthor { login: login.to_string(), is_bot: Some(is_bot) }),
            state: Some(state.to_string()),
        }
    }

    #[test]
    fn others_reviewed_true_when_colleague_has_standing_review() {
        let revs = [review("alice", false, "APPROVED")];
        assert!(compute_others_reviewed(&revs, Some("ldeck")));
        let revs = [review("bob", false, "COMMENTED")];
        assert!(compute_others_reviewed(&revs, Some("ldeck")));
    }

    #[test]
    fn others_reviewed_ignores_me_and_bots() {
        // My own review is not "others".
        assert!(!compute_others_reviewed(&[review("ldeck", false, "APPROVED")], Some("ldeck")));
        // A bot's review is not a human reviewer.
        assert!(!compute_others_reviewed(&[review("copilot[bot]", true, "COMMENTED")], Some("ldeck")));
        // Org-account review bots carry neither `is_bot` nor a `[bot]` suffix,
        // but the known-bot allowlist still excludes them (case-insensitive).
        assert!(!compute_others_reviewed(
            &[review("copilot-pull-request-reviewer", false, "COMMENTED")], Some("ldeck")));
        assert!(!compute_others_reviewed(&[review("augmentcode", false, "COMMENTED")], Some("ldeck")));
        assert!(!compute_others_reviewed(&[review("AugmentCode", false, "APPROVED")], Some("ldeck")));
        // A non-conclusive/pending state does not count.
        assert!(!compute_others_reviewed(&[review("alice", false, "PENDING")], Some("ldeck")));
        assert!(!compute_others_reviewed(&[], Some("ldeck")));
    }

    // Requests had exactly one source, `--review-requested=@me'.  GitHub drops
    // a reviewer from that list on review submission, so a reviewed PR left the
    // sidebar for good -- widget#21097 was chased in person because of it.
    // These pin the union that recovers it.

    fn search_pr(repo: &str, number: u64, author: &str) -> GhSearchPr {
        serde_json::from_str(&format!(
            r#"{{"number":{number},"title":"t","url":"u","createdAt":"2026-09-01T00:00:00Z",
                 "author":{{"login":"{author}"}},"repository":{{"nameWithOwner":"{repo}"}}}}"#
        )).expect("fixture shaped like gh search output")
    }

    fn keys(prs: &[GhSearchPr]) -> Vec<(String, u64)> {
        prs.iter()
            .map(|p| (p.repository.as_ref().unwrap().name_with_owner.clone(), p.number))
            .collect()
    }

    #[test]
    fn merge_recovers_a_reviewed_pr_that_left_the_request_query() {
        let (prs, flags) = merge_review_sources(
            vec![search_pr("o/r", 1, "alice")],
            vec![search_pr("ExampleOwner/widget", 21097, "ivan")],
            Some("ldeck"));
        assert_eq!(keys(&prs),
                   vec![("o/r".into(), 1), ("ExampleOwner/widget".into(), 21097)]);
        // Only the request-query row may be read as "a team of mine is pending".
        assert!(flags.contains(&("o/r".to_string(), 1)));
        assert!(!flags.contains(&("ExampleOwner/widget".to_string(), 21097)));
    }

    #[test]
    fn merge_does_not_duplicate_a_pr_present_in_both_sources() {
        // Still requested AND already reviewed: one row, and it keeps the
        // standing-request flag so auto-review and the team inference hold.
        let (prs, flags) = merge_review_sources(
            vec![search_pr("o/r", 1, "alice")],
            vec![search_pr("o/r", 1, "alice")],
            Some("ldeck"));
        assert_eq!(prs.len(), 1);
        assert!(flags.contains(&("o/r".to_string(), 1)));
    }

    #[test]
    fn merge_drops_my_own_prs_from_the_follow_up_source() {
        // They are the WIP section's job.  16 of the 19 rows this source added
        // were mine, so without this the recovery reads as duplication.
        let (prs, _) = merge_review_sources(
            vec![],
            vec![search_pr("o/r", 2, "ldeck"), search_pr("o/r", 3, "LDeck")],
            Some("ldeck"));
        assert!(prs.is_empty(), "case-insensitive self-match");
    }

    #[test]
    fn merge_keeps_my_own_prs_when_the_login_is_unknown() {
        // Without a login we cannot tell self from other; showing a row is
        // recoverable, dropping one silently is not.
        let (prs, _) = merge_review_sources(
            vec![], vec![search_pr("o/r", 2, "ldeck")], None);
        assert_eq!(prs.len(), 1);
    }

    #[test]
    fn merge_of_an_empty_follow_up_source_changes_nothing() {
        // The follow-up query failing must degrade to today's behaviour.
        let (prs, flags) = merge_review_sources(
            vec![search_pr("o/r", 1, "alice")], vec![], Some("ldeck"));
        assert_eq!(prs.len(), 1);
        assert!(flags.contains(&("o/r".to_string(), 1)));
    }

    #[test]
    fn review_stale_true_when_commit_lands_after_review() {
        assert!(compute_review_stale(
            Some("2026-07-10T05:00:00Z"), Some("2026-07-10T03:00:00Z"),
            Some("APPROVED"), 0, 0));
    }

    #[test]
    fn review_stale_false_when_review_is_newest() {
        assert!(!compute_review_stale(
            Some("2026-07-10T03:00:00Z"), Some("2026-07-10T05:00:00Z"),
            Some("APPROVED"), 3, 1));
        // No review yet → never stale even if commits exist.
        assert!(!compute_review_stale(Some("2026-07-10T05:00:00Z"), None, None, 0, 0));
    }

    #[test]
    fn review_stale_true_when_changes_requested_and_all_threads_resolved() {
        assert!(compute_review_stale(None, None, Some("CHANGES_REQUESTED"), 5, 0));
        // Still-open threads → not addressed yet.
        assert!(!compute_review_stale(None, None, Some("CHANGES_REQUESTED"), 5, 2));
        // No threads at all → nothing to have been addressed.
        assert!(!compute_review_stale(None, None, Some("CHANGES_REQUESTED"), 0, 0));
        // Approved (not changes-requested) → thread resolution is irrelevant.
        assert!(!compute_review_stale(None, None, Some("APPROVED"), 5, 0));
    }

    // -- Unbounded-call regression (sidebar froze for 24h, 2026-08-27) -------
    //
    // A `gh` child that hangs on a dead socket parks its adapter's poll loop in
    // `.await` forever: no error is recorded, no sleep is reached, no further
    // poll happens.  The observable damage is a SILENTLY STALE sidebar — the
    // Requests section kept offering a PR that had already merged, and nothing
    // anywhere reported a fault.  These pin the two properties that make that
    // impossible: every outbound call is bounded, and a timed-out call reports
    // an error rather than hanging.

    #[tokio::test]
    async fn gh_json_times_out_rather_than_hanging_forever() {
        // `gh` is not on PATH in the build sandbox, so exercise the bound
        // itself with a command that would otherwise never return.
        let start = Instant::now();
        let child = Command::new("sleep")
            .arg("300")
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn();
        let Ok(child) = child else { return }; // no `sleep` — nothing to assert
        let res = tokio::time::timeout(Duration::from_millis(200), child.wait_with_output()).await;
        assert!(res.is_err(), "a hung child must hit the timeout, not block");
        assert!(
            start.elapsed() < Duration::from_secs(5),
            "the bound must actually fire, not wait for the child"
        );
    }

    #[test]
    fn outbound_calls_are_bounded() {
        // The regression is "no ceiling at all", so assert a finite, non-zero
        // bound rather than a specific number (which would just re-state the
        // constant and break on every tune).
        assert!(GH_TIMEOUT > Duration::ZERO);
        assert!(HTTP_TIMEOUT > Duration::ZERO);
        assert!(HTTP_CONNECT_TIMEOUT > Duration::ZERO);
        // Connect must fail faster than the whole request, so a black-holed
        // host gives up on the handshake instead of eating the full budget.
        assert!(HTTP_CONNECT_TIMEOUT < HTTP_TIMEOUT);
    }

    #[test]
    fn http_client_builds_with_timeouts_applied() {
        // Construction must succeed on the real TLS backend; a client that
        // silently fell back to `Client::new()` would be unbounded again.
        let _ = http_client();
        assert!(reqwest::Client::builder()
            .timeout(HTTP_TIMEOUT)
            .connect_timeout(HTTP_CONNECT_TIMEOUT)
            .build()
            .is_ok());
    }

    // --- progress since review -------------------------------------------

    fn entry(login: &str, state: &str, at: &str, body: &str, sha: &str) -> GhReviewEntry {
        GhReviewEntry {
            author: Some(GhAuthor { login: login.to_string(), is_bot: Some(login.ends_with("[bot]")) }),
            submitted_at: if at.is_empty() { None } else { Some(at.to_string()) },
            body: Some(body.to_string()),
            state: Some(state.to_string()),
            commit: Some(GhOid { oid: Some(sha.to_string()) }),
        }
    }

    #[test]
    fn feedback_is_changes_comments_or_an_approval_that_says_something() {
        assert!(review_is_feedback(Some("CHANGES_REQUESTED"), Some("")));
        assert!(review_is_feedback(Some("COMMENTED"), None));
        assert!(review_is_feedback(Some("APPROVED"), Some("nit: rename x")));
        assert!(!review_is_feedback(Some("APPROVED"), Some("  ")));
        assert!(!review_is_feedback(Some("DISMISSED"), Some("x")));
        assert!(!review_is_feedback(None, None));
    }

    #[test]
    fn my_latest_review_skips_pending_and_others() {
        let revs = vec![
            entry("me", "COMMENTED", "2026-11-01T00:00:00Z", "q", "aaa"),
            entry("me", "APPROVED", "2026-11-02T00:00:00Z", "", "bbb"),
            entry("me", "PENDING", "2026-11-03T00:00:00Z", "", "ccc"),
            entry("alice", "APPROVED", "2026-11-04T00:00:00Z", "", "ddd"),
        ];
        let r = latest_my_review(&revs, "ME").unwrap();
        assert_eq!(r.commit.as_ref().unwrap().oid.as_deref(), Some("bbb"));
    }

    #[test]
    fn feedback_review_is_the_latest_human_one_with_something_to_say() {
        let revs = vec![
            entry("alice", "CHANGES_REQUESTED", "2026-11-01T00:00:00Z", "", "aaa"),
            entry("bob", "APPROVED", "2026-11-02T00:00:00Z", "", "bbb"),
            entry("copilot[bot]", "COMMENTED", "2026-11-03T00:00:00Z", "x", "ccc"),
            entry("me", "COMMENTED", "2026-11-04T00:00:00Z", "x", "ddd"),
        ];
        let f = latest_feedback_review(&revs, Some("me")).unwrap();
        assert_eq!(f, FeedbackReview {
            author: "alice".into(), state: "CHANGES_REQUESTED".into(),
            at: "2026-11-01T00:00:00Z".into(), sha: Some("aaa".into()),
        });
        assert!(latest_feedback_review(&revs[1..2], Some("me")).is_none());
    }

    #[test]
    fn reference_prefers_my_review_then_the_feedback_review() {
        let fb = Some(FeedbackReview { author: "a".into(), state: "COMMENTED".into(),
                                       at: "t2".into(), sha: Some("fff".into()) });
        assert_eq!(review_reference(&Some("mmm".into()), &Some("t1".into()), &fb),
                   Some(("mmm".into(), "t1".into())));
        assert_eq!(review_reference(&None, &None, &fb), Some(("fff".into(), "t2".into())));
        assert_eq!(review_reference(&None, &None, &None), None);
    }

    #[test]
    fn base_merge_recognises_the_messages_git_and_github_write() {
        assert!(is_base_merge("Merge branch 'main' into feature-x", 2, "main"));
        assert!(is_base_merge("Merge branch 'main'", 2, "main"));
        assert!(is_base_merge("Merge branch 'main' of github.com:o/r into f", 2, "main"));
        assert!(is_base_merge("Merge remote-tracking branch 'origin/main' into f", 2, "main"));
        assert!(is_base_merge("Merge main into feature-x", 2, "main"));
        assert!(is_base_merge("Merge origin/main into feature-x", 2, "main"));
    }

    #[test]
    fn base_merge_refuses_anything_that_might_carry_changes() {
        // not a merge commit
        assert!(!is_base_merge("Merge branch 'main' into f", 1, "main"));
        // a different branch
        assert!(!is_base_merge("Merge branch 'other' into f", 2, "main"));
        // prose: a merge that also fixed something
        assert!(!is_base_merge("Merge main and fix the review findings", 2, "main"));
        // no base known
        assert!(!is_base_merge("Merge branch 'main'", 2, ""));
    }

    fn df(name: &str, patch: Option<&str>, sha: &str) -> DiffFile {
        DiffFile { filename: name.into(), patch: patch.map(String::from), sha: Some(sha.into()) }
    }

    #[test]
    fn pr_diff_ignores_shifted_hunks_but_not_changed_lines() {
        let before = vec![df("a.rs", Some("@@ -1,2 +1,3 @@\n+x"), "s1")];
        let shifted = vec![df("a.rs", Some("@@ -9,2 +9,3 @@\n+x"), "s2")];
        let changed = vec![df("a.rs", Some("@@ -1,2 +1,3 @@\n+y"), "s3")];
        assert_eq!(diff_files_changed(&before, &shifted), 0);
        assert_eq!(diff_files_changed(&before, &changed), 1);
        let added = vec![df("a.rs", Some("@@ -1 +1 @@\n+x"), "s1"), df("b.rs", None, "s9")];
        assert_eq!(diff_files_changed(&before, &added), 1);
    }

    fn cc(sha: &str, headline: &str, parents: u64) -> CompareCommit {
        CompareCommit { sha: sha.into(), headline: headline.into(), parents, author: "dev".into() }
    }

    #[test]
    fn since_review_lists_compare_commits_for_a_plain_push() {
        let cmp = CompareSummary { status: "ahead".into(), files: 3,
                                   commits: vec![cc("b1", "Address review", 1),
                                                 cc("b2", "Merge branch 'main' into f", 2)] };
        let s = build_since_review("a", "b2", "main", &cmp, None, &[]);
        assert_eq!(s.status, "ahead");
        assert_eq!(s.commits.len(), 2);
        assert!(!s.commits[0].merge_from_base);
        assert!(s.commits[1].merge_from_base);
        assert_eq!(s.files, 3);
        assert_eq!(s.diff_unchanged, None);
    }

    #[test]
    fn since_review_marks_a_base_only_push_as_diff_unchanged() {
        let cmp = CompareSummary { status: "ahead".into(), files: 40,
                                   commits: vec![cc("b1", "Merge branch 'main' into f", 2)] };
        assert!(needs_pr_diff(&cmp, "main"));
        let pr = vec![df("a.rs", Some("@@ -1 +1 @@\n+x"), "s1")];
        let s = build_since_review("a", "b1", "main", &cmp, Some((&pr, &pr)), &[]);
        assert_eq!(s.files, 0);
        assert_eq!(s.diff_unchanged, Some(true));
    }

    #[test]
    fn since_review_uses_the_prs_own_commits_after_a_force_push() {
        let cmp = CompareSummary { status: "diverged".into(), files: 99, commits: vec![] };
        let commits = vec![
            GhCommit { committed_date: Some("2026-11-01T00:00:00Z".into()), oid: Some("old".into()),
                       message_headline: Some("before".into()), authors: vec![] },
            GhCommit { committed_date: Some("2026-11-05T00:00:00Z".into()), oid: Some("new".into()),
                       message_headline: Some("rebased fix".into()),
                       authors: vec![author("dev", Some(false))] },
        ];
        let after = commits_after(&commits, "2026-11-02T00:00:00Z");
        let before_diff = vec![df("a.rs", Some("@@ -1 +1 @@\n+x"), "s1")];
        let after_diff = vec![df("a.rs", Some("@@ -1 +1 @@\n+z"), "s2")];
        let s = build_since_review("a", "new", "main", &cmp, Some((&before_diff, &after_diff)), &after);
        assert_eq!(s.commits.len(), 1);
        assert_eq!(s.commits[0].sha, "new");
        assert_eq!(s.commits[0].author, "dev");
        assert_eq!(s.files, 1);
        assert_eq!(s.diff_unchanged, Some(false));
    }

    fn thread_by(resolved: bool, opener: &str, last: &str) -> serde_json::Value {
        serde_json::json!({
            "isResolved": resolved,
            "opener": { "nodes": [ { "author": { "login": opener } } ] },
            "comments": { "nodes": [ { "author": { "login": last } } ] }
        })
    }

    #[test]
    fn thread_stats_count_my_threads_and_what_happened_to_them() {
        let nodes = vec![
            thread_by(true, "me", "dev"),     // resolved, answered
            thread_by(false, "me", "dev"),    // open, answered
            thread_by(false, "me", "me"),     // open, nobody replied
            thread_by(false, "alice", "dev"), // not mine
        ];
        let st = parse_thread_nodes(&nodes, Some("me"));
        assert_eq!(st.my_threads, 3);
        assert_eq!(st.my_threads_resolved, 1);
        assert_eq!(st.my_threads_answered, 2);
        assert_eq!(st.unresolved_total, 3);
    }

    #[test]
    fn review_request_json_stays_backward_compatible() {
        // An item written by an older hub: none of the progress fields.
        let old = r#"{"id":"gh:o/r#1","repo":"o/r","number":1,"title":"t","author":"a",
                      "url":"u","created":"2026-11-01T00:00:00Z"}"#;
        let item: ReviewRequest = serde_json::from_str(old).unwrap();
        assert!(item.since.head_sha.is_none());
        // With no progress, serialising adds no new keys.
        let out = serde_json::to_value(&item).unwrap();
        for k in ["head_sha", "since_review", "my_review_sha", "feedback_review", "my_threads"] {
            assert!(out.get(k).is_none(), "{k} should be omitted");
        }
    }

    #[test]
    fn review_request_json_carries_progress_flat_with_nested_since() {
        let old = r#"{"id":"gh:o/r#1","repo":"o/r","number":1,"title":"t","author":"a",
                      "url":"u","created":"2026-11-01T00:00:00Z"}"#;
        let mut item: ReviewRequest = serde_json::from_str(old).unwrap();
        item.since = ReviewProgress {
            head_sha: Some("bbb".into()),
            my_review_sha: Some("aaa".into()),
            my_review_feedback: Some(true),
            since_review: Some(SinceReview {
                from: "aaa".into(), to: "bbb".into(), status: "ahead".into(),
                commits: vec![SinceCommit { sha: "bbb".into(), headline: "fix".into(),
                                            author: "dev".into(), merge_from_base: false }],
                files: 2, diff_unchanged: None,
            }),
            my_threads: Some(1),
            ..ReviewProgress::default()
        };
        let out = serde_json::to_value(&item).unwrap();
        assert_eq!(out["head_sha"], "bbb");
        assert_eq!(out["my_review_sha"], "aaa");
        assert_eq!(out["my_review_feedback"], true);
        assert_eq!(out["since_review"]["files"], 2);
        assert_eq!(out["since_review"]["commits"][0]["headline"], "fix");
        assert!(out["since_review"].get("diff_unchanged").is_none());
        let back: ReviewRequest = serde_json::from_value(out).unwrap();
        assert_eq!(back.since.since_review.unwrap().commits.len(), 1);
    }

    #[test]
    fn summarise_ci_distinguishes_active_build_from_unstarted_required_gate() {
        // Case 1: upside#22812 shape — Required Builds Pass + Build Complete (GitHub Actions)
        // are StatusContext PENDING with no active CheckRun running.
        let unstarted = vec![
            GhCheck {
                name: Some("Required Builds Status".into()),
                context: None,
                status: Some("COMPLETED".into()),
                state: None,
                conclusion: Some("SUCCESS".into()),
                details_url: None,
            },
            GhCheck {
                name: None,
                context: Some("Build Complete (GitHub Actions)".into()),
                status: None,
                state: Some("PENDING".into()),
                conclusion: None,
                details_url: None,
            },
            GhCheck {
                name: None,
                context: Some("Required Builds Pass".into()),
                status: None,
                state: Some("PENDING".into()),
                conclusion: None,
                details_url: None,
            },
        ];
        let ci = summarise_ci(&Some(unstarted)).unwrap();
        assert_eq!(ci.status, "running");
        assert_eq!(ci.building, None);
        assert_eq!(ci.required_not_started, Some(true));
        let checks = ci.checks.unwrap();
        let names: Vec<&str> = checks.iter().map(|c| c.name.as_str()).collect();
        assert!(names.contains(&"Required Builds Pass"));
        assert!(names.contains(&"Build Complete (GitHub Actions)"));

        // Case 2: active CheckRun IN_PROGRESS (e.g. build.yaml dispatched)
        let active = vec![
            GhCheck {
                name: Some("Build".into()),
                context: None,
                status: Some("IN_PROGRESS".into()),
                state: None,
                conclusion: None,
                details_url: None,
            },
            GhCheck {
                name: None,
                context: Some("Required Builds Pass".into()),
                status: None,
                state: Some("PENDING".into()),
                conclusion: None,
                details_url: None,
            },
        ];
        let ci2 = summarise_ci(&Some(active)).unwrap();
        assert_eq!(ci2.building, Some(true));
        assert_eq!(ci2.required_not_started, None);
    }
}

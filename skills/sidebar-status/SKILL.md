---
name: sidebar-status
description: >
  Inspect what the human sees in the Emacs `*Agent Sidebar*` (Reviews, WIP,
  ship queue, Kargo/TeamCity deploy stages, PR status glyphs, Tasks, Tokens,
  and monitor warnings) by reading the local JSON feeds in `~/.config/decknix/hub/`
  and `decknix session list --live`. Use whenever the user mentions something
  showing in the sidebar (e.g. a red/failed dev deploy, a stuck promotion, a PR
  status glyph, a stale monitor, or a task badge). NEVER use `emacsclient -e`
  to read the sidebar buffer; read these local files directly with `jq`.
---

# Inspecting `*Agent Sidebar*` Statuses from Local Feeds

Everything rendered in the Emacs `*Agent Sidebar*` comes from local JSON files written by `decknix-hub` under `~/.config/decknix/hub/` and live session state exported under `~/.local/state/decknix/sessions/`.

**Rule:** Never block the user's Emacs with `emacsclient -e` to inspect the sidebar. Read the underlying JSON feeds directly with `jq` or `decknix` CLI commands below.

## 1. Map Sidebar Sections to Local Files

Sidebar Section / Element                Local Source File / Command
---------------------------------------  ------------------------------------------------------------
Monitor warnings (`⚠ Kargo stale...`)    `~/.config/decknix/hub/meta.json`
`WIP -> ship queue` & Kargo stages       `~/.config/decknix/hub/kargo-stages.json`
`WIP -> ship queue` & TeamCity deploys   `~/.config/decknix/hub/teamcity-deploys.json`
TeamCity branch / PR builds              `~/.config/decknix/hub/teamcity-builds.json`
`WIP` authored PRs (open & merged)       `~/.config/decknix/hub/github-wip.json`
`WIP` live sessions & lanes              `decknix session list --live`
`Pipeline` (stages, transitions, lanes)  `~/.config/decknix/hub/pipeline.json`
`Reviews` (PRs awaiting review)          `~/.config/decknix/hub/github-reviews.json`
`Tasks` (`In progress` / `To pick up`)   `~/.config/decknix/hub/jira-tasks.json`
`Tokens` (model quota & auth status)     `~/.config/decknix/hub/token-quotas.json`
`Tokens` (local `decknix-llm` status)    `~/.config/decknix/hub/llm-confidence.json`

## 2. Checking Deployments (`ship queue`, red/failed stages, Kargo & TeamCity)

When the user says a deployment (e.g. `us-dev`, `au-dev`, `uk-prd`, `production`) looks red, failed, verifying, or awaiting promotion in the sidebar:

### A. Kargo GitOps stages (`~/.config/decknix/hub/kargo-stages.json`)

Each entry in `.prs[]` tracks a merged PR's progression across ordered Kargo stages:
- `stages`: ordered list of stages (e.g. `["us-dev", "us-stg", "us-prd"]`)
- `reached`: stages whose freight holds the merge and passed verification
- `promoting`: stages currently promoting
- `verifying`: stages currently running verification
- `failed`: stages where promotion or verification **failed** (renders **red** with `✗` in the sidebar)
- `manual`: stages requiring manual human promotion (renders **sky-blue** with `⇢` when ready)

```bash
# 1. Find any Kargo PR with failed, verifying, or promoting stages, or not yet fully reached:
jq '.prs[] | select((.failed // [] | length > 0) or (.verifying // [] | length > 0) or (.promoting // [] | length > 0) or ((.stages | length) != (.reached | length)))' \
  ~/.config/decknix/hub/kargo-stages.json

# 2. Check all Kargo entries for a specific stage (e.g. "us-dev") or repo:
jq '.prs[] | select((.stages // []) | index("us-dev")) | {repo, number, region, stages, reached, promoting, verifying, failed, manual, as_of}' \
  ~/.config/decknix/hub/kargo-stages.json

# 3. Check if any repos failed to poll (stale Kargo data):
jq '{updated, stale}' ~/.config/decknix/hub/kargo-stages.json
```

### B. TeamCity environment deploys (`~/.config/decknix/hub/teamcity-deploys.json`)

Each entry in `.repos[]` has `.branches[]` (usually `branch == "__default__"`) with `.environments[]` (`development`, `testing`, `production`, `uk_production`):
- `status`: `"SUCCESS"`, `"FAILURE"`, `"ERROR"` (renders **red** when `"FAILURE"` or `"ERROR"`)
- `state`: `"finished"`, `"running"`, `"queued"`

```bash
# 1. Find any failing or currently running TeamCity environment deploy across all repos:
jq '.repos[] | .repo as $repo | .branches[].environments[] | select(.status != "SUCCESS" or .state != "finished") | {repo: $repo, env, status, state, url, finished}' \
  ~/.config/decknix/hub/teamcity-deploys.json

# 2. Inspect all environment deploys for a specific repo:
jq '.repos[] | select(.repo | ascii_downcase | contains("monolith"))' \
  ~/.config/decknix/hub/teamcity-deploys.json
```

### C. Merged PRs & why a PR is still in `WIP` (`~/.config/decknix/hub/github-wip.json`)

The sidebar keeps a merged PR under its repo/session until every target stage in `kargo-stages.json` and/or `teamcity-deploys.json` has verified after `merged_at`:

```bash
# List recently merged PRs tracked by the hub:
jq '[.repos[].prs[] | select(.state == "MERGED") | {url, number, title, merged_at, merge_commit}]' \
  ~/.config/decknix/hub/github-wip.json
```

## 3. Checking Authored Open PRs (`WIP` PR rows & status glyphs)

In `WIP`, open PRs render a 2-character status glyph (`<primary><modifier>`):
- Primary (CI / state):
  - `●` (green): CI passing (`ci.status == "pass"`)
  - `◐` (amber/blue): CI running/pending (`ci.status == "pending"`)
  - `✗` / `●` (red): CI failing (`ci.status == "fail"`)
  - `○` (dim): Draft PR (`draft == true`)
- Modifier:
  - `⚡`: Merge conflict (`mergeable == "CONFLICTING"`)
  - `✗`: Changes requested (`review_decision == "CHANGES_REQUESTED"`)
  - `✓` (green): Approved by a reviewer with merge/CODEOWNERS authority (`review_decision == "APPROVED"` and `merge_state != "BLOCKED"`)
  - `✓` (yellow): Approved by a colleague (`approvers` non-empty), but a required CODEOWNERS review is still missing (`review_decision == "REVIEW_REQUIRED"`) or merging remains blocked (`merge_state == "BLOCKED"`)
  - `↩`: Unresolved review threads (`unresolved_total > 0`) or unaddressed human comment (`human_said_something == true`)

```bash
# Inspect all open authored PRs and their exact CI, approval, thread, and merge_ready state:
jq '.repos[].prs[] | select(.state == "OPEN") | {
  url,
  draft,
  ci_status: .ci.status,
  failed_checks: [.ci.checks[]? | select(.conclusion == "FAILURE" or .conclusion == "ERROR") | {name, url}],
  review_decision,
  approvers,
  mergeable,
  unresolved_total,
  human_unresolved,
  bot_unresolved,
  human_said_something,
  merge_ready
}' ~/.config/decknix/hub/github-wip.json
```

## 4. Checking Monitor Health & Token Quotas (`meta.json` & `token-quotas.json`)

```bash
# Check which hub monitors are failing or stale (surfaces in the sidebar under WIP and Tokens):
jq '.adapters[] | select(.ok == false or .last_error != null)' ~/.config/decknix/hub/meta.json

# Check model quota windows and auth status (surfaces in the sidebar Tokens section):
jq '.accounts[] | {provider, label, plan, ok, error, windows}' ~/.config/decknix/hub/token-quotas.json

# Check CLI login status across all configured tools:
decknix login --status
```

## 5. Checking Live Sessions & Lanes (`WIP` sessions)

```bash
# List all live sessions and their sidebar state (working, asking, idle, background):
decknix session list --live

# Inspect a specific lane's status and last message:
decknix session status <lane-tag>
```

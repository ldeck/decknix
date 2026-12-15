# Interactive Workbenches

`deckmacs` includes five dedicated Emacs workbenches that pair with `*Agent Sidebar*` and `agent-shell` sessions so code review, plan review, multi-session triage, ticket lineage, and token economics all happen inside Emacs with zero context switching.

## 1. `*PR Review*` Workbench (`decknix-pr-review-view.el`)

Opened from the `*Review Board*` (`v`) or from a PR review session (`M-x decknix-pr-review-view`):
- **Side-by-side plan & diff:** displays the review summary, verdict selector (`APPROVE`, `COMMENT`, `REQUEST_CHANGES`), inline file/line comments, bot comment reactions (`👍` / `👎`) and replies, and syntax-highlighted diffs.
- **2x PNG Mermaid rendering:** Mermaid diagrams in PR descriptions and review plans render asynchronously via `mmdc -s 2 -b white` as crisp 2x PNG images (avoiding Emacs `librsvg` dropping `<foreignObject>` text labels in Mermaid v11 SVGs) without ever blocking the Emacs UI thread.
- **One-key submission (`C-c C-c`):** submits the edited review atomically via `pr-review-execute` (or GitHub Reviews REST API `gh api .../reviews` so inline comments are never dropped), immediately records `my_review_sha = head_sha` locally so the sidebar row moves cleanly out of `Re-review`, and reflects live state (`●✓` green for CODEOWNER/sufficient approval, yellow for non-CODEOWNER approval while `REVIEW_REQUIRED`, plus `↩` when unresolved threads remain).
- **Dependabot / ops auto-draft, stale re-review (`R`), and bot-PR ship (`S`):** bot and ops PRs without a saved `plan.json` get an editable auto-draft plan (`APPROVE` if open/CI green, `COMMENT` otherwise); stale reviews display an amber `⚑ STALE REVIEW` banner where `R` opens the incremental `compare/OLD...NEW` diff (or `C-u R` dispatches an agent re-review); `S` ships bot-authored PRs (`[s]` dispatch `/ship`, `[a]` approve + squash merge, `[r]` approve + rebase merge).
- **Session lifecycle safety:** submitting `APPROVE` on a clean review marks the session done; submitting `COMMENT`, `REQUEST_CHANGES`, or leaving open questions keeps the review session open and prevents idle auto-reaping so follow-up rounds stay attached.

## 2. `*Plan Review*` Workbench (`decknix-plan-review.el`)

Opened via `M-x decknix-plan-review` (or from an agent's plan prompt):
- Renders the proposed Markdown implementation plan in a dedicated read-only review buffer with numbered sections.
- Supports adding targeted inline comments on any line or active region, editing or deleting draft comments, and dispatching either **Approve** or **Request Changes** (with all anchored feedback formatted cleanly) straight back into the owning `agent-shell` session.

## 3. `*Task Journey*` & Lineage (`decknix-task-journey.el`)

Opened via `M-x decknix-task-journey` (or from a sidebar task/ticket):
- Reconstructs the end-to-end timeline of a Jira ticket or workstream: linked agent sessions, forked branches, PRs, CI/review transitions, merges, and deployment stages.
- Lets you jump directly to any session buffer, PR review view, or external link from the timeline.

## 4. `*Session Board*` (`decknix-session-board.el`)

Opened via `M-x decknix-session-board`:
- Full-window multi-session command centre showing all live, idle, asking, waiting, and archived sessions grouped and filterable by workspace, tag, provider, or state.
- Supports jumping to sessions, tagging, bulk messaging, retiring idle lanes, and inspecting session metadata in one table.

## 5. `*Token Usage*` Workbench (`deckmacs-token-usage.el`)

Opened via `M-x deckmacs-token-usage` (or pressing `RET` on the sidebar `Tokens` heading):
- Aggregates real-time quota windows, 24-hour and 7-day token spend across every configured AI provider (`Claude` `✻`, `Codex` ``, `Antigravity` ``, `Vertex AI` ``, and local `decknix-llm` ``).
- In the sidebar `Tokens` section, press `TAB` on any provider row to expand per-harness/model/thinking breakdowns (and on `decknix local · v0` to inspect per-task shadow evaluation confidence and example counts from `~/.config/decknix/hub/llm-confidence.json`).

## 6. `*Conductor*` 3-Pane Workbench (`C-c A d`) & `*Decisions*` Inbox (`C-c A D`)

- **3-Pane `*Conductor*` Workbench (`C-c A d` / `M-x deckmacs-conductor`, `deckmacs-conductor.el`):**
  - Discord-style keyboard-first command centre toggling cleanly against your saved coding window layout (`q` or `C-c A d` restores your prior layout):
    - **Left (`*Conductor: Channels*`):** `⚑ All` + every configured channel (`#incidents`, `#ships`, `#pr-reviews`, `#decisions`, etc.) with `P0`/`P1` count badges (`+` / `N` creates a channel).
    - **Middle (`*Conductor: Queue*`):** priority-ranked DecisionCards (`P0`–`P3`, age boost, `★` manual pin via `!`, `/` filter by text/tag/priority, `C` clear filter).
    - **Right (`*Conductor: Detail*`):** full card context, inline Mission Phase Bar (`✓ impl → ✓ lint → ⚑ prd-gate → ○ verify`), numbered options (`[1]..[9]`, `[recommended]`, `[confirm]`), and instant actions (`1`–`9` decide immediately, `a` custom reply, `e` edit text, `c` Topic Composer [`C-c C-c` publishes directive without waiting], `d`/`z` defer, `!` pin/unpin, `M` visual Portfolio Overview, `m` single-mission Phase DAG, `l` live worker log tail, `A`/`J` attach originating `agent-shell`, `v` open `*PR Review*`, `TAB`/`S-TAB` cycle panes).
- **Visual Mermaid Overview (`M` / `m` inside `*Conductor*`, `deckmacs-conductor-overview.el`):**
  - Renders a live summary strip (active DAGs, router shipping/blocked/done counts, open `P0`/`P1` decisions, 24h local-LLM token offload), a non-blocking 2x PNG Mermaid flowchart (`mmdc -s 2 -b white`, cached by content hash) of either the full in-flight portfolio (`M`) or one mission's Phase DAG (`m`), instant inline ASCII phase bars, and `V` to open the interactive HTML/Mermaid canvas in a browser.
- **Flat `*Decisions*` Inbox (`C-c A D` / `M-x deckmacs-decisions`, `deckmacs-decisions.el`):**
  - Also opened by clicking or pressing `RET` on the `⚑ Decisions` sidebar badge. Reads `~/.config/decknix/hub/conductor-summary.json` (zero subprocesses on paint, mtime-cached).
- **Optional Training Wheels Mode (`H` in any workbench / `M-x deckmacs-guide-toggle`, `deckmacs-guide.el`):**
  - Controlled by `deckmacs-guide-mode` (on by default while learning; press `H` anywhere in `*Conductor*`, `*Conductor: Overview*`, `*Decisions*`, or `*PR Review*` to toggle off or back on immediately).
  - Renders compact, state-aware coaching boxes tailored to the exact item in view: highlights `[recommended]` choices and `[confirm]` irreversible gates in `*Conductor*`, explains Mermaid node colours in `*Conductor: Overview*`, and coaches next actions for stale reviews (`R`), bot/ops auto-drafts (`D` -> `S`), staged plans (`e`/`v`/`C-c C-c`), or manual reviews in `*PR Review*`.
- **Unified System Version & Pending-Updates Footer (`deckmacs-flake-inputs-insert-workbench-footer`):**
  - Every custom workbench (`*Review Board*`, `*PR Review*`, `*Plan Review*`, `*Task Journey*`, `*Session Board*`, `*Token Usage*`, `*Conductor*`, `*Conductor: Overview*`, `*Decisions*`) renders a zero-subprocess, mtime-cached footer line showing active `decknix`/`deckmacs` revisions, pending local `[switch.overrides]` commits/dirty files (`+N`, `*`), and upstream flake drift (`N inputs behind`). Clicking or pressing `RET` on the footer opens `*Flake Inputs*`.

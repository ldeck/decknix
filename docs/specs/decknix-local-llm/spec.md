# Specification: `decknix-llm` Continuous Local Distillation & Confidence-Gated Offload

## 1. Problem & Goal

Running multi-agent workflows exclusively on frontier cloud models (`claude-opus-5-5`, `claude-sonnet-5-5`, `gemini-4-neon`, `gemini-4-carbon`, `gpt-6.2-sol`) burns weekly subscription quota and cloud API spend on repetitive, bounded operational decisions:
- classifying closing session turns (`asking`, `waiting`, `done`, `stalled`, reply options),
- triaging automated bot review comments (`blocking`, `non-blocking-followup`, `decline`),
- evaluating fast-path/dependency PRs (`ctx.json` -> `plan.json` verdict + body),
- checking pre-merge and non-prod deployment readiness (`shipper-gate`).

Meanwhile, Apple Silicon workstations (48 GB+ unified memory) already hold thousands of real frontier-model transcripts, coordinator dispatch receipts, and structured PR review plans on disk, and `decknix` already defines the `local` (`v0` / `loc`) engine room pointing at `http://127.0.0.1:11480`.

**Goal:** Continuously distill frontier decisions (Claude, Gemini 4 Neon/Carbon/Hydrogen, Codex) into a local LoRA-adapted model (`decknix-llm`), shadow-evaluate it against live frontier decisions, promote individual tasks to local execution only once rolling confidence crosses a measurable gate (`>= 95%` agreement over `N >= 30` samples), and surface `decknix` local offload status directly in the `*Agent Sidebar*` `Tokens` section and `*Token Usage*` workbench.

## 2. Architecture

### 2.1 Four-Stage Continuous Distillation Loop

1. **Harvest (`decknix llm harvest`):**
   Scans local decision artifacts and writes chat-format training/validation JSONL under `~/.local/state/decknix/llm/datasets/{train,valid}.jsonl`:
   - **PR Review Pairs (`pr-review` / `bot-pr-review`):** `~/.local/state/decknix/reviews/<owner>/<repo>/<n>/{ctx.json, plan.json}` (PR summary, files, CI, bot threads -> teacher verdict, review body, inline comments, bot reactions).
   - **Turn Classification Pairs (`turn-classifier`):** `~/.local/state/decknix/agent-dispatch/receipts/*.answered.json` (closing message tail -> structured `{state, has_decision_block, reply_hint}`).
   - **Frontier Transcripts (`shepherd-triage`, `shipper-gate`, general assistant turns):** `~/.claude/projects/**/*.jsonl` and `~/.pi/agent/sessions/**/*.jsonl`, tagged with teacher model (`claude-opus-5-5`, `claude-sonnet-5-5`, `gemini-4-neon`, `gemini-4-carbon`, `gemini-4-hydrogen`, `gpt-6.2-sol`) and recency weight so newer frontier models automatically dominate subsequent fine-tunes.
   - **Mandatory Secret Scrubbing:** Every harvested record passes through a deterministic secret scrubber before hitting disk (redacting GitHub tokens `ghp_`/`gho_`/`ghs_`/`github_pat_`, Slack tokens `xox[pboa]-`, Google API keys `AIza...`, Anthropic keys `sk-ant-...`, OpenAI keys `sk-...`, Atlassian tokens `ATATT...`, Bearer tokens, and private key blocks).

2. **Local LoRA Fine-Tuning (`decknix llm train` - Phase 2):**
   - Default base model: `mlx-community/Qwen3-8B-4bit` (~4.6 GB once-off download, ~5.5 GB runtime RAM, ~100 tok/s on Apple Silicon; optional override via `--model` for `Qwen3-14B-4bit` or `Qwen3-Coder-30B-A3B-Instruct-4bit`).
   - Trainer: `mlx_lm.lora` (weekly scheduled `launchd` job on quiet hours / manual trigger) producing versioned LoRA adapters `decknix-llm-v<YYYYMMDD>` (~20–80 MB each) served directly by `mlx_lm.server` on `127.0.0.1:11480`.
   - Recency weighting: samples from the last 14 days and from newer teacher generations receive higher sampling weight so `decknix-llm` keeps pace as frontier models improve.

3. **Shadow Evaluation & Confidence Gate (`decknix llm eval-record` / `shadow` mode):**
   - New tasks start in **`shadow`** mode: the frontier model executes the task while `decknix-llm` produces a candidate decision in the background (zero cloud token cost).
   - Each comparison is appended to `~/.local/state/decknix/llm/evals.jsonl` with `{ts, task, teacher_model, local_model, adapter, agree, tokens_saved}`.
   - Rolling agreement is computed over the most recent window (default last 50 samples per task):
     - **`shadow`**: `< 30` samples or agreement `< 95%`.
     - **`ready`**: `>= 30` samples and agreement `>= 95%` (eligible for promotion).
     - **`active`**: promoted to run primarily on `local` (`v0`), escalating to `workhorse` / `vertex` on low self-confidence or error.
     - Automatic demotion back to `shadow` if rolling agreement drops below `90%`.

4. **Observability Feed (`~/.config/decknix/hub/llm-confidence.json`):**
   Written atomically (`llm-confidence.json.tmp` -> `llm-confidence.json`) by `decknix llm harvest`, `decknix llm eval-record`, and `decknix llm status`:

```json
{
  "version": 1,
  "updated": "2026-12-04T01:30:00Z",
  "base_model": "llama.cpp/qwen3-coder-30b-a3b",
  "adapter": "none (base)",
  "endpoint": "http://127.0.0.1:11480",
  "server_online": false,
  "corpus": {
    "total_examples": 612,
    "train_examples": 551,
    "valid_examples": 61,
    "by_source": {
      "pr_reviews": 44,
      "dispatch_receipts": 543,
      "transcripts": 25
    },
    "by_teacher": {
      "claude-opus-5-5": 120,
      "claude-sonnet-5-5": 450,
      "gemini-4-neon": 42
    },
    "secrets_redacted": 3
  },
  "tokens_offloaded_24h": 0,
  "tokens_offloaded_7d": 0,
  "tasks": [
    {
      "name": "turn-classifier",
      "mode": "shadow",
      "samples": 0,
      "agreements": 0,
      "confidence_pct": null,
      "threshold_pct": 95.0,
      "min_samples": 30,
      "examples": 543
    }
  ]
}
```

## 3. Sidebar & Engine Room Integration

- **Engine Room (`local` / `v0` / `loc`):** Already registered in `cli/src/session_lifecycle.rs` and `decknix-agent-purposes.el`. Coordinator presets (`v8+vtx+loc`, `all`) can route `shipper` and `shepherd` sub-tasks to `loc` once promoted.
- **Sidebar `Tokens` Section (`deckmacs-token-usage.el`):**
  - Reads `~/.config/decknix/hub/llm-confidence.json` from disk cache (zero subprocess/network calls on the render path).
  - Appends a `decknix` local row with the green server icon (`` `#xf233` in `#9ece6a`) and plan `local · v0`:
    - When offloading tokens: `24h <N> · <conf>% conf`
    - During corpus/shadow build-up: `<N> ex · shadow` (or `offline · <N> ex`)
  - Expanding `decknix` with `TAB` (or opening `M-x deckmacs-token-usage`) lists per-task mode, example count, and rolling confidence percentage (`turn-classifier`, `pr-review`, `shepherd-triage`, `shipper-gate`).

## 4. Rollout Phases

- **Phase 1 (done):** Specification, `decknix llm harvest | status | eval-record` with secret scrubbing, atomic `llm-confidence.json`, and `*Agent Sidebar*` `Tokens` + `*Token Usage*` integration.
- **Phase 2 (done):** `decknix llm train` (isolated `uv` `mlx-lm` LoRA training on Apple Silicon with atomic `adapters/current` symlink), `decknix llm serve` (`mlx_lm.server` OpenAI-compatible server on `:11480`), `decknix llm shadow-eval`, `decknix.services.localLlm` Darwin LaunchAgents (`org.nixos.decknix-local-llm` on-demand, daily 06:30 harvest, optional weekly Sunday 03:00 retrain), and `decknix.ai.pi.models` registering `decknix-llm` in `~/.pi/agent/models.json`.
- **Phase 3 (next):** Live shadow evaluator hooked into `decknix router` and `/review-service-pr` fast-path, with automatic promotion/demotion gates.

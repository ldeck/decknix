# Local LLM Distillation (`decknix llm`)

`decknix llm` continuously harvests secret-scrubbed operational decisions from your local frontier agent transcripts (Claude, Gemini, Codex), PR review plans, and dispatch receipts into an Apple Silicon MLX LoRA adapter served locally on `http://127.0.0.1:11480/v1` with zero cloud token spend.

## Four-Stage Distillation Loop

1. **Harvest (`decknix llm harvest`):**
   - Scans PR review pairs (`~/.local/state/decknix/reviews/**/ctx.json` + `plan.json`), dispatch receipts (`~/.local/state/decknix/agent-dispatch/receipts/*.answered.json`), and live + archived (`.jsonl` and `.jsonl.zst`) Claude/Pi/Codex transcripts (sampling the newest turns per distinct teacher model so long sessions include `gemini-4-neon`, `gpt-6-sol`, `claude-opus-5-5`, and `claude-sonnet-5-5`).
   - Redacts credentials and tokens (GitHub, Slack, Anthropic, OpenAI, Google, Atlassian, Bearer tokens, private keys) before writing disk datasets.
   - Emits deterministic 90/10 chat JSONL under `~/.local/state/decknix/llm/datasets/{train,valid}.jsonl` and updates `~/.config/decknix/hub/llm-confidence.json` atomically.
2. **Train (`decknix llm train`):**
   - Bootstraps an isolated `uv` `mlx-lm` environment at `~/.local/share/decknix/llm-venv`.
   - Runs `python -m mlx_lm lora --grad-checkpoint` over `mlx-community/Qwen3-8B-4bit` (~4.6 GB once-off download; each versioned adapter is ~20 to 80 MB).
   - Atomically swaps `~/.local/state/decknix/llm/adapters/current` and restarts `org.nixos.decknix-local-llm` if loaded.
3. **Serve (`decknix llm serve`):**
   - Execs `python -m mlx_lm server` on `127.0.0.1:11480`, attaching `--adapter-path .../adapters/current` automatically once trained.
   - Exposed to Pi via `~/.pi/agent/models.json` (`decknix.ai.pi.models`) as the `local` (`v0` / `loc` / `mlx`) engine room.
4. **Shadow Evaluation & Confidence Gate (`decknix llm shadow-eval` / `eval-record`):**
   - Evaluates held-out `valid.jsonl` tasks (`turn-classifier`, `bot-pr-review`, `pr-review`, `shepherd-triage`, `shipper-gate`) against the live local server, compares against frontier labels, and records rolling 50-sample agreement in `~/.local/state/decknix/llm/evals.jsonl`.
   - `decknix router tick` / `daemon` also automatically runs bounded (max 3/tick, 8s timeout) shadow evaluations against `:11480` on live PR/Kargo/lane transitions whenever the local server is online (zero latency when dormant), updating `llm-confidence.json` continuously.
   - Tasks stay in `shadow` mode until rolling agreement reaches `>= 95%` over `N >= 30` samples, then transition to `ready`.

## Commands

```bash
# Harvest local corpus and refresh ~/.config/decknix/hub/llm-confidence.json
decknix llm harvest

# Inspect server status, active adapter, corpus counts, and per-task confidence
decknix llm status

# Preview or run local Apple Silicon MLX LoRA fine-tuning
decknix llm train --dry-run
decknix llm train --iters 400

# Serve the OpenAI-compatible local endpoint on :11480
decknix llm serve

# Run shadow evaluations over held-out validation examples
decknix llm shadow-eval --limit 20
```

## Darwin Services (`decknix.services.localLlm`)

```nix
decknix.services.localLlm = {
  enable = true;
  model = "mlx-community/Qwen3-8B-4bit";
  port = 11480;
  autoStart = false;     # on-demand: launchctl kickstart -k gui/$(id -u)/org.nixos.decknix-local-llm
  dailyHarvest = true;   # 06:30 local time (org.nixos.decknix-llm-harvest)
  weeklyTrain = false;   # optional Sunday 03:00 retrain (org.nixos.decknix-llm-train)
};
```

In Emacs `*Agent Sidebar*`, the `Tokens` section renders a `decknix` local row (`local · v0`) from `~/.config/decknix/hub/llm-confidence.json` (`TAB` expands per-task mode, example count, and rolling confidence).

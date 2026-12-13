# decknix CLI

The `decknix` CLI is a Rust binary that manages your system configuration, flake inputs, secrets, logins, workspaces, agent sessions, event router, and local LLM distillation.

## Commands at a Glance

### System & Flake Management
- `decknix switch`: build and activate your configuration (`--warm`, `--restart-emacs`, `--dry-run`, `--override`)
- `decknix inputs`: inspect flake input drift across all flakes and run policy-driven updates (`status`, `update`)
- `decknix update`: update flake inputs in `~/.config/decknix`
- `decknix pull-local-changes`: sync live edits of agent skills/commands back to source repos

### Adoption, Health & Homebrew
- `decknix install`: install decknix with a tiered adoption plan (`--tier`)
- `decknix adopt`: adopt or remove a tier or component in `~/.config/decknix/adoption.toml`
- `decknix uninstall`: cleanly uninstall a tier, component, or the full system
- `decknix doctor`: verify system health or scan for leftover artifacts (`--leftovers`)
- `decknix brew`: read-only Homebrew audit classifying leaves and casks as duplicate, migratable, or keep

### Secrets, Logins & Workspaces
- `decknix secrets`: store and inject credentials via the OS keychain (`set`, `get`, `exec`, `list`, `migrate`)
- `decknix login`: check status of and run logins across core and org tools (auto-restarts `decknix-hub` on refresh)
- `decknix wt`: manage git worktrees across workspaces (`list`, `refresh`, `audit`, `prune`)
- `decknix repos`: keep local primary checkouts fast-forwarded (`sync`, `status`)
- `decknix hub`: live runtime settings for `decknix-hub` without rebuilding

### AI Orchestration & Local LLM
- `decknix session` (alias `s`): find, create, resume, message, watch, spawn, and retire agent sessions
- `decknix bus`: Kafka-shaped local SQLite WAL EventBus for Agent Conductor topics, channels, threads, and DecisionCards (`publish`, `poll`, `history`, `channels`, `decisions`, `answer`, `defer`, `pin`, `export-summary`)
- `decknix pipeline`: declarative Phased Pipeline DAG Engine (`templates`, `start`, `list`, `status`, `advance`, `fail`, `amend`, `abort`, `mermaid`)
- `decknix conductor`: Topic Composer & 3-tier hybrid worker pool (`compose`, `tick`, `status`, `daemon`)
- `decknix router`: model-free event router for role-specialised lanes (`status`, `tick`, `summary`, `ack`, `acks`, `daemon`)
- `decknix llm`: Apple Silicon MLX LoRA distillation, corpus harvesting, serving, and shadow evaluation (`harvest`, `train`, `serve`, `shadow-eval`, `status`)

### Extensions
- `decknix help`: show all built-in commands and registered extensions
- `decknix <ext>`: run any user-defined or org-defined extension from `/etc/decknix/extensions.json` or `~/.config/decknix/extensions.json`

## Guides & Reference

- [Core Commands](./core-commands.md): `switch`, `update`, `wt`, `repos`, `hub`, `secrets`, `login`, `install`/`adopt`/`uninstall`, `doctor`, `brew`, `pull-local-changes`
- [Flake Inputs & Auto-Updating](./flake-inputs.md): `decknix inputs status | update` and LaunchAgent policies
- [Agent Conductor EventBus](./conductor-bus.md): `decknix bus` SQLite WAL topics, channels, and DecisionCards
- [Event Router & Specialised Lanes](./event-router.md): `decknix router` and `pipeline.json`
- [Local LLM Distillation](./local-llm.md): `decknix llm` and Apple Silicon MLX serving
- [Session Messaging](./session-messaging.md) & [Agent Dispatch](./agent-dispatch.md): inter-session coordination
- [Extensions](./extensions.md): add custom subcommands
- [Command Reference](./reference.md): every built-in flag, auto-generated from the CLI itself

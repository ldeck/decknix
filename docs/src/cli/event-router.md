# Event Router & Specialised Lanes (`decknix router`)

`decknix router` is a model-free event router that watches local hub feeds (`~/.config/decknix/hub/*.json`) and live session state (`~/.local/state/decknix/sessions/*.json`), detects actionable state transitions with deduplication, and routes them to role-specialised agent lanes (`shipper`, `builder`, `shepherd`, `verifier`, `coordinator`) via `decknix session send`.

It also writes `~/.config/decknix/hub/pipeline.json` atomically so the Emacs `*Agent Sidebar*` `Pipeline` section stays current with zero subprocess calls on the paint path.

## Operating Modes & Safety

Configured via `~/.config/decknix/router.json` (and `decknix.services.router` in Darwin config):

| Mode | Behaviour |
|---|---|
| `shadow` (default) | Evaluates all rules, writes `pipeline.json` and `daily-summary.jsonl`, and routes digests to the configured coordinator only (never wakes worker lanes directly). Also enforced automatically outside active working hours (`07:00` to `19:00` local time). |
| `assist` | Routes `shepherd`, `builder`, and `verifier` events to their role lanes while keeping `shipper` merges and production promotions on `coordinator`. |
| `active` | Routes all enabled rules to their target role lanes. Production promotions (`kargo.prd_ready`, `kargo.stage_failed` on `*-prd`) remain permanently restricted to `coordinator`. |

Key noise-reduction guarantees:
- **Fire-once per token:** identical `(rule_id, subject, token)` transitions fire once and never repeat while state is unchanged.
- **Per-`(repo, stage)` collapsing:** Kargo stage failures and manual `*-prd` readiness collapse all affected PRs into one alert per `(repo, stage)`.
- **Already-promoted detection:** manual stages already in `promoting[]` or `verifying[]` do not trigger `kargo.prd_ready`; `pipeline.json` marks them `shipping` / `kargo.pr_open` (`pr-open`).
- **Post-merge build failures:** `decknix-hub` checks GitHub Actions `push` runs when a merged PR has not reached its first stage; failing builds classify immediately as `blocked` (`kargo.build_failed`), and merges waiting `>= 45m` with no freight flag `no freight built after <age>`.
- **Bot-settled gate:** `pr.approval_dismissed` waits until CI passes, bots are not pending, and bot unresolved threads are `0`.
- **Org scope & multi-coordinator routing:** `allowed_orgs`, `excluded_repos`, `default_coordinator`, and `repo_coordinators` keep routing scoped to owned repos and unambiguous across multiple live coordinators.

## Commands

```bash
# Inspect router config, mode, active hours, and tracked transition count
decknix router status

# Run one poll cycle (preview without sending or saving state)
decknix router tick --dry-run

# Print event summary by rule and target role
decknix router summary

# Acknowledge or snooze a PR or Kargo stage alert (persisted in state.json)
decknix router ack owner/repo#42 --rule pr.approved_with_comments --sha abc1234 --reason "non-blocking nit replied"
decknix router ack owner/repo#89 --stage au-prd --reason "rendered chart identical"
decknix router ack owner/repo#99 --until 24h --reason "holding for release window"

# List or clear active acknowledgements
decknix router acks
decknix router acks --clear owner/repo#42
decknix router acks --clear all

# Run continuously (managed by launchd agent org.nixos.decknix-router)
decknix router daemon --interval 120
```

## Darwin Service (`decknix.services.router`)

```nix
decknix.services.router = {
  enable = true;
  intervalSecs = 120;
};
```

Logs write to `/tmp/decknix-router.log`; state and daily summaries live under `~/.local/state/decknix/router/`.

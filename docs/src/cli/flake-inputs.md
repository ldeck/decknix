# Flake Inputs: Status & Policy-Driven Auto-Updating (`decknix inputs`)

`decknix inputs` tracks every pinned input across your system flake (`~/.config/decknix`) and local override repositories, compares pinned dates/revisions against upstream, and updates selected inputs automatically according to declarative per-input policies.

## Checking Status of All Flake Inputs

Run:

```bash
decknix inputs status
```

This inspects every configured flake's `flake.lock` concurrently and prints, per flake:
- **INPUT**: the flake input name.
- **POLICY**: `live`, `scheduled`, `notify`, or `pinned`.
- **PINNED**: locked commit date (`YYYY-MM-DD`) and short revision (or release tag for binary URLs).
- **UPSTREAM**: latest upstream commit date and short revision (or latest GitHub release tag).
- **STATUS**: `✓ current`, `+N commits, Nd behind`, `[pinned]`, or `offline`.

Useful flags:
- `decknix inputs status --flake <name>`: check one flake only.
- `decknix inputs status --offline`: read local `flake.lock` files without network calls.
- `decknix inputs status --json`: machine-readable output (also written atomically to `~/.config/decknix/hub/flake-inputs.json`).

## Update Policies (`decknix.services.flakeUpdater`)

Configure per-input policies in your Darwin configuration:

```nix
decknix.services.flakeUpdater = {
  enable = true;
  liveIntervalSecs = 1800;     # 30m polling for `live` inputs
  scheduledHour = 6;           # 06:15 daily for `scheduled` inputs
  scheduledMinute = 15;
  flakes.my-org = {
    path = "~/Code/my-org/my-org-config";
    inputs = {
      team-ai-plugins = {
        policy = "live";
        liveSyncCmd = "./scripts/sync-plugins.sh";
      };
      internal-cli.policy = "scheduled";
      upstream-server.policy = "notify";
      frozen-fork.policy = "pinned";
    };
  };
};
```

| Policy | Behaviour | Typical Inputs |
|---|---|---|
| `live` | `org.nixos.decknix-flake-live` polls every `liveIntervalSecs`, runs `nix flake update <input>`, verifies the flake evaluates cleanly (rolling back `flake.lock` on failure), runs `liveSyncCmd` to provision updated editable files in-place immediately, and warms `switch-warm.json`. | AI rules, skills, commands, and marketplace plugins |
| `scheduled` | `org.nixos.decknix-flake-scheduled` updates on the daily calendar schedule (`06:15`), verifies, and pre-warms `switch-warm.json` so your next `decknix switch` is fast. | Internal CLIs, linters, `nixpkgs-unstable` |
| `notify` | Never modifies `flake.lock`; hourly `org.nixos.decknix-flake-status` records drift in `~/.config/decknix/hub/flake-inputs.json`. | `nixpkgs`, `nix-darwin`, `home-manager` |
| `pinned` | Frozen by design; still checked and shown in `decknix inputs status` so drift stays visible. | Forked branches, pinned binary release URLs |

## Manual & Safe Rollback Updates

```bash
# Dry-run what a policy pass would update
decknix inputs update --policy live --dry-run

# Update one specific input safely (rolls back flake.lock if eval fails)
decknix inputs update my-input

# Update all `live` inputs, apply in-place sync hooks, and pre-warm switch cache
decknix inputs update --policy live --apply-live --warm
```

Every update backs up `flake.lock` before running `nix flake update` and verifies the flake evaluates cleanly (`nix flake metadata --no-write-lock-file`, or a custom `verifyCmd`). If verification fails, `flake.lock` is restored byte-for-byte.

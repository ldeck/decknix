# Installation

This guide walks you through setting up decknix on a fresh or existing macOS system.

## Prerequisites

- macOS (Apple Silicon or Intel)
- Administrator access (the installer uses `sudo` to back up `/etc` shell files and to activate nix-darwin)
- ~10GB disk space for the Nix store

## Option 1: Tiered Install (Recommended)

Run the idempotent v2 installer (safe to run on a fresh Mac or re-run later to check/upgrade; `bin/bootstrap.sh` delegates directly to `bin/install.sh`):

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ldeck/decknix/main/bin/install.sh)
```

Useful flags:

```bash
# Preview the exact adoption plan without changing anything
bash <(curl -fsSL https://raw.githubusercontent.com/ldeck/decknix/main/bin/install.sh) --dry-run

# Pick a specific tier (0=Nix only, 1=CLI/shell, 2=+AI, 3=+workstation, 4=+deckmacs, 5=+Agent Shell/Conductor)
bash <(curl -fsSL https://raw.githubusercontent.com/ldeck/decknix/main/bin/install.sh) --tier 2 --yes

# Onboard with an organisation overlay flake
bash <(curl -fsSL https://raw.githubusercontent.com/ldeck/decknix/main/bin/install.sh) --org github:my-org/my-org-config

# Cleanly remove a tier or the full decknix system
bash <(curl -fsSL https://raw.githubusercontent.com/ldeck/decknix/main/bin/install.sh) --uninstall --all
```

What `bin/install.sh` does:

1. **Stage 1 (Tier 0: Nix + flakes):** installs upstream Nix via the Determinate installer (skipped if Nix is already present) and ensures experimental `nix-command flakes` are enabled. On Linux or with `--tier 0`, stops cleanly here.
2. **Stage 2 (`decknix install`):** detects any existing install (never clobbering `flake.nix` or `local/`), prompts for your adoption tier and optional org components, displays a transparent **plan screen** (files, backups, LaunchAgents, secrets), writes `~/.config/decknix/adoption.toml` + `flake.nix` (adding `inputs.deckmacs` only at Tier 4+), and activates cleanly.
3. **Verify:** run `decknix doctor` and `decknix login --status` (or `decknix doctor --leftovers` after an uninstall).

### Non-interactive install

Pass `--non-interactive` (or set `CI=true`) to skip every prompt. Defaults come from these environment variables:

| Variable | Default | Meaning |
|----------|---------|---------|
| `DECKNIX_REF` | `main` | decknix git ref to install |
| `DECKNIX_INSTALLER` | `1` | Nix installer choice (1, 2 or 3, as above) |
| `DECKNIX_USER` | `$(whoami)` | macOS username |
| `DECKNIX_HOST` | `$(hostname -s)` | Hostname |
| `DECKNIX_ROLE` | `developer` | Value written to `role` in `settings.nix` |

Set `SKIP_NIX=1`, `SKIP_PREFLIGHT=1`, `SKIP_INIT=1` or `SKIP_ACTIVATE=1` to skip a phase.

## Option 2: Existing Nix Installation

If you already have Nix with flakes enabled:

```bash
# Create and enter your config directory
mkdir -p ~/.config/decknix && cd ~/.config/decknix

# Initialize from template
nix flake init -t github:ldeck/decknix

# Edit your settings
$EDITOR settings.nix
```

Edit `settings.nix` with your machine details:

```nix
{
  username = "your-username";     # macOS username (whoami)
  hostname = "your-hostname";     # Machine name (hostname -s)
  system   = "aarch64-darwin";    # or "x86_64-darwin" for Intel
  role     = "developer";         # "developer", "designer" or "minimal" (currently informational)
}
```

If nix-darwin is not managing `/etc` yet, move the shell files it will replace out of the way first (this is what the bootstrap pre-flight does):

```bash
for f in /etc/nix/nix.conf /etc/zshenv /etc/zshrc /etc/bashrc; do
  [ -f "$f" ] && [ ! -L "$f" ] && sudo mv "$f" "$f.before-decknix"
done
```

Then build and activate. The `decknix` CLI is installed by this first activation, so use nix-darwin directly:

```bash
sudo nix run nix-darwin -- switch --flake .#default --impure
```

From then on, use `decknix switch`.

## For Organisation Members

If your team maintains an org config overlay, check its README for a dedicated bootstrap script that sets up both decknix and the team configuration in one step.

See [Organisation Configs](../configuration/org-configs.md) for how org configs work.

## Next Steps

- [First Configuration](./first-config.md): set up your identity and packages
- [Applying Changes](./applying-changes.md): learn the day-to-day workflow

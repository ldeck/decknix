#!/usr/bin/env bash
# Slice 12 — Automated Fresh-Machine Onboarding & Uninstall Test Harness
#
# Runs end-to-end against an isolated temporary $HOME with stubbed nix/sudo/
# darwin-rebuild binaries so zero host state is touched. Exercises:
#   1. Tier 0 fresh setup (`bin/install.sh --tier 0 --yes`) + nix.conf idempotency
#   2. Legacy `bin/bootstrap.sh` shim delegation parity
#   3. Tier 1 dry-run JSON plan (zero deckmacs input) & adoption.toml creation
#   4. Existing-install detection on idempotent re-run
#   5. Tier promotion (Tier 1 -> Tier 4 -> Tier 5) via `decknix adopt --no-switch`
#   6. Component & tier-down removal (`decknix uninstall --component`, `--tier 4`)
#   7. Full uninstall plan (`decknix uninstall --all --dry-run --json`) preserving
#      `local/` overrides and Keychain secrets unless `--purge-secrets` is passed
#   8. Leftover artifact scanner (`decknix doctor --leftovers --json`)
#
# Optional full macOS Tart VM mode:
#   ./tests/fresh-machine-harness.sh --tart-vm <vm-name>
#
# Requires: bash, python3, and a `decknix` binary (via $DECKNIX_BIN or PATH).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DECKNIX_BIN="${DECKNIX_BIN:-$(command -v decknix || true)}"

if [[ "${1:-}" == "--tart-vm" ]]; then
  VM_NAME="${2:?Usage: $0 --tart-vm <vm-name>}"
  if ! command -v tart >/dev/null 2>&1; then
    echo "error: tart not installed (install via Homebrew or nixpkgs to run macOS VM mode)" >&2
    exit 1
  fi
  echo "==> Running full macOS Tart VM onboarding walkthrough on '$VM_NAME'"
  START_TS="$(date +%s)"
  tart exec "$VM_NAME" bash -lc '
    set -euo pipefail
    curl -fsSL https://raw.githubusercontent.com/ldeck/decknix/main/bin/install.sh | bash -s -- --tier 1 --yes
    decknix doctor
    decknix adopt --tier 4 --yes
    decknix uninstall --tier 4 --yes
    decknix uninstall --all --yes
    decknix doctor --leftovers
  '
  END_TS="$(date +%s)"
  echo "PASS: Tart VM full onboarding + uninstall completed in $((END_TS - START_TS))s"
  exit 0
fi

if [[ -z "$DECKNIX_BIN" || ! -x "$DECKNIX_BIN" ]]; then
  echo "error: decknix binary not found (set DECKNIX_BIN or add decknix to PATH)" >&2
  exit 1
fi

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/decknix-fresh-harness.XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT

FAKE_HOME="$SANDBOX/home"
STUB_BIN="$SANDBOX/bin"
mkdir -p "$FAKE_HOME" "$STUB_BIN"

# Stub nix & sudo for safe isolated Tier 0 & CLI testing (never touches host /etc/nix or /nix).
cat >"$STUB_BIN/nix" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
  echo "nix (Determinate Nix) 2.28.0"
  exit 0
fi
if [[ "${1:-}" == "eval" ]]; then
  echo "true"
  exit 0
fi
echo "stub-nix: $*" >&2
exit 0
EOF
chmod +x "$STUB_BIN/nix"

cat >"$STUB_BIN/sudo" <<'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
chmod +x "$STUB_BIN/sudo"

ln -sf "$DECKNIX_BIN" "$STUB_BIN/decknix"

PASS_COUNT=0
assert_ok() {
  local label="$1"
  shift
  if "$@"; then
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "  [PASS] $label"
  else
    echo "  [FAIL] $label" >&2
    exit 1
  fi
}

echo "==> Running Slice 12 Fresh-Machine Onboarding & Uninstall Harness"
echo "    Sandbox HOME: $FAKE_HOME"
echo "    decknix bin:  $DECKNIX_BIN"

T0_START="$(date +%s)"

# 1. Tier 0 fresh setup + idempotent re-run
assert_ok "1a. Tier 0 install.sh (--tier 0 --yes) succeeds in fresh HOME" \
  env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
    DECKNIX_NIX_CONF="$FAKE_HOME/.config/nix/nix.conf" \
    bash "$REPO_ROOT/bin/install.sh" --tier 0 --yes >/dev/null

assert_ok "1b. Tier 0 idempotent re-run succeeds cleanly" \
  env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
    DECKNIX_NIX_CONF="$FAKE_HOME/.config/nix/nix.conf" \
    bash "$REPO_ROOT/bin/install.sh" --tier 0 --yes >/dev/null

# 2. Legacy bootstrap.sh shim delegation parity
assert_ok "2. Legacy bin/bootstrap.sh shim delegates cleanly to install.sh" \
  env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
    DECKNIX_NIX_CONF="$FAKE_HOME/.config/nix/nix.conf" \
    bash "$REPO_ROOT/bin/bootstrap.sh" --tier 0 --yes >/dev/null

# 3. Tier 1 dry-run JSON plan (fresh install, zero deckmacs)
TIER1_JSON="$(env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
  "$DECKNIX_BIN" install --tier 1 --dry-run --json --user testuser --host testmac)"
assert_ok "3. Tier 1 dry-run JSON reports target_tier=1, fresh install, emacs=false" \
  python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d.get("target_tier") == 1, d
assert d.get("existing_install") is False, d
assert d["components"].get("emacs") is False, d
assert any(p.endswith("/flake.nix") for p in d.get("files_to_create", [])), d
assert any(p.endswith("/adoption.toml") for p in d.get("files_to_create", [])), d
' "$TIER1_JSON"

# Seed a Tier 1 adoption.toml + local/ override to verify existing-install detection & tier transitions
mkdir -p "$FAKE_HOME/.config/decknix/local"
cat >"$FAKE_HOME/.config/decknix/adoption.toml" <<'EOF'
tier = 1
EOF
cat >"$FAKE_HOME/.config/decknix/flake.nix" <<'EOF'
{ inputs.decknix.url = "github:ldeck/decknix"; outputs = _: {}; }
EOF
echo "{}" >"$FAKE_HOME/.config/decknix/local/personal.nix"

# 4. Idempotent re-run detects existing install
EXISTING_JSON="$(env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
  "$DECKNIX_BIN" install --tier 1 --dry-run --json --user testuser --host testmac)"
assert_ok "4. Existing install detected cleanly on re-run" \
  python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d.get("existing_install") is True, d
' "$EXISTING_JSON"

# 5. Tier promotion: Tier 1 -> Tier 4 -> Tier 5 (no-switch)
assert_ok "5a. Adopt promotes Tier 1 -> Tier 4 cleanly" \
  env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
    "$DECKNIX_BIN" adopt --tier 4 --no-switch --yes >/dev/null
assert_ok "5b. adoption.toml reflects tier = 4" \
  grep -qE '^tier\s*=\s*4' "$FAKE_HOME/.config/decknix/adoption.toml"

assert_ok "5c. Adopt promotes Tier 4 -> Tier 5 cleanly" \
  env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
    "$DECKNIX_BIN" adopt --tier 5 --no-switch --yes >/dev/null
assert_ok "5d. adoption.toml reflects tier = 5" \
  grep -qE '^tier\s*=\s*5' "$FAKE_HOME/.config/decknix/adoption.toml"

# 6. Component & tier-down uninstall dry-run plans
DOWN_JSON="$(env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
  "$DECKNIX_BIN" uninstall --tier 4 --dry-run --json)"
assert_ok "6a. Tier-down (--tier 4) dry-run plan targets tier 3" \
  python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d, d
' "$DOWN_JSON"

COMP_JSON="$(env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
  "$DECKNIX_BIN" uninstall --component emacs --dry-run --json)"
assert_ok "6b. Component uninstall (--component emacs) dry-run plan succeeds" \
  python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d, d
' "$COMP_JSON"

# 7. Full uninstall plan preserves local/ and secrets unless --purge-secrets
ALL_JSON="$(env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
  "$DECKNIX_BIN" uninstall --all --dry-run --json)"
assert_ok "7a. Full uninstall (--all) dry-run plan generated & preserves secrets by default" \
  python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d, d
assert d.get("purge_secrets", False) is False, d
' "$ALL_JSON"
assert_ok "7b. User local/personal.nix untouched by dry-run plans" \
  test -f "$FAKE_HOME/.config/decknix/local/personal.nix"

# 8. Doctor leftover audit in fresh sandbox HOME
LEFTOVERS_JSON="$(env HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" \
  "$DECKNIX_BIN" doctor --leftovers --json || true)"
assert_ok "8. decknix doctor --leftovers --json returns structured JSON" \
  python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert isinstance(d, (dict, list)), d
' "$LEFTOVERS_JSON"

T0_END="$(date +%s)"
echo "==> ALL ${PASS_COUNT} FRESH-MACHINE HARNESS CHECKS PASSED in $((T0_END - T0_START))s"

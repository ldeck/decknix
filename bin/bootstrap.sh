#!/usr/bin/env bash
# bin/bootstrap.sh: compatibility shim delegating to the v2 tiered installer
# (`bin/install.sh`). Preserves legacy curl URLs while routing every install,
# upgrade, dry-run, and --uninstall through `bin/install.sh` + `decknix install`.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
if [ -x "$SCRIPT_DIR/install.sh" ]; then
    exec "$SCRIPT_DIR/install.sh" "$@"
fi

INSTALL_TMP="$(mktemp -t decknix-install.XXXXXX)"
trap 'rm -f "$INSTALL_TMP"' EXIT
curl -fsSL "${DECKNIX_INSTALL_URL:-https://raw.githubusercontent.com/ldeck/decknix/main/bin/install.sh}" -o "$INSTALL_TMP"
chmod +x "$INSTALL_TMP"
exec bash "$INSTALL_TMP" "$@"

#!/usr/bin/env bash
# bin/install.sh — Decknix v2 installer entry point.
#
# Performs Tier 0 (Nix + flakes) using `bin/lib/tier0.sh`, then hands off to
# `decknix install` (or `decknix uninstall` when `--uninstall` is passed) for
# Tier 1+. On Linux (Decision 5) or when `--tier 0` is requested, stops cleanly
# after Tier 0.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
TIER0_LIB="$SCRIPT_DIR/lib/tier0.sh"
TIER0_TMP=""

if [ ! -f "$TIER0_LIB" ]; then
    TIER0_TMP="$(mktemp -t decknix-tier0.XXXXXX)"
    trap 'rm -f "$TIER0_TMP"' EXIT
    TIER0_URL="${DECKNIX_TIER0_URL:-https://raw.githubusercontent.com/ldeck/decknix/main/bin/lib/tier0.sh}"
    curl -fsSL "$TIER0_URL" -o "$TIER0_TMP"
    TIER0_LIB="$TIER0_TMP"
fi
# shellcheck source=lib/tier0.sh
. "$TIER0_LIB"

ASSUME_YES=0
DRY_RUN=0
UNINSTALL=0
TIER=""
FORWARD_ARGS=()

while [ $# -gt 0 ]; do
    case "$1" in
        -y|--yes|--non-interactive)
            ASSUME_YES=1
            FORWARD_ARGS+=("--yes")
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            FORWARD_ARGS+=("--dry-run")
            shift
            ;;
        --uninstall)
            UNINSTALL=1
            shift
            ;;
        --tier)
            TIER="${2:-}"
            FORWARD_ARGS+=("--tier" "$TIER")
            shift 2
            ;;
        --tier=*)
            TIER="${1#--tier=}"
            FORWARD_ARGS+=("$1")
            shift
            ;;
        *)
            FORWARD_ARGS+=("$1")
            shift
            ;;
    esac
done

OS="$(tier0_check_platform)"
tier0_load_nix_profile

if [ "$UNINSTALL" = "1" ]; then
    if command -v decknix >/dev/null 2>&1; then
        exec decknix uninstall "${FORWARD_ARGS[@]}"
    elif tier0_has_nix; then
        exec nix run "${DECKNIX_FLAKE_REF:-github:ldeck/decknix}#decknix" -- uninstall "${FORWARD_ARGS[@]}"
    else
        tier0_warn "Neither decknix nor nix is installed; nothing to uninstall."
        exit 0
    fi
fi

tier0_step "Stage 1: Tier 0 (Nix with flakes)"
tier0_install_nix "$ASSUME_YES" "$DRY_RUN"

if [ "$DRY_RUN" = "0" ] && ! tier0_has_flakes; then
    tier0_ensure_nix_conf
fi

if [ "$TIER" = "0" ] || [ "$OS" = "Linux" ]; then
    if [ "$OS" = "Linux" ] && [ -n "$TIER" ] && [ "$TIER" != "0" ]; then
        tier0_info "Linux supports Tier 0 (Nix + flakes) only; stopping after Tier 0."
    else
        tier0_info "Tier 0 complete."
    fi
    exit 0
fi

tier0_step "Stage 2: Handing off to decknix installer"
if command -v decknix >/dev/null 2>&1; then
    exec decknix install "${FORWARD_ARGS[@]}"
else
    exec nix run "${DECKNIX_FLAKE_REF:-github:ldeck/decknix}#decknix" -- install "${FORWARD_ARGS[@]}"
fi

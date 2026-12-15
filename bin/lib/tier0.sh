#!/usr/bin/env bash
# bin/lib/tier0.sh — Sourceable Tier 0 (Nix + flakes) bootstrap library.
#
# Provides a stable function interface for `bin/install.sh` and downstream
# org overlay wrappers. Safe to source in bash or zsh.

DECKNIX_NIX_CONF_MARKER="# decknix:tier0"
DECKNIX_DETERMINATE_INSTALLER_URL="${DECKNIX_DETERMINATE_INSTALLER_URL:-https://artifacts.nixos.org/experimental-installer}"

tier0_step() { printf '\n==> %s\n' "$1"; }
tier0_info() { printf '  -> %s\n' "$1"; }
tier0_warn() { printf '  !! %s\n' "$1" >&2; }

tier0_check_platform() {
    local os
    os="$(uname -s 2>/dev/null || echo unknown)"
    case "$os" in
        Darwin|Linux)
            printf '%s\n' "$os"
            return 0
            ;;
        *)
            tier0_warn "Unsupported operating system: $os (expected Darwin or Linux)"
            return 1
            ;;
    esac
}

tier0_load_nix_profile() {
    # Upstream nix-daemon.sh references $ZSH_VERSION / $BASH_VERSION unguarded,
    # which aborts under `set -u` in strict installers.
    local restore_nounset=0
    case "$-" in
        *u*)
            restore_nounset=1
            set +u
            ;;
    esac
    if [ -e '/nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh' ]; then
        # shellcheck disable=SC1091
        . '/nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh'
    elif [ -e "$HOME/.nix-profile/etc/profile.d/nix.sh" ]; then
        # shellcheck disable=SC1091
        . "$HOME/.nix-profile/etc/profile.d/nix.sh"
    fi
    if [ "$restore_nounset" = "1" ]; then
        set -u
    fi
}

tier0_has_nix() {
    command -v nix >/dev/null 2>&1
}

tier0_has_flakes() {
    tier0_has_nix && nix eval --expr 'builtins ? getFlake' 2>/dev/null | grep -q 'true'
}

tier0_confirm() {
    local prompt="$1"
    local assume_yes="${2:-0}"
    if [ "$assume_yes" = "1" ]; then
        return 0
    fi
    if [ "${CI:-}" = "true" ] || [ "${CI:-}" = "1" ]; then
        return 1
    fi
    if [ ! -t 0 ] && [ ! -r /dev/tty ]; then
        return 1
    fi
    local reply=""
    printf '%s [y/N]: ' "$prompt" >&2
    read -r reply </dev/tty || return 1
    case "$reply" in
        [yY]|[yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

tier0_ensure_nix_conf() {
    local conf_dir="${XDG_CONFIG_HOME:-$HOME/.config}/nix"
    local conf_file="$conf_dir/nix.conf"
    if [ -f "$conf_file" ] && grep -Fq "$DECKNIX_NIX_CONF_MARKER" "$conf_file"; then
        tier0_info "nix.conf already contains $DECKNIX_NIX_CONF_MARKER"
        return 0
    fi
    if [ -f "$conf_file" ] && grep -Eq 'experimental-features.*flakes' "$conf_file"; then
        tier0_info "nix.conf already enables flakes"
        return 0
    fi
    mkdir -p "$conf_dir"
    {
        printf '\n%s\n' "$DECKNIX_NIX_CONF_MARKER"
        printf 'experimental-features = nix-command flakes\n'
    } >>"$conf_file"
    tier0_info "Enabled nix-command and flakes in $conf_file"
}

tier0_install_nix() {
    local assume_yes="${1:-0}"
    local dry_run="${2:-0}"
    if tier0_has_nix; then
        tier0_info "Nix is already installed ($(command -v nix))"
        return 0
    fi
    if [ "$dry_run" = "1" ]; then
        tier0_info "[dry-run] Would install Nix via $DECKNIX_DETERMINATE_INSTALLER_URL"
        tier0_info "[dry-run] Undo command: /nix/nix-installer uninstall"
        return 0
    fi
    if ! tier0_confirm "Install Nix with flakes via the Nix Community installer?" "$assume_yes"; then
        tier0_warn "Nix installation declined; nothing changed."
        return 1
    fi
    tier0_info "Installing Nix (undo at any time with: /nix/nix-installer uninstall)..."
    curl --proto '=https' --tlsv1.2 -sSf -L "$DECKNIX_DETERMINATE_INSTALLER_URL" | \
        sh -s -- install --no-confirm --extra-conf "trusted-users = $(whoami)"
    tier0_load_nix_profile
}

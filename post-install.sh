#!/bin/bash
set -uo pipefail

DOTFILES_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; NC='\033[0m'
info() { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
error() { echo -e "${RED}[x]${NC} $*"; }

# Track failed steps instead of aborting the whole script on the first error
FAILURES=()
run() {
    local desc="$1"; shift
    if "$@"; then
        return 0
    fi
    error "Failed: $desc"
    FAILURES+=("$desc")
    return 1
}

# Keep sudo alive for the duration of the script
if ! sudo -v; then
    error "sudo authentication failed"
    exit 1
fi
while true; do sudo -n true; sleep 60; kill -0 "$$" 2>/dev/null || exit; done &

info "Installing scripts to ~/.local/bin..."
mkdir -p "$HOME/.local/bin"
if [[ -f "$DOTFILES_DIR/_setup/bin/changelogs" ]]; then
    if run "copy changelogs script" cp "$DOTFILES_DIR/_setup/bin/changelogs" "$HOME/.local/bin/changelogs"; then
        run "make changelogs executable" chmod +x "$HOME/.local/bin/changelogs"
    fi
else
    warn "_setup/bin/changelogs not found, skipping"
fi

info "Moving wallpaper to Pictures..."
WALLPAPER="$HOME/Pictures/default.jpg"

# Generate theme from wallpaper
info "Generating theme from wallpaper..."
if [[ -f "$WALLPAPER" ]]; then
    run "generate theme from wallpaper" matugen image "$WALLPAPER" -t scheme-vibrant --source-color-index 0
else
    warn "wallpaper not found at $WALLPAPER, skipping theme generation"
fi

# Tailscale login and configuration
if command -v tailscale &>/dev/null; then
    info "Logging in to Tailscale..."
    run "tailscale login" sudo tailscale login

    info "Configuring Tailscale..."
    run "set tailscale operator" sudo tailscale set --operator="$USER"
    run "configure tailscale systray" tailscale configure systray --enable-startup=freedesktop
fi

# Cloudflare WARP setup
if command -v warp-cli &>/dev/null; then
    info "Setting up Cloudflare WARP..."
    run "symlink resolv.conf" sudo ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
    run "enable warp-svc" sudo systemctl enable --now warp-svc
    run "register WARP" warp-cli registration new
    run "disable warp-taskbar" systemctl --user disable --now warp-taskbar
fi

# Disable copy-on-write for Steam library (avoids btrfs fragmentation)
STEAMAPPS="$HOME/.local/share/Steam/steamapps"

if [[ "$(findmnt -no FSTYPE -T "$HOME" 2>/dev/null)" != "btrfs" ]]; then
    info "Not btrfs, skipping CoW setup"
elif [[ -d "$STEAMAPPS/common" ]] && [[ -n "$(ls -A "$STEAMAPPS/common" 2>/dev/null)" ]]; then
    warn "steamapps already populated — +C won't apply retroactively, needs manual migration"
else
    info "Disabling CoW for Steam library..."
    mkdir -p "$STEAMAPPS"
    run "disable CoW on steamapps" chattr +C "$STEAMAPPS"

    # keep proton prefixes and saves CoW so they retain checksums
    mkdir -p "$STEAMAPPS/compatdata"
    run "keep CoW on compatdata" chattr -C "$STEAMAPPS/compatdata"
fi

# AppManager
info "Installing AppManager..."
mkdir -p "$HOME/Applications"

case "$(uname -m)" in
    x86_64|amd64) appmanager_arch="x86_64" ;;
    aarch64|arm64) appmanager_arch="aarch64" ;;
    *)
        warn "Unsupported architecture for AppManager, skipping"
        appmanager_arch=""
        ;;
esac

if [[ -n "$appmanager_arch" ]]; then
    appmanager_url=$(curl -fsSL --retry 3 --connect-timeout 15 \
        https://api.github.com/repos/kem-a/AppManager/releases/latest \
        | grep browser_download_url \
        | grep "${appmanager_arch}\.AppImage\"" \
        | head -1 \
        | sed 's/.*"\(https[^"]*\)".*/\1/' || true)

    if [[ -z "$appmanager_url" ]]; then
        appmanager_tag=$(curl -fsSL -o /dev/null -w '%{url_effective}' --retry 3 --connect-timeout 15 \
            https://github.com/kem-a/AppManager/releases/latest | sed 's|.*/||' || true)
        if [[ -n "$appmanager_tag" ]]; then
            appmanager_version="${appmanager_tag#v}"
            appmanager_url="https://github.com/kem-a/AppManager/releases/download/$appmanager_tag/AppManager-${appmanager_version}-anylinux-${appmanager_arch}.AppImage"
        fi
    fi

    if [[ -z "$appmanager_url" ]]; then
        error "Could not determine AppManager download URL"
        FAILURES+=("resolve AppManager download URL")
    elif appmanager_tmpdir="$(mktemp -d)"; then
        appmanager_stage="$appmanager_tmpdir/AppManager.AppImage"
        if run "download AppManager" curl -fL --retry 3 --connect-timeout 15 --progress-bar \
                "$appmanager_url" -o "$appmanager_stage"; then
            run "make AppManager executable" chmod +x "$appmanager_stage"
            # Use AppManager's own CLI installer
            if run "install AppManager" "$appmanager_stage" install "$appmanager_stage"; then
                info "  AppManager registered"
            else
                warn "AppManager CLI install failed; dropping AppImage into ~/Applications - complete the drag-to-install on first launch"
                run "stage AppManager fallback" cp "$appmanager_stage" "$HOME/Applications/AppManager.AppImage"
                run "make AppManager executable" chmod +x "$HOME/Applications/AppManager.AppImage"
            fi
        fi
        rm -rf "$appmanager_tmpdir"
    else
        error "Could not create temporary directory for AppManager"
        FAILURES+=("create temp dir for AppManager")
    fi
fi

# Restore AppManager preferences (stored in dconf, not a config file)
if command -v dconf &>/dev/null && [[ -f "$DOTFILES_DIR/_setup/appmanager.conf" ]]; then
    info "Restoring AppManager settings..."
    run "restore AppManager settings" dconf load /com/github/AppManager/ < "$DOTFILES_DIR/_setup/appmanager.conf"
else
    warn "dconf or _setup/appmanager.conf not found, skipping AppManager settings"
fi

# Cleanup dotfiles directory
info "Cleaning up dotfiles directory..."
if [[ -n "$DOTFILES_DIR" && -d "$DOTFILES_DIR" ]]; then
    run "remove dotfiles directory" rm -rf "$DOTFILES_DIR"
else
    warn "DOTFILES_DIR not set or missing, skipping cleanup"
fi

# Remove the one-shot autostart so it does not run again
info "Removing one-time post-install autostart..."
rm -f "$HOME/.config/autostart/post-install.desktop" "$HOME/.local/bin/post-install-once"

# Summary
echo
if ((${#FAILURES[@]} > 0)); then
    warn "${BOLD}Completed with ${#FAILURES[@]} failed step(s):${NC}"
    for f in "${FAILURES[@]}"; do
        echo -e "  ${RED}-${NC} $f"
    done
    echo
fi
echo -e "${BOLD}Done.${NC} Closing in 5 seconds..."
sleep 5

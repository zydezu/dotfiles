#!/bin/bash
set -uo pipefail

# Logging
LOG_FILE="${DOTFILES_INSTALL_LOG:-$HOME/install-$(date '+%Y%m%d-%H%M%S').log}"
mkdir -p -- "$(dirname -- "$LOG_FILE")"
exec > >(tee >(sed -u 's/\x1B\[[0-9;]*m//g' > "$LOG_FILE")) 2>&1

timestamp() { date '+%Y-%m-%d %H:%M:%S'; }
log() { printf '[%s] %s\n' "$(timestamp)" "$*" >&2; }
log "=== dotfiles install started ==="
log "Log file: $LOG_FILE"

if [[ "$EUID" -eq 0 ]]; then
    echo "Do not run this script as root. Run it as your normal user; sudo is called internally."
    exit 1
fi

DOTFILES_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
if [[ -z "$DOTFILES_DIR" ]]; then
    echo "Could not resolve dotfiles directory" >&2
    exit 1
fi
CONFIG_DIR="$HOME/.config"

# Let Make-based AUR/git builds use all cores (Cargo/ninja already default to it)
export MAKEFLAGS="-j$(nproc)"
export CARGO_BUILD_JOBS="$(nproc)"

# Build AUR packages concurrently in /tmp (tmpfs on most systems).
AUR_BUILD_DIR="${AUR_BUILD_DIR:-/tmp/yay}"
AUR_JOBS="${AUR_JOBS:-4}"

# Large assets are published on the GitHub release
ASSETS_URL="https://github.com/zydezu/dotfiles/releases/download/Assets"
FONTS_URL="$ASSETS_URL/fonts.7z"
FONTS_SHA256="71cad5cdd0be523ccfc6babce8f61d7f35537d5d6f6d233954e568bb126d7b30"
ICONS_URL="$ASSETS_URL/Neuwaita.7z"
ICONS_SHA256="e14c33fbaacb0ba7a5818474d40140bc734a89a691dacdcc67645d20e53ff7a3"

# Patched gpu-screen-recorder (with hvc1 tags so videos work on Apple devices)
GSR_SOURCE_REPO="${GSR_SOURCE_REPO:-https://github.com/zydezu/gpu-screen-recorder-hvc1-tag-patch}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; NC='\033[0m'
info() { echo -e "$(timestamp) ${GREEN}[+]${NC} $*"; }
warn() { echo -e "$(timestamp) ${YELLOW}[!]${NC} $*"; }
error() { echo -e "$(timestamp) ${RED}[x]${NC} $*"; }

# Track failed steps instead of aborting the whole script on the first error
FAILURES=()
run() {
    local desc="$1"; shift
    log "RUN: $desc -- $*"
    if "$@"; then
        return 0
    fi
    error "Failed: $desc"
    FAILURES+=("$desc")
    return 1
}

# Deleting the last entry in a JSONC list/key block leaves a trailing comma on
# the new last item. Strip those so waybar still parses the config.
normalize_json_trailing_commas() {
    python3 - "$1" <<'PY'
import re
import sys

path = sys.argv[1]
with open(path) as f:
    text = f.read()
cleaned = re.sub(r',(\s*(?://[^\n]*\n)?\s*[\]}])', r'\1', text)
if cleaned != text:
    with open(path, 'w') as f:
        f.write(cleaned)
PY
}

# True when a discrete GPU is present (the VRAM module is powered by nvidia-smi)
has_dedicated_gpu() {
    if command -v nvidia-smi &>/dev/null && [[ -n "$(nvidia-smi -L 2>/dev/null)" ]]; then
        return 0
    fi
    [[ -d /proc/driver/nvidia/gpus ]] && return 0

    # Without a usable nvidia-smi, fall back to lspci: more than one display
    # controller means at least one of them is discrete.
    if command -v lspci &>/dev/null; then
        local displays
        displays=$(lspci 2>/dev/null | grep -cE 'VGA compatible controller|3D controller' || true)
        ((displays > 1)) && return 0
    fi
    return 1
}

# True when the only graphics adapter is an old Intel iGPU (Sandy Bridge or
# older) with no hardware Vulkan support - it needs the software rasterizer.
has_old_igpu_without_vulkan() {
    local adapters
    has_dedicated_gpu && return 1
    command -v lspci &>/dev/null || return 1
    adapters=$(lspci -nn 2>/dev/null | grep -Ei 'VGA compatible controller|Display controller' || true)
    grep -qiE '\[8086:(0042|0046|0047|0102|0106|010a|0112|0116|0122|0126|27a2|27ae|29c2|29d2|2a02|2a03)\]' <<< "$adapters"
}

# True when the GPU can hardware-encode H265/HEVC - check every card
gpu_supports_h265() {
    local encoder device profiles nvinfo matches

    # check with a tiny encode
    if command -v ffmpeg &>/dev/null; then
        for encoder in hevc_nvenc hevc_qsv hevc_amf; do
            if ffmpeg -hide_banner -loglevel error \
                -f lavfi -i 'testsrc2=size=640x360:rate=1' \
                -frames:v 1 -c:v "$encoder" -f null - &>/dev/null; then
                return 0
            fi
        done
        for device in /dev/dri/renderD*; do
            [[ -e "$device" ]] || continue
            if ffmpeg -hide_banner -loglevel error \
                -vaapi_device "$device" \
                -f lavfi -i 'testsrc2=size=640x360:rate=1' \
                -vf 'format=nv12,hwupload' \
                -frames:v 1 -c:v hevc_vaapi -f null - &>/dev/null; then
                return 0
            fi
        done
        # No probe worked - keep checking the capability queries below
    fi

    # Check VAAPI entrypoints on every render node
    if command -v vainfo &>/dev/null; then
        for device in /dev/dri/renderD*; do
            [[ -e "$device" ]] || continue
            profiles=$(vainfo --display drm --device "$device" 2>/dev/null) || continue
            matches=$(printf '%s\n' "$profiles" \
                | grep -A1 -E 'VAProfileHEVCMain(10)?[[:space:]]*:' \
                | grep -E 'VAEntrypointEncSlice(LP)?' || true)
            [[ -n "$matches" ]] && return 0
        done
        profiles=$(vainfo 2>/dev/null) || true
        matches=$(printf '%s\n' "$profiles" \
            | grep -A1 -E 'VAProfileHEVCMain(10)?[[:space:]]*:' \
            | grep -E 'VAEntrypointEncSlice(LP)?' || true)
        [[ -n "$matches" ]] && return 0
    fi

    # NVIDIA fallback
    if command -v nvidia-smi &>/dev/null; then
        nvinfo=$(nvidia-smi -q 2>/dev/null) || true
        matches=$(printf '%s\n' "$nvinfo" \
            | grep -iE 'Product Architecture[[:space:]]*:[[:space:]]*(Maxwell|Pascal|Volta|Turing|Ampere|Ada|Hopper|Blackwell|Rubin)' || true)
        [[ -n "$matches" ]] && return 0
    fi

    # Fallall back to h264 when everything fails
    return 1
}

# True when ddcutil can see a DDC/CI capable display
has_ddc_display() {
    command -v ddcutil &>/dev/null || return 1
    ddcutil detect 2>/dev/null | grep -q '^Display [0-9]'
}

# Height of the primary connected display in pixels (falls back to 1440)
primary_display_height() {
    local height="" mode_file mode

    # detect_monitors already picked the primary output and its native height
    if [[ "$PRIMARY_HEIGHT" =~ ^[0-9]+$ ]] && ((PRIMARY_HEIGHT > 0)); then
        printf '%s\n' "$PRIMARY_HEIGHT"
        return 0
    fi

    # sysfs lists each connected output's preferred mode first - no session needed
    for mode_file in /sys/class/drm/card*-DP-1/modes /sys/class/drm/card*-eDP-1/modes /sys/class/drm/card*-*/modes; do
        [[ -f "$mode_file" ]] || continue
        [[ "$(cat "${mode_file%/modes}/status" 2>/dev/null)" == "connected" ]] || continue
        IFS=x read -r _ mode < "$mode_file"
        if [[ "$mode" =~ ^[0-9]+$ ]]; then
            height="$mode"
            break
        fi
    done

    # If sysfs had nothing, ask a running compositor (if there is one)
    if [[ -z "$height" ]] && command -v mmsg &>/dev/null; then
        height=$(mmsg get all-monitors 2>/dev/null | python3 -c '
import json, sys
try:
    for mon in json.load(sys.stdin).get("monitors", []):
        if mon.get("active", True):
            h = mon.get("height") or mon.get("size", {}).get("height")
            if isinstance(h, int) and h > 0:
                print(h)
                break
except Exception:
    pass
' 2>/dev/null || true)
    fi

    if [[ -z "$height" ]] && command -v hyprctl &>/dev/null; then
        height=$(hyprctl monitors -j 2>/dev/null | python3 -c '
import json, sys
try:
    for mon in json.load(sys.stdin):
        if not mon.get("disabled", False):
            print(mon["height"])
            break
except Exception:
    pass
' 2>/dev/null || true)
    fi

    [[ "$height" =~ ^[0-9]+$ ]] && ((height > 0)) || height=1440
    printf '%s\n' "$height"
}

# Detect connected outputs with `edid-decode`. The primary display is set to the one
# with the highest resolution/refresh rate. Results are exposed as globals.
PRIMARY_MONITOR=""
PRIMARY_WIDTH=0
PRIMARY_HEIGHT=0
PRIMARY_REFRESH=0
SECONDARY_MONITORS=()

detect_monitors() {
    local d name w h hz max_hz entry n sw sh shz
    local best_name="" best_w=0 best_h=0 best_hz=0
    local -a entries=()

    PRIMARY_MONITOR=""; PRIMARY_WIDTH=0; PRIMARY_HEIGHT=0; PRIMARY_REFRESH=0
    SECONDARY_MONITORS=()

    for d in /sys/class/drm/card*-*/; do
        [[ -f "$d/status" ]] || continue
        [[ "$(cat "$d/status" 2>/dev/null)" == "connected" ]] || continue
        [[ -f "$d/modes" ]] || continue
        name="${d%/}"; name="${name##*/}"; name="${name#card*-}"
        [[ "$name" == *-* ]] || continue

        # The first mode in sysfs is the preferred/native one.
        IFS=x read -r w h < "$d/modes" || continue
        [[ "$w" =~ ^[0-9]+$ && "$h" =~ ^[0-9]+$ ]] || continue

        # sysfs has no refresh rates - EDID range limits give the maximum.
        hz=60
        if command -v edid-decode &>/dev/null && [[ -f "$d/edid" ]]; then
            max_hz=$(edid-decode "$d/edid" 2>/dev/null \
                | grep -oE '[0-9]+-[0-9]+ Hz V' \
                | sed -E 's/^[0-9]+-([0-9]+) Hz V$/\1/' \
                | sort -n | tail -1)
            [[ "$max_hz" =~ ^[0-9]+$ ]] && ((max_hz >= 30)) && hz="$max_hz"
        fi

        entries+=("$name:$w:$h:$hz")
        if (( w * h > best_w * best_h )) || \
           (( w * h == best_w * best_h && hz > best_hz )); then
            best_name="$name"; best_w="$w"; best_h="$h"; best_hz="$hz"
        fi
    done

    ((${#entries[@]} > 0)) || return 1

    # Allow an explicit override with PRIMARY_MONITOR_OVERRIDE
    if [[ -n "${PRIMARY_MONITOR_OVERRIDE:-}" ]]; then
        for entry in "${entries[@]}"; do
            IFS=: read -r n w h hz <<< "$entry"
            if [[ "$n" == "$PRIMARY_MONITOR_OVERRIDE" ]]; then
                best_name="$n"; best_w="$w"; best_h="$h"; best_hz="$hz"
                break
            fi
        done
    fi

    PRIMARY_MONITOR="$best_name"
    PRIMARY_WIDTH="$best_w"
    PRIMARY_HEIGHT="$best_h"
    PRIMARY_REFRESH="$best_hz"

    for entry in "${entries[@]}"; do
        IFS=: read -r n sw sh shz <<< "$entry"
        [[ "$n" == "$PRIMARY_MONITOR" ]] || SECONDARY_MONITORS+=("$entry")
    done
    return 0
}

# Build monitor.toml for the detected displays - secondaries go to the left,
# starting at x=0, all coordinates stay >= 0
generate_monitor_toml() {
    local entry n w h hz x_offset=0 y_offset primary_x=0

    for entry in "${SECONDARY_MONITORS[@]}"; do
        IFS=: read -r n w h hz <<< "$entry"
        primary_x=$((primary_x + w))
    done

    printf '[[rule.monitor_rule]]\n'
    printf 'name = "^%s$"\n' "$PRIMARY_MONITOR"
    printf 'width = %s\nheight = %s\nrefresh = %s\n' "$PRIMARY_WIDTH" "$PRIMARY_HEIGHT" "$PRIMARY_REFRESH"
    printf 'x = %s\ny = 0\nvrr = 0\nprimary = 1\n' "$primary_x"

    for entry in "${SECONDARY_MONITORS[@]}"; do
        IFS=: read -r n w h hz <<< "$entry"
        # Vertically centre shorter displays
        y_offset=$(((PRIMARY_HEIGHT - h) / 2))
        ((y_offset < 0)) && y_offset=0
        printf '\n[[rule.monitor_rule]]\n'
        printf 'name = "^%s$"\n' "$n"
        printf 'width = %s\nheight = %s\nrefresh = %s\n' "$w" "$h" "$hz"
        printf 'x = %s\ny = %s\nvrr = 0\n' "$x_offset" "$y_offset"
        x_offset=$((x_offset + w))
    done
}

# Keep sudo alive for the duration of the script
if ! sudo -v; then
    error "sudo authentication failed"
    exit 1
fi
while true; do sudo -n true; sleep 60; kill -0 "$$" 2>/dev/null || exit; done &

# Install yay
if ! command -v yay &>/dev/null; then
    info "Installing yay..."
    run "install yay" sudo pacman -S --needed --noconfirm git go base-devel yay
fi

WALLPAPER="$DOTFILES_DIR/waypaper/default.jpg"

# Install packages
info "Installing packages..."
packages=(
    # Display manager & window manager
    layer-shell-qt mangowm sddm

    # Desktop portals & session integration
    dex xdg-desktop-portal xdg-desktop-portal-gtk xdg-desktop-portal-wlr xdg-terminal-exec

    # Authentication, locking & idle
    cachyos/wayland-pipewire-idle-inhibit gnome-keyring seahorse gnome-disk-utility hypridle hyprlock xfce-polkit

    # Bar, wallpapers, themes & fonts
    adw-gtk-theme adwaita-fonts matugen noto-fonts swaybg ttf-jetbrains-mono-nerd waybar waypaper

    # Notifications
    dunst mako

    # Application launcher
    rofi rofi-power-menu

    # Screenshots, screen recording & input
    grim slurp swappy wayfreeze wtype

    # Clipboard
    clipse wl-clip-persist wl-clipboard

    # Audio, video & display
    brightnessctl ddcutil pipewire wiremix wireplumber

    # Network, mounts & filesystems
    cifs-utils davfs2 fuse2 fuse3 networkmanager nfs-utils samba sshfs
    btrfs-progs dosfstools e2fsprogs exfatprogs f2fs-tools jfsutils ntfsprogs squashfs-tools xfsprogs
    gvfs-afc gvfs-dnssd gvfs-gphoto2 gvfs-mtp gvfs-nfs gvfs-smb gvfs-wsdd

    # Terminals, shell & CLI tools
    alacritty bat eza fastfetch fd fish github-cli pciutils starship uv zed

    # File manager & utilities
    actions-for-nautilus-git baobab file-roller gnome-font-viewer nautilus p7zip unrar unzip warehouse mousepad

    # Media & images
    exiftool imagemagick kimageformats libavif libheif mpv qimgv qtraw
    qt-heif-image-plugin qt5-avif-image-plugin qt5-jpegxl-image-plugin qt6-avif-image-plugin qt6-jpegxl-image-plugin

    # Bluetooth
    bluetui wlctl-bin cachyos/bpftune-git

    # Qt configuration & libraries
    qt5ct qt6ct
    qt5-declarative qt5-graphicaleffects qt5-quickcontrols qt5-quickcontrols2 qt5-wayland qt6-declarative qt6-svg

    # Browser
    helium-browser-bin

    # System maintenance
    cachy-update desktop-file-utils
)

if has_dedicated_gpu; then
    info "Dedicated GPU detected - installing lact"
    packages+=(lact)
elif has_old_igpu_without_vulkan; then
    info "Old iGPU without Vulkan detected - installing vulkan-swrast"
    packages+=(vulkan-swrast)
fi

# Dependencies for the patched gpu-screen-recorder source build.
gsr_build_packages=(
    meson ninja ffmpeg
    libx11 libxcomposite libxrandr libxfixes libxdamage
    libva libpulse libdrm wayland dbus libcap libpipewire
    vulkan-headers linux-api-headers
)
packages+=( "${gsr_build_packages[@]}" )

# Ask about optional components up front so they can be installed in the same
# yay transaction instead of running yay again later.
read -rp "Install Steam, proton-cachyos-slr and gamescope? [y/N] " _steam
read -rp "Install Discord? [y/N] " _discord
read -rp "Install Cloudflare Warp? [y/N] " _warp
read -rp "Enable low end mode (disable shadows and animations in mangowm)? [y/N] " _lowend
read -rp "Install yt-dlp and gallery-dl? [y/N] " _ytdlp
read -rp "Install Tailscale? [y/N] " _ts

if [[ "$_steam" =~ ^[Yy]$ ]]; then
    packages+=(steam proton-cachyos-slr gamescope)
fi
if [[ "$_discord" =~ ^[Yy]$ ]]; then
    packages+=(discord)
fi
if [[ "$_warp" =~ ^[Yy]$ ]]; then
    packages+=(aur/warp-cli)
fi
if [[ "$_ytdlp" =~ ^[Yy]$ ]]; then
    packages+=(yt-dlp yt-dlp-ejs deno gallery-dl)
fi
if [[ "$_ts" =~ ^[Yy]$ ]]; then
    packages+=(tailscale)
fi

log "RUN: install packages (parallel AUR) -- python3 $DOTFILES_DIR/_setup/aur-install.py --build-dir $AUR_BUILD_DIR --jobs $AUR_JOBS -- ${packages[*]}"
if ! python3 "$DOTFILES_DIR/_setup/aur-install.py" \
    --build-dir "$AUR_BUILD_DIR" \
    --jobs "$AUR_JOBS" \
    -- "${packages[@]}"; then
    warn "Parallel AUR install failed, falling back to sequential yay..."
    run "install packages (yay fallback)" yay -S --needed --noconfirm "${packages[@]}"
fi

# Start large asset downloads now so they overlap with the builds/config below.
ICONS_ARCHIVE=""
FONTS_ARCHIVE=""
ICONS_PID=""
FONTS_PID=""
ASSETS_CLEANUP=()
cleanup_assets() {
    local f
    [[ -n "$ICONS_PID" ]] && kill "$ICONS_PID" 2>/dev/null || true
    [[ -n "$FONTS_PID" ]] && kill "$FONTS_PID" 2>/dev/null || true
    for f in "${ASSETS_CLEANUP[@]}"; do
        rm -f -- "$f"
    done
}
trap cleanup_assets EXIT
if command -v curl &>/dev/null; then
    ICONS_ARCHIVE="$(mktemp /tmp/Neuwaita.7z.XXXXXX)"
    FONTS_ARCHIVE="$(mktemp /tmp/fonts.7z.XXXXXX)"
    ASSETS_CLEANUP+=("$ICONS_ARCHIVE" "$FONTS_ARCHIVE")
    info "Downloading fonts and icon theme in the background..."
    curl -fsSL --retry 3 --connect-timeout 15 "$ICONS_URL" -o "$ICONS_ARCHIVE" &
    ICONS_PID=$!
    curl -fsSL --retry 3 --connect-timeout 15 "$FONTS_URL" -o "$FONTS_ARCHIVE" &
    FONTS_PID=$!
else
    warn "curl not found, skipping font/icon downloads"
fi

# Build from git source, then discard it.
gsr_src="$(mktemp -d)"
if run "clone gpu-screen-recorder" git clone --depth 1 "$GSR_SOURCE_REPO" "$gsr_src"; then
    info "Building patched gpu-screen-recorder (hvc1 tag)..."
    if run "build gpu-screen-recorder" sudo "$gsr_src/install.sh"; then
        gsr_remove=()
        for pkg in "${gsr_build_packages[@]}"; do
            required="$(pacman -Qi "$pkg" 2>/dev/null | sed -n 's/^Required By[[:space:]]*:[[:space:]]*//p')"
            if [[ -z "$required" || "$required" == "None" ]]; then
                gsr_remove+=("$pkg")
            fi
        done
        if ((${#gsr_remove[@]} > 0)); then
            run "remove gsr build packages" sudo pacman -R --noconfirm "${gsr_remove[@]}"
        fi
    fi
else
    FAILURES+=("clone gpu-screen-recorder")
fi
run "clean up gpu-screen-recorder source" sudo rm -rf "$gsr_src"

# Detect displays with edid-decode
info "Detecting connected monitors..."
if detect_monitors; then
    info "  primary: ${PRIMARY_MONITOR} ${PRIMARY_WIDTH}x${PRIMARY_HEIGHT}@${PRIMARY_REFRESH}Hz"
    for entry in "${SECONDARY_MONITORS[@]}"; do
        info "  secondary: ${entry//:/ }"
    done
else
    warn "  no connected outputs found - falling back to stripping monitor config"
fi

# Remove smelly because I don't like it
remove_pkgs=()
for pkg in shelly firefox gedit micro cachyos-micro-settings cachyos-wallpapers ttf-meslo-nerd papirus-icon-theme pavucontrol; do
    if pacman -Qq "$pkg" &>/dev/null; then
        remove_pkgs+=("$pkg")
    fi
done
if ((${#remove_pkgs[@]} > 0)); then
    run "remove shelly/firefox" sudo pacman -Rns --noconfirm "${remove_pkgs[@]}"
fi

# Set fish as default shell
info "Setting fish as default shell..."
if command -v fish &>/dev/null; then
    run "set fish as default shell" chsh -s "$(command -v fish)"
else
    warn "fish not found, skipping default shell change"
fi

run "activating cachy-update" cachy-update --tray --enable

# Copy dotfiles
info "Copying dotfiles to $CONFIG_DIR..."
mkdir -p "$CONFIG_DIR"

# The webview theme is machine-specific: remove any stale local source copies
# so the copy loop below cannot install them again.
for file in "$DOTFILES_DIR/matugen/generic-webview.css" \
            "$DOTFILES_DIR/matugen/templates/webview-generic.css"; do
    if [[ -f "$file" ]]; then
        run "remove ${file#"$DOTFILES_DIR/"} from dotfiles" rm -f "$file"
    fi
done

dirs=(
    actions-for-nautilus alacritty bluetui clipse environment.d fastfetch fish
    hypr mango matugen rofi swappy mako
    qt5ct qt6ct waypaper wiremix wlctl xdg-desktop-portal zed
)
for dir in "${dirs[@]}"; do
    src="$DOTFILES_DIR/$dir"
    if [[ -d "$src" ]]; then
        rm -rf "$CONFIG_DIR/$dir"
        if cp -r "$src" "$CONFIG_DIR/"; then
            info "  $dir"
        else
            error "  failed to copy $dir"
            FAILURES+=("copy $dir to $CONFIG_DIR")
        fi
    else
        warn "  skipping $dir (not found)"
    fi
done

# copy ~/.config/starship.toml
if [[ -f "$DOTFILES_DIR/starship/starship.toml" ]]; then
    if cp "$DOTFILES_DIR/starship/starship.toml" "$CONFIG_DIR/starship.toml"; then
        info "  starship.toml"
    else
        error "  failed to copy starship.toml"
        FAILURES+=("copy starship.toml to $CONFIG_DIR")
    fi
else
    warn "  skipping starship.toml (not found)"
fi

# Override fish config with guarded versions from _setup
if [[ -d "$DOTFILES_DIR/_setup/fish" ]]; then
    info "Applying fish overrides from _setup/fish..."
    cp -r "$DOTFILES_DIR/_setup/fish/." "$CONFIG_DIR/fish/"
fi

if [[ -f "$DOTFILES_DIR/xdg-terminals.list" ]]; then
    run "copy xdg-terminals.list" cp "$DOTFILES_DIR/xdg-terminals.list" "$CONFIG_DIR/xdg-terminals.list"
else
    warn "xdg-terminals.list not found, skipping"
fi

if [[ -f "$DOTFILES_DIR/mimeapps.list" ]]; then
    run "copy mimeapps.list" cp "$DOTFILES_DIR/mimeapps.list" "$CONFIG_DIR/mimeapps.list"
else
    warn "mimeapps.list not found, skipping"
fi

# Local scripts
if [[ -d "$DOTFILES_DIR/_setup/bin" ]]; then
    info "Installing local scripts to ~/.local/bin..."
    mkdir -p "$HOME/.local/bin"
    for script in "$DOTFILES_DIR/_setup/bin"/*; do
        [[ -f "$script" ]] || continue
        run "install $(basename "$script")" cp "$script" "$HOME/.local/bin/"
        run "chmod $(basename "$script")" chmod +x "$HOME/.local/bin/$(basename "$script")"
    done
else
    warn "_setup/bin not found, skipping"
fi

# Desktop entries
if [[ -d "$DOTFILES_DIR/_setup/applications" ]]; then
    info "Installing desktop entries..."
    mkdir -p "$HOME/.local/share/applications"
    for entry in "$DOTFILES_DIR/_setup/applications"/*.desktop; do
        [[ -f "$entry" ]] || continue
        run "install $(basename "$entry")" sed "s|/home/zy/|$HOME/|g" "$entry" \
            > "$HOME/.local/share/applications/$(basename "$entry")"
        run "chmod $(basename "$entry")" chmod +x "$HOME/.local/share/applications/$(basename "$entry")"
    done
else
    warn "_setup/applications not found, skipping"
fi

if command -v update-desktop-database &>/dev/null; then
    run "refresh desktop database" update-desktop-database "$HOME/.local/share/applications"
else
    warn "update-desktop-database not found, desktop entries may not be registered"
fi

# Register winrun as the default handler for Windows executables and scripts
if command -v xdg-mime &>/dev/null; then
    if [[ -f "$HOME/.local/share/applications/winrun.desktop" ]]; then
        for mime in application/x-ms-dos-executable application/x-msdownload \
                    application/vnd.microsoft.portable-executable application/x-bat; do
            run "register winrun for $mime" xdg-mime default winrun.desktop "$mime"
        done
    fi
else
    warn "xdg-mime not found, relying on mimeapps.list for winrun associations"
fi

# Proton refuses to start if its compat data path does not already exist
run "create proton prefix" mkdir -p "$HOME/.protonprefix/pfx"

# Fix hardcoded /home/zy/ references left in copied configs
run "fix hardcoded home paths" find "$CONFIG_DIR" -type f \( -name "*.conf" -o -name "*.ini" -o -name "*.json" -o -name "*.jsonc" -o -name "*.fish" \) \
    -exec sed -i "s|/home/zy/|$HOME/|g" {} +

# Configure actions-for-nautilus
info "Configuring actions-for-nautilus..."
mkdir -p "$HOME/.local/share/actions-for-nautilus"
if [[ -f "$CONFIG_DIR/actions-for-nautilus/config.json" ]]; then
    # Drop the Opencode action before installing the config
    run "remove Opencode action from actions-for-nautilus config" python3 -c "
import json
path = '$CONFIG_DIR/actions-for-nautilus/config.json'
with open(path) as f:
    data = json.load(f)
data['actions'] = [a for a in data['actions'] if a.get('label') != 'Open in OpenCode']
with open(path, 'w') as f:
    json.dump(data, f)
"
    run "copy actions-for-nautilus config" cp "$CONFIG_DIR/actions-for-nautilus/config.json" \
       "$HOME/.local/share/actions-for-nautilus/config.json"
else
    warn "actions-for-nautilus config.json not found, skipping"
fi
nautilus -q 2>/dev/null || true


# Nautilus bookmarks
info "Adding Nautilus bookmarks..."
mkdir -p "$HOME/.config/gtk-3.0"
if ! cat > "$HOME/.config/gtk-3.0/bookmarks" <<EOF
file://$HOME/Documents Documents
file://$HOME/Downloads Downloads
file://$HOME/Projects Projects
file://$HOME/Music Music
file://$HOME/Pictures Pictures
file://$HOME/Videos Videos
EOF
then
    error "Failed to write Nautilus bookmarks"
    FAILURES+=("write Nautilus bookmarks")
fi

# Laptop-specific config
if ls /sys/class/power_supply/BAT* &>/dev/null; then
    info "Laptop detected - applying laptop config..."
    if [[ -f "$CONFIG_DIR/mango/waybar/config.laptop.jsonc" ]]; then
        run "apply laptop waybar config" cp "$CONFIG_DIR/mango/waybar/config.laptop.jsonc" "$CONFIG_DIR/mango/waybar/config.jsonc"
    else
        warn "laptop waybar config not found, skipping"
    fi
    if [[ -f "$CONFIG_DIR/mango/config.toml" ]]; then
        run "set sloppy_focus" sed -i 's/^sloppy_focus[[:space:]]*=.*/sloppy_focus = 1/' "$CONFIG_DIR/mango/config.toml"
    else
        warn "mango/config.toml not found, skipping sloppy_focus"
    fi
fi

# Generate monitor-specific config for the detected primary display
info "Applying monitor config..."
if [[ -n "$PRIMARY_MONITOR" ]]; then
    if [[ -f "$CONFIG_DIR/mango/monitor.toml" ]]; then
        run "generate monitor.toml" generate_monitor_toml > "$CONFIG_DIR/mango/monitor.toml"
    else
        warn "mango/monitor.toml not found, skipping"
    fi

    if [[ -f "$CONFIG_DIR/mango/waybar/config.jsonc" ]]; then
        run "set waybar output" sed -i -E \
            "s|(\"output\"[[:space:]]*:[[:space:]]*)\"[^\"]*\"|\1\"$PRIMARY_MONITOR\"|" \
            "$CONFIG_DIR/mango/waybar/config.jsonc"
    else
        warn "mango/waybar/config.jsonc not found, skipping"
    fi

    if [[ -f "$CONFIG_DIR/mako/config" ]]; then
        run "set mako output" sed -i -E "s|^output=.*|output=$PRIMARY_MONITOR|" "$CONFIG_DIR/mako/config"
    else
        warn "mako/config not found, skipping"
    fi

    if [[ -f "$CONFIG_DIR/mango/scripts/fullscreendnd.sh" ]]; then
        run "set MAIN_MON" sed -i "s|^MAIN_MON=.*|MAIN_MON=\"$PRIMARY_MONITOR\"|" \
            "$CONFIG_DIR/mango/scripts/fullscreendnd.sh"
    else
        warn "mango/scripts/fullscreendnd.sh not found, skipping"
    fi
else
    # No detected outputs (e.g. headless/live ISO) - so strip monitor lines
    warn "  stripping monitor config instead"
    if [[ -f "$CONFIG_DIR/mango/monitor.toml" ]]; then
        run "strip monitor_rule blocks" sed -i '/^\[\[rule\.monitor_rule\]\]$/,/^$/d' "$CONFIG_DIR/mango/monitor.toml"
    fi
    if [[ -f "$CONFIG_DIR/mango/waybar/config.jsonc" ]]; then
        run "strip waybar output line" sed -i '/"output":/d' "$CONFIG_DIR/mango/waybar/config.jsonc"
        run "normalize waybar trailing commas" normalize_json_trailing_commas "$CONFIG_DIR/mango/waybar/config.jsonc"
    fi
    if [[ -f "$CONFIG_DIR/mako/config" ]]; then
        run "strip mako output line" sed -i '/^output=/d' "$CONFIG_DIR/mako/config"
    fi
    if [[ -f "$CONFIG_DIR/mango/scripts/fullscreendnd.sh" ]]; then
        run "strip hardcoded monitor" sed -i '/^MAIN_MON=/d' "$CONFIG_DIR/mango/scripts/fullscreendnd.sh"
    fi
fi

# Hardware-dependent waybar modules
info "Tailoring waybar modules to detected hardware..."
WAYBAR_CONFIG="$CONFIG_DIR/mango/waybar/config.jsonc"
if [[ -f "$WAYBAR_CONFIG" ]]; then
    if ! has_dedicated_gpu; then
        info "  no dedicated GPU detected - hiding VRAM module"
        run "hide waybar VRAM module" sed -i \
            '/^[[:space:]]*"custom\/vram",\{0,1\}$/d' \
            "$WAYBAR_CONFIG"
    else
        info "  dedicated GPU detected - keeping VRAM module"
    fi

    if ! has_ddc_display; then
        info "  no DDC/CI display detected - hiding monitor backlight module"
        run "hide waybar DDC brightness module" sed -i \
            '/^[[:space:]]*"custom\/ddc-brightness",\{0,1\}$/d' \
            "$WAYBAR_CONFIG"
    else
        info "  DDC/CI display detected - keeping monitor backlight module"
    fi

    info "  opening disk usage in baobab"
    run "set waybar disks on-click to baobab" sed -i \
        -e 's|"on-click": "~/.config/mango/scripts/popup-toggle.sh storagetui"|"on-click": "baobab"|' \
        -e '/^[[:space:]]*"on-click-right": "baobab",\{0,1\}$/d' \
        "$WAYBAR_CONFIG"
    run "normalize waybar trailing commas" normalize_json_trailing_commas "$WAYBAR_CONFIG"
else
    warn "mango/waybar/config.jsonc not found, skipping hardware-specific waybar tweaks"
fi

# gpu-screen-recorder defaults to HEVC, check GPU support
if [[ -f "$CONFIG_DIR/mango/scripts/screenrecord.sh" ]]; then
    if gpu_supports_h265; then
        info "  GPU supports H265 encoding - keeping HEVC recording codec"
    else
        info "  GPU lacks H265 encoding - switching screenrecord.sh to H264"
        run "use h264 in screenrecord.sh" sed -i \
            's/^VIDEO_CODEC="hevc"/VIDEO_CODEC="h264"/' \
            "$CONFIG_DIR/mango/scripts/screenrecord.sh"
    fi
else
    warn "mango/scripts/screenrecord.sh not found, skipping codec tweak"
fi

if [[ -f "$CONFIG_DIR/mango/binds.toml" ]]; then
    run "strip capture/kiosk binds" sed -i '/^# Capture\/Kiosk$/,/^$/d' "$CONFIG_DIR/mango/binds.toml"
    run "strip chat bind" sed -i '/chat\.boysare\.moe/d' "$CONFIG_DIR/mango/binds.toml"

    # drop the block unless the script is actually present
    if [[ -d "$HOME/Tools/ytdlp" ]]; then
        info "  keeping personal script binds (found $HOME/Tools/ytdlp)"
    else
        run "strip personal script binds" sed -i '/^# Scripts$/,/^$/d' "$CONFIG_DIR/mango/binds.toml"
    fi
else
    warn "mango/binds.toml not found, skipping"
fi

# Remove machine-specific kiosk/capture-card scripts
machine_scripts=(
    statuskiosk.sh tplinkstatskiosk.sh watchkiosk.sh
    findcog.sh movecogwin.sh minimizeapps.sh
    capturecardsetup.sh webview-css-inject.py
)
for script in "${machine_scripts[@]}"; do
    if [[ -f "$CONFIG_DIR/mango/scripts/$script" ]]; then
        run "remove mango/scripts/$script" rm -f "$CONFIG_DIR/mango/scripts/$script"
    fi
done

# The webview theme belongs to those kiosk scripts - don't install it either.
for file in "$CONFIG_DIR/matugen/generic-webview.css" \
            "$CONFIG_DIR/matugen/templates/webview-generic.css"; do
    if [[ -f "$file" ]]; then
        run "remove ${file#"$CONFIG_DIR/"}" rm -f "$file"
    fi
done
if [[ -f "$CONFIG_DIR/matugen/config.toml" ]]; then
    run "strip webview-generic template" sed -i \
        '/^\[templates\.webview-generic\]/,/^\[/ { /^\[templates\.webview-generic\]/d; /^\[/!d; }' \
        "$CONFIG_DIR/matugen/config.toml"
else
    warn "matugen/config.toml not found, skipping webview-generic template strip"
fi

if [[ -f "$CONFIG_DIR/mango/autostart.sh" ]]; then
    run "strip minimizeapps autostart" sed -i \
        -e '/^# Minimize some apps on startup$/d' \
        -e '/minimizeapps\.sh/d' \
        "$CONFIG_DIR/mango/autostart.sh"
else
    warn "mango/autostart.sh not found, skipping"
fi

# hypr/hyprlock.conf - point monitor references at the detected outputs
if [[ -f "$CONFIG_DIR/hypr/hyprlock.conf" ]]; then
    SECONDARY_NAME=""
    if ((${#SECONDARY_MONITORS[@]} > 0)); then
        IFS=: read -r SECONDARY_NAME _ _ _ <<< "${SECONDARY_MONITORS[0]}"
    fi
    run "apply monitor config to hyprlock.conf" env \
        HYPRLOCK_CONFIG="$CONFIG_DIR/hypr/hyprlock.conf" \
        LOCK_PRIMARY="$PRIMARY_MONITOR" \
        LOCK_SECONDARY="$SECONDARY_NAME" python3 - <<'PY'
import os
import re

path = os.environ["HYPRLOCK_CONFIG"]
primary = os.environ.get("LOCK_PRIMARY", "")
secondary = os.environ.get("LOCK_SECONDARY", "")
mapping = {"DP-2": primary, "DP-1": secondary}  # names used in the shipped dotfiles

with open(path) as f:
    t = f.read()

# Keep the wallpaper background; drop the solid-colour background when there
# is no second monitor to place it on.
def keep_background(m):
    block = m.group()
    if "path =" in block or secondary:
        return block
    return ""

t = re.sub(r"\nbackground \{[^}]*\}", keep_background, t)

# Rewrite all monitor = lines in one pass so a swapped DP-1/DP-2 mapping
# cannot cascade into the other output.
monitor_re = re.compile(r"(?m)^([ \t]*)monitor[ \t]*=[ \t]*([^\n]+)\n")

def rewrite(m):
    indent, old = m.group(1), m.group(2).strip()
    new = mapping.get(old, old)
    if not new:
        return ""
    return f"{indent}monitor = {new}\n"

t = monitor_re.sub(rewrite, t)
with open(path, "w") as f:
    f.write(t)
PY

    # The layout is tuned for 1440p - scale the pixel values to the real display height
    HYPRLOCK_HEIGHT="$(primary_display_height)"
    if [[ "$HYPRLOCK_HEIGHT" != "1440" ]]; then
        info "Scaling hyprlock layout from 1440p to ${HYPRLOCK_HEIGHT}p..."
        run "scale hyprlock elements" env \
            HYPRLOCK_CONFIG="$CONFIG_DIR/hypr/hyprlock.conf" \
            HYPRLOCK_HEIGHT="$HYPRLOCK_HEIGHT" python3 - <<'PY'
import os
import re

path = os.environ["HYPRLOCK_CONFIG"]
scale = int(os.environ["HYPRLOCK_HEIGHT"]) / 1440
scalable = ("font_size", "position")
key_re = re.compile(r"^(\s*(?:%s)\s*=\s*)(.*?)(\s*)$" % "|".join(scalable))
block_re = re.compile(r"(label|input-field|background|animations|shape|image)\s*\{")

lines = []
block = ""
for line in open(path):
    stripped = line.strip()
    match = block_re.match(stripped)
    if match:
        block = match.group(1)
    elif stripped == "}":
        block = ""

    if block in ("label", "input-field"):
        match = key_re.match(line.rstrip("\n"))
        if match and re.search(r"-?\d", match.group(2)):
            values = re.sub(
                r"-?\d+(?:\.\d+)?",
                lambda n: str(round(float(n.group()) * scale)),
                match.group(2),
            )
            line = match.group(1) + values + match.group(3) + "\n"
    lines.append(line)

with open(path, "w") as f:
    f.writelines(lines)
PY
    else
        info "  display is 1440p - hyprlock layout left unchanged"
    fi
else
    warn "hypr/hyprlock.conf not found, skipping"
fi

# Wallpaper + matugen
info "Moving wallpaper to Pictures..."
mkdir -p "$HOME/Pictures"
if [[ -f "$WALLPAPER" ]]; then
    run "copy wallpaper" cp "$WALLPAPER" "$HOME/Pictures/default.jpg"
    WALLPAPER="$HOME/Pictures/default.jpg"
else
    warn "wallpaper source not found at $WALLPAPER, skipping"
fi

info "Setting wallpaper in waypaper config..."
if [[ -f "$CONFIG_DIR/waypaper/config.ini" ]]; then
    run "set waypaper wallpaper" sed -i "s|^wallpaper = .*|wallpaper = $WALLPAPER|" "$CONFIG_DIR/waypaper/config.ini"
else
    warn "waypaper/config.ini not found, skipping"
fi

info "Generating theme from wallpaper..."
# matugen image "$WALLPAPER" -t vibrant --source-color-index 0 2>/dev/null || true

# mpv config
info "Cloning mpv config..."
rm -rf "$CONFIG_DIR/mpv"
run "clone mpv config" git clone --depth 1 https://github.com/zydezu/mpvconfig.git "$CONFIG_DIR/mpv"

# Neuwaita icon theme
info "Installing Neuwaita icon theme..."
ICONS_DIR="$HOME/.local/share/icons/Neuwaita"
mkdir -p "$(dirname "$ICONS_DIR")"

if ! command -v 7z &>/dev/null; then
    warn "7z not found, skipping icon theme install (install p7zip)"
elif [[ -z "$ICONS_ARCHIVE" ]]; then
    warn "icon theme archive was not downloaded, skipping"
else
    info "  waiting for Neuwaita.7z download..."
    if run "download icon theme" wait "$ICONS_PID"; then
        if printf '%s  %s\n' "$ICONS_SHA256" "$ICONS_ARCHIVE" | sha256sum -c --status -; then
            rm -rf "$ICONS_DIR"
            mkdir -p "$ICONS_DIR"
            run "extract icon theme" 7z x -y -o"$ICONS_DIR" "$ICONS_ARCHIVE"
        else
            error "icon theme checksum mismatch"
            FAILURES+=("verify icon theme archive checksum")
        fi
    fi
    ICONS_PID=""
    rm -f "$ICONS_ARCHIVE"
    ICONS_ARCHIVE=""
fi

# GTK dark mode
info "Setting GTK dark mode..."
run "set color-scheme" gsettings set org.gnome.desktop.interface color-scheme 'prefer-dark'
run "set gtk-theme" gsettings set org.gnome.desktop.interface gtk-theme 'adw-gtk3'
run "set icon-theme" gsettings set org.gnome.desktop.interface icon-theme 'Neuwaita'

# Enable systemd services
info "Enabling system services..."
run "enable NetworkManager/bluetooth" sudo systemctl enable NetworkManager bluetooth

info "Enabling user audio services..."
run "enable pipewire/wireplumber" systemctl --user enable pipewire pipewire-pulse wireplumber

# XDG user directories
info "Creating XDG user directories..."
run "run xdg-user-dirs-update" xdg-user-dirs-update

# Templates
info "Copying templates..."
if [[ -d "$DOTFILES_DIR/_setup/Templates" ]]; then
    mkdir -p "$HOME/Templates"
    run "copy templates" cp -r "$DOTFILES_DIR/_setup/Templates/." "$HOME/Templates/"
else
    warn "_setup/Templates not found, skipping"
fi

# Extension configs (uBlock, SponsorBlock, Tampermonkey)
info "Copying extension configs to Downloads..."
if [[ -d "$DOTFILES_DIR/_setup/extensionconfigs" ]]; then
    mkdir -p "$HOME/Downloads"
    run "copy extension configs" cp -r "$DOTFILES_DIR/_setup/extensionconfigs/." "$HOME/Downloads/"
else
    warn "_setup/extensionconfigs not found, skipping"
fi

# SDDM themes
info "Installing SDDM themes..."
sudo mkdir -p /usr/share/sddm/themes
if [[ -d "$DOTFILES_DIR/_setup/sddmthemes" ]]; then
    run "install SDDM themes" sudo cp -r "$DOTFILES_DIR/_setup/sddmthemes/." /usr/share/sddm/themes/
else
    warn "_setup/sddmthemes not found, skipping"
fi
sudo rm -f /etc/sddm.conf.d/theme.conf
if [[ -f /etc/sddm.conf.d/kde_settings.conf ]]; then
    run "set SDDM theme" sudo sed -i 's/^Current=.*/Current=nier-automata/' /etc/sddm.conf.d/kde_settings.conf
else
    sudo mkdir -p /etc/sddm.conf.d
    if ! sudo tee /etc/sddm.conf.d/kde_settings.conf > /dev/null <<'EOF'
[Autologin]
Relogin=false
Session=
User=

[General]
HaltCommand=/usr/bin/systemctl poweroff
RebootCommand=/usr/bin/systemctl reboot

[Theme]
Current=nier-automata

[Users]
MaximumUid=60513
MinimumUid=1000
EOF
    then
        error "Failed to write SDDM kde_settings.conf"
        FAILURES+=("write SDDM kde_settings.conf")
    fi
fi

# SDDM Wayland greeter (mango is already installed as mangowm)
info "Enabling SDDM Wayland greeter..."
sudo mkdir -p /etc/sddm.conf.d

# logind handles the greeter session's device access and runtime directory.
if ! sudo tee /etc/sddm.conf.d/99-wayland.conf > /dev/null <<EOF
[General]
DisplayServer=wayland
GreeterEnvironment=QT_QPA_PLATFORM=wayland,QT_WAYLAND_SHELL_INTEGRATION=xdg-shell

[Wayland]
CompositorCommand=/usr/bin/mango
EOF
then
    error "Failed to write SDDM Wayland config"
    FAILURES+=("write SDDM Wayland config")
fi

# Xsetup is only ever executed by SDDM's X11 display server. Clear it.
if ! sudo tee /usr/share/sddm/scripts/Xsetup > /dev/null <<'EOF'
#!/bin/sh
# Unused: SDDM is configured with DisplayServer=wayland, so Xsetup is never executed.
EOF
then
    error "Failed to clear Xsetup"
    FAILURES+=("neutralize Xsetup")
fi

# Warp
if [[ $_warp =~ ^[Yy]$ ]]; then
    info "Enabling Warp daemon..."
    run "enable Warp daemon" sudo systemctl enable --now warp-svc.service
fi

if ! command -v warp-cli &>/dev/null; then
    info "Cloudflare Warp not installed - removing warptoggle bind..."
    if [[ -f "$CONFIG_DIR/mango/scripts/warptoggle.sh" ]]; then
        run "remove mango/scripts/warptoggle.sh" rm -f "$CONFIG_DIR/mango/scripts/warptoggle.sh"
    fi
    if [[ -f "$CONFIG_DIR/mango/binds.toml" ]]; then
        run "strip warptoggle bind" sed -i '/warptoggle\.sh/d' "$CONFIG_DIR/mango/binds.toml"
    fi
fi

# Low end mode
if [[ "$_lowend" =~ ^[Yy]$ ]]; then
    info "Enabling low end mode..."

    # Compositor - no blur, shadows or animations
    if [[ -f "$CONFIG_DIR/mango/visuals.toml" ]]; then
        run "disable mango effects and animations" sed -i \
            -e 's/^blur[[:space:]]*=.*/blur = 0/' \
            -e 's/^blur_optimized[[:space:]]*=.*/blur_optimized = 0/' \
            -e 's/^shadows[[:space:]]*=.*/shadows = 0/' \
            -e 's/^layer_shadows[[:space:]]*=.*/layer_shadows = 0/' \
            -e 's/^animations[[:space:]]*=.*/animations = 0/' \
            -e 's/^layer_animations[[:space:]]*=.*/layer_animations = 0/' \
            "$CONFIG_DIR/mango/visuals.toml"
    else
        warn "mango/visuals.toml not found, skipping compositor tweaks"
    fi

    # GTK animations (config files for apps, gsettings for the session)
    for gtk_settings in "$CONFIG_DIR/gtk-3.0/settings.ini" "$CONFIG_DIR/gtk-4.0/settings.ini"; do
        if [[ -f "$gtk_settings" ]]; then
            run "disable GTK animations in $gtk_settings" sed -i \
                's/^gtk-enable-animations[[:space:]]*=.*/gtk-enable-animations=false/' "$gtk_settings"
        fi
    done
    run "disable GTK animations (gsettings)" gsettings set org.gnome.desktop.interface enable-animations false

    # Lock screen
    if [[ -f "$CONFIG_DIR/hypr/hyprlock.conf" ]]; then
        run "disable hyprlock blur and animations" sed -i \
            -e 's/^[[:space:]]*blur_passes[[:space:]]*=.*/    blur_passes = 0/' \
            -e 's/^[[:space:]]*enabled[[:space:]]*=.*/    enabled = false/' \
            "$CONFIG_DIR/hypr/hyprlock.conf"
    else
        warn "hypr/hyprlock.conf not found, skipping lock screen tweaks"
    fi

    # Waybar: poll less often and drop the modules that shell out
    if [[ -f "$CONFIG_DIR/mango/waybar/config.jsonc" ]]; then
        run "reduce waybar polling" sed -i \
            -e 's/"interval": 0\.5/"interval": 1/g' \
            -e 's/"interval": 2/"interval": 5/g' \
            -e 's/"interval": 30/"interval": 60/g' \
            "$CONFIG_DIR/mango/waybar/config.jsonc"
        run "drop heavier waybar modules" sed -i \
            -e '/^[[:space:]]*"custom\/vram",\{0,1\}$/d' \
            -e '/^[[:space:]]*"custom\/ps_controller",\{0,1\}$/d' \
            "$CONFIG_DIR/mango/waybar/config.jsonc"
    else
        warn "mango/waybar/config.jsonc not found, skipping waybar tweaks"
    fi
fi

# Tailscale
if [[ "$_ts" =~ ^[Yy]$ ]]; then
    info "Configuring Tailscale daemon..."
    if run "enable tailscaled" sudo systemctl enable --now tailscaled; then
        info "Waiting for tailscaled to be ready..."
        for _ in {1..10}; do
            sudo tailscaled status &>/dev/null && break
            sleep 1
        done
        run "set tailscale operator" sudo tailscale set --operator="$USER"
    fi
fi

# Enable SDDM
info "Enabling SDDM..."
run "enable SDDM" sudo systemctl enable sddm

# Shorten the menu timeout in limine and strip the CachyOS theme
info "Configuring limine..."
# /boot is root-only, so check with sudo rather than the unprivileged shell.
if sudo test -f /boot/limine.conf; then
    run "set limine timeout" sudo sed -i -E 's/^timeout:[[:space:]]*[0-9]+[[:space:]]*$/timeout: 1/' /boot/limine.conf
    if ! sudo grep -q '^timeout:' /boot/limine.conf; then
        run "add limine timeout line" sudo sed -i '1i timeout: 1' /boot/limine.conf
    fi
    # CachyOS ships a decorative theme, remove it
    run "strip cachyos limine theme" sudo sed -i \
        -e '/^[[:space:]]*# CachyOS Limine theme/d' \
        -e '/^[[:space:]]*# Author: diegons490/d' \
        -e '/^[[:space:]]*term_\(palette\|palette_bright\|background\|foreground\|background_bright\|foreground_bright\)[[:space:]]*:/d' \
        -e '/^[[:space:]]*interface_branding:/d' \
        -e '/^[[:space:]]*wallpaper:/d' \
        /boot/limine.conf
    # ENABLE_ENROLL_LIMINE_CONFIG=yes means edits are ignored until the config
    # is regenerated and its checksum re-enrolled into the Limine binary.
    run "update limine config" sudo limine-update
else
    warn "/boot/limine.conf not found, skipping"
fi

# Remove Plymouth boot animation
info "Removing Plymouth boot animation..."
sudo pacman -Rns --noconfirm plymouth cachyos-plymouth-bootanimation cachyos-plymouth-theme 2>/dev/null || true
if [[ -f /etc/mkinitcpio.conf ]]; then
    if sudo grep -Eq '^HOOKS=.*\bplymouth\b' /etc/mkinitcpio.conf; then
        if run "strip plymouth hook" sudo sed -i '/^HOOKS=/s/\bplymouth\b[[:space:]]*//' /etc/mkinitcpio.conf; then
            run "rebuild initramfs" sudo mkinitcpio -P
        fi
    else
        info "  no plymouth hook in mkinitcpio.conf, skipping initramfs rebuild"
    fi
else
    warn "/etc/mkinitcpio.conf not found, skipping Plymouth hook removal"
fi

# Clipse uinput access (for auto-paste on Wayland)
info "Setting up clipse uinput access..."
if ! getent group input &>/dev/null; then
    run "create input group" sudo groupadd input
fi
run "add $USER to input group" sudo usermod -aG input "$USER"
if [[ ! -f /etc/udev/rules.d/99-uinput.rules ]]; then
    run "create uinput udev rule" sudo bash -c 'echo "KERNEL==\"uinput\", GROUP=\"input\", MODE=\"0660\"" > /etc/udev/rules.d/99-uinput.rules'
else
    info "  uinput udev rule already exists"
fi
run "reload udev rules" sudo udevadm control --reload-rules
run "trigger udev" sudo udevadm trigger --sysname-match=uinput

# Install fonts
info "Installing fonts..."
FONTS_DIR="$HOME/.local/share/fonts"
mkdir -p "$FONTS_DIR"

if ! command -v 7z &>/dev/null; then
    warn "7z not found, skipping font install (install p7zip)"
elif [[ -z "$FONTS_ARCHIVE" ]]; then
    warn "font archive was not downloaded, skipping"
else
    info "  waiting for fonts.7z (~159 MiB) download..."
    if run "download fonts" wait "$FONTS_PID"; then
        if printf '%s  %s\n' "$FONTS_SHA256" "$FONTS_ARCHIVE" | sha256sum -c --status -; then
            run "extract fonts" 7z x -y -o"$FONTS_DIR" "$FONTS_ARCHIVE"
        else
            error "fonts checksum mismatch"
            FAILURES+=("verify fonts archive checksum")
        fi
    fi
    FONTS_PID=""
    rm -f "$FONTS_ARCHIVE"
    FONTS_ARCHIVE=""
fi

# Rebuild font cache (only for the fonts we just installed)
info "Rebuilding font cache..."
run "rebuild font cache" fc-cache -f "$FONTS_DIR"

# Copy post-install script to home
info "Copying post-install script..."
if [[ -f "$DOTFILES_DIR/post-install.sh" ]]; then
    if run "copy post-install.sh" cp "$DOTFILES_DIR/post-install.sh" "$HOME/post-install.sh"; then
        run "set DOTFILES_DIR in post-install.sh" sed -i "s|DOTFILES_DIR=.*|DOTFILES_DIR=\"$DOTFILES_DIR\"|" "$HOME/post-install.sh"
        run "make post-install.sh executable" chmod +x "$HOME/post-install.sh"
    fi
else
    error "post-install.sh not found in dotfiles dir"
    FAILURES+=("copy post-install.sh")
fi

# Run post-install.sh once on the first login after the reboot
info "Setting up one-time post-install autostart..."
mkdir -p "$HOME/.local/bin" "$CONFIG_DIR/autostart"
if ! cat > "$HOME/.local/bin/post-install-once" <<'EOF'
#!/bin/bash
# Run post-install.sh in a terminal so sudo/interactive prompts work.
# post-install.sh removes this wrapper and its autostart entry when done.
exec alacritty --title 'Dotfiles post-install' -e bash -lc "$HOME/post-install.sh"
EOF
then
    error "Failed to write post-install-once wrapper"
    FAILURES+=("write post-install-once wrapper")
else
    run "make post-install-once executable" chmod +x "$HOME/.local/bin/post-install-once"
fi

if ! cat > "$CONFIG_DIR/autostart/post-install.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Dotfiles post-install
Exec=$HOME/.local/bin/post-install-once
Terminal=false
EOF
then
    error "Failed to write post-install autostart entry"
    FAILURES+=("write post-install autostart entry")
fi

# Summary
echo
if ((${#FAILURES[@]} > 0)); then
    warn "${BOLD}Completed with ${#FAILURES[@]} failed step(s):${NC}"
    for f in "${FAILURES[@]}"; do
        echo -e "  ${RED}-${NC} $f"
    done
    echo
else
    info "All steps completed successfully"
fi
log "=== dotfiles install finished ($(timestamp)) -- log: $LOG_FILE ==="

# Reboot
echo -e "${YELLOW}[!]${NC} ${BOLD}post-install.sh will run automatically once after you log in to generate the theme and finish setup.${NC}"
echo
echo -e "${BOLD}Done. Rebooting in 5 seconds... (Ctrl+C to cancel)${NC}"
sleep 5
reboot

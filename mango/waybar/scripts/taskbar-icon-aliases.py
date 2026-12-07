#!/usr/bin/env python3
"""Make Waybar's wlr/taskbar resolve the right desktop entry (and icon).

Writes alias .desktop files for window ids (StartupWMClass, steam_app_<id>)
that don't match an existing desktop entry, and generates Steam icons at all
hicolor sizes. Only touches files that are missing or out of date.

Run at login and whenever a new game/application is installed. A systemd user
path unit handles the "whenever" part.
"""

import configparser
import os
import re
import shutil
import subprocess
import sys

HOME = os.path.expanduser("~")
DATA_HOME = os.environ.get("XDG_DATA_HOME") or os.path.join(HOME, ".local/share")
APPS_DIR = os.path.join(DATA_HOME, "applications")
ICONS_DIR = os.path.join(DATA_HOME, "icons", "hicolor")
ICON_SIZES = (16, 24, 32, 48, 64, 96, 128, 160, 192, 256)
DESKTOP_SUFFIX = ".desktop"
ALIAS_MARKER = "X-Waybar-AppId-Alias"
MAGICK = shutil.which("magick")

DATA_DIRS = [APPS_DIR]
for p in ["/usr/local/share", "/usr/share"] + os.environ.get("XDG_DATA_DIRS", "").split(":"):
    if p:
        d = os.path.join(p, "applications")
        if d not in DATA_DIRS:
            DATA_DIRS.append(d)


def read_entry(path):
    """Read a desktop entry with a single file open."""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            raw = f.read()
    except OSError:
        return None
    # Some generated entries start with a shebang, which configparser rejects.
    lines = [line for line in raw.splitlines() if not line.startswith("#!")]
    cp = configparser.ConfigParser(interpolation=None, strict=False)
    try:
        cp.read_string("\n".join(lines))
    except configparser.Error:
        return None
    if not cp.has_section("Desktop Entry"):
        return None
    d = cp["Desktop Entry"]
    wmclasses = [line.split("=", 1)[1].strip().rstrip(";") for line in lines
                 if line.startswith("StartupWMClass=")]
    return {
        "name": d.get("Name", ""),
        "icon": d.get("Icon", ""),
        "exec": d.get("Exec", ""),
        "comment": d.get("Comment", ""),
        "categories": d.get("Categories", ""),
        "terminal": d.get("Terminal", "false"),
        "wmclass": wmclasses,
        "alias": d.get(ALIAS_MARKER, ""),
    }


def scan_desktop_files():
    """Return (entries in XDG_DATA_HOME, ids owned by other data dirs)."""
    entries = {}
    taken = set()
    for d in DATA_DIRS:
        try:
            names = os.listdir(d)
        except OSError:
            continue
        for name in names:
            if not name.endswith(DESKTOP_SUFFIX):
                continue
            app_id = name[:-len(DESKTOP_SUFFIX)]
            if d == APPS_DIR:
                entries.setdefault(app_id, read_entry(os.path.join(d, name)))
            else:
                taken.add(app_id)
    return entries, taken


def write_alias(app_id, src, wmclass=None):
    dest = os.path.join(APPS_DIR, app_id + DESKTOP_SUFFIX)
    content = (
        "[Desktop Entry]\n"
        "Type=Application\n"
        f"Name={src['name'] or app_id}\n"
        + (f"Comment={src['comment']}\n" if src["comment"] else "")
        + f"Exec={src['exec'] or app_id}\n"
        f"Icon={src['icon']}\n"
        + (f"Categories={src['categories']}\n" if src["categories"] else "")
        + f"Terminal={src['terminal']}\n"
        f"StartupWMClass={wmclass or (src['wmclass'][0] if src['wmclass'] else app_id)}\n"
        + "NoDisplay=true\n"
        f"{ALIAS_MARKER}=true\n"
    )
    try:
        with open(dest, encoding="utf-8") as f:
            if f.read() == content:
                return False
    except OSError:
        pass
    with open(dest, "w", encoding="utf-8") as f:
        f.write(content)
    return True


def steam_roots():
    roots = []
    for p in (os.path.join(DATA_HOME, "Steam"),
              os.path.join(HOME, ".steam", "steam"),
              os.path.join(HOME, "steam", "steam")):
        real = os.path.realpath(p)
        if real not in roots and os.path.isdir(real):
            roots.append(real)
    return roots


def steam_icon_source(steam_id):
    """Find a square Steam client icon; no external `identify` call needed."""
    for size in reversed(ICON_SIZES):
        p = os.path.join(ICONS_DIR, f"{size}x{size}", "apps", f"steam_icon_{steam_id}.png")
        if os.path.isfile(p):
            return p

    for root in steam_roots():
        cache = os.path.join(root, "appcache", "librarycache")
        flat = os.path.join(cache, f"{steam_id}_icon.jpg")  # current Steam layout
        if os.path.isfile(flat):
            return flat
        app_dir = os.path.join(cache, steam_id)             # older layout
        if os.path.isdir(app_dir):
            try:
                names = os.listdir(app_dir)
            except OSError:
                continue
            named = os.path.join(app_dir, f"{steam_id}_icon.jpg")
            if os.path.isfile(named):
                return named
            for name in sorted(names):
                if "icon" in name.lower() and name.lower().endswith((".jpg", ".png")):
                    return os.path.join(app_dir, name)
    return None


def ensure_steam_icon(steam_id):
    if not MAGICK:
        return 0
    have = {s for s in ICON_SIZES if os.path.isfile(
        os.path.join(ICONS_DIR, f"{s}x{s}", "apps", f"steam_icon_{steam_id}.png"))}
    if len(have) == len(ICON_SIZES):
        return 0
    src = steam_icon_source(steam_id)
    if not src:
        return 0
    written = 0
    for size in ICON_SIZES:
        if size in have:
            continue
        out_dir = os.path.join(ICONS_DIR, f"{size}x{size}", "apps")
        os.makedirs(out_dir, exist_ok=True)
        try:
            subprocess.run(
                [MAGICK, src, "-resize", f"{size}x{size}", "-background", "none",
                 "-gravity", "center", "-extent", f"{size}x{size}",
                 os.path.join(out_dir, f"steam_icon_{steam_id}.png")],
                check=True, capture_output=True)
        except (OSError, subprocess.CalledProcessError):
            continue
        written += 1
    return written


def main():
    os.makedirs(APPS_DIR, exist_ok=True)
    aliases = 0
    icons = 0
    seen = set()
    entries, taken = scan_desktop_files()
    # Every real entry (including unreadable ones) wins over an alias.
    taken.update(base for base, entry in entries.items() if not (entry and entry["alias"]))
    sources = {base for base, entry in entries.items() if entry and not entry["alias"]}

    for base in sorted(sources):
        src = entries[base]
        if not src["icon"]:
            continue
        ids = list(src["wmclass"])
        match = re.search(r"rungameid/(\d+)", src["exec"])
        steam_id = match.group(1) if match else None
        if steam_id:
            steam_app_id = f"steam_app_{steam_id}"
            ids.append(steam_app_id)
            icons += ensure_steam_icon(steam_id)

        for app_id in ids:
            if not app_id or app_id == base or "/" in app_id or app_id.startswith("."):
                continue
            if app_id in taken or app_id in seen:
                continue
            seen.add(app_id)
            # Proton windows report steam_app_<id>, not the source's WM_CLASS.
            wmclass = f"steam_app_{steam_id}" if app_id == f"steam_app_{steam_id}" else None
            if write_alias(app_id, src, wmclass):
                aliases += 1

    if icons:
        subprocess.run(["gtk-update-icon-cache", "-f", "-t", ICONS_DIR],
                       capture_output=True)
    print(f"aliases written: {aliases}, icons written: {icons}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

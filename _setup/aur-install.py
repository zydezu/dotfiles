#!/usr/bin/env python3
"""Install repo and AUR packages, building AUR PKGBUILDs in parallel.

Usage: aur-install.py [--build-dir DIR] [--jobs N] -- <packages...>

Packages in the official repos (including repo/build dependencies discovered
from AUR PKGBUILDs) are installed with yay first. AUR PKGBUILDs are then
fetched with `yay -G` into --build-dir (tmpfs on most systems) and built
concurrently with `makepkg --nocheck`.
"""

import argparse
import concurrent.futures
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

AUR_RPC = "https://aur.archlinux.org/rpc/v5/info"
PKG_FILE_RE = re.compile(r"^(.+)-[^-]+-[^-]+-[^-]+\.pkg\.tar\.[^.]+$")


def log(message):
    print(f"{time.strftime('%Y-%m-%d %H:%M:%S')} [aur] {message}", flush=True)


def strip_version(dep):
    return re.split(r"[<>=]", dep, maxsplit=1)[0]


def quietly(cmd):
    return (
        subprocess.run(
            cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        ).returncode
        == 0
    )


def pacman_has_repo(name):
    # -Si checks exact package names; -Sp also resolves repo provides
    # (e.g. virtual deps like python-nautilus -> nautilus-python).
    return quietly(["pacman", "-Si", name]) or quietly(
        ["pacman", "-Sp", "--print-format", "%n", name]
    )


def pacman_installed(name):
    return quietly(["pacman", "-Q", name])


def dep_satisfied(dep):
    return quietly(["pacman", "-T", dep])


def rpc_info(names):
    meta = {}
    names = sorted(set(names))
    for i in range(0, len(names), 50):
        chunk = names[i : i + 50]
        query = "&".join("arg[]=" + urllib.parse.quote(n) for n in chunk)
        with urllib.request.urlopen(f"{AUR_RPC}?{query}", timeout=30) as resp:
            data = json.load(resp)
        for pkg in data.get("results", []):
            deps = (pkg.get("Depends") or []) + (pkg.get("MakeDepends") or [])
            meta[pkg["Name"]] = {
                "base": pkg.get("PackageBase") or pkg["Name"],
                "deps": deps,
            }
    return meta


def run_logged(cmd, cwd=None):
    log("RUN: " + " ".join(cmd))
    return subprocess.run(cmd, cwd=cwd).returncode


def resolve(targets):
    """Split targets into repo packages and AUR package metadata/deps."""
    repo_targets = []
    aur_targets = set()
    aur_queue = []
    repo_deps = []

    for target in targets:
        if target.startswith("aur/"):
            name = target[4:]
            aur_targets.add(name)
            if not pacman_installed(name):
                aur_queue.append(name)
            continue
        bare = target.split("/", 1)[-1]
        if pacman_has_repo(bare) or pacman_has_repo(target):
            repo_targets.append(target)
        else:
            aur_targets.add(bare)
            if not pacman_installed(bare):
                aur_queue.append(bare)

    meta_all = {}
    seen = set()
    pending = list(aur_queue)
    while pending:
        batch = []
        for name in pending:
            if name in seen:
                continue
            seen.add(name)
            if pacman_installed(name) or dep_satisfied(name):
                continue
            batch.append(name)
        pending = []
        if not batch:
            continue
        resolved = rpc_info(batch)
        missing = [n for n in batch if n not in resolved]
        if missing:
            raise RuntimeError(
                "not found in repos or AUR: " + ", ".join(sorted(missing))
            )
        for name, data in resolved.items():
            meta_all[name] = data
            for dep in data["deps"]:
                if dep_satisfied(dep):
                    continue
                bare = strip_version(dep)
                if bare in meta_all or bare in seen:
                    continue
                if pacman_has_repo(bare):
                    repo_deps.append(dep)
                else:
                    pending.append(bare)

    base_pkgs = {}
    base_deps = {}
    for name, data in meta_all.items():
        base = data["base"]
        base_pkgs.setdefault(base, set()).add(name)
        base_deps.setdefault(base, set())

    for name, data in meta_all.items():
        base = data["base"]
        for dep in data["deps"]:
            bare = strip_version(dep)
            dep_meta = meta_all.get(bare)
            if dep_meta and dep_meta["base"] != base:
                base_deps[base].add(dep_meta["base"])

    # Deduplicate while preserving order.
    repo_deps = list(dict.fromkeys(repo_deps))
    return repo_targets, repo_deps, aur_targets, base_pkgs, base_deps


def build_one(base, build_dir, log_dir):
    pkg_dir = build_dir / base
    log_file = log_dir / f"{base}.log"
    start = time.monotonic()
    with open(log_file, "wb") as fh:
        fh.write(f"$ cd {pkg_dir} && makepkg --noconfirm --nocheck\n".encode())
        fh.flush()
        rc = subprocess.run(
            ["makepkg", "--noconfirm", "--nocheck"],
            cwd=pkg_dir,
            stdout=fh,
            stderr=subprocess.STDOUT,
        ).returncode
    elapsed = time.monotonic() - start
    return base, rc, elapsed, log_file


def install_built(base, build_dir, aur_targets):
    pkg_dir = build_dir / base
    files = sorted(
        p
        for p in pkg_dir.glob("*.pkg.tar.*")
        if not p.name.endswith(".sig")
    )
    if not files:
        log(f"ERROR: no package file produced for {base}")
        return False

    explicit = []
    deps = []
    for pkg_file in files:
        match = PKG_FILE_RE.match(pkg_file.name)
        pkg_name = match.group(1) if match else pkg_file.name
        (explicit if pkg_name in aur_targets else deps).append(str(pkg_file))

    ok = True
    if explicit:
        rc = run_logged(
            ["sudo", "pacman", "-U", "--needed", "--noconfirm", *explicit]
        )
        ok = ok and rc == 0
    if deps:
        rc = run_logged(
            [
                "sudo",
                "pacman",
                "-U",
                "--needed",
                "--noconfirm",
                "--asdeps",
                *deps,
            ]
        )
        ok = ok and rc == 0
    return ok


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--build-dir", default="/tmp/yay")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("targets", nargs="+")
    args = parser.parse_args(argv)

    build_dir = Path(args.build_dir)
    log_dir = build_dir / "logs"
    build_dir.mkdir(parents=True, exist_ok=True)
    log_dir.mkdir(parents=True, exist_ok=True)

    nproc = os.cpu_count() or 1
    os.environ.setdefault("MAKEFLAGS", f"-j{nproc}")
    os.environ.setdefault("CARGO_BUILD_JOBS", str(nproc))

    try:
        (
            repo_targets,
            repo_deps,
            aur_targets,
            base_pkgs,
            base_deps,
        ) = resolve(args.targets)
    except Exception as exc:
        log(f"ERROR: could not resolve packages: {exc}")
        return 2

    # Fetch all AUR PKGBUILDs up front (in the build directory, not ~/.cache).
    base_names = sorted(base_pkgs)
    if base_names:
        log(
            f"Fetching {len(base_names)} AUR PKGBUILD(s) into {build_dir}"
        )
        rc = run_logged(["yay", "-G", *base_names], cwd=build_dir)
        if rc != 0:
            log("ERROR: failed to download AUR PKGBUILDs")
            return 1
        missing_dirs = [b for b in base_names if not (build_dir / b / "PKGBUILD").is_file()]
        if missing_dirs:
            log("ERROR: PKGBUILD missing for: " + ", ".join(missing_dirs))
            return 1

    repo_pkgs = list(dict.fromkeys(repo_targets + repo_deps))
    if repo_pkgs:
        log(f"Installing {len(repo_pkgs)} repo package(s)")
        rc = run_logged(["yay", "-S", "--needed", "--noconfirm", *repo_pkgs])
        if rc != 0:
            log("ERROR: repository package installation failed")
            return 1

    jobs = max(1, args.jobs)
    pending = set(base_names)
    built = set()
    failed = set()

    while pending:
        ready = sorted(
            base for base in pending if base_deps[base] <= (built | failed)
            and not (base_deps[base] & failed)
        )
        if not ready:
            log(
                "ERROR: unresolved AUR dependencies among: "
                + ", ".join(sorted(pending))
            )
            failed.update(pending)
            break

        log(
            f"Building {len(ready)} AUR package(s) with {jobs} job(s): "
            + " ".join(ready)
        )
        with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
            futures = [
                pool.submit(build_one, base, build_dir, log_dir)
                for base in ready
            ]
            results = [f.result() for f in futures]

        for base, rc, elapsed, log_file in results:
            pending.discard(base)
            if rc != 0:
                log(f"FAILED: {base} ({elapsed:.1f}s) -- see {log_file}")
                try:
                    tail = log_file.read_text(errors="replace").splitlines()[-40:]
                    for line in tail:
                        print("    " + line, flush=True)
                except OSError:
                    pass
                failed.add(base)
                continue
            log(f"Built {base} in {elapsed:.1f}s")
            if install_built(base, build_dir, aur_targets):
                built.add(base)
            else:
                log(f"FAILED: could not install {base}")
                failed.add(base)

    if failed:
        log("Failed AUR package(s): " + ", ".join(sorted(failed)))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

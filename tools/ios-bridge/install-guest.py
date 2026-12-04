#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Install the bridge into a new Debian 13 arm64 producer root, offline."""

import argparse
import csv
import hashlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import zipfile


def main():
    repository = Path(__file__).resolve().parents[2]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--cache", type=Path, default=repository / ".build/dependency-cache")
    parser.add_argument("--calendar", action="store_true", help="Include the GTK calendar and its desktop entry")
    args = parser.parse_args()
    root = args.root.resolve(strict=True)
    if not (root / "usr/bin/python3.13").is_file():
        raise RuntimeError("The guest root requires Debian's Python 3.13")
    prefix = root / "usr/local/share/kernarium/ios-bridge"
    if prefix.exists():
        raise RuntimeError("The producer root already contains an iOS bridge")
    with (repository / "dependencies/ios-bridge/guest-archives.tsv").open() as manifest:
        entry = next(row for row in csv.DictReader(
            (line for line in manifest if not line.startswith("#")), delimiter="\t")
            if row["name"].startswith("pycapnp-"))
    wheel = args.cache / "archives" / (entry["sha256"] + "-" + entry["name"])
    if hashlib.sha256(wheel.read_bytes()).hexdigest() != entry["sha256"]:
        raise RuntimeError("The pycapnp archive differs from its pinned identity")
    python_prefix = root / "usr/local/lib/python3.13/dist-packages"
    if (python_prefix / "capnp").exists():
        raise RuntimeError("The producer root already contains pycapnp")
    with tempfile.TemporaryDirectory() as temporary:
        stage = Path(temporary)
        inputs = repository / "dependencies/ios-bridge/node"
        for name in ("package.json", "package-lock.json"):
            shutil.copyfile(inputs / name, stage / name)
        cache = stage / "npm-cache"
        shutil.copytree(args.cache / "npm", cache)
        empty_config = stage / "empty.npmrc"
        empty_config.touch()
        subprocess.run(["npm", "ci", "--prefix", str(stage), "--cache", str(cache),
                        "--userconfig", "/dev/null", "--globalconfig", str(empty_config),
                        "--offline", "--ignore-scripts", "--omit=optional", "--no-audit", "--no-fund"],
                       stdin=subprocess.DEVNULL, check=True, timeout=120)
        for name in ("runtime", "guest", "schema"):
            shutil.copytree(repository / "tools/ios-bridge" / name, prefix / name,
                            ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
        if args.calendar:
            shutil.copytree(repository / "tools/ios-bridge/examples/calendar", prefix / "examples/calendar")
        shutil.copytree(stage / "node_modules", prefix / "node_modules")
        for name in ("package.json", "package-lock.json"):
            shutil.copyfile(inputs / name, prefix / name)
    python_prefix.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(wheel) as archive:
        archive.extractall(python_prefix)
    unit = root / "usr/lib/systemd/user/kernarium-ios-bridge.service"
    unit.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(prefix / "guest" / unit.name, unit)
    if args.calendar:
        desktop = root / "usr/share/applications/org.linux-um-darwin.Calendar.desktop"
        desktop.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(prefix / "examples/calendar" / desktop.name, desktop)
    print("Installed the guest agent and SDKs")


if __name__ == "__main__":
    main()

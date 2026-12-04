#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Build the pinned NativeScript metadata tool in a verified private prefix."""

import argparse
import csv
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ARCHIVES = ROOT / "dependencies/ios-bridge/metadata-archives.tsv"
spec = importlib.util.spec_from_file_location("bridge_dependency_build", Path(__file__).with_name("build-ios-bridge.py"))
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)


def output(*args):
    return subprocess.check_output(args, stdin=subprocess.DEVNULL, text=True, timeout=30).strip()


def identity():
    base = build.identity("macos")
    sdk = Path(output("xcrun", "--sdk", "macosx", "--show-sdk-path"))
    return {"format": 1, "source": next(row for row in base["sources"] if row.startswith("nativescript-ios\t")),
            "tree": base["trees"]["nativescript-ios"], "recipe": build.digest(Path(__file__)),
            "shared_recipe": build.digest(ROOT / "dependencies/build-ios-bridge.py"),
            "archives": build.digest(ARCHIVES), "sdk": build.digest(sdk / "SDKSettings.json"),
            "compiler": build.digest(Path(output("xcrun", "--find", "clang")).resolve())}


def verify(prefix, expected):
    receipt = json.loads((prefix / build.RECEIPT).read_text())
    if receipt["identity"] != expected or receipt["payload"] != build.payload(prefix):
        raise RuntimeError("metadata tool prefix is stale or modified; build a new prefix")
    if not (prefix / "bin/objc-metadata-generator").is_file() or not (prefix / "bin/lib/clang").is_dir():
        raise RuntimeError("metadata tool prefix is incomplete")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", type=Path, default=ROOT / ".build/dependencies/ios-bridge-metadata/macos-arm64")
    parser.add_argument("--source-root", type=Path, default=ROOT / "external/sources")
    parser.add_argument("--cache", type=Path, default=ROOT / ".build/dependency-cache")
    parser.add_argument("--work-root", type=Path, default=ROOT / ".build/dependency-build/ios-bridge-metadata")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    for name in ("prefix", "source_root", "cache", "work_root"):
        setattr(args, name, getattr(args, name).resolve())
    expected = identity()
    if args.verify_only or args.prefix.exists():
        verify(args.prefix, expected)
        print("Verified the NativeScript metadata tool prefix")
        return
    build.run([ROOT / "dependencies/prepare.sh", "--product", "ios-bridge", "--root", args.source_root, "--verify"])
    build.run([ROOT / "dependencies/prepare.sh", "--archive-manifest", ARCHIVES, "--cache", args.cache, "--verify"])
    work = args.work_root
    work.mkdir(parents=True, exist_ok=True)
    source = work / "metadata-generator"
    if source.exists():
        shutil.rmtree(source)
    shutil.copytree(args.source_root / "nativescript-ios/metadata-generator", source)
    llvm = work / "llvm"
    llvm.mkdir(exist_ok=True)
    with ARCHIVES.open() as stream:
        archive = next(csv.DictReader((line for line in stream if not line.startswith("#")), delimiter="\t"))
    with tarfile.open(args.cache / "archives" / (archive["sha256"] + "-" + archive["name"])) as stream:
        stream.extractall(llvm, filter="data")
    sdk = Path(output("xcrun", "--sdk", "macosx", "--show-sdk-path"))
    cmake = build.tool("cmake")
    directory = source / "build"
    build.run([cmake, "-S", source, "-B", directory, "-G", "Ninja",
               "-DCMAKE_MAKE_PROGRAM=" + build.tool("ninja"), "-DMETADATA_BINARY_ARCH=arm64",
               "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_INSTALL_PREFIX=/nonexistent",
               "-DCMAKE_FIND_USE_CMAKE_ENVIRONMENT_PATH=OFF", "-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local",
               f"-DLIBXML2_INCLUDE_DIR={sdk}/usr/include/libxml2", f"-DLIBXML2_LIBRARY={sdk}/usr/lib/libxml2.tbd"])
    build.run([cmake, "--build", directory, "--parallel", args.jobs])
    args.prefix.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".ios-metadata-", dir=args.prefix.parent) as temporary:
        image = Path(temporary)
        build.run([cmake, "--install", directory], env={**os.environ, "DESTDIR": str(image)})
        stage = image / "nonexistent"
        receipt = stage / build.RECEIPT
        receipt.parent.mkdir(parents=True, exist_ok=True)
        receipt.write_text(json.dumps({"identity": expected, "payload": build.payload(stage)}, indent=2) + "\n")
        verify(stage, expected)
        result = subprocess.run([sys.executable, ROOT / "dependencies/publish-prefix.py", stage, args.prefix],
                                stdin=subprocess.DEVNULL, timeout=30, check=False)
        if result.returncode == 1:
            verify(args.prefix, expected)
        elif result.returncode:
            raise RuntimeError("could not publish the metadata tool prefix")
    print("Published the NativeScript metadata tool prefix")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"build-ios-bridge-metadata.py: {error}")

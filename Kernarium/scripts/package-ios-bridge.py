#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Package CMake's native bridge and SDK resources for the iOS application."""

from __future__ import annotations

import argparse
import mmap
from pathlib import Path
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def run(*arguments: str) -> None:
    subprocess.run(arguments, cwd=ROOT, check=True, timeout=600)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", choices=("device", "simulator"), action="append", required=True)
    args = parser.parse_args()
    if len(set(args.sdk)) != len(args.sdk):
        parser.error("each SDK may be selected once")
    output = ROOT / ".build/kernarium-xcframeworks/KernariumNativeBridge.xcframework"
    resources = ROOT / "Kernarium/Kernarium/KernariumNativeBridgeResources.bundle"
    if output.exists() or resources.exists():
        parser.error("remove the previous generated bridge framework and resource bundle before packaging")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="bridge-package-", dir=ROOT / ".build") as temporary:
        staging = Path(temporary)
        resource_bundle = staging / resources.name
        resource_bundle.mkdir()
        frameworks = []
        for sdk in args.sdk:
            preset = "ios-bridge-" + ("device" if sdk == "device" else "simulator")
            run("cmake", "--preset", preset)
            build = ROOT / ".build/presets" / preset
            run("cmake", "--build", str(build), "--target", "ios-bridge-framework", "--parallel", "3")
            product = build / "GuestHost/NativeBridge"
            binary = product / "KernariumNativeBridge.framework/KernariumNativeBridge"
            with binary.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
                if any(data.find(str(path).encode()) >= 0 for path in (ROOT, Path.home())):
                    raise RuntimeError("the native bridge archive contains a build-host path")
            frameworks += ["-framework", str(product / "KernariumNativeBridge.framework")]
            platform = "ios" if sdk == "device" else "ios-simulator"
            source = product / "KernariumNativeBridgeResources.bundle"
            shutil.copytree(source / platform, resource_bundle / platform)
            shutil.copy2(source / "Info.plist", resource_bundle / "Info.plist")
        assembled = staging / output.name
        run("xcodebuild", "-create-xcframework", *frameworks, "-output", str(assembled))
        assembled.rename(output)
        resource_bundle.rename(resources)
    print("packaged the native bridge and SDK resources")


if __name__ == "__main__":
    main()

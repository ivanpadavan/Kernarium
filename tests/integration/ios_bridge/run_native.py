#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Run the real NativeScript adapter in an isolated iOS Simulator."""

import argparse
import json
from pathlib import Path
import subprocess
import time
import uuid


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app-executable", type=Path, required=True)
    args = parser.parse_args()
    app = args.app_executable.parent
    deadline = time.monotonic() + 300

    def run(*command, budget=30, merge=False):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("NativeScript Simulator probe exceeded its deadline")
        result = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True,
                                text=True, timeout=min(budget, remaining))
        if result.returncode:
            raise RuntimeError(f"{command[0]} failed: {result.stdout[-6000:]}{result.stderr[-6000:]}")
        return result.stdout + result.stderr if merge else result.stdout

    runtimes = json.loads(run("xcrun", "simctl", "list", "runtimes", "-j"))["runtimes"]
    available = [runtime for runtime in runtimes if runtime["isAvailable"] and
                 runtime["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-") and
                 tuple(int(part) for part in runtime["version"].split(".")) >= (26,)]
    if not available:
        raise RuntimeError("An installed iOS 26 or newer Simulator runtime is required")
    runtime = max(available, key=lambda item: tuple(int(part) for part in item["version"].split(".")))
    run("codesign", "--force", "--sign", "-", str(app))
    identifier = run("xcrun", "simctl", "create", "KernariumBridgeProbe-" + uuid.uuid4().hex,
                     "com.apple.CoreSimulator.SimDeviceType.iPhone-16", runtime["identifier"]).strip()
    try:
        run("xcrun", "simctl", "boot", identifier, budget=60)
        run("xcrun", "simctl", "bootstatus", identifier, "-b", budget=180)
        run("xcrun", "simctl", "install", identifier, str(app))
        output = run("xcrun", "simctl", "launch", "--console", identifier,
                     "org.example.kernarium.bridge-probe", budget=120, merge=True)
        if "IOS_BRIDGE_NATIVE_OK" not in output:
            raise RuntimeError("NativeScript probe did not finish: " + output[-6000:])
        print("NativeScript/Foundation, references, callbacks, errors and context closure passed")
    finally:
        for action in ("shutdown", "delete"):
            subprocess.run(["xcrun", "simctl", action, identifier], stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30, check=False)


if __name__ == "__main__":
    main()

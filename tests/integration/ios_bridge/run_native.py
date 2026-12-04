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
    parser.add_argument("--rpc-image", help="Prepared arm64 Debian peer image; enables guest SDK RPC checks")
    args = parser.parse_args()
    app = args.app_executable.parent
    deadline = time.monotonic() + (720 if args.rpc_image else 540)

    def run(*command, budget=30, merge=False):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("NativeScript Simulator probe exceeded its deadline")
        try:
            result = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True,
                                    text=True, timeout=min(budget, remaining))
        except subprocess.TimeoutExpired as error:
            def captured(value):
                return value.decode(errors="replace") if isinstance(value, bytes) else value or ""
            raise RuntimeError(f"{command[0]} timed out: " +
                               captured(error.stdout)[-6000:] + captured(error.stderr)[-6000:]) from error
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
    container = None
    try:
        run("xcrun", "simctl", "boot", identifier, budget=60)
        run("xcrun", "simctl", "bootstatus", identifier, "-b", budget=180)
        run("xcrun", "simctl", "install", identifier, str(app), budget=90)
        # Installation can return while Launch Services still exposes a
        # placeholder. Resolve the real application's metadata before asking
        # SpringBoard to launch it, rather than queueing a placeholder launch.
        registration_deadline = time.monotonic() + 60
        while True:
            try:
                info = run("xcrun", "simctl", "appinfo", identifier,
                           "org.example.kernarium.bridge-probe")
                parsed = subprocess.run(["plutil", "-convert", "json", "-o", "-", "--", "-"],
                    input=info, capture_output=True, text=True, timeout=10, check=True)
                record = json.loads(parsed.stdout)
                if record.get("CFBundleExecutable") == "KernariumBridgeProbe" and not record.get("IsPlaceholder"):
                    break
            except (RuntimeError, subprocess.CalledProcessError):
                pass
            if time.monotonic() >= registration_deadline:
                raise RuntimeError("Launch Services did not register the test application")
            time.sleep(0.25)
        launch = []
        if args.rpc_image:
            run("xcrun", "simctl", "privacy", identifier, "grant", "calendar",
                "org.example.kernarium.bridge-probe")
            root = Path(__file__).resolve().parents[3]
            container = run("docker", "run", "--detach", "--platform", "linux/arm64",
                "--publish", "127.0.0.1::31338", "--mount", f"type=bind,src={root},dst=/workspace,readonly",
                args.rpc_image, "dbus-run-session", "--", "python3",
                "/workspace/tests/integration/ios_bridge/rpc_peer.py").strip()
            ready = time.monotonic() + 90
            while True:
                log = run("docker", "logs", container, merge=True)
                if "IOS_BRIDGE_PEER_READY" in log:
                    break
                if time.monotonic() >= ready or run("docker", "inspect", "--format", "{{.State.Running}}", container).strip() != "true":
                    raise RuntimeError("The Linux RPC peer did not start: " + log[-6000:])
                time.sleep(0.25)
            port = run("docker", "port", container, "31338/tcp").strip().rsplit(":", 1)[1]
            launch = ["--rpc-port", port]
        output = run("xcrun", "simctl", "launch", "--console", identifier,
                     "org.example.kernarium.bridge-probe", *launch, budget=360 if container else 240, merge=True)
        marker = "IOS_BRIDGE_RPC_OK" if container else "IOS_BRIDGE_NATIVE_OK"
        if marker not in output:
            raise RuntimeError("NativeScript probe did not finish: " + output[-6000:])
        if container:
            log = run("docker", "logs", container, merge=True)
            status = run("docker", "wait", container, budget=30).strip()
            if status != "0" or any(marker not in log for marker in ("IOS_BRIDGE_NODE_OK", "IOS_BRIDGE_GJS_OK")):
                raise RuntimeError("Guest RPC checks failed: " + log[-8000:])
            print("NativeScript/Cap'n Proto ↔ Debian/D-Bus ↔ Node and GJS passed")
        else:
            print("NativeScript/Foundation, references, callbacks, errors and context closure passed")
    except Exception:
        if container:
            print(run("docker", "logs", container, merge=True)[-10000:])
        raise
    finally:
        if container:
            subprocess.run(["docker", "rm", "--force", container], stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30, check=False)
        for action in ("shutdown", "delete"):
            subprocess.run(["xcrun", "simctl", action, identifier], stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30, check=False)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Generate NativeScript bindings from the application's actual iOS SDK."""

import argparse
from pathlib import Path
import re
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--generator-prefix", type=Path, required=True)
    parser.add_argument("--sdk", choices=("iphoneos", "iphonesimulator"), required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    directory = Path(__file__).resolve().parent
    sdk = subprocess.check_output(["xcrun", "--sdk", args.sdk, "--show-sdk-path"],
                                  stdin=subprocess.DEVNULL, text=True, timeout=30).strip()
    version = subprocess.check_output(["xcrun", "--sdk", args.sdk, "--show-sdk-version"],
                                      stdin=subprocess.DEVNULL, text=True, timeout=30).strip()
    # Metadata describes the SDK; the runtime checks native availability.
    triple = "arm64-apple-ios" + version + ("-simulator" if args.sdk == "iphonesimulator" else "")
    resources = subprocess.check_output(["xcrun", "--sdk", args.sdk, "clang", "-print-resource-dir"],
                                        stdin=subprocess.DEVNULL, text=True, timeout=30).strip()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".metadata-", dir=args.output.parent) as temporary:
        target = Path(temporary) / "metadata-arm64.bin"
        command = [str(args.generator_prefix / "bin/objc-metadata-generator"),
                   "-strict-includes", "-input-umbrella", str(directory / "metadata.h"),
                   "-output-bin", str(target), "Xclang", "-isysroot", sdk,
                   "-target", triple, "-resource-dir", str(resources), "-fno-modules",
                   "-iframework", str(Path(sdk) / "System/Library/SubFrameworks"),
                   "-fno-color-diagnostics"]
        result = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True,
                                text=True, timeout=300)
        # The upstream tool does not propagate Clang's failure status.
        errors = re.search(r"(?m)^.*\b(?:fatal )?error: ", result.stderr)
        if result.returncode or errors or not target.is_file() or not target.stat().st_size:
            diagnostics = "\n".join(line for line in result.stderr.splitlines() if "error:" in line)
            raise RuntimeError("NativeScript SDK metadata generation failed:\n" + (diagnostics or result.stderr[-12000:]))
        target.replace(args.output)
    print("Generated NativeScript metadata from the application SDK")


if __name__ == "__main__":
    main()

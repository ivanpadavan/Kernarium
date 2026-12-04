#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Verify a produced Phosh disk and stage its compressed application resource."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def stage(image: Path, output: Path) -> None:
    if image.name != "debian-13-phosh.img":
        raise ValueError("expected the producer's debian-13-phosh.img")
    release = json.loads((image.parent / "release-manifest.json").read_text())
    record = release["artifacts"][image.name]
    size, checksum = image.stat().st_size, digest(image)
    if record["size"] != size or record["sha256"] != checksum:
        raise ValueError("Phosh image does not match its release manifest")
    audit = json.loads((image.parent / "debian-13-phosh.audit.json").read_text())
    if audit.get("ios_bridge") is not True:
        raise ValueError("Phosh image has not passed the iOS bridge installation audit")
    if output.exists():
        raise FileExistsError(f"resource already exists: {output}")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".embedded-phosh-", dir=output.parent) as scratch:
        bundle = Path(scratch) / output.name
        bundle.mkdir()
        payload = bundle / "image.lzfse"
        subprocess.run(["/usr/bin/compression_tool", "-encode", "-a", "lzfse",
                        "-i", str(image), "-o", str(payload)], check=True, timeout=1800)
        # Refuse a concurrently replaced producer input rather than publish a mixed manifest.
        if image.stat().st_size != size or digest(image) != checksum:
            raise ValueError("Phosh image changed during compression")
        manifest = {"format": 1, "filename": image.name, "size": size, "sha256": checksum,
                    "compressedSize": payload.stat().st_size, "compressedSha256": digest(payload)}
        (bundle / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        (bundle / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "org.linux-um-darwin.EmbeddedPhosh", "CFBundlePackageType": "BNDL"}))
        bundle.rename(output)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", type=Path, required=True)
    parser.add_argument("--output", type=Path,
                        default=Path(__file__).resolve().parents[1] / "Kernarium/EmbeddedPhosh.bundle")
    arguments = parser.parse_args()
    stage(arguments.image, arguments.output)
    print("staged the verified embedded Phosh image")


if __name__ == "__main__":
    main()

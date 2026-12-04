#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the actual Swift first-launch installer with compressed disk fixtures."""

from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[3]
SPEC = importlib.util.spec_from_file_location("stage_phosh", ROOT / "Kernarium/scripts/stage-embedded-phosh.py")
assert SPEC is not None and SPEC.loader is not None
stage_phosh = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(stage_phosh)


class BundledPhoshTests(unittest.TestCase):
    def test_delivery_and_first_launch(self) -> None:
        with tempfile.TemporaryDirectory(prefix="bundled-phosh-") as temporary:
            scratch = Path(temporary)
            driver = scratch / "main.swift"
            driver.write_text('''
import Foundation
do {
    let installed = try BundledPhosh.install(from: URL(fileURLWithPath: CommandLine.arguments[1]),
        into: URL(fileURLWithPath: CommandLine.arguments[2]))
    print(installed ? "installed" : "preserved")
} catch {
    FileHandle.standardError.write(Data(error.localizedDescription.utf8))
    exit(1)
}
''')
            executable = scratch / "installer"
            subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-warnings-as-errors",
                            "-module-cache-path", str(scratch / "modules"),
                            str(ROOT / "Kernarium/Kernarium/BundledPhosh.swift"), str(driver),
                            "-o", str(executable)], check=True, capture_output=True, timeout=180)
            # Cross multiple compressed and decoded input buffers, including zero-filled disk space.
            data = hashlib.shake_256(b"synthetic disk").digest(2_500_000) + bytes(3_000_000)
            image = scratch / "debian-13-phosh.img"
            image.write_bytes(data)
            (scratch / "release-manifest.json").write_text(json.dumps({"artifacts": {
                image.name: {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}}}))
            (scratch / "debian-13-phosh.audit.json").write_text(json.dumps({"ios_bridge": True}))
            bundle = scratch / "EmbeddedPhosh.bundle"
            stage_phosh.stage(image, bundle)
            original_payload = (bundle / "image.lzfse").read_bytes()
            original_manifest = json.loads((bundle / "manifest.json").read_text())

            def invoke(directory: Path, success: bool, result: str = "") -> None:
                done = subprocess.run([str(executable), str(bundle), str(directory)],
                                      capture_output=True, text=True, timeout=30)
                self.assertEqual(done.returncode == 0, success, done.stdout + done.stderr)
                if success:
                    self.assertEqual(done.stdout.strip(), result)
                self.assertFalse(any(directory.glob(".phosh-install-*")))

            documents = scratch / "Documents"
            invoke(documents, True, "installed")
            self.assertEqual((documents / image.name).read_bytes(), data)
            (documents / image.name).write_bytes(b"persistent user changes")
            # An IPA update with even a corrupt payload must leave an existing disk alone.
            (bundle / "manifest.json").write_text("invalid")
            invoke(documents, True, "preserved")
            self.assertEqual((documents / image.name).read_bytes(), b"persistent user changes")

            for kind in ("truncated", "corrupt", "trailing", "wrong-digest", "oversized", "wrong-name"):
                with self.subTest(kind=kind):
                    manifest = dict(original_manifest)
                    payload = original_payload
                    if kind == "truncated":
                        payload = payload[:-8]
                    elif kind == "corrupt":
                        payload = b"bad!" + payload[4:]
                    elif kind == "trailing":
                        payload += b"extra"
                    elif kind == "wrong-digest":
                        manifest["sha256"] = "0" * 64
                    elif kind == "oversized":
                        manifest["size"] = 1
                    else:
                        manifest["filename"] = "../escape.img"
                    manifest["compressedSize"] = len(payload)
                    if kind != "trailing":
                        manifest["compressedSha256"] = hashlib.sha256(payload).hexdigest()
                    (bundle / "manifest.json").write_text(json.dumps(manifest))
                    (bundle / "image.lzfse").write_bytes(payload)
                    directory = scratch / kind
                    invoke(directory, False)
                    self.assertFalse((directory / image.name).exists())

            image.write_bytes(b"changed after audit")
            with self.assertRaisesRegex(ValueError, "release manifest"):
                stage_phosh.stage(image, scratch / "rejected.bundle")
            self.assertFalse((scratch / "rejected.bundle").exists())


if __name__ == "__main__":
    unittest.main()

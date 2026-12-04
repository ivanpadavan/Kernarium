#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Build the bridge's pinned static dependencies without network access."""

import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ARCHIVES = ROOT / "dependencies/ios-bridge/archives.tsv"
RECEIPT = "share/ios-bridge/receipt.json"


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def run(command, *, cwd=ROOT, env=None):
    subprocess.run([str(item) for item in command], cwd=cwd, env=env,
                   stdin=subprocess.DEVNULL, check=True, timeout=1800)


def tool(name):
    found = shutil.which(name)
    if not found:
        raise RuntimeError(f"required build tool is unavailable: {name}")
    return str(Path(found).resolve())


def identity(platform):
    lines = (ROOT / "dependencies/manifest.tsv").read_text().splitlines()
    sources = [line for line in lines if not line.startswith("#") and
               len(line.split("\t")) == 7 and "ios-bridge" in line.split("\t")[2].split(",")]
    trees = {}
    for line in sources:
        fields = line.split("\t")
        if fields[6] != "-":
            series = ROOT / "dependencies" / fields[6].split("+")[-1]
            trees[fields[0]] = next(row.split("\t")[1] for row in series.read_text().splitlines()
                                    if row.startswith("tree\t"))
    return {"format": 1, "platform": platform,
            "deployment": "27.0" if platform == "macos" else "26.0",
            "sources": sources, "trees": trees, "archives": digest(ARCHIVES),
            "recipe": digest(Path(__file__))}


def payload(prefix):
    files = {}
    for path in sorted(prefix.rglob("*")):
        if path.is_symlink():
            if not path.resolve().is_relative_to(prefix.resolve()) or not path.is_file():
                raise RuntimeError(f"external or dangling symlink in bridge prefix: {path.name}")
            files[path.relative_to(prefix).as_posix()] = "link:" + os.readlink(path)
        elif path.is_file() and path.relative_to(prefix).as_posix() != RECEIPT:
            files[path.relative_to(prefix).as_posix()] = digest(path)
    return files


def verify(prefix, expected):
    receipt = json.loads((prefix / RECEIPT).read_text())
    if receipt["identity"] != expected or receipt["payload"] != payload(prefix):
        raise RuntimeError("bridge dependency prefix is stale or modified; build a new prefix")
    required = ["lib/libcapnp-rpc.a", "lib/libkj-async.a"]
    if expected["platform"] == "macos":
        required += ["bin/capnp", "bin/capnpc-c++"]
    else:
        required += ["lib/libNativeScript.a", "lib/libffi.a",
                     "include/nativescript/NativeScript.h", "share/ios-bridge/metadata-arm64.bin"]
    if any(not (prefix / name).is_file() for name in required):
        raise RuntimeError("bridge dependency prefix is incomplete")


def capnproto(args, stage, work):
    cmake, ninja = tool("cmake"), tool("ninja")
    build = work / "capnproto"
    command = [cmake, "-S", args.source_root / "capnproto", "-B", build, "-G", "Ninja",
               f"-DCMAKE_MAKE_PROGRAM={ninja}", "-DCMAKE_BUILD_TYPE=Release",
               "-DBUILD_SHARED_LIBS=OFF", "-DBUILD_TESTING=OFF", "-DWITH_OPENSSL=OFF",
               "-DWITH_ZLIB=OFF", "-DCMAKE_INSTALL_PREFIX=/nonexistent",
               "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_FIND_USE_CMAKE_ENVIRONMENT_PATH=OFF",
               "-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local",
               f"-DCMAKE_CXX_FLAGS=-fmacro-prefix-map={args.source_root / 'capnproto'}=capnproto"]
    if args.platform != "macos":
        command += ["-DCMAKE_SYSTEM_NAME=iOS", "-DCMAKE_OSX_DEPLOYMENT_TARGET=26.0",
                    "-DCMAKE_OSX_SYSROOT=" + ("iphoneos" if args.platform == "ios" else "iphonesimulator"),
                    "-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO", "-DCMAKE_MACOSX_BUNDLE=OFF"]
    else:
        command += ["-DCMAKE_OSX_DEPLOYMENT_TARGET=27.0"]
    run(command)
    run([cmake, "--build", build, "--parallel", args.jobs])
    image = work / "capnproto-install"
    if image.exists():
        shutil.rmtree(image)
    run([cmake, "--install", build], env={**os.environ, "DESTDIR": str(image)})
    shutil.copytree(image / "nonexistent", stage, dirs_exist_ok=True)
    # Cross-built schema compilers cannot run on the build host and are not
    # installed into an application prefix. The macOS prefix owns those tools.
    if args.platform != "macos":
        shutil.rmtree(stage / "bin", ignore_errors=True)


def nativescript(args, stage, work):
    run([ROOT / "dependencies/prepare.sh", "--archive-manifest", ARCHIVES,
         "--cache", args.cache, "--verify"])
    source = work / "nativescript-source"
    if source.exists():
        shutil.rmtree(source)
    shutil.copytree(args.source_root / "nativescript-ios", source,
                    ignore=shutil.ignore_patterns(".git", "dist", ".v8-prebuilt", "build"))
    unpacked = work / "v8"
    if unpacked.exists():
        shutil.rmtree(unpacked)
    unpacked.mkdir()
    with ARCHIVES.open() as stream:
        for row in csv.DictReader((line for line in stream if not line.startswith("#")), delimiter="\t"):
            archive = args.cache / "archives" / f"{row['sha256']}-{row['name']}"
            with tarfile.open(archive) as contents:
                contents.extractall(unpacked, filter="data")
    variant = "device" if args.platform == "ios" else "simulator"
    sdk = "iphoneos" if args.platform == "ios" else "iphonesimulator"
    v8 = unpacked / f"ios-arm64-{variant}"
    native = source / "NativeScript"
    shutil.copytree(v8 / "include", native / "include", dirs_exist_ok=True)
    libraries = native / "lib" / f"arm64-{sdk}"
    for library in (v8 / "lib").glob("*.a"):
        shutil.copy2(library, libraries / library.name)
    run([sys.executable, source / "tools/v8/vendor_inspector_sources.py",
         "--v8-dir", unpacked / "src-headers", "--gen-dir", unpacked / "src-headers",
         "--dest", native / "inspector"])
    run([tool("xcodebuild"), "-project", source / "v8ios.xcodeproj", "-target", "NativeScript",
         "-configuration", "Release", "-sdk", sdk, "-arch", "arm64", "-jobs", args.jobs,
         f"SYMROOT={work / 'products'}", f"OBJROOT={work / 'objects'}", "MACH_O_TYPE=staticlib",
         "CODE_SIGNING_ALLOWED=NO", "IPHONEOS_DEPLOYMENT_TARGET=26.0", "OTHER_LDFLAGS=",
         f"CLANG_MODULE_CACHE_PATH={work / 'module-cache'}", f"SHARED_PRECOMPS_DIR={work / 'pch'}",
         "OTHER_CFLAGS=-fno-rtti -Wall -Werror -Wno-documentation -Wno-error=deprecated-declarations",
         # Assertion strings ship; they must not contain the producer's path.
         f"OTHER_CPLUSPLUSFLAGS=$(inherited) -fmacro-prefix-map={source}=nativescript",
         "ENABLE_USER_SCRIPT_SANDBOXING=NO", f"NODE_BINARY={tool('node')}"])
    built = work / "products" / f"Release-{sdk}" / "NativeScript.framework/NativeScript"
    if built.read_bytes()[:8] != b"!<arch>\n":
        raise RuntimeError("NativeScript build did not produce a static archive")
    (stage / "include/nativescript").mkdir(parents=True, exist_ok=True)
    shutil.copy2(native / "NativeScript.h", stage / "include/nativescript/NativeScript.h")
    shutil.copy2(built, stage / "lib/libNativeScript.a")
    for library in libraries.glob("*.a"):
        shutil.copy2(library, stage / "lib" / library.name)
    (stage / "share/ios-bridge").mkdir(parents=True, exist_ok=True)
    shutil.copy2(source / "NativeScriptDefaultMetadata/metadata-arm64.bin",
                 stage / "share/ios-bridge/metadata-arm64.bin")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", choices=["macos", "ios", "ios-simulator"], default="ios-simulator")
    parser.add_argument("--source-root", type=Path, default=ROOT / "external/sources")
    parser.add_argument("--cache", type=Path, default=ROOT / ".build/dependency-cache")
    parser.add_argument("--prefix", type=Path)
    parser.add_argument("--work-root", type=Path, default=ROOT / ".build/dependency-build/ios-bridge")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    for name in ("source_root", "cache", "work_root"):
        setattr(args, name, getattr(args, name).resolve())
    prefix = (args.prefix or ROOT / f".build/dependencies/ios-bridge/{args.platform}-arm64").resolve()
    expected = identity(args.platform)
    if args.verify_only or prefix.exists():
        verify(prefix, expected)
        print(f"verified bridge dependency prefix: {prefix}")
        return
    run([ROOT / "dependencies/prepare.sh", "--product", "ios-bridge", "--root", args.source_root, "--verify"])
    work = args.work_root / args.platform
    work.mkdir(parents=True, exist_ok=True)
    prefix.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".ios-bridge-", dir=prefix.parent) as temporary:
        stage = Path(temporary) / "prefix"
        stage.mkdir()
        capnproto(args, stage, work)
        if args.platform != "macos":
            nativescript(args, stage, work)
        receipt = stage / RECEIPT
        receipt.parent.mkdir(parents=True, exist_ok=True)
        receipt.write_text(json.dumps({"identity": expected, "payload": payload(stage)}, indent=2) + "\n")
        verify(stage, expected)
        result = subprocess.run([sys.executable, ROOT / "dependencies/publish-prefix.py", stage, prefix],
                                check=False, stdin=subprocess.DEVNULL, timeout=30)
        if result.returncode == 1:
            verify(prefix, expected)
        elif result.returncode:
            raise RuntimeError("could not publish bridge dependency prefix")
    print(f"published bridge dependency prefix: {prefix}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"build-ios-bridge.py: {error}")

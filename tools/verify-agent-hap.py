#!/usr/bin/env python3
"""Verify the actual HAP contains the checked runtime libraries and archive.

This catches packaging precedence (for example an SDK libc++ replacing the
matching Node libc++) after the source-tree preflight has already passed.
"""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def load_verifier():
    spec = importlib.util.spec_from_file_location("hdcctl_node_verify", Path(__file__).with_name("verify-agent-node.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def member_digest(archive, name):
    with archive.open(name) as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("hap", type=Path)
    args = parser.parse_args()
    verifier = load_verifier()
    verified = []
    raw = ROOT / "entry/src/main/resources/rawfile"
    manifest = json.loads((raw / "agent-runtime-manifest.json").read_text(encoding="utf-8"))
    with zipfile.ZipFile(args.hap) as archive:
        names = archive.namelist()
        if len(names) != len(set(names)):
            raise ValueError("HAP has duplicate member names")
        for abi in verifier.ABI:
            directory = ROOT / "entry/libs" / abi
            member = f"libs/{abi}/libnode.so"
            # Every ABI advertised by a native HAP payload needs the matching
            # Agent runtime. An x86 libhdcagent without x86 Node is not a
            # complete emulator build, even if ARM passed the preflight.
            packaged_abi = any(name.startswith(f"libs/{abi}/") for name in names)
            if not packaged_abi and not (directory / "libnode.so").exists():
                continue
            status = verifier.verify_directory(directory, abi)
            for filename, key in (("libnode.so", "nodeSha256"), ("libc++_shared.so", "libcxxSha256"),
                                  ("libhdcnode_embed.so", "embedSha256")):
                if member_digest(archive, f"libs/{abi}/{filename}") != status[key]:
                    raise ValueError(f"Packaged {abi}/{filename} differs from the verified runtime")
            verified.append(abi)
        if "arm64-v8a" not in verified:
            raise ValueError("HAP is missing its required arm64 Agent runtime")
        runtime = "resources/rawfile/agent-runtime.zip"
        if member_digest(archive, runtime) != manifest["archiveSha256"]:
            raise ValueError("HAP contains a stale or modified Agent archive")
        packaged_manifest = json.loads(archive.read("resources/rawfile/agent-runtime-manifest.json"))
        if packaged_manifest != manifest:
            raise ValueError("HAP runtime manifest differs from the checked source manifest")
    print(json.dumps({"ok": True, "hap": str(args.hap.resolve()), "verifiedAbis": verified,
                      "runtimeSha256": manifest["archiveSha256"]}, indent=2))


if __name__ == "__main__":
    main()

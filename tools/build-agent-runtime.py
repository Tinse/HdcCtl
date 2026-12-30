"""Deterministically package the pinned DSH dependency tree and HdcCtl bridge.

Install dependencies with the committed lockfile first (npm ci --ignore-scripts
--include=optional). Host tests need their platform dependencies; this packager
excludes optional packages from the phone archive. No package scripts, npx, or
dynamically downloaded tools run.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import zipfile

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = ROOT / "runtime" / "dsh"
RAW = ROOT / "entry" / "src" / "main" / "resources" / "rawfile"


def sha256(file):
    with file.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def tree_sha256(directory):
    digest = hashlib.sha256()
    for file in sorted(directory.rglob("*")):
        if file.is_file():
            digest.update(file.relative_to(directory).as_posix().encode("utf-8") + b"\0")
            digest.update(bytes.fromhex(sha256(file)))
    return digest.hexdigest()


def archive_tree_sha256(archive, prefix):
    digest = hashlib.sha256()
    for name in sorted(name for name in archive.namelist() if name.startswith(prefix) and not name.endswith("/")):
        digest.update(name[len(prefix):].encode("utf-8") + b"\0")
        with archive.open(name) as stream:
            digest.update(hashlib.file_digest(stream, "sha256").digest())
    return digest.hexdigest()


def verify_bundle():
    manifest = json.loads((RAW / "agent-runtime-manifest.json").read_text(encoding="utf-8"))
    expected = {
        "archiveSha256": sha256(RAW / "agent-runtime.zip"),
        "lockSha256": sha256(RUNTIME / "package-lock.json"),
        "bridgeSha256": tree_sha256(RAW / "agent_bridge"),
        "licensesSha256": tree_sha256(ROOT / "licenses"),
        "noticesSha256": sha256(ROOT / "THIRD_PARTY_NOTICES.md"),
    }
    for key, value in expected.items():
        if manifest.get(key) != value:
            raise RuntimeError(f"Agent runtime bundle is stale ({key}); run tools/build-agent-runtime.py.")
    with zipfile.ZipFile(RAW / "agent-runtime.zip") as archive:
        entries = archive.infolist()
        if len(entries) != manifest["files"] or sum(item.file_size for item in entries) != manifest["uncompressedBytes"]:
            raise RuntimeError("Agent runtime bundle counts do not match its manifest.")
        # A source could change during a long dependency pack. Compare the
        # actual embedded bytes, not just a source hash captured afterwards.
        if len(archive.namelist()) != len(set(archive.namelist())):
            raise RuntimeError("Agent runtime bundle contains duplicate paths.")
        for prefix, key in (("bridge/", "bridgeSha256"), ("licenses/", "licensesSha256")):
            if archive_tree_sha256(archive, prefix) != manifest[key]:
                raise RuntimeError(f"Agent runtime bundle embeds stale {prefix} content; rebuild it.")
        for name, expected_hash in (("package-lock.json", manifest["lockSha256"]),
                                    ("package.json", sha256(RUNTIME / "package.json")),
                                    ("THIRD_PARTY_NOTICES.md", manifest["noticesSha256"])):
            with archive.open(name) as stream:
                if hashlib.file_digest(stream, "sha256").hexdigest() != expected_hash:
                    raise RuntimeError(f"Agent runtime bundle embeds stale {name}; rebuild it.")
    print("PASS: runtime archive, lockfile, bridge sources and licenses match the manifest.")


def inputs():
    lock_packages = json.loads((RUNTIME / "package-lock.json").read_text(encoding="utf-8"))["packages"]
    optional_prefixes = tuple(name + "/" for name, meta in lock_packages.items()
                              if name and meta.get("optional") is True)
    for filename in ("package.json", "package-lock.json"):
        yield RUNTIME / filename, filename
    for file in sorted((RUNTIME / "node_modules").rglob("*")):
        if file.is_symlink():
            raise ValueError(f"Runtime dependency contains an unsupported symlink: {file}")
        if file.is_file():
            name = file.relative_to(RUNTIME).as_posix()
            # Host tests install Windows native optional packages. Production
            # mirrors npm --omit=optional, rather than shipping host binaries.
            if name.startswith(optional_prefixes):
                continue
            # Reviewed compatibility replacement, not an authentication bypass.
            if name == "node_modules/node-addon-require-builtin/lib/index.js":
                yield RAW / "agent_bridge" / "require-builtin.cjs", name
            elif name == "node_modules/@deepseek-ai/node-addon-system/lib/flock.js":
                yield RAW / "agent_bridge" / "flock-compat.mjs", name
            else:
                yield file, name
    for file in sorted((RAW / "agent_bridge").rglob("*")):
        if file.is_file():
            yield file, "bridge/" + file.relative_to(RAW / "agent_bridge").as_posix()
    for file in sorted((ROOT / "licenses").rglob("*")):
        if file.is_file():
            yield file, "licenses/" + file.relative_to(ROOT / "licenses").as_posix()
    yield ROOT / "THIRD_PARTY_NOTICES.md", "THIRD_PARTY_NOTICES.md"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--prepare-test", action="store_true", help="copy bridge beside installed dependencies only")
    modes.add_argument("--verify", action="store_true", help="reject a missing, corrupt or stale production archive")
    args = parser.parse_args()
    if args.verify:
        verify_bundle()
        return
    installed = RUNTIME / "node_modules" / "@deepseek-ai" / "dsh" / "package.json"
    if not installed.is_file():
        raise RuntimeError("Run locked npm ci in runtime/dsh first.")
    package = json.loads((RUNTIME / "package.json").read_text(encoding="utf-8"))
    lock = json.loads((RUNTIME / "package-lock.json").read_text(encoding="utf-8"))
    version = json.loads(installed.read_text(encoding="utf-8"))["version"]
    if version != package["dependencies"]["@deepseek-ai/dsh"]:
        raise RuntimeError("Installed DSH version does not match the pinned runtime.")
    if lock["packages"][""]["dependencies"] != package["dependencies"]:
        raise RuntimeError("Runtime package-lock is stale.")
    if args.prepare_test:
        shutil.copytree(RAW / "agent_bridge", RUNTIME / "bridge", dirs_exist_ok=True)
        shutil.copyfile(RAW / "agent_bridge" / "require-builtin.cjs",
                        RUNTIME / "node_modules/node-addon-require-builtin/lib/index.js")
        print("Prepared runtime/dsh/bridge for local engine tests.")
        return
    output = RAW / "agent-runtime.zip"
    temporary = ROOT / "shots" / "agent-runtime.zip.tmp"
    temporary.parent.mkdir(parents=True, exist_ok=True)
    count = total = 0
    seen = set()
    with zipfile.ZipFile(temporary, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for file, name in inputs():
            if name in seen or name.startswith("/") or ".." in name.split("/"):
                raise ValueError("Invalid or duplicate archive path: " + name)
            seen.add(name)
            info = zipfile.ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o100600 << 16
            with file.open("rb") as source, archive.open(info, "w") as target:
                shutil.copyfileobj(source, target, 1024 * 1024)
            count += 1
            total += file.stat().st_size
    temporary.replace(output)
    manifest = {
        "schemaVersion": 1, "runtimeVersion": package["version"], "dshVersion": version,
        "archiveSha256": sha256(output), "lockSha256": sha256(RUNTIME / "package-lock.json"),
        "bridgeSha256": tree_sha256(RAW / "agent_bridge"),
        "licensesSha256": tree_sha256(ROOT / "licenses"),
        "noticesSha256": sha256(ROOT / "THIRD_PARTY_NOTICES.md"),
        "files": count, "uncompressedBytes": total, "compressedBytes": output.stat().st_size,
        "nodeEngine": package["engines"]["node"],
        "compatibilityReplacements": [
            "node-addon-require-builtin/lib/index.js: explicit exposed Node internals",
            "@deepseek-ai/node-addon-system/lib/flock.js: native POSIX lock bridge",
        ],
    }
    (RAW / "agent-runtime-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(manifest, indent=2))


if __name__ == "__main__":
    main()

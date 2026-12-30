#!/usr/bin/env python3
"""Build the real pinned Node release for OHOS; Linux/WSL, one compiler by default.

Recipe references (not executed or downloaded by this script):
  fellow99/ohos-node-runtime@25ab2d1e1d96cd85e15b9d4945ea2a1047f3138f
  lakutata/libnode@0cffd6ae23d5fa860a4cbae45d9db8718c99c88d
Uses the existing read-only OHOS sysroot and an isolated LLVM19 toolchain.
Does not modify system Node, the SDK, or project libraries automatically.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tarfile

VERSION = "26.13.1"
SOURCE_SHA = "a7f6204ff63b6a2cd274d48903285abb86ed53a99070e532d4c2fd787457d9e6"
LLVM_SHA = "f26d97fb52375109a54ca9622c6e96670a2b98d5f2ca5408de5d9c489070255c"


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        # A 1.7 GiB compiler archive should not remain in WSL's page cache after
        # each resume. Drop only pages already consumed by this sequential hash;
        # the immutable archive remains intact and the checksum is unchanged.
        can_advise = hasattr(os, "posix_fadvise")
        offset = advised = 0
        for part in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(part)
            offset += len(part)
            if can_advise and offset - advised >= 16 * 1024 * 1024:
                try:
                    os.posix_fadvise(stream.fileno(), advised, offset - advised, os.POSIX_FADV_DONTNEED)
                    advised = offset
                except OSError:
                    can_advise = False  # Some mounted filesystems do not support this hint.
        if can_advise and offset > advised:
            try:
                os.posix_fadvise(stream.fileno(), advised, offset - advised, os.POSIX_FADV_DONTNEED)
            except OSError:
                pass
    return value.hexdigest()


def run(args, cwd, env=None, log=None):
    print("+", shlex.join(map(str, args)), flush=True)
    if log:
        with log.open("a", encoding="utf-8") as stream:
            result = subprocess.run(args, cwd=cwd, env=env, stdout=stream, stderr=subprocess.STDOUT)
        if result.returncode:
            print(log.read_text(errors="replace")[-12000:], file=sys.stderr)
            raise RuntimeError(f"Build command failed ({result.returncode}); see {log}")
    else:
        subprocess.run(args, cwd=cwd, env=env, check=True)


def optimize_x64_v8_host(source, work):
    """Only optimize the build tools' compilation time, never target runtime flags."""
    out = source / "out"
    report_path = work / "host-optimization.json"
    previous = json.loads(report_path.read_text()) if report_path.exists() else {}
    previous_files = {row["path"]: row for row in previous.get("files", [])}

    def snapshots(pattern):
        return {str(file.relative_to(source)): digest(file) for file in sorted(out.glob(pattern))}

    targets_before = snapshots("**/*.target.mk")
    icu_before = snapshots("tools/icu/*.host.mk")
    if not targets_before or not icu_before:
        raise RuntimeError("Missing generated target/ICU configuration for host-only optimization")
    records = []
    changed = False
    for file in sorted((out / "tools/v8_gypfiles").glob("*.host.mk")):
        relative = str(file.relative_to(source))
        before_sha = digest(file)
        old = file.read_text()
        lines = old.splitlines(keepends=True)
        active = False
        replacements = 0
        has_o1 = False
        for index, line in enumerate(lines):
            if line.startswith(("CFLAGS_Release :=", "CFLAGS_C_Release :=", "CFLAGS_CC_Release :=")):
                active = True
            elif active and (not line.strip() or not line[0].isspace()):
                active = False
            if active:
                flag = line.strip().rstrip("\\").strip()
                if flag == "-O1":
                    has_o1 = True
                if flag == "-O3":
                    lines[index] = line.replace("-O3", "-O1", 1)
                    replacements += 1
        if replacements:
            if has_o1:
                raise RuntimeError("Unexpected mixed V8 host Release optimization flags")
            file.write_text("".join(lines))
            records.append({"path": relative, "beforeSha256": before_sha,
                            "afterSha256": digest(file), "replacedFlags": replacements})
            changed = True
        elif has_o1:
            known = previous_files.get(relative)
            if not known or known["afterSha256"] != before_sha:
                raise RuntimeError("Unrecorded V8 host -O1 configuration; regenerate pinned GYP files")
            records.append(known)
    if not records:
        raise RuntimeError("Pinned V8 host-only optimization matched no Release flags")
    targets_after = snapshots("**/*.target.mk")
    icu_after = snapshots("tools/icu/*.host.mk")
    if targets_before != targets_after or icu_before != icu_after:
        raise RuntimeError("Host optimization unexpectedly changed target or ICU configuration")

    def combined(values):
        return hashlib.sha256(json.dumps(values, sort_keys=True).encode()).hexdigest()

    report = {"rule": "V8 *.host.mk CFLAGS[_C|_CC]_Release standalone -O3 to -O1 only",
              "targetOptimization": "Not modified by the host rule; see separate targetOptimization when supplied", "icuHostOptimization": "unchanged",
              "matchingFiles": len(records), "replacedFlags": sum(row["replacedFlags"] for row in records),
              "targetConfigsSha256": combined(targets_after),
              "icuHostConfigsSha256": combined(icu_after), "files": records}
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    return report, changed


def v8_host_objects(source):
    """Read the generated host object graph without expanding arbitrary Make code."""
    objects = set()
    output = source / "out/Release"
    for file in (source / "out/tools/v8_gypfiles").glob("*.host.mk"):
        text = file.read_text()
        target = re.search(r"^TARGET := ([A-Za-z0-9_-]+)$", text, re.MULTILINE)
        if "OBJS :=" not in text or not target:
            continue
        block = text.split("OBJS :=", 1)[1].split("\n\n", 1)[0]
        for item in block.replace("\\\n", " ").split():
            if not item.endswith(".o"):
                raise RuntimeError("Unexpected pinned V8 host object expression")
            value = item.replace("$(obj).host", str(output / "obj.host"))
            value = value.replace("$(obj)", str(output / "obj")).replace("$(TARGET)", target[1])
            if "$" in value or any(c.isspace() or c in "#:\\" for c in value):
                raise RuntimeError("Host object plan requires unambiguous Make paths")
            path = Path(value)
            if not path.is_relative_to(output / "obj.host"):
                raise RuntimeError("Host optimization must never address target objects")
            objects.add(str(path.relative_to(source)))
    if not objects:
        raise RuntimeError("Pinned V8 host object graph is empty")
    return sorted(objects)


def object_command(source, relative, machine=62):
    obj = source / relative
    dep = source / "out/Release/.deps" / (str(obj).lstrip("/") + ".d")
    if not obj.is_file() or not dep.is_file():
        return None
    with obj.open("rb") as stream:
        header = stream.read(20)
    if header[:6] != b"\x7fELF\x02\x01" or header[16:18] != b"\x01\x00" or header[18:20] != machine.to_bytes(2, "little"):
        raise RuntimeError("Existing object is not an ELF64 relocatable for its expected architecture")
    command = dep.read_text().splitlines()[0]
    flags = shlex.split(command.split(" := ", 1)[1])
    optimization = [flag for flag in flags if flag in ("-O0", "-O1", "-O2", "-O3", "-Os", "-Oz")]
    return {"commandSha256": hashlib.sha256(command.encode()).hexdigest(),
            "effectiveOptimization": optimization[-1] if optimization else "default"}


def arm_remaining_host_plan(source, work, create=False):
    """Freeze a private per-object flag overlay, preserving completed host objects."""
    report_path = work / "host-object-plan.json"
    makefile = work / "host-object-plan.mk"
    objects = v8_host_objects(source)
    def config_sha(pattern):
        records = {str(file.relative_to(source)): digest(file) for file in sorted((source / "out").glob(pattern))}
        if not records:
            raise RuntimeError("Missing generated target/ICU configuration")
        return hashlib.sha256(json.dumps(records, sort_keys=True).encode()).hexdigest()
    target_before, icu_before = config_sha("**/*.target.mk"), config_sha("tools/icu/*.host.mk")
    if report_path.exists():
        report = json.loads(report_path.read_text())
        expected = {"schemaVersion": 1, "sourceRoot": str(source),
                    "sourceSha256": SOURCE_SHA, "llvmArchiveSha256": LLVM_SHA}
        if any(report.get(key) != value for key, value in expected.items()):
            raise RuntimeError("Frozen host object plan belongs to a different build")
        recorded = sorted([row["path"] for row in report["keptO3Objects"]] + report["plannedO1Objects"])
        if objects != recorded:
            raise RuntimeError("Generated host graph changed after the object plan was frozen")
    elif create:
        kept, planned = [], []
        for relative in objects:
            command = object_command(source, relative)
            if command is None:
                planned.append(relative)
            else:
                if command["effectiveOptimization"] != "-O3":
                    raise RuntimeError("Existing V8 host object does not have the expected -O3 command")
                kept.append({"path": relative, **command})
        report = {"schemaVersion": 1, "sourceRoot": str(source),
                  "sourceSha256": SOURCE_SHA, "llvmArchiveSha256": LLVM_SHA,
                  "rule": "Frozen missing V8 host .o only: private GYP_CFLAGS/GYP_CXXFLAGS += -O1",
                  "keptO3Objects": kept, "plannedO1Objects": planned,
                  "keptO3Count": len(kept), "plannedO1Count": len(planned),
                  "targetConfigsSha256AtFreeze": target_before, "icuHostConfigsSha256AtFreeze": icu_before}
    else:
        return None, None
    lines = ["# Frozen HdcCtl host-only optimization; generated command caches are never edited.\n"]
    for relative in report["plannedO1Objects"]:
        path = source / relative
        lines += [f"{path}: private GYP_CFLAGS += -O1\n", f"{path}: private GYP_CXXFLAGS += -O1\n"]
    contents = "".join(lines)
    expected_sha = hashlib.sha256(contents.encode()).hexdigest()
    if makefile.exists() and digest(makefile) != expected_sha:
        raise RuntimeError("Frozen host Make overlay was changed externally")
    if not makefile.exists():
        makefile.write_text(contents)
    report["makefileSha256"] = expected_sha
    report["targetOptimization"] = "Host overlay has no target or ICU rules; see separate targetOptimization when supplied"
    if target_before != config_sha("**/*.target.mk") or icu_before != config_sha("tools/icu/*.host.mk"):
        raise RuntimeError("Host object plan unexpectedly altered target or ICU configuration")
    report["targetConfigsSha256AtBuild"] = target_before
    report["icuHostConfigsSha256AtBuild"] = icu_before
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    return report, makefile


def verify_arm_host_plan(source, report):
    for row in report["keptO3Objects"]:
        current = object_command(source, row["path"])
        if current is None or current["commandSha256"] != row["commandSha256"]:
            raise RuntimeError("A preserved host -O3 command changed unexpectedly")
    built = 0
    for relative in report["plannedO1Objects"]:
        command = object_command(source, relative)
        if command is not None:
            if command["effectiveOptimization"] != "-O1":
                raise RuntimeError("A planned host object was built without its private -O1 flag")
            built += 1
    report["builtO1Count"] = built
    return report


def v8_target_objects(source):
    objects = set()
    output = source / "out/Release"
    for file in (source / "out/tools/v8_gypfiles").glob("*.target.mk"):
        text = file.read_text()
        target = re.search(r"^TARGET := ([A-Za-z0-9_-]+)$", text, re.MULTILINE)
        if "OBJS :=" not in text or not target:
            continue
        for item in text.split("OBJS :=", 1)[1].split("\n\n", 1)[0].replace("\\\n", " ").split():
            value = item.replace("$(obj).target", str(output / "obj.target"))
            value = value.replace("$(obj)", str(output / "obj")).replace("$(TARGET)", target[1])
            value = value.replace("$(TOOLSET)", "target")
            if not value.endswith(".o") or "$" in value or any(c.isspace() or c in "#:\\" for c in value):
                raise RuntimeError("Target object plan requires unambiguous Make object paths")
            path = Path(value)
            if not path.is_relative_to(output / "obj.target"):
                raise RuntimeError("Target optimization must never address host/non-V8 objects")
            objects.add(str(path.relative_to(source)))
    if not objects:
        raise RuntimeError("Pinned V8 target object graph is empty")
    return sorted(objects)


def remaining_target_plan(source, work, arch, create=False):
    """Frozen V8 target optimization, never alters macros or completed commands."""
    report_path = work / "target-object-plan.json"
    makefile = work / "target-object-plan.mk"
    if not report_path.exists() and not create:
        return None, None
    objects = v8_target_objects(source)
    expected = {"schemaVersion": 1, "sourceRoot": str(source), "architecture": arch,
                "sourceSha256": SOURCE_SHA, "llvmArchiveSha256": LLVM_SHA}
    if report_path.exists():
        report = json.loads(report_path.read_text())
        if any(report.get(key) != value for key, value in expected.items()):
            raise RuntimeError("Frozen target object plan belongs to a different build")
        recorded = sorted([row["path"] for row in report["keptO3Objects"]] + report["plannedO1Objects"])
        if objects != recorded:
            raise RuntimeError("Generated target graph changed after the object plan was frozen")
    else:
        kept, planned = [], []
        for relative in objects:
            command = object_command(source, relative, 183 if arch == "arm64" else 62)
            if command is None:
                planned.append(relative)
            else:
                if command["effectiveOptimization"] != "-O3":
                    raise RuntimeError("Existing V8 target object does not have the expected -O3 command")
                kept.append({"path": relative, **command})
        report = {**expected,
                  "rule": "Frozen missing V8 target .o only: private GYP_CFLAGS/GYP_CXXFLAGS += -O1",
                  "keptO3Objects": kept, "plannedO1Objects": planned,
                  "keptO3Count": len(kept), "plannedO1Count": len(planned),
                  "runtimeTradeoff": "Same source/macros/ABI; interpreter/native V8 speed may be lower than O3",
                  "nonV8Targets": "Unchanged compiler commands and optimization"}
    contents = "# Frozen HdcCtl V8 target-only optimization; no command-cache editing.\n"
    for relative in report["plannedO1Objects"]:
        path = source / relative
        contents += f"{path}: private GYP_CFLAGS += -O1\n{path}: private GYP_CXXFLAGS += -O1\n"
    expected_sha = hashlib.sha256(contents.encode()).hexdigest()
    if makefile.exists() and digest(makefile) != expected_sha:
        raise RuntimeError("Frozen target Make overlay was changed externally")
    if not makefile.exists():
        makefile.write_text(contents)
    report["makefileSha256"] = expected_sha
    generated = {str(file.relative_to(source)): digest(file)
                 for file in sorted((source / "out").glob("**/*.target.mk"))}
    report["generatedTargetConfigurationsSha256"] = hashlib.sha256(json.dumps(generated, sort_keys=True).encode()).hexdigest()
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    return report, makefile


def verify_target_plan(source, report):
    machine = 183 if report["architecture"] == "arm64" else 62
    for row in report["keptO3Objects"]:
        current = object_command(source, row["path"], machine)
        if current is None or current["commandSha256"] != row["commandSha256"]:
            raise RuntimeError("A preserved target -O3 command changed unexpectedly")
    built = 0
    for relative in report["plannedO1Objects"]:
        command = object_command(source, relative, machine)
        if command is not None:
            if command["effectiveOptimization"] != "-O1":
                raise RuntimeError("A planned V8 target object was built without its private -O1 flag")
            built += 1
    report["builtO1Count"] = built
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=("arm64", "x64"), required=True)
    parser.add_argument("--work-root", type=Path, required=True)
    parser.add_argument("--source-archive", type=Path, required=True)
    parser.add_argument("--llvm-archive", type=Path, required=True)
    parser.add_argument("--toolchain", type=Path, required=True)
    parser.add_argument("--sysroot", type=Path, required=True)
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--configure-only", action="store_true")
    parser.add_argument("--finalize-only", action="store_true", help="Verify/relink an already completed shared library, then package its embedding shim")
    parser.add_argument("--remaining-host-o1", action="store_true", help="Freeze an arm64 plan optimizing only not-yet-built V8 host objects")
    parser.add_argument("--remaining-target-o1", action="store_true", help="Freeze a plan using O1 only for not-yet-built V8 target objects")
    args = parser.parse_args()
    if not sys.platform.startswith("linux"):
        raise RuntimeError("Run inside Linux/WSL; the OHOS cross toolchain is a Linux executable")
    if not 1 <= args.jobs <= 4:
        raise RuntimeError("jobs must be 1..4; use 1 on the shared 16 GiB development machine")
    if args.remaining_host_o1 and args.arch != "arm64":
        raise RuntimeError("x64 already uses the complete V8 host-only optimization")
    for archive, expected in ((args.source_archive, SOURCE_SHA), (args.llvm_archive, LLVM_SHA)):
        if digest(archive) != expected:
            raise RuntimeError(f"Pinned SHA256 mismatch: {archive.name}")
    root = args.work_root.resolve()
    root.mkdir(parents=True, exist_ok=True)
    toolchain = args.toolchain.resolve(strict=True)
    sysroot = args.sysroot.resolve(strict=True)
    sdk_package = sysroot.parent / "oh-uni-package.json"
    sdk_metadata = json.loads(sdk_package.read_text())
    clang = toolchain / "bin/clang"
    clang_version = subprocess.check_output([str(clang), "--version"], text=True)
    if "19.1.7" not in clang_version:
        raise RuntimeError("Expected the pinned OHOS LLVM 19.1.7 toolchain")
    work = root / f"node-{VERSION}-{args.arch}"
    source = work / "source"
    work.mkdir(exist_ok=True)
    marker = work / "source.sha256"
    if not marker.exists():
        source.mkdir(exist_ok=True)
        with tarfile.open(args.source_archive, "r:xz") as archive:
            # The full upstream archive was pinned above. Python data filtering
            # additionally rejects absolute paths and links escaping extraction.
            archive.extractall(source, filter="data")
        marker.write_text(SOURCE_SHA + "\n")
    if marker.read_text().strip() != SOURCE_SHA:
        raise RuntimeError("Workspace contains a different source revision")
    source = source / f"node-v{VERSION}"
    configure = source / "configure.py"
    old = "  if options.dest_os == 'android':\n    shlib_suffix = 'so'"
    new = "  if options.dest_os in ('android', 'openharmony'):\n    shlib_suffix = 'so'"
    content = configure.read_text()
    if old in content:
        if content.count(old) != 1:
            raise RuntimeError("Node shared-library naming patch is ambiguous")
        configure.write_text(content.replace(old, new))
    elif new not in content:
        raise RuntimeError("Pinned Node shared-library naming patch no longer applies")
    triple = "aarch64-linux-ohos" if args.arch == "arm64" else "x86_64-linux-ohos"
    cxx_headers = toolchain / "include/libcxx-ohos/include/c++/v1"
    if not cxx_headers.is_dir():
        cxx_headers = toolchain / "include/c++/v1"
    if not cxx_headers.is_dir():
        raise RuntimeError("Matching OHOS libc++ headers were not found")
    wrappers = work / "wrappers"
    wrappers.mkdir(exist_ok=True)
    common = [f"--target={triple}", f"--sysroot={sysroot}", "-fno-emulated-tls", "-D__MUSL__"]
    for name, exe, extra in (("cc", "clang", []), ("cxx", "clang++", ["-isystem", str(cxx_headers)])):
        file = wrappers / name
        command = shlex.join([str(toolchain / "bin" / exe), *common, *extra])
        if name == "cxx":
            runtime_dir = toolchain / "lib" / triple.replace("-linux-", "-unknown-linux-")
            if not (runtime_dir / "libc++_shared.so").is_file():
                raise RuntimeError("Matching OHOS libc++ shared runtime was not found")
            # The compiler otherwise links the platform libc++.so. HAP libraries
            # must use the supplied matching NDK libc++_shared.so explicitly.
            text = "#!/bin/sh\nlink=1\nfor arg do\n  case \"$arg\" in -c|-E|-S|-M|-MM) link=0;; esac\ndone\n"
            text += 'if [ "$link" = 1 ]; then\n  exec ' + command + " -nostdlib++ " + shlex.quote("-L" + str(runtime_dir)) + ' "$@" -l:libc++_shared.so\nfi\n'
            text += "exec " + command + ' "$@"\n'
            file.write_text(text)
        else:
            file.write_text("#!/bin/sh\nexec " + command + ' "$@"\n')
        file.chmod(0o755)
    env = os.environ.copy()
    env.update(CC=str(wrappers / "cc"), CXX=str(wrappers / "cxx"),
               AR=str(toolchain / "bin/llvm-ar"), AR_target=str(toolchain / "bin/llvm-ar"),
               AR_host="ar", CC_host=str(toolchain / "bin/clang"), CXX_host=str(toolchain / "bin/clang++"),
               LINK_host=str(toolchain / "bin/clang++") + " -Wl,--no-as-needed,-latomic",
               CFLAGS="-DNDEBUG", CXXFLAGS="-DNDEBUG")
    flags = [f"--dest-cpu={args.arch}", "--dest-os=openharmony", "--cross-compiling",
             "--openssl-no-asm", "--shared", "--v8-disable-temporal-support", "--without-npm"]
    if not args.finalize_only:
        run(["./configure", *flags], source, env, work / "configure.log")
    host_optimization = None
    if args.arch == "x64":
        host_optimization, changed = optimize_x64_v8_host(source, work)
        if args.finalize_only and changed:
            raise RuntimeError("Host flags changed; run the normal build before finalizing")
    object_plan, plan_makefile = (None, None)
    if args.arch == "arm64":
        if args.finalize_only and args.remaining_host_o1 and not (work / "host-object-plan.json").exists():
            raise RuntimeError("A new object plan must be built before finalizing")
        object_plan, plan_makefile = arm_remaining_host_plan(source, work, args.remaining_host_o1)
        if object_plan:
            host_optimization = object_plan
    make_args = ["make", "-C", "out", "-f", "Makefile"]
    if plan_makefile:
        make_args += ["-f", str(plan_makefile)]
    if args.finalize_only and args.remaining_target_o1 and not (work / "target-object-plan.json").exists():
        raise RuntimeError("A new target object plan must be built before finalizing")
    target_plan, target_makefile = remaining_target_plan(source, work, args.arch, args.remaining_target_o1)
    if target_makefile:
        make_args += ["-f", str(target_makefile)]
    # Ark and Node both export uv_/napi_/OpenSSL functions. RTLD_LOCAL alone
    # does not stop preemption of Node's own references by app-global symbols.
    # Bind functions inside libnode, preserving normal data/RTTI identity.
    link_overlay = work / "embed-link-policy.mk"
    link_contents = str(source / "out/Release/obj.target/libnode.so") + \
        ": private GYP_LDFLAGS += -Wl,-Bsymbolic-functions\n"
    if not link_overlay.exists() or link_overlay.read_text() != link_contents:
        link_overlay.write_text(link_contents)
    make_args += ["-f", str(link_overlay)]
    make_args += ["BUILDTYPE=Release", "libnode", f"-j{args.jobs}"]
    metadata = {"schemaVersion": 1, "nodeVersion": VERSION, "architecture": args.arch, "sourceSha256": SOURCE_SHA,
                "sourceUrl": f"https://nodejs.org/dist/v{VERSION}/node-v{VERSION}.tar.xz",
                "llvmArchiveSha256": LLVM_SHA, "clangVersion": clang_version.strip(),
                "hostCompiler": "same pinned LLVM19 Clang with host libstdc++ and libatomic",
                "sysroot": str(sysroot), "configureFlags": flags, "temporal": False,
                "sysrootPackage": sdk_metadata, "sysrootPackageSha256": digest(sdk_package),
                "buildDriverSha256": digest(Path(__file__)), "patchedConfigureSha256": digest(configure),
                "patches": ["OHOS shared library SONAME libnode.so"], "makeTarget": "libnode",
                "internalFunctionBinding": "-Bsymbolic-functions",
                "linkPolicySha256": digest(link_overlay),
                "status": "configured"}
    reuse_manifest = work / "host-reuse.json"
    if reuse_manifest.exists():
        metadata["hostReuseManifestSha256"] = digest(reuse_manifest)
    if host_optimization:
        metadata["hostOptimization"] = host_optimization
    if target_plan:
        metadata["targetOptimization"] = target_plan
    (work / "build-manifest.json").write_text(json.dumps(metadata, indent=2) + "\n")
    if args.configure_only:
        return
    if args.finalize_only and not (source / "out/Release/libnode.so").is_file():
        raise RuntimeError("Finalize requires an already completed shared Node build")
    # Top-level `make` also compiles unrelated CLI/test executables. Finalize
    # still checks this shared-library target so a new link-only policy takes
    # effect through real Make command tracking, without editing .d records.
    run(make_args, source, env, work / "make.log")
    if args.arch == "x64":
        # GYP may regenerate makefiles when build inputs change. Reapply
        # exactly the same rule, then let command hashes rebuild affected
        # host tools once. Fail closed if configuration keeps changing.
        host_optimization, regenerated = optimize_x64_v8_host(source, work)
        if regenerated:
            run(make_args, source, env, work / "make.log")
            host_optimization, regenerated = optimize_x64_v8_host(source, work)
            if regenerated:
                raise RuntimeError("V8 host configuration kept regenerating during make")
        metadata["hostOptimization"] = host_optimization
    if object_plan:
        metadata["hostOptimization"] = verify_arm_host_plan(source, object_plan)
    if target_plan:
        metadata["targetOptimization"] = verify_target_plan(source, target_plan)
    candidates = list((source / "out/Release").rglob("libnode.so"))
    if not candidates:
        raise RuntimeError("Build did not produce the expected shared libnode.so")
    library = max(candidates, key=lambda file: file.stat().st_size)
    output = work / "dist"
    output.mkdir(exist_ok=True)
    stripped = output / "libnode.so"
    run([str(toolchain / "bin/llvm-strip"), "-o", str(stripped), str(library)], work)
    elf = subprocess.check_output([str(toolchain / "bin/llvm-readelf"), "-h", "-d", "-l", str(stripped)], text=True)
    symbols = subprocess.check_output([str(toolchain / "bin/llvm-nm"), "-D", str(stripped)], text=True)
    machine = "AArch64" if args.arch == "arm64" else "X86-64"
    if "DYN" not in elf or machine.lower() not in elf.lower() or "INTERP" in elf:
        raise RuntimeError("ELF architecture/shared-library checks failed")
    if "_ZN4node5StartEiPPc" not in symbols or "[libnode.so]" not in elf:
        raise RuntimeError("node::Start export or SONAME check failed")
    shutil.copyfile(source / "LICENSE", output / "NODE-LICENSE.txt")
    runtime = toolchain / "lib" / triple.replace("-linux-", "-unknown-linux-") / "libc++_shared.so"
    shutil.copyfile(runtime, output / "libc++_shared.so")
    shutil.copyfile(toolchain / "NOTICE", output / "OHOS-LLVM-NOTICE.txt")
    # A tiny same-toolchain shim exposes C ABI only to the Ark NAPI module.
    # Node::Start is intentionally not used: it performs CLI process setup.
    embed_source = Path(__file__).resolve().parents[1] / "entry/src/main/cpp/agent/embed/hdcctl_node_embed.cpp"
    embed = output / "libhdcnode_embed.so"
    run([str(wrappers / "cxx"), "-std=c++20", "-O2", "-fPIC", "-fvisibility=hidden",
         "-DNODE_SHARED_MODE", "-DNDEBUG", "-D_FILE_OFFSET_BITS=64",
         "-fno-rtti", "-shared", "-Wl,-z,defs", "-Wl,-soname,libhdcnode_embed.so",
         "-I" + str(source / "src"), "-I" + str(source / "deps/v8/include"),
         "-I" + str(source / "deps/uv/include"), str(embed_source),
         "-L" + str(output), "-l:libnode.so", "-o", str(embed)], work)
    run([str(toolchain / "bin/llvm-strip"), str(embed)], work)
    (output / "elf.txt").write_text(elf)
    metadata.update(status="built-not-device-verified", sha256=digest(stripped), bytes=stripped.stat().st_size,
                    libcxxSha256=digest(runtime), dynamicDependencies=["libc++_shared.so", "libc.so"],
                    libcxxDependencies=["libc.so"], deviceTested=False,
                    embedSha256=digest(embed), embedSourceSha256=digest(embed_source),
                    embedSignalPolicySha256=digest(embed_source.with_name("thread_signal_policy.h")),
                    embedDependencies=["libc++_shared.so", "libc.so", "libnode.so"],
                    embeddingAbi=1,
                    embeddingPolicy={"ownsProcessState": False, "defaultSignals": False,
                        "stdioInitialization": False, "nativeAddons": False,
                        "nodeThreadBlocksSigpipe": True,
                        "processExit": "stop-environment", "jitless": True},
                    nodeVersionEvidence="pinned source plus ELF version string; runtime startup is separate")
    (output / "build-manifest.json").write_text(json.dumps(metadata, indent=2) + "\n")
    (output / "agent-node-manifest.json").write_text(json.dumps(metadata, indent=2) + "\n")
    run([sys.executable, str(Path(__file__).with_name("verify-agent-node.py")), "--abi",
         "arm64-v8a" if args.arch == "arm64" else "x86_64", "--directory", str(output)], work)
    # The full frozen object plan stays in the manifest, not a giant tool log.
    display = {key: value for key, value in metadata.items() if key not in ("hostOptimization", "targetOptimization")}
    for optimization in ("hostOptimization", "targetOptimization"):
        if optimization in metadata:
            display[optimization] = {key: value for key, value in metadata[optimization].items()
                if key not in ("files", "keptO3Objects", "plannedO1Objects")}
    print(json.dumps(display, indent=2), flush=True)


if __name__ == "__main__":
    main()

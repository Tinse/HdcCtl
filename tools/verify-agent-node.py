#!/usr/bin/env python3
"""Fail closed before packaging an embedded Node runtime (no external ELF tools).

Run: python tools/verify-agent-node.py --abi arm64-v8a
Verifies libnode.so, matching libc++_shared.so, embedding shim, and provenance.
This checks build inputs/artifacts; on-device Node startup is a separate check.
"""
import argparse
import hashlib
import json
import mmap
from pathlib import Path
import struct

ROOT = Path(__file__).resolve().parents[1]
NODE_VERSION = "26.13.1"
SOURCE_SHA = "a7f6204ff63b6a2cd274d48903285abb86ed53a99070e532d4c2fd787457d9e6"
LLVM_SHA = "f26d97fb52375109a54ca9622c6e96670a2b98d5f2ca5408de5d9c489070255c"
ABI = {"arm64-v8a": (183, "arm64"), "x86_64": (62, "x64")}
INTERNAL_FUNCTION_PREFIXES = ("uv_", "napi_", "node_api_", "ossl_", "SSL_", "EVP_", "OPENSSL_", "CRYPTO_",
                              "OSSL_", "BIO_", "X509_", "BN_", "RSA_", "EC_", "ERR_", "HMAC_")


def digest(file):
    with file.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def inspect_elf(file):
    with file.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
        def unpack(fmt, at):
            if at < 0 or at + struct.calcsize(fmt) > len(data):
                raise ValueError("ELF structure exceeds file bounds")
            return struct.unpack_from(fmt, data, at)

        def cstring(at, end):
            if not 0 <= at < end <= len(data):
                raise ValueError("ELF string exceeds file bounds")
            stop = data.find(b"\0", at, end)
            if stop < 0:
                raise ValueError("ELF string is not terminated")
            return data[at:stop].decode("utf-8")

        if len(data) < 64 or data[:6] != b"\x7fELF\x02\x01":
            raise ValueError("Expected a little-endian ELF64 library")
        kind, machine = unpack("<HH", 16)
        if kind != 3:
            raise ValueError("Expected an ET_DYN shared library")
        phoff = unpack("<Q", 32)[0]
        shoff = unpack("<Q", 40)[0]
        phsize, phnum, shsize, shnum = unpack("<HHHH", 54)
        if phsize != 56 or shsize != 64 or not 0 < phnum < 1024 or not 0 < shnum < 65535:
            raise ValueError("Unsupported ELF header counts/sizes")
        segments = [unpack("<IIQQQQQQ", phoff + n * phsize) for n in range(phnum)]
        if any(item[0] == 3 for item in segments):
            raise ValueError("PT_INTERP is invalid for the embedded shared library")
        dynamic = next((item for item in segments if item[0] == 2), None)
        if dynamic is None:
            raise ValueError("Missing ELF dynamic section")
        tags = []
        for at in range(dynamic[2], dynamic[2] + dynamic[5], 16):
            tag, value = unpack("<qQ", at)
            if tag == 0:
                break
            tags.append((tag, value))
        straddr = next(value for tag, value in tags if tag == 5)
        strsize = next(value for tag, value in tags if tag == 10)
        load = next(item for item in segments if item[0] == 1 and item[3] <= straddr < item[3] + item[5])
        strings = load[2] + straddr - load[3]
        needed = sorted(cstring(strings + value, strings + strsize) for tag, value in tags if tag == 1)
        soname = next((cstring(strings + value, strings + strsize) for tag, value in tags if tag == 14), "")
        sections = [unpack("<IIQQQQIIQQ", shoff + n * shsize) for n in range(shnum)]
        exported_start = False
        exported_embed = set()
        internal_functions = set()
        undefined_internal = set()
        dynamic_tables = {}
        for section_index, section in enumerate(sections):
            if section[1] != 11:
                continue
            if section[9] != 24 or section[6] >= len(sections):
                raise ValueError("Unsupported ELF dynamic symbol table")
            table = sections[section[6]]
            symbols = {}
            for at in range(section[4], section[4] + section[5], 24):
                name, info, other, defined, value, size = unpack("<IBBHQQ", at)
                symbol = cstring(table[4] + name, table[4] + table[5])
                symbols[(at - section[4]) // 24] = (symbol, defined, info & 15, other & 3)
                if symbol.startswith(INTERNAL_FUNCTION_PREFIXES):
                    if not defined:
                        undefined_internal.add(symbol)
                    elif info & 15 in (2, 10):
                        internal_functions.add(symbol)
                if defined and info >> 4 in (1, 2):
                    if symbol in ("_ZN4node5StartEiPPc", "node_start"):
                        exported_start = True
                    if symbol in ("hdcctl_node_embed_start", "hdcctl_node_embed_version"):
                        exported_embed.add(symbol)
            dynamic_tables[section_index] = symbols
        preemptible = set()
        for section in sections:
            if section[1] not in (4, 9) or section[6] not in dynamic_tables:
                continue
            size = 24 if section[1] == 4 else 16
            if section[9] != size:
                raise ValueError("Unsupported ELF relocation entry size")
            symbols = dynamic_tables[section[6]]
            for at in range(section[4], section[4] + section[5], size):
                _, info = unpack("<QQ", at)
                symbol_index = info >> 32
                symbol = symbols.get(symbol_index)
                if symbol and symbol[0] in internal_functions and symbol[3] == 0:
                    # Includes PLT/GOT and absolute dynamic function-pointer
                    # references. Locally bound functions need no such lookup.
                    preemptible.add(symbol[0])
        return {"machine": machine, "soname": soname, "needed": needed,
                "nodeStartExport": exported_start,
                "embedExports": sorted(exported_embed),
                "internalFunctionCount": len(internal_functions),
                "bindingAnchors": sorted(internal_functions & {"uv_write", "napi_create_string_utf8", "SSL_new", "EVP_DigestInit_ex"}),
                "preemptibleInternalFunctions": sorted(preemptible),
                "undefinedInternalFunctions": sorted(undefined_internal),
                "hasPinnedNodeVersion": data.find(("v" + NODE_VERSION + "\0").encode()) >= 0}


def verify_directory(directory, abi):
    expected_machine, expected_arch = ABI[abi]
    manifest_path = directory / "agent-node-manifest.json"
    if not manifest_path.is_file():
        raise ValueError("Missing agent-node-manifest.json; legacy/unverified Node libraries cannot be packaged")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    expected = {"schemaVersion": 1, "nodeVersion": NODE_VERSION, "architecture": expected_arch,
                "sourceSha256": SOURCE_SHA, "llvmArchiveSha256": LLVM_SHA}
    for name, value in expected.items():
        if manifest.get(name) != value:
            raise ValueError(f"Unexpected runtime manifest {name}; rebuild the pinned runtime")
    if manifest.get("status") not in ("built-not-device-verified", "device-verified"):
        raise ValueError("Runtime build is incomplete")
    node = directory / "libnode.so"
    libcxx = directory / "libc++_shared.so"
    embed = directory / "libhdcnode_embed.so"
    for file, key in ((node, "sha256"), (libcxx, "libcxxSha256"), (embed, "embedSha256")):
        if not file.is_file() or digest(file) != manifest.get(key):
            raise ValueError(f"Missing or changed {file.name}; runtime hash does not match manifest")
    node_elf, cpp_elf, embed_elf = inspect_elf(node), inspect_elf(libcxx), inspect_elf(embed)
    for elf in (node_elf, cpp_elf, embed_elf):
        if elf["machine"] != expected_machine:
            raise ValueError("Runtime ELF architecture does not match the HAP ABI")
    if node_elf["soname"] != "libnode.so" or cpp_elf["soname"] != "libc++_shared.so":
        raise ValueError("Unexpected Node/C++ SONAME")
    if not node_elf["hasPinnedNodeVersion"] or not node_elf["nodeStartExport"]:
        raise ValueError("Pinned Node version string or node::Start export is missing")
    if manifest.get("internalFunctionBinding") != "-Bsymbolic-functions" or \
            node_elf["bindingAnchors"] != ["EVP_DigestInit_ex", "SSL_new", "napi_create_string_utf8", "uv_write"] or \
            node_elf["preemptibleInternalFunctions"] or node_elf["undefinedInternalFunctions"]:
        raise ValueError("Node internal uv/NAPI/OpenSSL function binding is missing or preemptible")
    if node_elf["needed"] != ["libc++_shared.so", "libc.so"] or cpp_elf["needed"] != ["libc.so"]:
        raise ValueError("Unexpected ELF shared dependencies; inspect before packaging")
    if manifest.get("dynamicDependencies") != node_elf["needed"] or manifest.get("libcxxDependencies") != cpp_elf["needed"]:
        raise ValueError("ELF dependencies do not match the provenance manifest")
    if embed_elf["soname"] != "libhdcnode_embed.so" or not embed_elf["hasPinnedNodeVersion"] or \
            embed_elf["embedExports"] != ["hdcctl_node_embed_start", "hdcctl_node_embed_version"]:
        raise ValueError("Matching Node embedding shim entry points/version are missing")
    if embed_elf["needed"] != ["libc++_shared.so", "libc.so", "libnode.so"] or \
            manifest.get("embedDependencies") != embed_elf["needed"] or manifest.get("embeddingAbi") != 1:
        raise ValueError("Unexpected embedding shim dependencies/ABI")
    embed_source = ROOT / "entry/src/main/cpp/agent/embed/hdcctl_node_embed.cpp"
    if digest(embed_source) != manifest.get("embedSourceSha256"):
        raise ValueError("Embedding shim source changed; rebuild before packaging")
    if digest(embed_source.with_name("thread_signal_policy.h")) != manifest.get("embedSignalPolicySha256"):
        raise ValueError("Embedding thread signal policy changed; rebuild before packaging")
    policy = {"ownsProcessState": False, "defaultSignals": False,
              "stdioInitialization": False, "nativeAddons": False,
              "nodeThreadBlocksSigpipe": True,
              "processExit": "stop-environment", "jitless": True}
    if manifest.get("embeddingPolicy") != policy:
        raise ValueError("Embedding process-ownership/exit/addon policy does not match")
    return {"ok": True, "abi": abi, "nodeVersion": NODE_VERSION,
            "nodeSha256": manifest["sha256"], "libcxxSha256": manifest["libcxxSha256"],
            "embedSha256": manifest["embedSha256"],
            "status": manifest["status"], "elf": node_elf}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--abi", choices=ABI, required=True)
    parser.add_argument("--directory", type=Path)
    args = parser.parse_args()
    directory = args.directory or ROOT / "entry/libs" / args.abi
    print(json.dumps(verify_directory(directory, args.abi), indent=2))


if __name__ == "__main__":
    main()

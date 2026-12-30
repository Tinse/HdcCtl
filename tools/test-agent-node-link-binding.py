#!/usr/bin/env python3
"""Real Linux loader/ELF check for the function-binding flag; not a device test."""
import argparse
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-root", type=Path, required=True)
    parser.add_argument("--cc", default="cc")
    parser.add_argument("--ohos-build-root", type=Path)
    args = parser.parse_args()
    args.work_root.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="link-binding-", dir=args.work_root))
    library = """
int uv_write(void) { return 1; }
int napi_create_string_utf8(void) { return 2; }
int SSL_new(void) { return 3; }
int EVP_DigestInit_ex(void) { return 4; }
int binding_probe(void) {
  return uv_write() + napi_create_string_utf8() + SSL_new() + EVP_DigestInit_ex();
}
"""
    executable = """
#include <dlfcn.h>
#include <stdio.h>
int uv_write(void) { return 101; }
int napi_create_string_utf8(void) { return 102; }
int SSL_new(void) { return 103; }
int EVP_DigestInit_ex(void) { return 104; }
int main(int argc, char** argv) {
  if (argc != 3) return 2;
  int values[2];
  for (int i = 0; i < 2; ++i) {
    void* lib = dlopen(argv[i + 1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) return 3;
    int (*run)(void) = (int (*)(void))dlsym(lib, "binding_probe");
    if (!run) return 4;
    values[i] = run();
  }
  printf("normal=%d bound=%d\\n", values[0], values[1]);
  return values[0] == 410 && values[1] == 10 ? 0 : 5;
}
"""
    (work / "library.c").write_text(library)
    (work / "main.c").write_text(executable)
    normal, bound = work / "libnormal.so", work / "libbound.so"
    for output, flags in ((normal, []), (bound, ["-Wl,-Bsymbolic-functions"])):
        subprocess.run([args.cc, "-O0", "-fPIC", "-shared", *flags,
                        str(work / "library.c"), "-o", str(output)], check=True)
    exe = work / "binding-test"
    subprocess.run([args.cc, "-O0", "-rdynamic", str(work / "main.c"), "-ldl", "-o", str(exe)], check=True)
    result = subprocess.run([str(exe), str(normal), str(bound)], check=True, text=True, capture_output=True)
    spec = importlib.util.spec_from_file_location("agent_node_verify", ROOT / "tools/verify-agent-node.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    plain_elf, bound_elf = module.inspect_elf(normal), module.inspect_elf(bound)
    assert len(plain_elf["preemptibleInternalFunctions"]) == 4
    assert bound_elf["preemptibleInternalFunctions"] == []
    report = {"work": str(work), "execution": result.stdout.strip(),
              "plainPreemptible": plain_elf["preemptibleInternalFunctions"],
              "boundPreemptible": bound_elf["preemptibleInternalFunctions"]}
    if args.ohos_build_root:
        report["ohosElfChecks"] = []
        for arch, machine in (("arm64", 183), ("x64", 62)):
            compiler = args.ohos_build_root / ("node-" + module.NODE_VERSION + "-" + arch) / "wrappers/cc"
            pair = []
            for label, flags in (("normal", []), ("bound", ["-Wl,-Bsymbolic-functions"])):
                output = work / ("lib" + arch + "-" + label + ".so")
                subprocess.run([str(compiler), "-O0", "-fPIC", "-shared", *flags,
                                str(work / "library.c"), "-o", str(output)], check=True)
                elf = module.inspect_elf(output)
                assert elf["machine"] == machine
                pair.append(elf["preemptibleInternalFunctions"])
            assert len(pair[0]) == 4 and pair[1] == []
            report["ohosElfChecks"].append({"arch": arch, "normalRelocations": len(pair[0]),
                                          "boundRelocations": len(pair[1])})
    (work / "result.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()

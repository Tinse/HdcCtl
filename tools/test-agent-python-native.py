"""Run the real CPython embedding regressions on Linux / WSL system Python.

Use /usr/bin/python3 tools/test-agent-python-native.py. Requires g++ and matching
Python dev headers, or --include /path/to/extracted/usr/include/python3.x.
This tests the production engine against host CPython; it is not an arm64 run.
"""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import sysconfig
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--include', type=Path)
    args = parser.parse_args()
    if sys.platform != 'linux':
        raise RuntimeError('Run this test in Linux/WSL with /usr/bin/python3; Windows Python is not the phone ABI.')
    version = f'{sys.version_info.major}.{sys.version_info.minor}'
    include = args.include or Path(sysconfig.get_path('include'))
    cached = ROOT / 'shots/python-host-deps/extracted/usr/include' / f'python{version}'
    if not (include / 'Python.h').is_file() and cached.is_dir():
        include = cached
    if not (include / 'Python.h').is_file():
        raise RuntimeError('Matching Python development headers are missing; install python3-dev or use --include.')
    multiarch = sysconfig.get_config_var('MULTIARCH')
    library_dir = Path(sysconfig.get_config_var('LIBDIR'))
    library = library_dir / f'libpython{version}.so.1.0'
    if not library.is_file():
        library = Path('/usr/lib') / multiarch / f'libpython{version}.so.1.0'
    if not library.is_file():
        raise RuntimeError('Matching shared host CPython library was not found.')
    compiler = shutil.which('g++')
    with tempfile.TemporaryDirectory(prefix='hdcctl-python-native-test-') as temp:
        executable = Path(temp) / 'python-engine-test'
        subprocess.run([compiler, '-std=c++17', '-O1', '-g', '-DHDCCTL_HAS_CPYTHON=1',
                        '-DHDCCTL_PYTHON_HOST_TEST=1', '-I' + str(include),
                        '-I' + str(include.parent), '-I' + str(include.parent / multiarch / f'python{version}'),
                        str(ROOT / 'entry/src/main/cpp/agent/python/python_engine.cpp'),
                        str(ROOT / 'entry/src/main/cpp/agent/python/tests/python_engine_test.cpp'),
                        str(library), '-pthread', '-ldl', '-o', str(executable)], check=True)
        subprocess.run([str(executable), str(ROOT / 'entry/src/main/resources/rawfile/agent_python')], check=True, timeout=40)


if __name__ == '__main__':
    main()

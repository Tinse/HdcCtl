# Embedded Python provenance

CPython 3.13.5 headers/modules, the HarmonyOS arm64 `libpython3.13.a`, the standard
library archive and zlib 1.3.1 come from shuwei-ai/swai commit
`cf77620bb6912bea1041b2d3b1082121ff2431d3`.

The exact source paths, lengths and SHA-256 hashes are in
`runtime/python-deps.json`; run `python tools/prepare-agent-python.py` to restore
them or append `--verify` for an offline integrity check. The prep script only
extracts manifest-listed members after matching their hashes.

CPython uses the PSF license and bundled component notices in
`CPython-LICENSE.txt`, `licenses/cpython-3.13.5.txt` and
`licenses/cpython-third-party-3.13.5.rst`. zlib retains its license in `vendor/zlib.h`
and `licenses/zlib-1.3.1.txt`. HdcCtl's wrapper and bootstrap are Apache-2.0.

HdcCtl changes: the `_locale` module is rebuilt without GNU libintl; pure Python
gettext remains available. No libintl, OpenSSL, libffi, pip, ctypes, socket/SSL or
arbitrary downloaded native extensions are linked by this Python target. The
provided Python static archive itself is unmodified and hash-pinned.

Runtime limits: one dedicated interpreter thread, fresh execution globals,
explicit `__workspace__` (process cwd is unchanged), 256 KiB source and 32 KiB
combined UTF-8 output captured at write time. Pure Python bytecode, sleep and
phone-tool waits cooperate with cancellation. Unresponsive C calls and memory
exhaustion are not a security sandbox; a stuck native call prevents another
Python run and may require restarting the app. There is no x86_64 binary, so that
ABI reports unsupported. `SystemExit` is formatted as an execution error and
never passed to `PyErr_Print` or `Py_Finalize`.

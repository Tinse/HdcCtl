"""Verify the default HAP contains the native runtime and no legacy engine payload."""
import sys
import zipfile
from pathlib import Path

path = Path(sys.argv[1])
with zipfile.ZipFile(path) as hap:
    names = hap.namelist()
    if len(names) != len(set(names)):
        raise SystemExit('HAP contains duplicate entries')
    required = ['libs/arm64-v8a/libhdcagent.so', 'libs/x86_64/libhdcagent.so',
                'resources/rawfile/licenses/quickjs-MIT.txt']
    missing = [name for name in required if name not in names]
    forbidden = [name for name in names if name.endswith(('/libnode.so', '/libhdcnode_embed.so')) or
                 name.startswith(('resources/rawfile/agent_bridge/', 'resources/rawfile/agent_python/',
                                  'resources/rawfile/agent-runtime'))]
    if missing or forbidden:
        raise SystemExit(f'Native HAP validation failed: missing={missing}, legacy={forbidden}')
    if b'QuickJS Javascript Engine' not in hap.read(required[-1]):
        raise SystemExit('QuickJS license is missing from HAP')
print('Native HAP payload: PASS')

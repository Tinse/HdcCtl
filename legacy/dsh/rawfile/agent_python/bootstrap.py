# SPDX-License-Identifier: Apache-2.0
# HdcCtl CPython host setup. This is an in-process execution environment, not
# a security sandbox or a promise that arbitrary C extensions can be killed.
import builtins
import io
import json
import os
import sys
import time
import types
import _thread
import _hdcctl_python as _host


class _CapturedStream:
    encoding = 'utf-8'
    errors = 'strict'

    def __init__(self, channel):
        self.channel = channel

    def write(self, text):
        if not isinstance(text, str):
            raise TypeError('write() requires text')
        _host.write(self.channel, text)
        return len(text)

    def flush(self):
        pass

    def isatty(self):
        return False


def _unsupported(*args, **kwargs):
    raise RuntimeError('This operation is unavailable in embedded phone Python. Use hdc.call for phone commands.')


def _call(name, arguments=None):
    """Invoke an existing HdcCtl MCP tool, keeping its original arguments."""
    if not isinstance(name, str) or not isinstance(arguments or {}, dict):
        raise TypeError('hdc.call expects a tool name and argument dict')
    result = json.loads(_host.call(name, json.dumps(arguments or {}, ensure_ascii=False)))
    if result.get('isError'):
        raise RuntimeError(result.get('text') or 'HdcCtl phone tool failed')
    return result


hdc = types.ModuleType('hdc')
hdc.call = _call
hdc.shell = lambda command, timeout_ms=60000: _call('shell', {'command': command, 'timeout_ms': timeout_ms})
hdc.__doc__ = 'HdcCtl authoritative tool bridge; no independent HDC connection.'
sys.modules['hdc'] = hdc

# These operations affect the whole application process or create untracked
# threads. Keep process cwd and termination under the application lifecycle.
os.chdir = _unsupported
os.fchdir = _unsupported
os._exit = _unsupported
os.system = _unsupported
for _name in ('fork', 'forkpty', 'posix_spawn', 'posix_spawnp', 'execv', 'execve', 'execvp', 'execvpe'):
    if hasattr(os, _name):
        setattr(os, _name, _unsupported)
_thread.start_new_thread = _unsupported
if hasattr(_thread, 'start_joinable_thread'):
    _thread.start_joinable_thread = _unsupported
time.sleep = _host.sleep
builtins.input = _unsupported

# Keep tracing installed by the host. Code can still consume memory or remain
# inside a non-cooperative C call; callers must not treat this as isolation.
sys.settrace = _unsupported
sys.setprofile = _unsupported
sys.stdout = _CapturedStream('stdout')
sys.stderr = _CapturedStream('stderr')


def _prepare_run(workspace):
    # Relative filesystem paths intentionally remain process-relative. Provide
    # an explicit root without chdir(), which would alter the embedded Node cwd.
    return {'__name__': '__main__', '__workspace__': workspace, '__builtins__': builtins}

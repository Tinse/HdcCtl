"""Opt-in smoke against a disposable emulator. Uses HDCCTL_ENDPOINT/TOKEN.

Creates a unique test script, increments only its own state, tests cancellation,
and deletes the test script afterwards. Never targets a device automatically.
"""
import json
import os
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from hdcctl_pc.bridge import Bridge, TERMINAL
from hdcctl_pc.server import API, LOCAL
from hdcctl_pc.transport import Phone, data


def main():
    phone = Phone(os.environ['HDCCTL_ENDPOINT'], os.environ['HDCCTL_TOKEN'], 15)
    checks = []
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / 'pc.sqlite3'
        bridge = Bridge(phone, path)
        api = API(bridge)
        tools = api.tools()
        assert {'pc_start', 'pc_cancel', 'phone_create_script', 'phone_screenshot'} <= {t['name'] for t in tools}
        checks.append('live phone discovery and PC tools')
        script = data(api.call('phone_create_script', {'name': 'PC smoke ' + uuid.uuid4().hex[:8],
            'language': 'javascript', 'content': 'const x = await hdc.state.get("n"); await hdc.state.set("n", (x.value || 0) + 1, x.version); console.log("PC_BRIDGE_OK");'}))
        def wait(task_id):
            end = time.monotonic() + 25
            while time.monotonic() < end:
                task = bridge.sync(task_id)
                if task['state'] in TERMINAL:
                    return task
                time.sleep(.2)
            raise AssertionError('Phone task did not settle')
        try:
            task = bridge.start('smoke-start', 'Verify one execution', {'script_id': script['id']})
            task = wait(task['id'])
            assert task['state'] == 'succeeded', task
            assert 'PC_BRIDGE_OK' in task['snapshot']['result']['text']
            assert bridge.store.history(task['id'])
            checks.append('saved JavaScript execution and incremental events')
            same = Bridge(phone, path).start('smoke-start', 'Verify one execution', {'script_id': script['id']})
            assert same['run_id'] == task['run_id']
            state = data(api.call('phone_get_script_state', {'script_id': script['id'], 'key': 'n'}))
            assert state['value'] == 1
            checks.append('restart recovery without duplicate execution')
            slow = bridge.start('smoke-cancel', 'Verify cancellation', {'language': 'javascript',
                'source': 'await new Promise(r => setTimeout(r, 20000)); console.log("unexpected");'})
            bridge.cancel(slow['id'])
            cancelled = wait(slow['id'])
            assert cancelled['state'] == 'cancelled', cancelled
            checks.append('persisted cancellation and phone confirmation')
            image = api.call('phone_screenshot', {'scale': .25})
            assert not image.get('isError'), image
            assert any(c.get('type') == 'image' for c in image['content'])
            checks.append('native MCP image forwarding')
        finally:
            current = data(api.call('phone_get_script', {'id': script['id']}))
            deleted = api.call('phone_delete_script', {'id': script['id'], 'expected_revision': current['revision']})
            assert not deleted.get('isError'), deleted
            checks.append('test script cleanup')
    print(json.dumps({'passed': checks, 'phone_tools': len(tools) - len(LOCAL)}, ensure_ascii=False))


if __name__ == '__main__':
    main()

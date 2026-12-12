"""Basic v2 smoke against a disposable emulator. No device/UI actions are run."""
import argparse
import json
import time
import urllib.request
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--url', default='http://127.0.0.1:18899/mcp')
parser.add_argument('--token', required=True)
parser.add_argument('--report', default='.hvigor/v2-smoke.json')
args = parser.parse_args()
sequence = 0
checks = []


def rpc(method, params):
    global sequence
    sequence += 1
    body = json.dumps(dict(jsonrpc='2.0', id=sequence, method=method, params=params)).encode()
    request = urllib.request.Request(args.url, body, {
        'Content-Type': 'application/json', 'Authorization': 'Bearer ' + args.token})
    with urllib.request.urlopen(request, timeout=25) as response:
        result = json.load(response)
    assert 'error' not in result, result
    return result['result']


def call(tool_name, expect=True, **arguments):
    result = rpc('tools/call', {'name': tool_name, 'arguments': arguments})
    data = result['structuredContent']
    assert data['ok'] == expect, (tool_name, data)
    return data['data'] if expect else data


def terminal(run_id):
    until = time.monotonic() + 20
    while time.monotonic() < until:
        record = call('get_run', run_id=run_id)
        if record['state'] not in ('queued', 'running', 'cancel_requested'):
            return record
        time.sleep(.15)
    raise AssertionError('run did not settle')


tools = {tool['name'] for tool in rpc('tools/list', {})['tools']}
assert {'execute_script', 'get_capabilities', 'apply_script_patch', 'create_schedule',
        'list_occurrences', 'get_script_state'} <= tools
capabilities = call('get_capabilities')
checks.append('MCP discovery and capabilities')

source = ('const old = hdc.state.get("total");\n'
          'const total = hdc.inputs.base + 2;\n'
          'hdc.state.set("total", total, old.version);\n'
          'console.log("total=" + total);\nString(total);')
script = call('create_script', name='V2 基本验收 ' + str(int(time.time())),
              language='javascript', content=source,
              input_schema={'type': 'object', 'properties': {'base': {'type': 'number', 'default': 40}},
                            'required': ['base'], 'additionalProperties': False})
script_id = script['id']
checks.append('saved JavaScript and parameter schema')

execution = dict(script_id=script_id, revision=script['revision'], parameters={'base': 40},
                 idempotency_key='smoke-' + script_id)
run = call('execute_script', **execution)
run_id = run.get('run_id', run.get('id'))
assert run_id, run
result = terminal(run_id)
assert result['state'] == 'succeeded', result
assert json.loads(result['result']['text'])['value'] == '42', result
assert 'source' not in result['request'], result
assert call('get_script_state', script_id=script_id, key='total')['value'] == 42
again = call('execute_script', **execution)
assert again.get('run_id', again.get('id')) == run_id, again
assert call('get_script_state', script_id=script_id, key='total')['version'] == 1
checks.append('saved run, inputs, persistent numeric state, idempotency and run result')

updated = call('update_script', id=script_id, expected_revision=script['revision'],
               name=script['name'] + ' 已改名')
assert updated['revision'] > script['revision']
conflict = call('update_script', expect=False, id=script_id,
                expected_revision=script['revision'], content='0')
assert 'CONFLICT' in conflict['code'] or 'CONFLICT' in conflict['message'], conflict
checks.append('rename and stale revision rejection')

slow = call('execute_script', language='javascript',
            source='await new Promise(resolve => setTimeout(resolve, 60000)); "late";', timeout_ms=90000)
slow_id = slow.get('run_id', slow.get('id'))
call('cancel_run', run_id=slow_id)
assert terminal(slow_id)['state'] == 'cancelled'
checks.append('cancel asynchronous JavaScript')

schedule = call('create_schedule', name='V2 禁用计划验收', script_id=script_id,
                script_revision=updated['revision'], parameters={'base': 40},
                due_at=int(time.time() * 1000) + 3600000, hdc_port=5555, enabled=False)
assert schedule['state'] == 'disabled', schedule
schedule = call('delete_schedule', id=schedule['id'], expected_revision=schedule['revision'])
assert schedule['state'] == 'deleted', schedule
checks.append('create/read/delete disabled one-shot schedule without running it')

trashed = call('trash_script', id=script_id, expected_revision=updated['revision'])
assert trashed['deleted_at'] > 0
restored = call('restore_script', id=script_id, expected_revision=trashed['revision'])
assert restored['deleted_at'] == 0
assert call('get_script_state', script_id=script_id, key='total')['value'] == 42
checks.append('trash, restore and retained state')

report = dict(checks=checks, script_id=script_id, script_name=restored['name'],
              run_id=run_id, tool_count=len(tools), capabilities=capabilities)
Path(args.report).write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding='utf-8')
print(json.dumps({'passed': checks, 'tool_count': len(tools), 'report': args.report}, ensure_ascii=False))

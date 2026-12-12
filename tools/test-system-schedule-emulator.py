"""Register and cancel a harmless snapshot on a disposable emulator.

Requires a running emulator. Replaces its clipboard and restarts the app. Only the
uniquely named test script and the schedule created by this test are removed.
No scheduled device action is requested; this is not a timing or HDC test.
"""
import argparse
import json
import re
import time
from pathlib import Path
from importlib.machinery import SourceFileLoader

base = SourceFileLoader('mcp_scripts', str(Path(__file__).with_name('test-mcp-scripts.py'))).load_module()
p = argparse.ArgumentParser()
p.add_argument('--device', required=True)
p.add_argument('--hdc', required=True)
p.add_argument('--disposable-emulator', required=True, action='store_true')
p.add_argument('--local-port', type=int, default=18905)
p.add_argument('--callback', action='store_true', help='after the due time, ask the emulator system to trigger the sole registered test task')
args = p.parse_args()
args.mcp_port = 8899
t = base.McpScriptTest(args)
out = Path(__file__).resolve().parents[1] / 'shots' / 'system-schedule'
out.mkdir(parents=True, exist_ok=True)
schedule_created = False
failure = None

def tap_node(node, long=False):
    x1,y1,x2,y2 = map(int, re.findall(r'-?\d+', node['bounds']))
    operation = 'longClick' if long else 'click'
    t.hdc('shell', f'uitest uiInput {operation} {(x1+x2)//2} {(y1+y2)//2}')
    time.sleep(.4)

def scroll_down():
    t.hdc('shell', 'uitest uiInput swipe 35 1450 35 700 900')
    time.sleep(.3)

def seek(control, upward):
    for _ in range(8):
        if any(n.get('id') == control and n.get('visible') == 'true' for n in t.nodes()): return
        if upward: t.hdc('shell', 'uitest uiInput swipe 35 700 35 1450 900')
        else: scroll_down()
        time.sleep(.3)
    raise AssertionError('control not found after scrolling: ' + control)

try:
    t.hdc('shell', 'aa force-stop com.gtc.hdcctl')
    t.hdc('shell', 'aa start -a EntryAbility -b com.gtc.hdcctl')
    time.sleep(2)
    t.start_mcp()
    t.baseline = t.metadata(t.call('list_scripts')['scripts'])
    script = t.create('-schedule', '6 * 7')
    print('PASS test script created', flush=True)
    # Set a syntactically valid test port without attempting a device connection.
    t.rpc('tools/call', {'name':'clipboard_set', 'arguments':{'text':'12345'}})
    t.tap('设备')
    nodes = t.nodes()
    inputs = [n for n in nodes if n.get('hint') == '无线调试端口' or n.get('placeholder') == '无线调试端口']
    if not inputs:
        inputs = [n for n in nodes if n.get('type') == 'TextInput' and n.get('visible') == 'true']
    if not inputs:
        raise AssertionError('wireless port input not found')
    tap_node(inputs[0], True)
    if any(n.get('text') == '全选' and n.get('visible') == 'true' for n in t.nodes()): t.tap('全选')
    t.tap('粘贴')
    t.hdc('shell', 'uitest uiInput keyEvent Back')
    t.show_library()
    scroll_down()
    t.tap('script-open-' + script['id'], 'id')
    if any(n.get('text') == '放弃修改' and n.get('visible') == 'true' for n in t.nodes()): t.tap('放弃修改')
    for _ in range(5):
        current = t.nodes()
        if any(n.get('id') == 'schedule-create' and n.get('visible') == 'true' for n in current): break
        scroll_down()
    t.tap('schedule-refresh', 'id')
    time.sleep(.5)
    count_text = t.find('schedule-system-count', 'id').get('text', '')
    if args.callback and count_text != '系统中已注册：0 项':
        raise AssertionError('callback test requires zero registered jobs: ' + count_text)
    if args.callback:
        t.rpc('tools/call', {'name':'clipboard_set', 'arguments':{'text':'1'}})
        tap_node(t.find('schedule-minutes', 'id'), True)
        if any(n.get('text') == '全选' and n.get('visible') == 'true' for n in t.nodes()): t.tap('全选')
        t.tap('粘贴')
        t.hdc('shell', 'uitest uiInput keyEvent Back')
    t.tap('schedule-create', 'id')
    submitted = time.monotonic()
    schedule_created = True  # A failed/ambiguous registration can still leave a record.
    time.sleep(1)
    # Search the entire layout; feedback may be above the current viewport.
    for _ in range(6):
        t.hdc('shell', 'uitest uiInput swipe 35 700 35 1450 1200')
        time.sleep(.3)
        if any(n.get('id') == 'script-feedback' and n.get('visible') == 'true' for n in t.nodes()): break
    feedback = t.find('script-feedback', 'id').get('text', '')
    print('registration feedback: ' + feedback, flush=True)
    if '已提交系统' not in feedback:
        raise AssertionError('system registration failed: ' + feedback)
    for _ in range(5):
        if any(n.get('id','').startswith('schedule-cancel-' + script['id'] + '-') and n.get('visible') == 'true' for n in t.nodes()): break
        scroll_down()
    cancel_id = next(n['id'] for n in t.nodes() if n.get('id','').startswith('schedule-cancel-' + script['id'] + '-') and n.get('visible') == 'true')
    remove_id = cancel_id.replace('schedule-cancel-', 'schedule-remove-', 1)
    state_id = cancel_id.replace('schedule-cancel-', 'schedule-state-', 1)
    if args.callback:
        print('Waiting until the test task is due before asking the system for its callback.', flush=True)
        while time.monotonic() - submitted < 65:
            time.sleep(min(10, 65 - (time.monotonic() - submitted)))
        # Refresh and verify that no other job was registered before the system-wide trigger.
        seek('schedule-refresh', True)
        t.tap('schedule-refresh', 'id'); time.sleep(.5)
        count_text = t.find('schedule-system-count', 'id').get('text', '')
        seek(state_id, False)
        state = t.find(state_id, 'id').get('text', '')
        if 'pending' in state:
            if count_text != '系统中已注册：1 项':
                raise AssertionError('callback test no longer has exactly one registered job: ' + count_text)
            response = t.hdc('shell', "hidumper -s 1904 -a '-t com.gtc.hdcctl ScriptWorkAbility'")
            (out / 'callback-command.txt').write_text(response, encoding='utf-8')
        for _ in range(10):
            time.sleep(2)
            seek('schedule-refresh', True)
            t.tap('schedule-refresh', 'id'); time.sleep(.4)
            seek(state_id, False)
            state = t.find(state_id, 'id').get('text', '')
            if 'failed' in state or 'completed' in state or 'missed' in state: break
        if 'failed' not in state:
            raise AssertionError('callback did not record expected failure for unavailable local HDC: ' + state)
        message_id = cancel_id.replace('schedule-cancel-', 'schedule-message-', 1)
        seek(message_id, False)
        detail = t.find(message_id, 'id').get('text', '')
        if not any(word in detail for word in ('密钥', '连接', '锁屏', '屏幕已锁定')):
            raise AssertionError('unexpected callback failure: ' + detail)
        print('PASS system callback reached the headless executor and recorded a failure', flush=True)
    else:
        t.tap(cancel_id, 'id')
        time.sleep(.5)
    seek(remove_id, False)
    t.tap(remove_id, 'id')
    schedule_created = False
    print('PASS system registration and record removal' + ('' if args.callback else ' after cancellation'), flush=True)
except Exception as e:
    failure = str(e)
    print('FAIL ' + failure, flush=True)
finally:
    if schedule_created:
        try:
            for _ in range(6):
                matches = [n['id'] for n in t.nodes() if n.get('id','').startswith('schedule-cancel-' + script['id'] + '-') and n.get('visible') == 'true']
                removals = [n['id'] for n in t.nodes() if n.get('id','').startswith('schedule-remove-' + script['id'] + '-') and n.get('visible') == 'true']
                if matches:
                    t.tap(matches[0], 'id'); time.sleep(.5)
                    removals = [matches[0].replace('schedule-cancel-', 'schedule-remove-', 1)]
                if removals:
                    t.tap(removals[0], 'id'); schedule_created = False; break
                scroll_down()
        except Exception as e:
            print('Schedule cleanup requires inspection: ' + str(e), flush=True)
    t.cleanup()
    (out / 'result.json').write_text(json.dumps({'failure':failure,'schedule_cleanup_pending':schedule_created,
        'cleanup_errors':t.cleanup_errors},ensure_ascii=False,indent=2),encoding='utf-8')
if failure or t.cleanup_errors: raise SystemExit(1)

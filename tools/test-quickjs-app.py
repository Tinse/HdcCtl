"""Disposable-emulator UI smoke test. Uses the simulator clipboard and MCP.

Does not save a script or make HDC device actions. Existing script data stays in
place. Run only against a test emulator; clipboard contents are replaced.
"""
import argparse
import concurrent.futures
import json
import re
import subprocess
import time
import urllib.request
from pathlib import Path

p = argparse.ArgumentParser()
p.add_argument('--hdc', required=True)
p.add_argument('--device', required=True)
p.add_argument('--disposable-emulator', action='store_true', required=True)
p.add_argument('--mcp-only', action='store_true')
p.add_argument('--capsule-debug', action='store_true', help='test resume from PiP on an enabled disposable emulator')
a = p.parse_args()
out = Path(__file__).resolve().parents[1] / 'shots' / 'quickjs-app'
out.mkdir(parents=True, exist_ok=True)
report = out / ('mcp-result.json' if a.mcp_only else ('capsule-result.json' if a.capsule_debug else 'result.json'))
report.unlink(missing_ok=True)

def run(*args):
    proc = subprocess.run([a.hdc, '-t', a.device, *args], capture_output=True, text=True,
                          encoding='utf-8', errors='replace', timeout=40)
    if proc.returncode:
        raise RuntimeError(proc.stdout + proc.stderr)
    return proc.stdout

def nodes():
    run('shell', 'uitest dumpLayout -p /data/local/tmp/hdcctl-js-layout.json')
    run('file', 'recv', '/data/local/tmp/hdcctl-js-layout.json', str(out / 'layout.json'))
    def walk(n):
        yield n.get('attributes', {})
        for child in n.get('children', []):
            yield from walk(child)
    return list(walk(json.loads((out / 'layout.json').read_text(encoding='utf-8'))))

def find(key, value):
    matches = [n for n in nodes() if n.get(key) == value and n.get('visible') == 'true']
    if not matches:
        raise AssertionError('missing visible control: ' + value)
    return matches[-1]

def tap(key, value):
    n = find(key, value)
    x1, y1, x2, y2 = map(int, re.findall(r'\d+', n['bounds']))
    run('shell', f'uitest uiInput click {(x1+x2)//2} {(y1+y2)//2}')
    time.sleep(.4)

def clipboard(text):
    body = {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call',
            'params': {'name': 'clipboard_set', 'arguments': {'text': text}}}
    request = urllib.request.Request('http://127.0.0.1:18899/mcp',
        data=json.dumps(body).encode(), headers={'Content-Type': 'application/json', 'Authorization': 'Bearer ' + token})
    with urllib.request.urlopen(request, timeout=15) as response:
        result = json.load(response)
    if result['result']['isError']:
        raise AssertionError('clipboard tool failed')

def mcp_call(name, arguments):
    body = {'jsonrpc': '2.0', 'id': 7, 'method': 'tools/call',
            'params': {'name': name, 'arguments': arguments}}
    request = urllib.request.Request('http://127.0.0.1:18899/mcp',
        data=json.dumps(body).encode(), headers={'Content-Type': 'application/json', 'Authorization': 'Bearer ' + token})
    with urllib.request.urlopen(request, timeout=20) as response:
        return json.load(response)['result']

def fill(code):
    clipboard(code)
    run('shell', 'uitest uiInput swipe 35 700 35 1450 1200')
    time.sleep(.3)
    n = find('id', 'script-content')
    x1, y1, x2, y2 = map(int, re.findall(r'\d+', n['bounds']))
    run('shell', f'uitest uiInput longClick {(x1+x2)//2} {(y1+y2)//2}')
    time.sleep(.4)
    if n.get('text'):
        tap('text', '全选')
    tap('text', '粘贴')
    run('shell', 'uitest uiInput keyEvent Back')
    time.sleep(.3)
    assert find('id', 'script-content')['text'] == code

def scroll_down():
    run('shell', 'uitest uiInput swipe 35 1450 35 800 900')
    time.sleep(.3)

forwarded = False
started_service = False
try:
    run('shell', 'aa start -a EntryAbility -b com.gtc.hdcctl')
    time.sleep(4)
    tap('text', '自动化')
    tap('text', 'MCP')
    if any(n.get('text') == '启动服务' and n.get('visible') == 'true' for n in nodes()):
        tap('text', '启动服务')
        started_service = True
    token = next(n['text'] for n in nodes() if re.fullmatch(r'\d{6}', n.get('text', '')))
    assert 'tcp:18899' not in run('fport', 'ls'), 'test forwarding port is already owned'
    run('fport', 'tcp:18899', 'tcp:8899')
    forwarded = True
    request = urllib.request.Request('http://127.0.0.1:18899/mcp',
        data=json.dumps({'jsonrpc':'2.0','id':8,'method':'tools/list'}).encode(),
        headers={'Content-Type':'application/json','Authorization':'Bearer ' + token})
    with urllib.request.urlopen(request, timeout=15) as response:
        names = {item['name'] for item in json.load(response)['result']['tools']}
    assert 'find_image' in names, 'image match tool not advertised'
    assert 'check_javascript' in names, 'syntax check tool not advertised'
    start = time.monotonic()
    checked = mcp_call('check_javascript', {'script':'await deviceCall("wait", {ms:10000}); while (true) {}'})
    assert not checked['isError'] and time.monotonic() - start < 3, 'syntax check executed code or failed'
    invalid = mcp_call('check_javascript', {'script':'const a = 1;\nconst = 2;'})
    assert invalid['isError'] and 'script.js:2' in str(invalid), 'syntax error line missing'
    failure = mcp_call('run_javascript', {'script':'const a = 1;\nthrow new Error("debug-line");', 'timeout_ms':5000})
    assert failure['isError'] and 'debug-line' in str(failure) and 'script.js:2' in str(failure), 'runtime stack line missing'
    start = time.monotonic()
    timer = mcp_call('run_javascript', {'script':'await new Promise(r => setTimeout(r, 150, 42))', 'timeout_ms':5000})
    assert not timer['isError'] and '42' in str(timer) and time.monotonic()-start >= .1, 'timer did not wait or return the value'
    cancelled_timer = mcp_call('run_javascript', {'script': 'let id=setTimeout(()=>{throw Error("cancel failed")}, 5); clearTimeout(id); 7', 'timeout_ms':5000})
    assert not cancelled_timer['isError'] and '7' in str(cancelled_timer), 'clearTimeout failed'
    timer_timeout = mcp_call('run_javascript', {'script':'await new Promise(r => setTimeout(r, 5000))', 'timeout_ms':150})
    assert timer_timeout['isError'] and '超时' in str(timer_timeout), 'timer ignored script timeout'
    async_error = mcp_call('run_javascript', {'script':'setTimeout(async ()=>{await new Promise(r=>setTimeout(r, 10)); throw Error("timer async failure")}, 10)', 'timeout_ms':5000})
    assert async_error['isError'] and 'timer async failure' in str(async_error), 'async timer failure was lost'
    interval = mcp_call('run_javascript', {'script':'let n=0; await new Promise(r=>{let id=setInterval(x=>{n+=x; if(n===6){clearInterval(id); r()}},20,2)}); n', 'timeout_ms':5000})
    assert not interval['isError'] and '"value":"6"' in interval['content'][0]['text'], 'interval self-cancellation failed'
    interval_error = mcp_call('run_javascript', {'script':'setInterval(()=>{throw Error("interval failure")},10)', 'timeout_ms':5000})
    assert interval_error['isError'] and 'interval failure' in str(interval_error), 'interval exception lost'
    interval_timeout = mcp_call('run_javascript', {'script':'setInterval(()=>{},5)', 'timeout_ms':150})
    assert interval_timeout['isError'] and '超时' in str(interval_timeout), 'interval ignored script timeout'
    response = mcp_call('run_javascript', {'script': 'console.log("mcp-log"); 3 * 7', 'timeout_ms': 5000})
    assert not response['isError'] and 'mcp-log' in str(response) and '21' in str(response)
    response = mcp_call('run_javascript', {'script': 'deviceCall("run_javascript", {})', 'timeout_ms': 5000})
    assert response['isError'] and '嵌套' in str(response)
    remote_pause = mcp_call('run_javascript', {'script':'debugPause("remote", {n:42})', 'timeout_ms':5000})
    assert remote_pause['isError'] and '编辑器' in str(remote_pause), 'headless breakpoint must fail instead of hanging'
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        first = pool.submit(mcp_call, 'run_javascript',
            {'script': 'deviceCall("wait", {ms: 3000})', 'timeout_ms': 10000})
        time.sleep(.8)
        second = pool.submit(mcp_call, 'run_javascript', {'script': '42', 'timeout_ms': 5000})
        busy = second.result(timeout=15)
        finished = first.result(timeout=15)
    assert busy['isError'] and '已有' in str(busy), 'concurrent execution was not rejected'
    assert not finished['isError'], 'first execution did not finish'
    timed = mcp_call('run_javascript', {'script': 'while (true) {}', 'timeout_ms': 150})
    assert timed['isError'] and '超时' in str(timed), 'execution timeout was not reported'
    start = time.monotonic()
    timed_wait = mcp_call('run_javascript', {'script': 'deviceCall("wait", {ms: 8000})', 'timeout_ms': 500})
    elapsed = time.monotonic() - start
    assert timed_wait['isError'] and '超时' in str(timed_wait), 'waiting script timeout not reported'
    assert elapsed < 3, f'wait ignored script timeout: {elapsed:.2f}s'
    after = mcp_call('run_javascript', {'script': '42', 'timeout_ms': 5000})
    assert not after['isError'] and '42' in str(after), 'executor did not recover after timeout'
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(mcp_call, 'run_javascript',
            {'script': 'deviceCall("wait", {ms: 10000})', 'timeout_ms': 120000})
        time.sleep(1)
        stopped_at = time.monotonic()
        tap('text', '停止服务')
        try:
            pending.result(timeout=5)
        except concurrent.futures.TimeoutError:
            raise AssertionError('MCP stop did not release the running request')
        except Exception:
            # Stopping the server closes the client connection.
            pass
    tap('text', '启动服务')
    # The token can change on server restart; always read it again.
    token = next(n['text'] for n in nodes() if re.fullmatch(r'\d{6}', n.get('text', '')))
    recovered = mcp_call('run_javascript', {'script': '43', 'timeout_ms': 5000})
    assert not recovered['isError'] and '43' in str(recovered), 'executor remained busy after MCP stop'
    assert time.monotonic() - stopped_at < 8, 'executor recovery after MCP stop was too slow'
    print('PASS MCP JavaScript execution and nested-call rejection', flush=True)
    print('PASS concurrent JavaScript execution rejected', flush=True)
    print('PASS MCP JavaScript timeout', flush=True)
    print('PASS wait cancellation and executor recovery', flush=True)
    print('PASS MCP stop and executor recovery', flush=True)
    if a.mcp_only:
        report.write_text(json.dumps({'passed': ['find_image schema', 'compile-only syntax check', 'syntax and runtime error lines', 'setTimeout and clearTimeout', 'timer timeout', 'async timer error', 'setInterval self-clear', 'interval error and timeout', 'MCP JavaScript', 'nested rejection', 'concurrency', 'timeout', 'wait timeout recovery', 'MCP stop recovery'],
            'device': a.device}, ensure_ascii=False, indent=2), encoding='utf-8')
        raise SystemExit(0)
    tap('text', '脚本')
    run('shell', 'uitest uiInput swipe 35 700 35 1450 1200')
    for code, expected in [('const a = 1;\nconst = 2;', 'script.js:2'),
                           ('await deviceCall("wait", {ms: 10000}); while (true) {}', '语法检查通过；脚本未执行')]:
        fill(code)
        for _ in range(5):
            if any(n.get('id') == 'script-check-js' and n.get('visible') == 'true' for n in nodes()): break
            scroll_down()
        tap('id', 'script-check-js')
        for _ in range(5):
            run('shell', 'uitest uiInput swipe 35 700 35 1450 1200')
            time.sleep(.3)
            if any(n.get('id') == 'script-feedback' and n.get('visible') == 'true' for n in nodes()): break
        assert expected in find('id', 'script-feedback')['text'], 'syntax check feedback missing: ' + expected
        print('PASS editor syntax check: ' + expected, flush=True)
    marker = 'qjs' + str(time.time_ns())
    if a.capsule_debug:
        tag = marker + '-capsule'
        fill(f'debugPause("capsule-check", {{secret:"test-only"}}); console.log("{tag}-resumed"); 7')
        scroll_down(); tap('id', 'script-run-js')
        for _ in range(6):
            if any(n.get('id') == 'script-debug-snapshot' and n.get('visible') == 'true' for n in nodes()): break
            run('shell', 'uitest uiInput swipe 35 700 35 1450 900'); time.sleep(.3)
        find('id', 'script-debug-snapshot')
        run('shell', 'uitest uiInput keyEvent Home')
        for _ in range(10):
            current = nodes()
            if any(n.get('id') == 'hdcctlCapsuleContinue' and n.get('visible') == 'true' for n in current): break
            time.sleep(.5)
        task = find('id', 'hdcctlCapsuleTask')['text']
        assert '暂停' in task and 'test-only' not in task, 'capsule should show paused status without variables'
        tap('id', 'hdcctlCapsuleContinue')
        for _ in range(12):
            logs = run('shell', 'hilog -x | grep JSAPP | tail -n 100')
            if tag + '-resumed' in logs: break
            time.sleep(.4)
        assert tag + '-resumed' in logs, 'capsule continue did not resume the script'
        print('PASS capsule resumes paused script while app is backgrounded', flush=True)
        run('shell', 'aa start -a EntryAbility -b com.gtc.hdcctl'); time.sleep(2)
        tap('text', '自动化'); tap('text', '脚本')
    for action in ('continue', 'stop'):
        tag = marker + '-debug-' + action
        fill(f'console.log("{tag}-before"); debugPause("checkpoint", {{count:42}}); console.log("{tag}-after")')
        scroll_down()
        tap('id', 'script-run-js')
        for _ in range(6):
            visible = [n for n in nodes() if n.get('id') == 'script-debug-snapshot' and n.get('visible') == 'true']
            if visible: break
            run('shell', 'uitest uiInput swipe 35 700 35 1450 900'); time.sleep(.3)
        snapshot = find('id', 'script-debug-snapshot')['text']
        assert 'checkpoint' in snapshot and '42' in snapshot, 'debug variables were not displayed'
        logs = run('shell', 'hilog -x | grep JSAPP | tail -n 100')
        assert tag + '-after' not in logs, 'script passed the pause without user action'
        if action == 'continue':
            tap('id', 'script-debug-continue')
        else:
            scroll_down()
            tap('text', '停止')
        time.sleep(1)
        logs = run('shell', 'hilog -x | grep JSAPP | tail -n 100')
        assert (tag + '-after' in logs) == (action == 'continue'), 'unexpected breakpoint continuation'
        print('PASS breakpoint ' + action, flush=True)
    fill(f'console.log("{marker}-live-before"); await new Promise(r => setTimeout(r, 10000)); console.log("{marker}-live-after")')
    scroll_down()
    tap('id', 'script-run-js')
    live_seen = False
    for _ in range(8):
        time.sleep(.25)
        logs = run('shell', 'hilog -x | grep JSAPP | tail -n 100')
        if marker + '-live-before' in logs:
            assert marker + '-live-after' not in logs, 'log was not observed before the wait completed'
            live_seen = True
            break
    assert live_seen, 'live log did not appear while the script was running'
    tap('text', '停止')
    time.sleep(.6)
    logs = run('shell', 'hilog -x | grep JSAPP | tail -n 100')
    assert marker + '-live-after' not in logs, 'stop did not prevent the later log'
    print('PASS live log appears before timer and stop prevents later output', flush=True)
    for code, expected in [
        (f'"{marker}-value-" + (6 * 7)', marker + '-value-42'),
        (f'"{marker}-tool-" + (await deviceCall("wait", {{ms: 50}})).text', marker + '-tool-waited 50ms'),
        (f'console.log("{marker}-log", 42); 1', marker + '-log 42'),
        (f'throw new Error("{marker}-failure")', marker + '-failure'),
    ]:
        fill(code)
        scroll_down()
        tap('id', 'script-run-js')
        time.sleep(2)
        logs = run('shell', 'hilog -x | grep JSAPP | tail -n 100')
        assert expected in logs, 'expected script result absent: ' + expected
        print('PASS ' + expected, flush=True)
    report.write_text(json.dumps({'passed': ['editor syntax check', 'syntax and runtime error lines', 'breakpoint snapshot, continue and stop', 'headless breakpoint rejection', 'timer and clear', 'timer timeout', 'live log and timer stop', 'MCP JavaScript', 'nested rejection', 'value', 'MCP wait', 'console log', 'error'] + (['capsule debug resume'] if a.capsule_debug else []),
        'device': a.device}, ensure_ascii=False, indent=2), encoding='utf-8')
except Exception as error:
    report.write_text(json.dumps({'device':a.device, 'error':type(error).__name__ + ': ' + str(error)},
                                 ensure_ascii=False, indent=2), encoding='utf-8')
    raise
finally:
    if a.capsule_debug:
        try:
            run('shell', 'aa start -a EntryAbility -b com.gtc.hdcctl'); time.sleep(1)
            if any(n.get('id') == 'script-debug-snapshot' and n.get('visible') == 'true' for n in nodes()):
                scroll_down(); tap('text', '停止')
        except Exception as error:
            print('Paused script cleanup may require inspection: ' + type(error).__name__, flush=True)
    if forwarded:
        try:
            run('fport', 'rm', 'tcp:18899', 'tcp:8899')
        except Exception:
            pass
    if started_service:
        try:
            tap('text', 'MCP')
            tap('text', '停止服务')
        except Exception as error:
            print('MCP cleanup failed: ' + type(error).__name__, flush=True)
    (out / 'layout.json').unlink(missing_ok=True)
    try:
        run('shell', 'rm /data/local/tmp/hdcctl-js-layout.json')
    except Exception:
        pass

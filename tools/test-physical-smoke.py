"""Non-destructive HdcCtl smoke test after a verified physical-device update.

Requires the bundle updateTime observed *before* installation. Does not save,
delete or execute device-action scripts; does not change AI configuration or the
clipboard. UI layout and pairing code stay in memory and are not written to the
report. A temporary MCP service/forward started here is stopped on exit.
"""
import argparse
import base64
import concurrent.futures
import io
import json
import re
import socket
import subprocess
import time
import urllib.request
import uuid
from pathlib import Path
from PIL import Image

p = argparse.ArgumentParser()
p.add_argument('--device', required=True)
p.add_argument('--hdc', required=True)
p.add_argument('--previous-update-time', required=True, type=int)
p.add_argument('--local-port', type=int, default=18917)
a = p.parse_args()
if not 1024 <= a.local_port <= 65535:
    p.error('local port must be between 1024 and 65535')

bundle = 'com.gtc.hdcctl'
remote_layout = '/data/local/tmp/hdcctl-smoke-' + uuid.uuid4().hex + '.json'
report_path = Path(__file__).resolve().parents[1] / 'shots' / 'physical-smoke' / 'result.json'
report_path.parent.mkdir(parents=True, exist_ok=True)
passed, notes, cleanup_errors = [], [], []
token = ''
started_service = False
forwarded = False
went_home = False
error = None

def hdc(*args):
    result = subprocess.run([a.hdc, '-t', a.device, *args], capture_output=True, text=True,
                            encoding='utf-8', errors='replace', timeout=45)
    output = result.stdout + result.stderr
    if result.returncode or '[Fail]' in output or re.search(r'(?i)error:\s*failed', output):
        raise RuntimeError('HDC command failed')
    return output

def nodes():
    hdc('shell', 'uitest dumpLayout -p ' + remote_layout)
    raw = hdc('shell', 'cat ' + remote_layout)
    def walk(node):
        yield node.get('attributes', {})
        for child in node.get('children', []): yield from walk(child)
    return list(walk(json.loads(raw)))

def find(key, value):
    matches = [n for n in nodes() if n.get(key) == value and n.get('visible') == 'true']
    if not matches: raise AssertionError('UI control unavailable: ' + value)
    return matches[-1]

def tap(key, value):
    node = find(key, value)
    left, top, right, bottom = map(int, re.findall(r'-?\d+', node['bounds']))
    hdc('shell', f'uitest uiInput click {(left+right)//2} {(top+bottom)//2}')
    time.sleep(.5)

def rpc(method, params=None):
    body = {'jsonrpc':'2.0','id':1,'method':method}
    if params is not None: body['params'] = params
    request = urllib.request.Request(f'http://127.0.0.1:{a.local_port}/mcp',
        data=json.dumps(body).encode(), headers={'Content-Type':'application/json','Authorization':'Bearer '+token})
    with urllib.request.urlopen(request, timeout=30) as response:
        result = json.load(response)
    if 'error' in result: raise AssertionError('MCP request rejected: ' + method)
    return result['result']

def call(name, arguments):
    result = rpc('tools/call', {'name':name,'arguments':arguments})
    return result, '\n'.join(item.get('text','') for item in result.get('content',[]) if item.get('type') == 'text')

def check(label, condition):
    if not condition: raise AssertionError(label)
    passed.append(label)
    print('PASS ' + label, flush=True)

try:
    raw = hdc('shell', 'bm dump -n ' + bundle)
    info = json.loads(raw[raw.index('{'):])
    update = int(info.get('updateTime', 0))
    check('installed bundle has a newer update time', update > a.previous_update_time)
    check('installed bundle contains scheduled extension', any(
        'ScriptWorkAbility' in json.dumps(item, ensure_ascii=False)
        for item in info.get('hapModuleInfos', [])))
    hdc('shell', 'aa start -a EntryAbility -b ' + bundle)
    time.sleep(3)
    tap('text', '自动化'); tap('text', 'MCP')
    current = nodes()
    if any(n.get('text') == '启动服务' and n.get('visible') == 'true' for n in current):
        tap('text', '启动服务'); started_service = True
    current = nodes()
    matches = [n.get('text','') for n in current if n.get('visible') == 'true' and re.fullmatch(r'\d{6}', n.get('text',''))]
    if not matches: raise AssertionError('MCP pairing code is not visible')
    token = matches[0]
    if re.search(r'(?<!\d)tcp:' + str(a.local_port) + r'(?!\d)', hdc('fport','ls')):
        raise RuntimeError('test forwarding port is already in use')
    with socket.socket() as probe:
        probe.bind(('127.0.0.1', a.local_port))
    hdc('fport', f'tcp:{a.local_port}', 'tcp:8899'); forwarded = True
    definitions = rpc('tools/list').get('tools', [])
    names = {item.get('name') for item in definitions}
    check('MCP advertises native script and device tools',
          {'run_javascript','check_javascript','list_scripts','device_info','get_ui_tree'} <= names)
    result, text = call('check_javascript', {'script':'await new Promise(r => setTimeout(r, 20))'})
    check('JavaScript syntax check succeeds without execution', not result.get('isError') and json.loads(text).get('ok'))
    result, text = call('run_javascript', {'script':'await new Promise(r => setTimeout(r, 50, 42))','timeout_ms':5000})
    check('native QuickJS and timer execute on arm64', not result.get('isError') and json.loads(text).get('value') == '42')
    result, text = call('list_scripts', {})
    check('saved-script library is readable', not result.get('isError') and isinstance(json.loads(text).get('scripts'),list))
    result, _ = call('device_info', {})
    if result.get('isError'):
        notes.append('app-side wireless HDC connection unavailable or not authorized; device operations not verified')
    else:
        check('app-side wireless HDC device info', True)
        result, _ = call('get_ui_tree', {})
        check('app-side HDC can read foreground UI tree', not result.get('isError'))
        shot, _ = call('screenshot', {'scale': 1})
        images = [item for item in shot.get('content', []) if item.get('type') == 'image']
        check('MCP screenshot returns an image', not shot.get('isError') and len(images) > 0)
        with Image.open(io.BytesIO(base64.b64decode(images[0]['data'], validate=True))) as img:
            check('screenshot decodes at physical screen resolution', img.width > 500 and img.height > 500)
            x, y = img.width // 3, img.height // 5
            crop = img.crop((x, y, x + 80, y + 60)).convert('RGB')
            buffer = io.BytesIO()
            crop.save(buffer, format='PNG')
            template = base64.b64encode(buffer.getvalue()).decode('ascii')
        matched, text = call('find_image', {'template_base64': template, 'threshold': 0.85,
                                           'x': x, 'y': y, 'width': 80, 'height': 60})
        check('screen image matching finds a screenshot region',
              not matched.get('isError') and json.loads(text).get('found') is True)
        recognized, text = call('screen_ocr', {})
        parsed = json.loads(text) if not recognized.get('isError') else {}
        check('on-device OCR recognizes visible screen text',
              not recognized.get('isError') and len(parsed.get('text', '').strip()) > 0)
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        started = time.monotonic()
        pending = pool.submit(call, 'run_javascript', {
            'script': 'await new Promise(r => setTimeout(r, 3000, 42))', 'timeout_ms': 12000})
        time.sleep(.5)
        hdc('shell', 'uitest uiInput keyEvent Home')
        went_home = True
        result, text = pending.result(timeout=20)
        elapsed = time.monotonic() - started
        check('three-second JavaScript timer completes after switching to Home',
              not result.get('isError') and json.loads(text).get('value') == '42' and elapsed < 10)
    hdc('shell', 'aa start -a EntryAbility -b ' + bundle)
    went_home = False
    time.sleep(1)
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        started = time.monotonic()
        pending = pool.submit(call, 'run_javascript', {
            'script': 'await new Promise(r => setTimeout(r, 10000, 43))', 'timeout_ms': 25000})
        time.sleep(.5)
        response = hdc('shell', 'aa start -a com.huawei.hmos.settings.MainAbility -b com.huawei.hmos.settings')
        went_home = True
        check('system Settings launched', 'start ability successfully' in response.lower())
        foreground = subprocess.run(['devecocli.cmd', 'device', 'app', 'foreground', '--device', a.device],
                                    capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=20)
        check('system Settings is in foreground',
              foreground.returncode == 0 and 'com.huawei.hmos.settings#' in foreground.stdout)
        result, text = pending.result(timeout=30)
        elapsed = time.monotonic() - started
        check('ten-second JavaScript timer completes with another app in foreground',
              not result.get('isError') and json.loads(text).get('value') == '43' and elapsed < 22)
    tree, tree_text = call('get_ui_tree', {'max_nodes': 20})
    check('background MCP reads foreground app UI tree',
          not tree.get('isError') and bool(re.search(r'(?m)^\[0\] ', tree_text)))
    background_shot, _ = call('screenshot', {'scale': 0.25})
    check('background MCP captures foreground app screen',
          not background_shot.get('isError') and any(
              item.get('type') == 'image' and item.get('data') for item in background_shot.get('content', [])))
    pressed, pressed_text = call('press_key', {'key': 'Home'})
    check('background MCP sends the Home key', not pressed.get('isError') and 'OK' in pressed_text)
    foreground = subprocess.run(['devecocli.cmd', 'device', 'app', 'foreground', '--device', a.device],
                                capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=20)
    check('Home key leaves system Settings',
          foreground.returncode == 0 and 'com.huawei.hmos.settings#' not in foreground.stdout)
    hdc('shell', 'aa start -a EntryAbility -b ' + bundle)
    went_home = False
    time.sleep(1)
except Exception as exc:
    error = type(exc).__name__ + ': ' + str(exc)
    print('FAIL ' + error, flush=True)
finally:
    if went_home:
        try: hdc('shell', 'aa start -a EntryAbility -b ' + bundle); time.sleep(1)
        except Exception: cleanup_errors.append('could not return to app for cleanup')
    if forwarded:
        try: hdc('fport','rm',f'tcp:{a.local_port}','tcp:8899')
        except Exception: cleanup_errors.append('port forwarding cleanup failed')
    if started_service:
        try:
            if any(n.get('text') == '停止服务' and n.get('visible') == 'true' for n in nodes()): tap('text','停止服务')
            else: cleanup_errors.append('temporary MCP service state could not be confirmed')
        except Exception: cleanup_errors.append('temporary MCP service cleanup failed')
    try: hdc('shell', 'rm ' + remote_layout)
    except Exception: cleanup_errors.append('temporary layout cleanup failed')
    report_path.write_text(json.dumps({'device':'physical','passed':passed,'notes':notes,
        'error':error,'cleanup_errors':cleanup_errors},ensure_ascii=False,indent=2),encoding='utf-8')
if error or cleanup_errors: raise SystemExit(1)

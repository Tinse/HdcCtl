"""Real embedded DSH -> local SSE -> actual ArkTS list_scripts/wait on a disposable emulator.

Preparation only until an x86 HAP with the verified Node/C++/embedding libraries
is installed. Does NOT boot an emulator, install a HAP, bypass DSH auth, replace
the native tool bridge, use real model keys, or require the app's HDC TCP link.

  python tools/test-agent-emulator.py --device 127.0.0.1:5555 --disposable-emulator

The app must be idle, unlocked, and have an EMPTY agent/home. A nonempty home is
refused before changes. Its empty directory is renamed to a unique backup; a
test-only plugin and profile are installed via debug `hdc ... -b <bundle>`.
The plugin reports the real launch URL through authenticated rport into memory.
The host forwards the actual DSH port and exchanges its token for HttpOnly
cookies. Session create/prompt/history use real authenticated DSH RPCs, not UI
typing. ArkWeb presence and screenshots are separate UI evidence; screenshot
inspection is still necessary to confirm frontend rendering on a new image.

Default: core list_scripts + wait; HOST Home + 3 x 3 s background waits; native
Stop Task then a new turn; UI engine shutdown + confirmed app restart/history. Use
--core-only for the first boot diagnosis. Host Home is not AI-driven UI control.
Only timing/counts/sanitized state are persisted, never launch URLs, tokens,
cookies, complete model requests, or the contents of the script library.

Finally stops the test app, restores the original home, removes only this run's
fixture/forward rules. A safety marker gates recursive cleanup. Interrupted
runs leave a redacted recovery.json naming the backup; never rerun over it or
delete it blindly. This script has not yet been validated on the target image.
"""
from __future__ import annotations

import argparse
import hashlib
import http.client
import importlib.util
import json
import re
import secrets
import shlex
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit

_spec = importlib.util.spec_from_file_location('_agent_e2e_helpers', Path(__file__).with_name('test-ai-background.py'))
assert _spec and _spec.loader
_background = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_background)
BUNDLE = 'com.gtc.hdcctl'
FINAL = 'HDCCTL_EMBEDDED_AGENT_E2E_OK'


def check(value, message):
    if not value:
        raise AssertionError(message)


def wait_until(predicate, timeout, message):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(.2)
    raise AssertionError(message)


class Device(_background.BackgroundDevice):
    def run(self, *args):
        # Do not leak command output (a private file or URL) on hdc failure.
        result = subprocess.run([self.hdc, '-t', self.device, *args], capture_output=True,
                                encoding='utf-8', errors='replace', timeout=40)
        if result.returncode or '[Fail]' in result.stdout:
            raise RuntimeError('hdc operation failed: ' + str(args[0]))
        return result.stdout

    def app(self, command):
        return self.run('shell', '-b', BUNDLE, command)

    def checked(self, command):
        output = self.app(command + " && printf '\\nHDCCTL_E2E_OK\\n'")
        check(output.rstrip().endswith('HDCCTL_E2E_OK'), 'debug application file operation failed')

    def send(self, source: Path, destination: str):
        self.run('file', 'send', '-b', BUNDLE, str(source), destination)
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        check(self.app('sha256sum ' + shlex.quote(destination)).split()[0] == digest,
              'debug file transfer hash mismatch')

    def agent_page(self):
        self.foreground()
        if not any(n.get('id') == 'agent-runtime-status' and n.get('visible') == 'true' for n in self.nodes()):
            # Agent is a bottom navigation item and also the native page title.
            self.tap('Agent', last=True)
        wait_until(self.runtime_state, 8, 'Agent page is not visible after bottom-tab navigation')

    def runtime_state(self):
        nodes = self.nodes()
        return next((n.get('text', '') for n in nodes if n.get('id') == 'agent-runtime-status'
                     and n.get('visible') == 'true'), '')

    def visible_id(self, identifier):
        return any(n.get('id') == identifier and n.get('visible') == 'true' for n in self.nodes())

    def wait_initialized(self):
        # The initial idle label precedes async AgentRuntime.init. Its published
        # workspace indicator distinguishes a completed idle init from that frame.
        wait_until(lambda: self.runtime_state() not in ('', '尚未启动') or
                   any(n.get('text') == '本机工作区已配置' and n.get('visible') == 'true' for n in self.nodes()),
                   15, 'Agent runtime initialization did not publish its UI state')

    def start_agent(self):
        self.agent_page()
        self.wait_initialized()
        state = self.runtime_state()
        check(state != '设备暂不支持', 'HAP does not support this emulator ABI; install verified x86 embedded Node build')
        check(state not in ('已连接', '正在准备', '正在启动'), 'unexpected existing active engine')
        check(not self.visible_id('agent-restart-app'), 'embedded engine requires the visible app restart flow first')
        start = self.find('agent-start', 'id')
        check(start.get('enabled') != 'false', 'Agent start button is disabled')
        self.tap('agent-start', 'id')

    def close_engine(self):
        self.tap('agent-more', 'id')
        self.tap('关闭引擎', last=True)
        # A missing/hidden status label alone is not evidence of engine stop.
        # A started embedded Node instance cannot be restarted in this process;
        # the actual stopped UI must expose the dedicated restart control.
        wait_until(lambda: self.visible_id('agent-restart-app') and not self.visible_id('agent-webview'),
                   25, 'closed engine did not expose the app restart control')
        check(self.runtime_state() != '已连接', 'closed engine still reports connected')

    def restart_agent_app(self):
        self.tap('agent-restart-app', 'id')
        wait_until(lambda: any(n.get('text') == '重启' and n.get('visible') == 'true' for n in self.nodes()),
                   8, 'app restart confirmation was not shown')
        self.tap('重启', last=True)
        # Observe the new process's idle Agent page; do not replace the UI action
        # with aa force-stop/start or permit a stale restart button to pass.
        wait_until(lambda: self.visible_id('agent-start') and not self.visible_id('agent-restart-app'),
                   25, 'confirmed UI restart did not return to the Agent start screen')
        self.wait_initialized()

    def safe_screenshot(self, name):
        nodes = self.nodes()
        visible = ' '.join(n.get('text', '') for n in nodes if n.get('visible') == 'true')
        check(not re.search(r'[?&]token=|sk-|\b\d{6}\b', visible), 'screenshot refused: potential credential visible')
        self.screenshot(name)


class Fixture:
    def __init__(self, max_gap):
        self.secret = secrets.token_hex(32)
        self.launches = []                 # Real launch URLs remain in memory only.
        self.failure = ''
        self.mode = 'none'
        self.step = 0
        self.calls = 0
        self.wait_intervals = []
        self.previous_reply = None
        self.gate = threading.Event()
        self.entered = threading.Event()
        self.reply_sent = threading.Event()
        self.finished = threading.Event()
        self.max_gap = max_gap
        self.aborted = False
        self.lock = threading.Lock()

    def reset(self, mode):
        with self.lock:
            self.mode, self.step, self.previous_reply = mode, 0, None
            self.gate.clear(); self.entered.clear(); self.reply_sent.clear(); self.finished.clear()

    def model(self, body):
        with self.lock:
            check(not self.aborted, 'fixture stopped')
            names = {tool.get('name') for tool in body.get('tools', [])}
            check({'hdc_wait', 'hdc_list_scripts'} <= names, 'real phone tool definitions absent')
            results = []
            for message in body.get('messages', []):
                content = message.get('content', [])
                if isinstance(content, list):
                    results.extend(block for block in content if isinstance(block, dict) and block.get('type') == 'tool_result')
            self.calls += 1
            if self.step:
                check(results and not results[-1].get('is_error'), 'actual phone tool returned an error')
                text = json.dumps(results[-1].get('content', ''), ensure_ascii=False)
                if self.mode == 'core' and self.step == 1:
                    check('scripts' in text and 'count' in text, 'real script repository result missing')
                elif self.mode == 'core':
                    check('waited 200ms' in text, 'real short wait result missing')
                elif self.mode == 'background':
                    check('waited 3000ms' in text, 'real background wait result missing')
                    elapsed = time.monotonic() - self.previous_reply
                    check(2.7 <= elapsed <= self.max_gap, 'background timer/model round-trip outside bound')
                    self.wait_intervals.append(round(elapsed * 1000, 1))
                elif self.mode == 'cancel':
                    raise AssertionError('cancelled wait unexpectedly resumed the model')
            if self.mode == 'background' and self.step == 0:
                self.entered.set()
                check(self.gate.wait(30) and not self.aborted, 'Home observation gate timed out')
            choices = {'core': [('hdc_list_scripts', {}), ('hdc_wait', {'ms': 200})],
                       'background': [('hdc_wait', {'ms': 3000})] * 3,
                       'cancel': [('hdc_wait', {'ms': 10000})], 'recovery': []}
            check(self.mode in choices, 'unexpected model request outside test turn')
            selected = choices[self.mode]
            if self.step < len(selected):
                name, arguments = selected[self.step]
                self.step += 1
                self.previous_reply = time.monotonic()
                return name, arguments, self.mode + '-' + str(self.step)
            return None, None, FINAL + ':' + self.mode


def handler_for(fixture):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            try:
                size = int(self.headers.get('Content-Length', '0'))
                check(0 < size <= 4 * 1024 * 1024, 'invalid request size')
                body = json.loads(self.rfile.read(size))
                if self.path == '/fixture/ready':
                    check(self.headers.get('Authorization') == 'Bearer ' + fixture.secret, 'fixture auth failed')
                    url = urlsplit(body.get('launchUrl', ''))
                    check(url.scheme == 'http' and url.hostname == '127.0.0.1' and url.port and
                          re.search(r'(?:^|&)token=[^&]+', url.query), 'invalid launch report')
                    check(body.get('nodeVersion') == 'v26.13.1', 'unexpected embedded Node version')
                    check(body.get('arch') == 'x64', 'this harness requires an x64 emulator, not a physical arm64 device')
                    fixture.launches.append(body)
                    self.send_response(200); self.end_headers(); self.wfile.write(b'{}'); return
                check(self.path.endswith('/messages') and self.path.startswith('/model/'), 'unexpected model endpoint')
                check(self.headers.get('x-api-key') == 'sk-emulator-' + fixture.secret, 'unexpected model credentials')
                name, arguments, identifier = fixture.model(body)
                events = [{'type': 'message_start', 'message': {'id': 'emulator-' + str(fixture.calls),
                    'type': 'message', 'role': 'assistant', 'model': 'deepseek-flash', 'content': [],
                    'usage': {'input_tokens': 20, 'output_tokens': 0}}}]
                if name:
                    events += [{'type': 'content_block_start', 'index': 0, 'content_block':
                        {'type': 'tool_use', 'id': identifier, 'name': name, 'input': {}}},
                        {'type': 'content_block_delta', 'index': 0, 'delta':
                         {'type': 'input_json_delta', 'partial_json': json.dumps(arguments)}}]
                else:
                    events += [{'type': 'content_block_start', 'index': 0, 'content_block': {'type': 'text', 'text': ''}},
                        {'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'text_delta', 'text': identifier}}]
                events += [{'type': 'content_block_stop', 'index': 0}, {'type': 'message_delta',
                    'delta': {'stop_reason': 'tool_use' if name else 'end_turn'}, 'usage': {'output_tokens': 12}},
                    {'type': 'message_stop'}]
                encoded = ''.join('event: ' + e['type'] + '\ndata: ' + json.dumps(e, ensure_ascii=False) + '\n\n'
                                  for e in events).encode()
                self.send_response(200); self.send_header('Content-Type', 'text/event-stream')
                self.send_header('Content-Length', str(len(encoded))); self.end_headers()
                self.wfile.write(encoded); self.wfile.flush()
                fixture.reply_sent.set()
                if not name:
                    fixture.finished.set()
            except Exception as error:
                # Assertions are fixed messages; do not persist request bodies or URLs.
                fixture.failure = str(error) if isinstance(error, AssertionError) else type(error).__name__
                try:
                    self.send_error(500, 'emulator fixture failed')
                except OSError:
                    pass
    return Handler


class Dsh:
    def __init__(self, device, forward_port):
        self.device, self.forward_port = device, forward_port
        self.remote_port = None
        self.origin = self.host = self.cookie = ''

    def connect(self, report):
        self.close()
        url = urlsplit(report['launchUrl'])
        self.remote_port = url.port
        self.origin, self.host = urlunsplit((url.scheme, url.netloc, '', '', '')), url.netloc
        self.device.run('fport', 'tcp:' + str(self.forward_port), 'tcp:' + str(self.remote_port))
        status, _, _ = self.request('GET', '/')
        check(status == 401, 'anonymous DSH UI access was not rejected')
        status, headers, _ = self.request('GET', '/?' + url.query)
        check(status in (302, 303), 'real launch token did not exchange for a cookie')
        cookies = [value for key, value in headers if key.lower() == 'set-cookie']
        check(any('httponly' in value.lower() for value in cookies), 'DSH cookie lacks HttpOnly')
        self.cookie = '; '.join(value.split(';')[0] for value in cookies)
        status, _, page = self.request('GET', '/')
        check(status == 200 and b'<html' in page.lower(), 'authenticated DSH frontend did not load')

    def request(self, method, target, data=None):
        connection = http.client.HTTPConnection('127.0.0.1', self.forward_port, timeout=12)
        try:
            headers = {'Host': self.host, 'Origin': self.origin, 'Cookie': self.cookie}
            if data is not None:
                headers['Content-Type'] = 'application/json'
            connection.request(method, target, body=data, headers=headers)
            response = connection.getresponse()
            return response.status, response.getheaders(), response.read(4 * 1024 * 1024)
        finally:
            connection.close()

    def rpc(self, method, request):
        argument = '_request' if method == 'session/list' else 'request'
        payload = json.dumps({'type': 'client-request', 'rpcId': str(uuid.uuid4()), 'method': method,
                              'payload': {'args': {argument: request}}}).encode()
        status, _, data = self.request('POST', '/api/' + method, payload)
        check(status == 200, 'DSH RPC transport failed: ' + method)
        result = json.loads(data)['result']
        check(result.get('ok'), 'DSH RPC rejected: ' + method)
        return result['value']

    def prompt(self, session, text):
        return self.rpc('session/prompt', {'sessionId': session, 'requestId': str(uuid.uuid4()),
            'mode': 'queue', 'content': [{'type': 'text', 'text': text}]})

    def wait_turn(self, fixture, session, timeout, completed=True):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            check(not fixture.failure, fixture.failure)
            result = self.rpc('session/wait', {'sessionId': session, 'timeoutMs': 1000})
            if result.get('reason') == 'idle' and (not completed or fixture.finished.is_set()):
                if completed:
                    check(FINAL in json.dumps(result, ensure_ascii=False), 'final model answer missing')
                return result
        raise AssertionError('DSH turn did not reach expected idle state')

    def close(self):
        if self.remote_port is not None:
            self.device.run('fport', 'rm', 'tcp:' + str(self.forward_port), 'tcp:' + str(self.remote_port))
        self.remote_port = None
        self.cookie = ''


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--device', required=True)
    parser.add_argument('--hdc', default=shutil.which('hdc'))
    parser.add_argument('--disposable-emulator', action='store_true', required=True)
    parser.add_argument('--files-root', default='/data/storage/el2/base/files')
    parser.add_argument('--device-port', type=int, default=18443)
    parser.add_argument('--forward-port', type=int, default=18908)
    parser.add_argument('--startup-timeout', type=float, default=180)
    parser.add_argument('--max-wait-gap', type=float, default=20)
    parser.add_argument('--core-only', action='store_true')
    parser.add_argument('--out', type=Path)
    args = parser.parse_args()
    if not args.hdc:
        parser.error('provide --hdc or put hdc on PATH')
    if not re.fullmatch(r'/data/storage/el2/base/files', args.files_root):
        parser.error('only the app-local /data/storage/el2/base/files root is supported')
    if not all(1024 <= value <= 65535 for value in (args.device_port, args.forward_port)):
        parser.error('ports must be 1024..65535')
    if args.startup_timeout < 20 or args.max_wait_gap < 3:
        parser.error('invalid timeout')
    out = args.out or Path(__file__).resolve().parents[1] / 'shots/agent-emulator' / datetime.now().strftime('%Y%m%d-%H%M%S')
    out.mkdir(parents=True, exist_ok=True)
    run_id = secrets.token_hex(16)
    agent = args.files_root + '/agent'
    home, backup, owned = agent + '/home', agent + '/home.e2e-backup-' + run_id, agent + '/e2e/' + run_id
    device = Device(args.hdc, args.device, out, args.forward_port)
    fixture = Fixture(args.max_wait_gap)
    server = ThreadingHTTPServer(('127.0.0.1', 0), handler_for(fixture))
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    host_port = server.server_address[1]
    dsh = Dsh(device, args.forward_port)
    changed = reverse = home_ready = home_moved = False
    had_home = False
    passed, cleanup_errors = [], []
    report = {'started_at': datetime.now(timezone.utc).isoformat(), 'passed': passed,
        'limitations': ['disposable emulator only; Mate 70 not verified', 'session input uses authenticated RPC, not UI typing',
                       'Home pressed by host; no app-side HDC connection or AI-driven Home proved',
                       'screen rendering requires screenshot review', 'task cancel does not undo issued system operations']}
    def mark(label):
        passed.append(label); print('PASS: ' + label, flush=True)

    def await_launch(count):
        deadline = time.monotonic() + args.startup_timeout
        while time.monotonic() < deadline:
            check(not fixture.failure, fixture.failure)
            if len(fixture.launches) > count:
                return fixture.launches[-1]
            state = device.runtime_state()
            check(state not in ('启动失败', '设备暂不支持'), 'embedded runtime failed; inspect native UI diagnostics')
            time.sleep(.5)
        raise AssertionError('real embedded Node readiness timed out')

    try:
        device.agent_page()
        device.wait_initialized()
        check(device.runtime_state() != '设备暂不支持',
              'HAP does not support this emulator ABI; no test configuration was changed')
        check(device.runtime_state() not in ('已连接', '正在启动', '正在准备'), 'refusing an existing active Agent')
        device.checked('test -d ' + shlex.quote(agent) + ' && test ! -L ' + shlex.quote(agent))
        device.checked('test ! -L ' + shlex.quote(home) + ' && { test ! -e ' + shlex.quote(home) +
                       ' || test -d ' + shlex.quote(home) + '; }')
        # Do not read/serialize arbitrary existing credentials or overwrite a user's home.
        empty = device.app('if [ -d ' + shlex.quote(home) + ' ]; then if [ -z "$(ls -A ' + shlex.quote(home) + ')" ]; then echo EMPTY; else echo NONEMPTY; fi; else echo ABSENT; fi').strip()
        check(empty in ('EMPTY', 'ABSENT'), 'nonempty DSH home refused; use a blank disposable emulator, no settings changed')
        had_home = empty == 'EMPTY'
        (out / 'recovery.json').write_text(json.dumps({'bundle': BUNDLE, 'home': home, 'backup': backup if had_home else None,
            'fixture': owned, 'note': 'Stop app before restoring. Verify owner marker; preserve backup on any failure. No auth values stored.'}, indent=2), encoding='utf-8')
        # HDC's fport ls/rm manage both forward and reverse tasks; rport has no ls/rm subcommands.
        rules = device.run('fport', 'ls')
        check(not any(re.search(r'\btcp:' + str(port) + r'\b', rules) for port in (args.forward_port, args.device_port)), 'test forwarding port is already owned')
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', args.forward_port))
        device.run('shell', 'aa force-stop ' + BUNDLE)
        with tempfile.TemporaryDirectory(prefix='hdcctl-emulator-fixture-') as temporary:
            local = Path(temporary)
            marker = {'runId': run_id, 'secret': fixture.secret}
            (local / 'owner.json').write_text(json.dumps(marker), encoding='utf-8')
            fixture_path = Path(__file__).with_name('fixtures') / 'agent-emulator-ready.mjs'
            device.checked('mkdir -p ' + shlex.quote(owned))
            device.send(local / 'owner.json', owned + '/owner.json')
            # Mark ownership before moving the empty home, so interrupted setup can be recovered.
            changed = True
            device.send(fixture_path, owned + '/fixture.mjs')
            if had_home:
                device.checked('test ! -e ' + shlex.quote(backup) + ' && mv ' + shlex.quote(home) + ' ' + shlex.quote(backup))
                home_moved = True
            device.checked('mkdir -p ' + shlex.quote(home))
            home_ready = True
            patches = [{'id': 'session-title-llm', 'disabled': True}, {'id': 'llm-deepseek', 'config': {
                'baseURL': f'http://127.0.0.1:{args.device_port}/model/', 'thinking': 'disabled',
                'reasoningEffort': 'off', 'apiKeyEnv': 'HDCCTL_EMULATOR_MODEL_KEY'}},
                {'insert': [{'id': 'hdcctl-emulator-fixture', 'name': owned + '/fixture.mjs',
                             'config': {'runId': run_id, 'secret': fixture.secret, 'port': args.device_port}}]}]
            (local / 'cordis.patch.yml').write_text(json.dumps(patches), encoding='utf-8')
            device.send(local / 'cordis.patch.yml', home + '/cordis.patch.yml')
        device.run('rport', 'tcp:' + str(args.device_port), 'tcp:' + str(host_port)); reverse = True
        device.start_agent()
        launch = await_launch(0)
        report['runtime'] = {key: launch[key] for key in ('nodeVersion', 'arch', 'platform')}
        wait_until(lambda: device.runtime_state() == '已连接', 15, 'native runtime UI did not become connected')
        dsh.connect(launch)
        check(any(n.get('id') == 'agent-webview' and n.get('visible') == 'true' for n in device.nodes()), 'actual ArkWeb container not visible')
        device.safe_screenshot('01-authenticated-agent-ui')
        mark('embedded Node ready, real token/cookie authentication and frontend HTML, ArkWeb present')
        core = dsh.rpc('session/create', {'agentPreset': 'standard'})['sessionId']
        title = 'Agent-E2E-' + run_id[:8]
        dsh.rpc('session/rename', {'sessionId': core, 'title': title})
        fixture.reset('core'); dsh.prompt(core, 'List saved phone scripts, then wait 200 milliseconds.')
        dsh.wait_turn(fixture, core, 45)
        check(fixture.step == 2, 'core phone tool count mismatch')
        mark('real DSH model -> actual list_scripts -> actual wait -> model answer')
        if not args.core_only:
            background_session = dsh.rpc('session/create', {'agentPreset': 'standard'})['sessionId']
            fixture.reset('background'); dsh.prompt(background_session, 'Wait 3000 milliseconds three times, then answer.')
            check(fixture.entered.wait(20), 'background model request did not arrive')
            device.run('shell', 'uitest uiInput keyEvent Home')
            check(not any(n.get('id') == 'agent-runtime-status' and n.get('visible') == 'true' for n in device.nodes()), 'main Agent view still foreground')
            device.safe_screenshot('02-host-home-before-waits'); fixture.gate.set()
            dsh.wait_turn(fixture, background_session, 3 * args.max_wait_gap + 15)
            check(len(fixture.wait_intervals) == 3, 'did not observe all three background round trips')
            report['background_wait_intervals_ms'] = fixture.wait_intervals
            device.safe_screenshot('03-background-rounds-finished')
            mark('host Home followed by three real 3000 ms phone wait/model round trips without foregrounding')
            device.agent_page()
            cancel_session = dsh.rpc('session/create', {'agentPreset': 'standard'})['sessionId']
            fixture.reset('cancel'); dsh.prompt(cancel_session, 'Wait 10000 milliseconds.')
            check(fixture.reply_sent.wait(20), 'cancel test tool was not requested')
            time.sleep(.5)  # Device claim timing is not asserted; this exercises the visible Stop Task control.
            started = time.monotonic(); device.tap('agent-cancel-tasks', 'id')
            dsh.wait_turn(fixture, cancel_session, 8, completed=False)
            check(time.monotonic() - started < 9, 'Stop Task did not promptly cancel the turn')
            check(device.runtime_state() == '已连接', 'Stop Task shut down the engine')
            fixture.reset('recovery'); dsh.prompt(cancel_session, 'Continue with one sentence, do not call tools.')
            dsh.wait_turn(fixture, cancel_session, 20)
            mark('native Stop Task cancels a requested wait; same engine accepts a new turn')
            model_count = fixture.calls
            device.close_engine()
            dsh.close()
            launch_count = len(fixture.launches)
            device.restart_agent_app()
            device.start_agent(); dsh.connect(await_launch(launch_count))
            wait_until(lambda: device.runtime_state() == '已连接' and device.visible_id('agent-webview'),
                       15, 'restarted Agent did not show the connected ArkWeb container')
            listing = dsh.rpc('session/list', {})
            check(core in json.dumps(listing) and title in json.dumps(listing), 'session not restored after process restart')
            history = dsh.rpc('session/events', {'address': {'kind': 'session', 'sessionId': core}, 'maxMessages': 100})
            check(FINAL + ':core' in json.dumps(history) and 'hdc_list_scripts' in json.dumps(history), 'persisted tool/answer history missing')
            check(fixture.calls == model_count, 'restart unexpectedly replayed model work')
            device.safe_screenshot('04-restarted-agent-ui')
            mark('confirmed UI app restart restores actual DSH session/tool/answer history without model replay')
        report['ok'] = True
    except Exception as error:
        report['ok'] = False
        # Never print opaque HTTP/hdc payloads, URLs, keys or raw UI dumps.
        report['error'] = str(error) if isinstance(error, AssertionError) else type(error).__name__
        print('FAIL: ' + report['error'], flush=True)
    finally:
        fixture.aborted = True; fixture.gate.set()
        if changed:
            try:
                device.run('shell', 'aa force-stop ' + BUNDLE)
                expected = hashlib.sha256(json.dumps({'runId': run_id, 'secret': fixture.secret}).encode()).hexdigest()
                actual = device.app('sha256sum ' + shlex.quote(owned + '/owner.json')).split()[0]
                check(actual == expected, 'cleanup ownership marker changed; original home backup preserved')
                # Both exact absolute targets are fixed descendants of the known app agent root.
                if home_ready:
                    device.checked('test ! -L ' + shlex.quote(home) + ' && rm -rf ' + shlex.quote(home))
                if home_moved:
                    device.checked('mv ' + shlex.quote(backup) + ' ' + shlex.quote(home))
                device.checked('rm -rf ' + shlex.quote(owned))
                report['home_restored'] = True
            except Exception as error:
                cleanup_errors.append('home restore: ' + type(error).__name__ + '; preserve backup and consult recovery.json')
        for label, cleanup in [('DSH forward', dsh.close), ('reverse port', lambda: device.run('fport', 'rm',
                'tcp:' + str(args.device_port), 'tcp:' + str(host_port)) if reverse else None)]:
            try:
                cleanup()
            except Exception as error:
                cleanup_errors.append(label + ': ' + type(error).__name__)
        server.shutdown(); server.server_close()
        report['cleanup_errors'] = cleanup_errors
        report['model_requests'] = fixture.calls
        report['finished_at'] = datetime.now(timezone.utc).isoformat()
        if cleanup_errors:
            report['ok'] = False
        (out / 'report.json').write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding='utf-8')
        print('Evidence: ' + str(out), flush=True)
    return 0 if report.get('ok') else 1


if __name__ == '__main__':
    raise SystemExit(main())

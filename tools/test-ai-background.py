"""Test the installed AiAgent's background loop against a local, free SSE mock.

Requires a disposable test device with no unsaved chat/draft, an empty AI key,
the default DeepSeek URL, and (in the default mode) HdcCtl's own HDC connection
already established. The host's hdc connection alone is not sufficient for the
AI's Home tool.

MCP is used only for temporary configuration/clipboard access, then explicitly
stopped BEFORE sending the prompt. The mock asks the device AI to press Home,
perform three separate wait(3000) calls, and obtain a final model response.
No host action brings HdcCtl foreground until all mock requests finish/fail.

    python tools/test-ai-background.py --device 127.0.0.1:5555

For an emulator without an app-side HDC connection:

    python tools/test-ai-background.py --device 127.0.0.1:5555 --host-background

In host-background mode, the first mock response is gated while HOST hdc presses
Home. After verifying the main chat is hidden, the mock returns three wait tools
for the on-device AI to execute. This tests the AI's background timer/model loop,
NOT AI-driven HDC commands, app launching, or the pre-action capsule preparation.

For a physical device, use a reachable private host IP, e.g. --mock-host
192.168.1.10 --listen-host 0.0.0.0. This only checks that device/OS combination;
an emulator pass does not prove Mate 70 / HarmonyOS 7 compatibility.

Reuses Emulator and the SSE handler from test-ai-scripts.py without modifying it.
Reports, timing, sanitized diagnostics and screenshots go to shots/ai-background/.
No token/key or complete model request is printed or written to the report.
"""
from __future__ import annotations

import argparse
import importlib.util
import ipaddress
import json
import re
import shutil
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from http.server import ThreadingHTTPServer
from pathlib import Path


_spec = importlib.util.spec_from_file_location(
    '_hdcctl_ai_script_helpers', Path(__file__).with_name('test-ai-scripts.py'))
assert _spec is not None and _spec.loader is not None
helpers = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(helpers)

DEFAULT_BASE = helpers.DEFAULT_BASE
FINAL_TEXT = '后台等待回归完成：MCP 已关闭，三次等待后仍收到回复。'
BUNDLE = 'com.gtc.hdcctl'


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec='milliseconds')


class BackgroundScenario:
    def __init__(self, max_gap: float, host_background: bool = False):
        self.key = 'sk-local-background-' + str(time.time_ns())
        self.finished = threading.Event()
        self.ready_for_background = threading.Event()
        self.allow_waits = threading.Event()
        self.error = ''
        self.step = 0
        self.passed: list[str] = []
        self.requests: list[dict] = []
        self.responses: list[dict] = []
        self.wait_intervals_ms: list[float] = []
        self.max_gap = max_gap
        self.host_background = host_background
        self.aborted = False
        self.lock = threading.Lock()
        self.choices = ([] if host_background else [('press_key', {'key': 'Home'})]) + [('wait', {'ms': 3000})] * 3

    def accept(self, body: dict) -> dict:
        with self.lock:
            assert not self.aborted, 'test aborted during cleanup'
            now = time.monotonic()
            self.requests.append({'index': self.step, 'utc': utc_now(), 'monotonic_s': now})
            names = {t['function']['name'] for t in body.get('tools', [])}
            required = {'wait'} if self.host_background else {'press_key', 'wait'}
            assert required <= names, 'AI lacks required test tools'
            tool_messages = [m for m in body['messages'] if m.get('role') == 'tool']
            assert len(tool_messages) == self.step, 'unexpected tool-message count'
            if self.step:
                last = tool_messages[-1]
                expected = self.choices[self.step - 1][0]
                assert last.get('name') == expected, 'unexpected tool-result order'
                result = last.get('content', '')
                assert isinstance(result, str), 'expected a text tool result'
                if expected == 'press_key':
                    assert 'Home' in result and 'OK' in result, 'Home tool failed; check app HDC connection'
                    self.passed.append('AI Home tool completed with MCP stopped')
                else:
                    assert ('3000' in result and not any(
                        x in result for x in ('错误', '失败', '[用户已停止]'))), 'wait tool did not succeed'
                    gap_ms = (now - self.responses[-1]['monotonic_s']) * 1000
                    self.wait_intervals_ms.append(round(gap_ms, 1))
                    assert gap_ms >= 2700, 'wait returned too early'
                    assert gap_ms <= self.max_gap * 1000, 'background wait/model round-trip stalled'
                    self.passed.append(f'background wait {len(self.wait_intervals_ms)} reached next model request')

            if self.step == (0 if self.host_background else 1):
                self.ready_for_background.set()
                # The observer takes a screenshot/window dump without resuming the app.
                # In host mode it also presses Home BEFORE the first response is sent.
                # This gate is outside the measured wait interval in both modes.
                assert self.allow_waits.wait(25), 'background evidence collection did not finish'
                assert not self.aborted, 'test aborted before waits'
            if self.step == len(self.choices):
                self.passed.append('all three wait results reached the local model while backgrounded')
                return {'content': FINAL_TEXT}
            name, arguments = self.choices[self.step]
            self.responses.append({'tool': name, 'utc': utc_now(), 'monotonic_s': time.monotonic()})
            self.step += 1
            return {'tool_calls': [{'index': 0, 'id': 'mock_background_' + str(self.step),
                                   'type': 'function', 'function': {
                                       'name': name, 'arguments': json.dumps(arguments)}}]}


class BackgroundDevice(helpers.Emulator):
    def __init__(self, hdc, device, out, port, isolated=False):
        super().__init__(hdc, device, out, port)
        self.isolated = isolated

    def screenshot(self, name):
        if not self.isolated:
            return super().screenshot(name)

    def allow_app_notification_prompt(self):
        nodes = [n for n in self.nodes() if n.get('visible') == 'true']
        text = ' '.join(n.get('text', '') for n in nodes)
        # Do not blanket-approve arbitrary permission dialogs or location access.
        if 'hdcctl' in text.lower() and '通知' in text and any(n.get('text') == '允许' for n in nodes):
            self.tap('允许')

    def foreground(self):
        if self.isolated:
            self.run('shell', 'aa start -a EntryAbility -b com.gtc.hdcctl.aitest')
            time.sleep(.8)
        else:
            super().foreground()
        self.allow_app_notification_prompt()

    def start_mcp(self):
        self.dismiss_keyboard()
        self.tap('MCP')
        if self.visible('启动服务'):
            self.tap('启动服务')
        self.allow_app_notification_prompt()
        self.token = next(n['text'] for n in self.nodes() if re.fullmatch(r'\d{6}', n.get('text', '')))
        if not self.forwarded:
            self.run('fport', 'tcp:' + str(self.port), 'tcp:8899')
            self.forwarded = True

    def visible(self, text: str) -> bool:
        return any(n.get('text') == text and n.get('visible') == 'true' for n in self.nodes())

    def stop_mcp(self):
        self.dismiss_keyboard()
        self.tap('MCP')
        if self.visible('停止服务'):
            self.tap('停止服务')
        assert self.visible('启动服务'), 'MCP did not switch to stopped UI state'

    def status(self) -> dict:
        request = urllib.request.Request(f'http://127.0.0.1:{self.port}/status',
                                         headers={'Authorization': 'Bearer ' + self.token})
        with urllib.request.urlopen(request, timeout=2) as response:
            return json.loads(response.read())

    def assert_mcp_stopped(self):
        try:
            self.status()
        except urllib.error.HTTPError as exc:
            raise AssertionError('MCP still answered HTTP after stopping') from exc
        except (urllib.error.URLError, TimeoutError, ConnectionError):
            return
        raise AssertionError('MCP still responded after stopping')


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', required=True)
    parser.add_argument('--hdc', default=shutil.which('hdc'))
    parser.add_argument('--mock-port', type=int, default=18083)
    parser.add_argument('--mcp-port', type=int, default=18903)
    parser.add_argument('--mock-host', default='10.0.2.2')
    parser.add_argument('--listen-host', default='127.0.0.1')
    parser.add_argument('--timeout', type=float, default=60)
    parser.add_argument('--max-wait-gap', type=float, default=15)
    parser.add_argument('--host-background', action='store_true',
                        help='host hdc presses Home before the first mock reply; does not test AI HDC/app launching')
    parser.add_argument('--isolated-test-bundle', action='store_true',
                        help='use only com.gtc.hdcctl.aitest with preconfigured mock and prompt; no clipboard or screenshots')
    parser.add_argument('--out', type=Path)
    args = parser.parse_args()
    if not args.hdc:
        parser.error('hdc must be on PATH or supplied via --hdc')
    try:
        address = ipaddress.ip_address(args.mock_host)
        if address.version != 4 or not (address.is_private or address.is_loopback):
            raise ValueError()
    except ValueError:
        parser.error('--mock-host must be a private/loopback IPv4 address for the local mock')
    if args.timeout < 20 or args.max_wait_gap < 3:
        parser.error('--timeout must be >=20 and --max-wait-gap must be >=3 seconds')
    mode = 'host-background' if args.host_background else 'ai-home'
    out = args.out or (Path(__file__).resolve().parents[1] / 'shots' / 'ai-background' /
                       (datetime.now().strftime('%Y%m%d-%H%M%S') + '-' + mode))
    out.mkdir(parents=True, exist_ok=True)
    device = BackgroundDevice(args.hdc, args.device, out, args.mcp_port, args.isolated_test_bundle)
    scenario = BackgroundScenario(args.max_wait_gap, args.host_background)
    if args.isolated_test_bundle:
        scenario.key = 'sk-hdcctl-isolated-mock'
    server = None
    changed = False
    mcp_touched = False
    original_mcp_running = False
    clipboard_before: str | None = None
    error = None
    skipped = None
    cleanup_errors: list[str] = []
    parameters = {'mode': mode, 'host_background': args.host_background, 'device': args.device,
                  'mock_host': args.mock_host, 'mock_port': args.mock_port, 'mcp_port': args.mcp_port,
                  'timeout_s': args.timeout, 'max_wait_gap_s': args.max_wait_gap}
    limitations = ['observed device only; not a long-duration/lock-screen guarantee']
    if args.host_background:
        limitations.append('host pressed Home; AI-driven HDC commands, opening other apps, and pre-action capsule preparation NOT tested')
    diagnostics: dict = {'started_at': utc_now(), 'phase': 'preflight', 'parameters': parameters,
                        'coverage_limitations': limitations}

    def sanitize(value):
        if isinstance(value, str):
            for secret in (scenario.key, device.token):
                if secret:
                    value = value.replace(secret, '[REDACTED]')
            return value
        if isinstance(value, list):
            return [sanitize(item) for item in value]
        if isinstance(value, dict):
            return {key: sanitize(item) for key, item in value.items()}
        return value

    def save(name: str, value):
        (out / name).write_text(json.dumps(sanitize(value), ensure_ascii=False, indent=2), encoding='utf-8')

    try:
        device.foreground()
        if not args.isolated_test_bundle:
            device.config()
            key_node = device.config_input('ai-config-key')
            empty_key = key_node.get('text', '') in ('', 'DeepSeek API Key（sk-…）')
            unconfigured = any(n.get('text') == '尚未配置 Key' for n in device.nodes())
            base_node = device.config_input('ai-config-base')
            if not empty_key or not unconfigured or base_node.get('text', '').rstrip('/') != DEFAULT_BASE:
                skipped = 'existing AI settings detected; no configuration changed or prompt sent'
                print('SKIP: device already has AI settings; no settings changed.', flush=True)
                return 0

        device.dismiss_keyboard()
        device.tap('MCP')
        original_mcp_running = device.visible('停止服务')
        mcp_touched = True
        device.start_mcp()
        diagnostics['before_test'] = device.status()
        # Default mode requires the app-side channel. Host mode deliberately omits
        # this prerequisite and never changes the device's hdcd transport/config.
        if not args.host_background:
            device.tool('current_app', {})
        if not args.isolated_test_bundle:
            clipboard_before = device.tool('clipboard_get', {})
            if clipboard_before.startswith('(剪贴板为空'):
                clipboard_before = ''
        server = ThreadingHTTPServer((args.listen_host, args.mock_port), helpers.make_handler(scenario))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        if not args.isolated_test_bundle:
            device.config()
            changed = True
            device.fill('ai-config-base', f'http://{args.mock_host}:{args.mock_port}')
            device.fill('ai-config-key', scenario.key)
            device.save_config()
        if args.isolated_test_bundle:
            device.tap('AI')
        device.tap('新对话')
        prompt = ('执行本地后台等待回归：宿主会将应用切到后台，然后分三轮各等待 3000 毫秒，最后回复测试完成。'
                  if args.host_background else
                  '执行本地后台回归：按 Home 离开本应用，然后分三轮各等待 3000 毫秒，最后回复测试完成。')
        if args.isolated_test_bundle:
            prompt = 'a'
        if args.isolated_test_bundle:
            assert device.find('ai-chat-input', 'id').get('text') == prompt, 'isolated test prompt missing'
        else:
            device.fill('ai-chat-input', prompt)
        # Fill first, since helper.fill relies on clipboard_set through the MCP server.
        device.stop_mcp()
        device.assert_mcp_stopped()
        scenario.passed.append('MCP stopped before AI prompt was sent')
        diagnostics['mcp_stopped_at'] = utc_now()
        device.tap('AI')
        device.tap('发送')
        diagnostics['phase'] = 'background_ai_loop'
        print('STEP: mode=' + mode + '; MCP stopped; waiting for the local AI request.', flush=True)

        deadline = time.monotonic() + args.timeout
        while not scenario.ready_for_background.wait(.1):
            if scenario.finished.is_set():
                raise AssertionError(scenario.error or 'AI ended before the background gate')
            if time.monotonic() > deadline:
                raise AssertionError('AI did not reach the background gate; check local mock route and mode prerequisites')

        if args.host_background:
            diagnostics['host_home_sent_at'] = utc_now()
            device.run('shell', 'uitest uiInput keyEvent Home')
            time.sleep(.5)
            scenario.passed.append('host pressed Home before releasing the first mock response (AI HDC not tested)')

        nodes = device.nodes()
        visible = [n for n in nodes if n.get('visible') == 'true']
        diagnostics['background_observation'] = {
            'utc': utc_now(),
            'bundles': sorted({n.get('bundleName', '') for n in visible if n.get('bundleName')}),
            'chat_input_visible': any(n.get('id') == 'ai-chat-input' for n in visible),
            'windows': [{k: n.get(k) for k in ('type', 'bundleName', 'bounds', 'id')}
                        for n in visible if n.get('type') in ('WindowScene', 'UIAbility')],
        }
        device.screenshot(mode + '-background-after-home')
        assert not diagnostics['background_observation']['chat_input_visible'], 'AI main page remained visible after Home'
        scenario.passed.append('main chat hidden after Home; host did not resume app')
        scenario.allow_waits.set()
        remaining = max(0, deadline - time.monotonic())
        if not scenario.finished.wait(remaining):
            raise AssertionError('AI stalled while backgrounded; test did not resume it to obtain a pass')
        if scenario.error:
            raise AssertionError(scenario.error)
        assert len(scenario.wait_intervals_ms) == 3, 'not all three waits completed'
        device.assert_mcp_stopped()
        device.screenshot(mode + '-background-completed')
        diagnostics['completed_in_background_at'] = utc_now()
        # Only now is returning to the app allowed; the final SSE response is already sent.
        device.foreground()
        device.tap('AI')
        for _ in range(8):
            if device.visible(FINAL_TEXT):
                break
            time.sleep(.4)
        else:
            raise AssertionError('final mock response did not appear in chat')
        scenario.passed.append('final AI response displayed after background completion')
        device.screenshot(mode + '-completed-chat')
        print('PASS: mode=' + mode + '; AI completed three wait(3000) rounds with MCP stopped.', flush=True)
        if args.host_background:
            print('COVERAGE: host Home only; AI HDC/app launching was not tested.', flush=True)
    except Exception as exc:
        error = sanitize(type(exc).__name__ + ': ' + (str(exc) or 'no exception detail'))
        # Capture the failure before bringing the app back for cleanup.
        if mcp_touched and not args.isolated_test_bundle:
            try:
                device.screenshot(mode + '-failure-before-cleanup')
            except Exception:
                pass
    finally:
        scenario.aborted = True
        scenario.allow_waits.set()
        # Capture only the two runtime tags, not general logs containing MCP credentials.
        if mcp_touched and not args.isolated_test_bundle:
            try:
                logs = device.run('shell', 'hilog -x -T BackgroundGuard,ExecutionCapsule')
                (out / 'runtime-hilog.txt').write_text(sanitize(logs), encoding='utf-8')
            except Exception as exc:
                diagnostics['log_collection_error'] = str(exc)
        if changed and not args.isolated_test_bundle:
            print('STEP: restarting MCP to restore default AI settings and clipboard.', flush=True)
            try:
                device.foreground()
                device.tap('AI')
                if device.visible('停止'):
                    device.tap('停止')
                device.start_mcp()
                diagnostics['after_test_mcp_restarted'] = device.status()
                device.config()
                device.fill('ai-config-base', DEFAULT_BASE)
                device.fill('ai-config-key', ' ')
                device.save_config()
                device.tool('clipboard_set', {'text': clipboard_before or ''})
                device.stop_mcp()
                device.run('shell', 'aa force-stop ' + BUNDLE)
                device.foreground()
                device.config()
                assert any(n.get('text') == '尚未配置 Key' for n in device.nodes()), 'empty key was not restored'
                assert device.config_input('ai-config-base').get('text') == DEFAULT_BASE, 'default base was not restored'
                scenario.passed.append('empty-key/default-base configuration restored after restart')
            except Exception as exc:
                cleanup_errors.append('configuration restore: ' + str(exc))
        if mcp_touched:
            try:
                device.foreground()
                if original_mcp_running:
                    device.start_mcp()
                else:
                    device.stop_mcp()
                device.tap('AI')
            except Exception as exc:
                cleanup_errors.append('MCP state restore: ' + str(exc))
        if device.forwarded:
            try:
                device.run('fport', 'rm', 'tcp:' + str(args.mcp_port), 'tcp:8899')
            except Exception as exc:
                cleanup_errors.append('forward cleanup: ' + str(exc))
        if server is not None:
            server.shutdown()
            server.server_close()
        diagnostics['finished_at'] = utc_now()
        save('diagnostics.json', diagnostics)
        save('results.json', {'device': args.device, 'parameters': parameters, 'passed': scenario.passed, 'error': error,
                              'skipped': skipped, 'cleanup_errors': cleanup_errors,
                              'requests': scenario.requests, 'tool_responses': scenario.responses,
                              'wait_intervals_ms': scenario.wait_intervals_ms,
                              'coverage_limitations': limitations})
    if error or cleanup_errors:
        print('FAIL: ' + sanitize(error or '; '.join(cleanup_errors)), flush=True)
        return 1
    print('ALL PASS: ' + str(len(scenario.passed)), flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

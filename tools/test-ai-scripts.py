"""Exercise the on-device AI -> script tools loop against a local SSE mock.

Requires a test emulator with an empty API key and the default DeepSeek base URL;
otherwise the test skips without changing the configuration. No real AI request
is made. Only a harmless test script is executed. Temporary configuration and records are cleaned
up, and the MCP server and local forwards are stopped at the end.

python tools/test-ai-scripts.py --device 127.0.0.1:5555
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DEFAULT_BASE = 'https://api.deepseek.com'
REQUIRED_TOOLS = {'list_scripts', 'get_script', 'create_script', 'update_script', 'delete_script', 'run_javascript'}
FINAL_TEXT = '脚本工具链测试完成。'


class Scenario:
    def __init__(self):
        self.name = 'AI回归-' + str(time.time_ns())[-16:]
        self.content = '# 中文长正文 "保留"\n' * 600 + 'delay 10\n'
        assert len(self.content) > 6000
        self.updated = 'throw new Error("synthetic regression error")'
        self.corrected = '6 * 7'
        self.key = 'sk-local-test-' + str(time.time_ns())
        self.script_id = ''
        self.version = 0
        self.step = 0
        self.passed: list[str] = []
        self.error = ''
        self.finished = threading.Event()

    def accept(self, body: dict) -> dict:
        assert body.get('model') == 'hdcctl-custom-test-model', 'custom model was not sent'
        assert REQUIRED_TOOLS <= {t['function']['name'] for t in body['tools']}, 'AI request lacks script tools'
        if self.step == 0:
            self.passed.append('script library and JavaScript tools advertised to AI')
        else:
            messages = [m for m in body['messages'] if m['role'] == 'tool']
            assert len(messages) == self.step, 'unexpected AI tool-message count'
            last = messages[-1]
            expected = ['create_script', 'get_script', 'update_script', 'run_javascript',
                        'update_script', 'run_javascript', 'delete_script', 'list_scripts'][self.step - 1]
            assert last['name'] == expected, 'unexpected tool result'
            # Failed tools are explicitly marked; successful library responses remain complete JSON.
            result = None if self.step == 4 else json.loads(last['content'])
            if self.step == 1:
                assert result['name'] == self.name
                self.script_id = result['id']
                self.version = result['updated_at']
                self.passed.append('AI created a persisted script')
            elif self.step == 2:
                assert result['id'] == self.script_id and result['content'] == self.content, 'long body truncated or changed'
                assert len(result['content']) > 6000
                self.passed.append('AI received complete script body beyond 6000 characters')
            elif self.step == 3:
                assert result['name'] == self.name + '-改名' and result['updated_at'] > self.version
                self.version = result['updated_at']
                self.passed.append('AI updated script name and content')
            elif self.step == 4:
                assert '工具执行失败' in last['content'] and 'synthetic regression error' in last['content']
                self.passed.append('AI received the JavaScript error and explicit failure marker')
            elif self.step == 5:
                assert result['id'] == self.script_id and result['updated_at'] > self.version
                self.version = result['updated_at']
                self.passed.append('AI saved the corrected script using the current version')
            elif self.step == 6:
                assert result['ok'] and result['value'] == '42'
                self.passed.append('AI tested the corrected script successfully')
            elif self.step == 7:
                assert result['deleted'] is True and result['id'] == self.script_id
                self.passed.append('AI deleted the target script')
            elif self.step == 8:
                assert not any(s['id'] == self.script_id for s in result['scripts'])
                self.passed.append('AI listed scripts and verified deletion')
                return {'content': FINAL_TEXT}
        choices = [
            ('create_script', {'name': self.name, 'content': self.content}),
            ('get_script', {'id': self.script_id}),
            ('update_script', {'id': self.script_id, 'expected_updated_at': self.version,
                               'name': self.name + '-改名', 'content': self.updated}),
            ('run_javascript', {'script': self.updated, 'timeout_ms': 5000}),
            ('update_script', {'id': self.script_id, 'expected_updated_at': self.version, 'content': self.corrected}),
            ('run_javascript', {'script': self.corrected, 'timeout_ms': 5000}),
            ('delete_script', {'id': self.script_id, 'expected_updated_at': self.version}),
            ('list_scripts', {}),
        ]
        tool, args = choices[self.step]
        self.step += 1
        return {'tool_calls': [{'index': 0, 'id': 'mock_script_' + str(self.step), 'type': 'function',
                               'function': {'name': tool, 'arguments': json.dumps(args, ensure_ascii=False)}}]}


def make_handler(scenario: Scenario):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_POST(self):
            try:
                assert self.path.endswith('/chat/completions'), 'unexpected endpoint'
                assert self.headers.get('Authorization') == 'Bearer ' + scenario.key, 'unexpected local test authorization'
                body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                delta = scenario.accept(body)
                reason = 'tool_calls' if 'tool_calls' in delta else 'stop'
                chunks = [{'choices': [{'index': 0, 'delta': delta, 'finish_reason': None}]},
                          {'choices': [{'index': 0, 'delta': {}, 'finish_reason': reason}]}]
                data = ''.join('data: ' + json.dumps(c, ensure_ascii=False) + '\n\n' for c in chunks) + 'data: [DONE]\n\n'
                encoded = data.encode('utf-8')
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream; charset=utf-8')
                self.send_header('Content-Length', str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)
                self.wfile.flush()
                if reason == 'stop':
                    scenario.finished.set()
            except Exception as exc:
                scenario.error = str(exc)
                scenario.finished.set()
                try:
                    self.send_error(500, 'mock assertion failed')
                except OSError:
                    pass
    return Handler


class Emulator:
    def __init__(self, hdc: str, device: str, out: Path, port: int):
        self.hdc, self.device, self.out, self.port = hdc, device, out, port
        self.token = ''
        self.forwarded = False

    def run(self, *args: str) -> str:
        r = subprocess.run([self.hdc, '-t', self.device, *args], capture_output=True, text=True,
                           encoding='utf-8', errors='replace', timeout=30)
        if r.returncode:
            raise RuntimeError('hdc command failed: ' + r.stdout + r.stderr)
        return r.stdout

    def nodes(self) -> list[dict]:
        remote = '/data/local/tmp/ai-script-layout.json'
        self.run('shell', 'uitest dumpLayout -p ' + remote)
        raw = self.run('shell', 'cat ' + remote)
        def walk(n):
            yield n.get('attributes', {})
            for c in n.get('children', []):
                yield from walk(c)
        return list(walk(json.loads(raw)))

    def find(self, value: str, key: str = 'text', last: bool = False) -> dict:
        hits = [n for n in self.nodes() if n.get(key) == value and n.get('visible') == 'true']
        if not hits:
            raise AssertionError('Missing visible control: ' + value)
        return hits[-1] if last else hits[0]

    @staticmethod
    def center(n: dict) -> tuple[int, int]:
        x1, y1, x2, y2 = map(int, re.findall(r'-?\d+', n['bounds']))
        return (x1 + x2) // 2, (y1 + y2) // 2

    def tap(self, value: str, key: str = 'text', last: bool = False):
        if key == 'text' and value in ('MCP', '脚本'):
            self.tap('自动化')
        x, y = self.center(self.find(value, key, last))
        self.run('shell', f'uitest uiInput click {x} {y}')
        time.sleep(.25)

    def config(self):
        self.dismiss_keyboard()
        self.tap('AI')
        if any(n.get('text') == '配置' and n.get('visible') == 'true' for n in self.nodes()):
            self.tap('配置')

    def foreground(self):
        self.run('shell', 'aa start -a EntryAbility -b com.gtc.hdcctl')
        time.sleep(.8)

    def dismiss_keyboard(self):
        # Long-press Paste can leave no IME window, especially in password fields.
        # An unconditional Back then exits the app instead of dismissing a keyboard.
        ns = self.nodes()
        hide = next((n for n in ns if n.get('id') == 'hideButton' and n.get('visible') == 'true'), None)
        if hide is not None:
            # HarmonyOS secure keyboard omits bundleName but exposes its hide button.
            x, y = self.center(hide)
            self.run('shell', f'uitest uiInput click {x} {y}')
            time.sleep(.3)
            return
        ime_visible = any(n.get('visible') == 'true' and (
            'inputmethod' in n.get('bundleName', '').lower() or
            (n.get('type') == 'WindowScene' and n.get('id', '').startswith('keyboard'))
        ) for n in ns)
        if ime_visible:
            self.run('shell', 'uitest uiInput keyEvent Back')
            time.sleep(.25)

    def scroll_config(self, down: bool):
        # Use the Scroll's inner padding, outside TextInput bounds and the scrollbar.
        scroll = next(n for n in self.nodes() if n.get('type') == 'Scroll'
                      and n.get('visible') == 'true')
        left, top, right, bottom = map(int, re.findall(r'-?\d+', scroll['bounds']))
        x = left + 6
        high = top + (bottom - top) // 5
        low = bottom - (bottom - top) // 5
        start, end = (low, high) if down else (high, low)
        self.run('shell', f'uitest uiInput swipe {x} {start} {x} {end} 900')
        time.sleep(.25)

    def config_input(self, key: str):
        for attempt in range(4):
            hits = [n for n in self.nodes() if n.get('id') == key and n.get('visible') == 'true']
            if hits:
                return hits[0]
            if attempt < 3:
                self.scroll_config(down=key in ('ai-config-base', 'ai-config-model'))
        raise AssertionError('Configuration input is not reachable: ' + key)

    def tool(self, name: str, args: dict):
        body = {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call', 'params': {'name': name, 'arguments': args}}
        req = urllib.request.Request(f'http://127.0.0.1:{self.port}/mcp', data=json.dumps(body).encode(),
                                     headers={'Content-Type': 'application/json', 'Authorization': 'Bearer ' + self.token})
        result = json.loads(urllib.request.urlopen(req, timeout=20).read())['result']
        text = result['content'][0]['text']
        if result.get('isError'):
            raise AssertionError(text)
        return text

    def fill(self, key: str, value: str):
        self.tool('clipboard_set', {'text': value})
        n = self.config_input(key) if key.startswith('ai-config-') else self.find(key, 'id')
        x, y = self.center(n)
        self.run('shell', f'uitest uiInput click {x} {y}')
        time.sleep(.4)
        # Keyboard appearance resizes the page; re-read coordinates before opening the menu.
        for attempt in range(3):
            n = self.config_input(key) if key.startswith('ai-config-') else self.find(key, 'id')
            x, y = self.center(n)
            self.run('shell', f'uitest uiInput longClick {x} {y}')
            time.sleep(.3)
            if any(n.get('text') == '粘贴' and n.get('visible') == 'true' for n in self.nodes()):
                break
        else:
            raise AssertionError('Paste menu is not reachable for ' + key)
        if any(n.get('text') == '全选' and n.get('visible') == 'true' for n in self.nodes()):
            self.tap('全选', last=True)
        self.tap('粘贴', last=True)
        self.dismiss_keyboard()
        # Password values may be redacted; presence is verified by the mock's Authorization check.
        if key != 'ai-config-key':
            assert self.find(key, 'id').get('text') == value, 'input was not replaced: ' + key

    def save_config(self):
        for _ in range(3):
            if any(n.get('text') == '保存配置' and n.get('visible') == 'true' for n in self.nodes()):
                self.tap('保存配置')
                time.sleep(.5)
                return
            self.scroll_config(down=True)
        raise AssertionError('Save configuration button is not reachable')

    def start_mcp(self):
        self.tap('MCP')
        if any(n.get('text') == '启动服务' and n.get('visible') == 'true' for n in self.nodes()):
            self.tap('启动服务')
        self.token = next(n['text'] for n in self.nodes() if re.fullmatch(r'\d{6}', n.get('text', '')))
        self.run('fport', 'tcp:' + str(self.port), 'tcp:8899')
        self.forwarded = True

    def screenshot(self, name: str):
        remote = '/data/local/tmp/ai-script-shot.jpeg'
        self.run('shell', 'snapshot_display -f ' + remote)
        self.run('file', 'recv', remote, str(self.out / (name + '.jpeg')))


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument('--device', required=True)
    parser.add_argument('--hdc', default=shutil.which('hdc'))
    parser.add_argument('--mock-port', type=int, default=18081)
    parser.add_argument('--mcp-port', type=int, default=18901)
    args = parser.parse_args()
    if not args.hdc:
        parser.error('hdc must be on PATH or supplied via --hdc')
    out = Path(__file__).resolve().parents[1] / 'shots' / 'ai-scripts'
    out.mkdir(parents=True, exist_ok=True)
    emu = Emulator(args.hdc, args.device, out, args.mcp_port)
    scenario = Scenario()
    server = None
    config_changed = False
    clipboard_before = None
    error = None
    cleanup_errors = []
    try:
        emu.run('shell', 'aa start -a EntryAbility -b com.gtc.hdcctl')
        time.sleep(2)
        emu.config()
        ns = emu.nodes()
        key_node = next(n for n in ns if n.get('id') == 'ai-config-key')
        base_node = next(n for n in ns if n.get('id') == 'ai-config-base')
        model_node = emu.config_input('ai-config-model')
        empty_key = key_node.get('text', '') in ('', 'DeepSeek API Key（sk-…）')
        explicitly_unconfigured = any(n.get('text') == '尚未配置 Key' for n in ns)
        if not empty_key or not explicitly_unconfigured or base_node.get('text', '').rstrip('/') != DEFAULT_BASE or model_node.get('text') != 'deepseek-flash':
            print('SKIP: emulator already has an AI configuration; no settings changed.', flush=True)
            return 0
        emu.start_mcp()
        print('STEP: emulator preflight passed; preparing local AI endpoint.', flush=True)
        try:
            clipboard_before = emu.tool('clipboard_get', {})
            if clipboard_before.startswith('(剪贴板为空'):
                clipboard_before = None
        except Exception:
            pass
        server = ThreadingHTTPServer(('127.0.0.1', args.mock_port), make_handler(scenario))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        emu.config()
        config_changed = True  # Restore even if configuring fails halfway through.
        emu.fill('ai-config-base', f'http://10.0.2.2:{args.mock_port}')
        emu.fill('ai-config-key', scenario.key)
        emu.fill('ai-config-model', 'hdcctl-custom-test-model')
        emu.save_config()
        print('STEP: local AI configuration saved.', flush=True)
        emu.tap('新对话')
        emu.fill('ai-chat-input', '执行本地脚本回归：新建、查看、修改并测试脚本，出错后修正再测试，最后删除测试脚本并查看列表。')
        emu.tap('发送')
        print('STEP: waiting for the AI tool loop.', flush=True)
        if not scenario.finished.wait(60):
            raise AssertionError('AI loop did not complete within 60 seconds; verify emulator access to 10.0.2.2')
        if scenario.error:
            raise AssertionError(scenario.error)
        assert scenario.step == 8, 'not all tools were invoked'
        for _ in range(5):
            if any(n.get('text') == FINAL_TEXT for n in emu.nodes()):
                break
            time.sleep(.5)
        else:
            raise AssertionError('AI final response did not reach the chat UI')
        scenario.passed.append('final AI response displayed in chat')
        emu.screenshot('completed-chat')
        print('PASS: on-device AI loop used script library and JavaScript tools.', flush=True)
    except Exception as exc:
        error = str(exc) or repr(exc)
    finally:
        if config_changed:
            print('STEP: restoring configuration and cleaning temporary test records.', flush=True)
        if emu.token and emu.forwarded:
            # Do not touch records belonging to another run or to the user.
            try:
                records = json.loads(emu.tool('list_scripts', {}))['scripts']
                for item in records:
                    if item['name'] in (scenario.name, scenario.name + '-改名'):
                        emu.tool('delete_script', {'id': item['id'], 'expected_updated_at': item['updated_at']})
            except Exception as exc:
                cleanup_errors.append('test script cleanup: ' + str(exc))
        if config_changed:
            try:
                # Recover from a failed input step leaving the application in the background.
                emu.foreground()
                if any(n.get('text') == '停止' and n.get('visible') == 'true' for n in emu.nodes()):
                    emu.tap('停止')
                emu.config()
                emu.fill('ai-config-base', DEFAULT_BASE)
                emu.fill('ai-config-model', 'deepseek-flash')
                # Preferences save trims whitespace; pasting a space clears the key
                # without depending on a broken emulator keyboard's Delete key.
                emu.fill('ai-config-key', ' ')
                emu.save_config()
                if clipboard_before is not None:
                    emu.tool('clipboard_set', {'text': clipboard_before})
                else:
                    emu.tool('clipboard_set', {'text': ''})
                emu.run('shell', 'aa force-stop com.gtc.hdcctl')
                emu.run('shell', 'aa start -a EntryAbility -b com.gtc.hdcctl')
                time.sleep(2)
                emu.config()
                ns = emu.nodes()
                assert any(n.get('text') == '尚未配置 Key' for n in ns), 'empty-key configuration not restored'
                assert next(n for n in ns if n.get('id') == 'ai-config-base')['text'] == DEFAULT_BASE
                assert emu.config_input('ai-config-model')['text'] == 'deepseek-flash'
                scenario.passed.append('default AI configuration restored after restart')
            except Exception as exc:
                cleanup_errors.append('AI configuration restore: ' + str(exc))
        if emu.token:
            try:
                emu.foreground()
                emu.tap('MCP')
                if any(n.get('text') == '停止服务' and n.get('visible') == 'true' for n in emu.nodes()):
                    emu.tap('停止服务')
                emu.tap('AI')
            except Exception as exc:
                cleanup_errors.append('MCP stop: ' + str(exc))
        if emu.forwarded:
            try:
                emu.run('fport', 'rm', 'tcp:' + str(args.mcp_port), 'tcp:8899')
            except Exception as exc:
                cleanup_errors.append('forward cleanup: ' + str(exc))
        if server is not None:
            server.shutdown()
            server.server_close()
        report = {'device': args.device, 'passed': scenario.passed, 'error': error, 'cleanup_errors': cleanup_errors}
        (out / 'results.json').write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding='utf-8')
    if error or cleanup_errors:
        print('FAIL: ' + (error or '; '.join(cleanup_errors)), flush=True)
        return 1
    print('ALL PASS: ' + str(len(scenario.passed)), flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

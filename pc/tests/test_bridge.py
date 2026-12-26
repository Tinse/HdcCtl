import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from hdcctl_pc.bridge import Bridge
from hdcctl_pc.server import API, LOCAL
from hdcctl_pc.transport import Phone, RemoteError, data


def response(value):
    return {'content': [{'type': 'text', 'text': json.dumps(value)}], 'structuredContent': {'data': value}}


class FakePhone:
    endpoint = 'http://127.0.0.1:18899/mcp'
    token = 'unit-test-credential'

    def __init__(self):
        self.runs, self.keys, self.calls = {}, {}, []
        self.revision, self.fail, self.lost_start, self.lost_cancel = 4, False, False, False

    def tools(self):
        if self.fail:
            raise RemoteError('offline')
        return [{'name': n, 'description': n, 'inputSchema': {'type': 'object'}} for n in
                ['get_script', 'execute_script', 'get_run', 'read_run_events', 'cancel_run', 'screenshot']]

    def call(self, name, args):
        self.calls.append((name, dict(args)))
        if self.fail:
            raise RemoteError('offline')
        if name == 'get_script':
            return response({'revision': args.get('revision', self.revision)})
        if name == 'execute_script':
            key = args['idempotency_key']
            if key not in self.keys:
                self.keys[key] = 'run-' + str(len(self.keys))
                self.runs[self.keys[key]] = {'id': self.keys[key], 'state': 'running', 'result': {'text': '', 'imageB64': 'secret-image'}}
            if self.lost_start:
                self.lost_start = False
                raise RemoteError('connection lost after dispatch')
            return response(self.runs[self.keys[key]])
        if name == 'get_run':
            return response(dict(self.runs[args['run_id']]))
        if name == 'cancel_run':
            self.runs[args['run_id']]['state'] = 'cancelled'
            if self.lost_cancel:
                self.lost_cancel = False
                raise RemoteError('lost cancellation response')
            return response(self.runs[args['run_id']])
        if name == 'read_run_events':
            return response([{'sequence': s, 'type': 'log', 'message': 'event ' + str(s)} for s in range(1, 5) if s > args['after']])
        if name == 'screenshot':
            return {'content': [{'type': 'image', 'mimeType': 'image/png', 'data': 'aW1hZ2U='}]}
        raise AssertionError(name)


class BridgeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name) / 'db.sqlite3'
        self.phone = FakePhone()
        self.bridge = Bridge(self.phone, self.path)

    def start(self):
        return self.bridge.start('request-1', 'test goal', {'script_id': 'saved-1'})

    def test_persisted_idempotency_and_revision_after_lost_response(self):
        self.phone.lost_start = True
        a = self.start()
        self.assertIsNone(a['run_id'])
        self.assertEqual(a['connection'], 'unavailable')
        self.phone.revision = 7
        self.bridge = Bridge(self.phone, self.path)
        b = self.start()
        self.assertEqual(a['id'], b['id'])
        self.assertEqual(len(self.phone.runs), 1)
        submissions = [args for name, args in self.phone.calls if name == 'execute_script']
        self.assertEqual(submissions[0], submissions[1])
        self.assertEqual(submissions[1]['revision'], 4)
        self.assertNotIn('imageB64', b['snapshot']['result'])

    def test_no_duplicate_submit_on_known_run(self):
        a = self.start()
        for _ in range(3):
            self.bridge.sync(a['id'])
        self.assertEqual(sum(n == 'execute_script' for n, _ in self.phone.calls), 1)
        self.assertEqual(len(self.bridge.store.history(a['id'])), 4)
        self.assertEqual(self.bridge.store.get(a['id'])['cursor'], 4)

    def test_conflict_and_identity_isolation(self):
        task = self.start()
        with self.assertRaisesRegex(ValueError, 'CONFLICT'):
            self.bridge.start('request-1', 'new goal', {'source': '0', 'language': 'javascript'})
        self.phone.token = 'different-credential'
        other = Bridge(self.phone, self.path)
        self.assertEqual(other.store.list(), [])
        with self.assertRaisesRegex(ValueError, 'NOT_FOUND'):
            other.store.get(task['id'])

    def test_disconnect_does_not_become_run_failure(self):
        task = self.start()
        self.phone.fail = True
        task = self.bridge.sync(task['id'])
        self.assertEqual(task['state'], 'running')
        self.assertEqual(task['connection'], 'unavailable')
        self.phone.fail = False
        self.assertEqual(self.bridge.sync(task['id'])['connection'], 'online')

    def test_cancel_survives_restart_and_lost_response(self):
        task = self.start()
        # Simulate process exit after persisting intent but before immediate delivery.
        # Otherwise the delivery thread races the deliberately lost reply below.
        from unittest.mock import patch
        with patch('threading.Thread.start'):
            self.bridge.cancel(task['id'])
        self.phone.lost_cancel = True
        task = Bridge(self.phone, self.path).sync(task['id'])
        self.assertTrue(task['cancel_requested'])
        self.assertEqual(task['state'], 'running')
        task = Bridge(self.phone, self.path).sync(task['id'])
        self.assertEqual(task['state'], 'cancelled')

    def test_events_and_cursor_rollback_together(self):
        task = self.start()
        with self.assertRaises(ValueError):
            self.bridge.store.append_events(task['id'], [{'sequence': 5}, {'sequence': 'invalid'}])
        self.assertEqual(self.bridge.store.get(task['id'])['cursor'], 4)
        self.assertEqual(len(self.bridge.store.history(task['id'])), 4)

    def test_concurrent_submissions_use_one_run(self):
        results, errors = [], []
        def start():
            try:
                results.append(Bridge(self.phone, self.path).start('same', 'goal', {'language': 'javascript', 'source': '0'}))
            except Exception as exc:
                errors.append(exc)
        workers = [threading.Thread(target=start) for _ in range(4)]
        for w in workers:
            w.start()
        for w in workers:
            w.join()
        self.assertFalse(errors)
        self.assertEqual(len(self.phone.runs), 1)
        self.assertEqual(len(set(t['id'] for t in results)), 1)

    def test_images_forwarded_and_credentials_redacted(self):
        api = API(self.bridge)
        api.refresh()
        self.assertEqual(api.call('phone_screenshot', {})['content'][0]['type'], 'image')
        task = self.start()
        api.call('pc_note', {'task_id': task['id'], 'role': 'assistant', 'text': self.phone.token})
        self.assertEqual(self.bridge.store.notes(task['id'])[0]['text'], '[REDACTED]')
        with self.assertRaises(ValueError):
            api.call('pc_start', {'request_key': 'x', 'goal': 'goal', 'execution': {'source': self.phone.token, 'language': 'javascript'}})
        with self.assertRaises(ValueError):
            api.call('pc_events', {'task_id': task['id'], 'limit': True})

    def test_offline_discovery_keeps_local_tools_and_does_not_retry_direct_calls(self):
        api = API(self.bridge)
        api.refresh()
        self.phone.fail = True
        before = len(self.phone.calls)
        result = api.call('phone_screenshot', {})
        self.assertTrue(result['isError'])
        self.assertEqual(len(self.phone.calls), before + 1)
        self.assertEqual({x['name'] for x in api.tools()}, {x['name'] for x in LOCAL})
        self.assertFalse(api.call('pc_list', {})['isError'])

    def test_terminal_log_backlog_drains_after_first_page_budget(self):
        task = self.start()
        self.phone.runs[task['run_id']]['state'] = 'succeeded'
        original = self.phone.call
        def with_events(name, args):
            if name == 'read_run_events':
                return response([{'sequence': s, 'message': str(s)} for s in
                    range(args['after'] + 1, min(args['after'] + 201, 1251))])
            return original(name, args)
        self.phone.call = with_events
        task = self.bridge.sync(task['id'])
        self.assertEqual(task['state'], 'succeeded')
        self.assertFalse(task['events_complete'])
        worker = self.bridge.start_monitor()
        try:
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline and not self.bridge.store.get(task['id'])['events_complete']:
                time.sleep(.02)
            self.assertTrue(self.bridge.store.get(task['id'])['events_complete'])
            self.assertEqual(self.bridge.store.get(task['id'])['cursor'], 1250)
        finally:
            self.bridge.stop.set()
            worker.join(3)

    def test_cancel_intent_during_blocked_sync_is_not_lost(self):
        task = self.start()
        entered, release = threading.Event(), threading.Event()
        original = self.phone.call
        def blocking(name, args):
            if name == 'get_run':
                entered.set()
                release.wait(3)
            return original(name, args)
        self.phone.call = blocking
        worker = threading.Thread(target=lambda: self.bridge.sync(task['id']))
        worker.start()
        try:
            self.assertTrue(entered.wait(2))
            started = time.monotonic()
            self.assertTrue(self.bridge.cancel(task['id'])['cancel_requested'])
            self.assertLess(time.monotonic() - started, .5)
        finally:
            release.set()
            worker.join(3)
        self.assertTrue(self.bridge.store.get(task['id'])['cancel_requested'])
        self.assertEqual(self.bridge.sync(task['id'])['state'], 'cancelled')


class HttpFixture:
    def __init__(self):
        self.fake, self.ids, self.auth = FakePhone(), [], []
        self.sse, self.slow, self.redirect = False, False, False
        owner = self
        class Handler(BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'
            def log_message(self, *args):
                pass
            def do_POST(self):
                value = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                owner.auth.append(self.headers.get('Authorization'))
                if owner.redirect:
                    self.send_response(302)
                    self.send_header('Location', 'http://127.0.0.1:1/secret')
                    self.send_header('Content-Length', '0')
                    self.end_headers()
                    return
                if 'id' not in value:
                    self.send_response(202)
                    self.send_header('Content-Length', '0')
                    self.end_headers()
                    return
                owner.ids.append(value['id'])
                method = value['method']
                if method == 'initialize':
                    result = {'protocolVersion': '2025-06-18', 'capabilities': {'tools': {}}}
                elif method == 'tools/list':
                    if owner.slow:
                        time.sleep(.7)
                    result = {'tools': owner.fake.tools()}
                elif method == 'ping':
                    result = {}
                else:
                    result = owner.fake.call(value['params']['name'], value['params']['arguments'])
                raw = json.dumps({'jsonrpc': '2.0', 'id': value['id'], 'result': result}).encode()
                if owner.sse:
                    raw = b': heartbeat\n\nevent: message\ndata: ' + raw + b'\n\n'
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream' if owner.sse else 'application/json')
                self.send_header('Content-Length', str(len(raw)))
                self.send_header('Mcp-Session-Id', 'fixture-session')
                self.end_headers()
                try:
                    self.wfile.write(raw)
                except (BrokenPipeError, ConnectionResetError):
                    pass
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.url = 'http://127.0.0.1:' + str(self.server.server_port) + '/mcp'
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class TransportTests(unittest.TestCase):
    def setUp(self):
        self.http = HttpFixture()
        self.addCleanup(self.http.close)
        self.phone = Phone(self.http.url, 'test-auth-token', 2)

    def test_json_sse_new_ids_and_session(self):
        self.assertEqual(len(self.phone.tools()), 6)
        self.assertEqual(self.phone.session, 'fixture-session')
        self.http.sse = True
        self.assertEqual(len(self.phone.tools()), 6)
        self.assertEqual(len(self.http.ids), len(set(self.http.ids)))
        self.assertTrue(all(a == 'Bearer test-auth-token' for a in self.http.auth))

    def test_redirect_is_not_followed(self):
        self.http.redirect = True
        with self.assertRaisesRegex(RemoteError, 'HTTP_302'):
            self.phone.tools()

    def test_stdio_subprocess_handshake_image_and_parallel_ping(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = subprocess.Popen([sys.executable, str(Path(__file__).resolve().parents[1] / 'hdcctl-pc.py'),
                '--endpoint', self.http.url, '--db', str(Path(tmp) / 'db'), 'serve'],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                env={**os.environ, 'HDCCTL_TOKEN': 'test-auth-token'})
            messages = queue.Queue()
            def reader():
                for line in p.stdout:
                    messages.put(json.loads(line))
            thread = threading.Thread(target=reader, daemon=True)
            thread.start()
            def send(value):
                p.stdin.write((json.dumps({'jsonrpc': '2.0', **value}) + '\n').encode())
                p.stdin.flush()
            try:
                send({'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18'}})
                self.assertEqual(messages.get(timeout=3)['result']['protocolVersion'], '2025-06-18')
                send({'method': 'notifications/initialized'})
                self.http.slow = True
                send({'id': 2, 'method': 'tools/list'})
                send({'id': 3, 'method': 'ping'})
                self.assertEqual(messages.get(timeout=3)['id'], 3)
                self.assertIn('phone_execute_script', [t['name'] for t in messages.get(timeout=3)['result']['tools']])
                send({'id': 4, 'method': 'tools/call', 'params': {'name': 'phone_screenshot', 'arguments': {}}})
                self.assertEqual(messages.get(timeout=3)['result']['content'][0]['type'], 'image')
                send({'id': 5, 'method': 'tools/call', 'params': {'name': 'pc_start', 'arguments': {
                    'request_key': 'stdio-test', 'goal': 'test', 'execution': {'language': 'javascript', 'source': '0'}}}})
                task = data(messages.get(timeout=3)['result'])
                self.assertEqual(task['state'], 'running')
                p.stdin.close()
                p.wait(timeout=5)
                self.assertEqual(p.returncode, 0)
                self.assertEqual(p.stderr.read(), b'')
            finally:
                if p.poll() is None:
                    p.kill()
                    p.wait()
                p.stdout.close()
                p.stderr.close()


if __name__ == '__main__':
    unittest.main()

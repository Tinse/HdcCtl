import base64
import hashlib
import http.client
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from test_interactive import ScreenPhone
from hdcctl_pc.bridge import Bridge
from hdcctl_pc.server import API
from hdcctl_pc.dashboard import Dashboard
from hdcctl_pc.transport import Phone, RemoteError


class ConditionalPhone(ScreenPhone):
    def __init__(self):
        super().__init__()
        self.captures = self.image_chars_sent = 0

    def tools(self):
        return [{'name': 'screenshot', 'inputSchema': {'properties': {'if_hash': {'type': 'string'}}}}]

    def call(self, name, args):
        out = super().call(name, args)
        if name == 'screenshot':
            self.captures += 1
            digest = hashlib.sha256(self.pixels.encode()).hexdigest()
            out['content'][0]['text'] += '\nimage_hash=' + digest
            if args.get('if_hash') == digest:
                out['content'] = out['content'][:1]
                out['content'][0]['text'] += '\nunchanged=true'
            else:
                self.image_chars_sent += len(self.pixels)
        return out


class ImagePerformanceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.phone = ConditionalPhone()
        self.api = API(Bridge(self.phone, Path(self.tmp.name) / 'test.db'))
        self.ui = self.api.interactive

    def test_unchanged_phone_image_omitted_but_observation_is_fresh(self):
        first = self.ui.observe()
        second = self.ui.observe(since_hash=first['hash'])
        self.assertEqual(self.phone.captures, 2)
        self.assertEqual(self.phone.image_chars_sent, len(self.phone.pixels))
        self.assertNotEqual(first['id'], second['id'])
        self.assertFalse(second['changed'])
        self.assertNotIn('image', second)
        self.phone.pixels = base64.b64encode(b'changed').decode()
        third = self.ui.observe(since_hash=second['hash'])
        self.assertIn('image', third)
        self.assertTrue(third['changed'])

    def test_preview_reuses_agent_capture_without_refreshing_time(self):
        first = self.ui.observe()
        second = self.ui.preview()
        self.assertEqual(self.phone.captures, 1)
        self.assertEqual(first['id'], second['id'])
        self.assertEqual(first['started_at'], second['started_at'])
        self.assertTrue(second['cached'])
        self.ui.latest['received_at'] -= 3
        self.ui.preview()
        self.assertEqual(self.phone.captures, 2)

    def test_frame_cache_byte_budget_and_oversize_rejection(self):
        with patch('hdcctl_pc.interactive.MAX_FRAME_BYTES', 16):
            for _ in range(5):
                self.ui.observe()
            self.assertLessEqual(sum(len(f['image']['data']) for f in self.ui.frames.values()), 16)
        with patch('hdcctl_pc.interactive.MAX_IMAGE_CHARS', 4):
            with self.assertRaisesRegex(ValueError, 'TOO_LARGE'):
                self.ui.observe()

    def test_http_metadata_excludes_base64_and_binary_preserves_bytes(self):
        payload = bytes(range(256)) * 4096
        self.phone.pixels = base64.b64encode(payload).decode()
        class Model:
            model = 'test'
        dashboard = Dashboard(self.api, port=0, model=Model())
        dashboard.start()
        self.addCleanup(dashboard.close)
        def request(path, body=None, auth=True):
            conn = http.client.HTTPConnection('127.0.0.1', dashboard.server.server_port, timeout=3)
            headers = {'X-HdcCtl-Token': dashboard.token} if auth else {}
            conn.request('GET' if body is None else 'POST', path, json.dumps(body) if body is not None else None, headers)
            response = conn.getresponse()
            value, status = response.read(), response.status
            conn.close()
            return status, value
        status, raw = request('/api/observe', {})
        self.assertEqual(status, 200)
        self.assertLess(len(raw), 2000)
        metadata = json.loads(raw)
        self.assertNotIn('image', metadata)
        self.assertEqual(request(metadata['image_url'], auth=False)[0], 403)
        dashboard.image_slots.acquire(); dashboard.image_slots.acquire()
        try:
            self.assertEqual(request(metadata['image_url'])[0], 429)
            self.assertEqual(request('/api/status')[0], 200)
        finally:
            dashboard.image_slots.release(); dashboard.image_slots.release()
        status, binary = request(metadata['image_url'])
        self.assertEqual(status, 200)
        self.assertEqual(binary, payload)
        self.assertLess(len(binary), len(self.phone.pixels))
        _, unchanged = request('/api/observe', {'since_hash': metadata['hash']})
        self.assertNotIn('image_url', json.loads(unchanged))
        task = self.api.bridge.store.create('big', 'summary', {'source': 'x' * 1000000})
        self.api.bridge.store.patch(task['id'], snapshot={'text': 'y' * 1000000})
        _, summary = request('/api/status')
        self.assertLess(len(summary), 3000)

    def test_slow_stream_deadline_and_fragmented_sse(self):
        phone = Phone('http://127.0.0.1:1/mcp', 'test', .1)
        class Stream:
            def read1(self, size):
                return b'x' * min(100, size)
        with patch('hdcctl_pc.transport.time.monotonic', side_effect=[0, .06, .12]):
            iterator = phone._chunks(Stream(), .1)
            self.assertEqual(len(next(iterator)), 100)
            with self.assertRaisesRegex(RemoteError, 'DEADLINE'):
                next(iterator)
        raw = b'data: {"id":"request","result":{"ok":true}}\r\n\r\n'
        class Fragmented:
            def __init__(self):
                self.chunks = iter([raw[i:i+3] for i in range(0, len(raw), 3)] + [b''])
            def read1(self, size):
                return next(self.chunks)
        self.assertTrue(phone._sse(Fragmented(), 'request')['result']['ok'])

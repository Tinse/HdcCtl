import gc
import http.client
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from test_bridge import FakePhone
from test_image_performance import ConditionalPhone
from hdcctl_pc.agent import CompatibleModel
from hdcctl_pc.bridge import Bridge
from hdcctl_pc.dashboard import Dashboard
from hdcctl_pc.server import API
from hdcctl_pc.store import Store
from hdcctl_pc.transport import Phone, RemoteError, bounded_chunks


class RefactorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.phone = FakePhone()
        self.bridge = Bridge(self.phone, Path(self.tmp.name) / 'pc.db')
        self.store = self.bridge.store
        self.api = API(self.bridge)

    def test_status_counts_all_tasks_without_reading_payloads(self):
        with self.store.connect() as db:
            db.executemany('INSERT INTO tasks(id,scope,request_key,goal,original,state,connection,created,updated) '
                           "VALUES(?,?,?,'goal','{}','running','online',1,1)",
                           [(str(i), self.store.scope, str(i)) for i in range(1001)])
        with patch.object(Store, 'decode', side_effect=AssertionError('read a payload')):
            self.assertIn('"cached_tasks": 1001', self.api.call('pc_status', {})['content'][0]['text'])
            self.assertTrue(self.store.busy())
            self.assertEqual(len(self.store.unfinished_ids()), 1001)
            self.assertEqual(self.store.monitored_ids(), [])

    def test_cursor_and_scope_are_checked_without_decoding_source(self):
        key = self.store.create('events', 'test', {'source': 'a' * 10000})['id']
        other = Store(self.store.path, 'other')
        with patch.object(Store, 'decode', side_effect=AssertionError('read a payload')):
            self.assertEqual(self.store.append_events(key, [{'sequence': 5}, {'sequence': 3}]), 5)
            self.assertEqual(self.store.append_events(key, [{'sequence': 3}]), 5)
            self.assertEqual(self.store.append_events(key, []), 5)
            with self.assertRaisesRegex(ValueError, 'TASK_NOT_FOUND'):
                other.append_events(key, [{'sequence': 6}])
            with self.assertRaisesRegex(ValueError, 'TASK_NOT_FOUND'):
                other.patch(key, state='cancelled')
        self.assertEqual([e['sequence'] for e in self.store.history(key)], [3, 5])

    def test_task_locks_released_when_unreferenced(self):
        lock = self.bridge.task_lock('same')
        self.assertIs(lock, self.bridge.task_lock('same'))
        for i in range(100):
            with self.bridge.task_lock(str(i)):
                pass
        gc.collect()
        self.assertEqual(list(self.bridge.locks), ['same'])

    def test_paused_allows_observation_but_not_side_effects_or_unknown_tools(self):
        self.store.block(True)
        self.api.refresh()
        self.assertIn('content', self.api.call('phone_screenshot', {}))
        for name, args in [('screenshot', {'save_path': 'test.png'}), ('get_future_tool', {}), ('execute_script', {})]:
            with self.assertRaisesRegex(ValueError, 'PAUSED'):
                self.api.call('phone_' + name, args)
        self.assertEqual(self.phone.calls, [('screenshot', {})])

    def test_model_and_phone_endpoint_validation(self):
        for url in ['http://example.invalid/model', 'https://user@example.invalid/model', 'https://localhost:99999/']:
            with self.assertRaises(ValueError):
                CompatibleModel(url, 'test-only', 'test')
        for url in ['http://127.0.0.1:8000/model', 'http://[::1]:8000/model', 'https://example.invalid/model']:
            self.assertEqual(CompatibleModel(url, 'test-only', 'test').endpoint, url)
        with self.assertRaises(ValueError):
            Phone('http://localhost:8899/mcp', 'invalid\nvalue')

    def test_model_response_budget(self):
        class Stream:
            def read1(self, size):
                return b'abc'
        with self.assertRaisesRegex(RemoteError, 'MODEL_RESPONSE_TOO_LARGE'):
            list(bounded_chunks(Stream(), float('inf'), 4, 'MODEL'))
        with self.assertRaisesRegex(RemoteError, 'MODEL_RESPONSE_DEADLINE'):
            list(bounded_chunks(Stream(), 0, 4, 'MODEL'))

    def test_reused_image_skips_rehash_but_new_observation_is_recorded(self):
        ui = API(Bridge(ConditionalPhone(), self.store.path)).interactive
        first = ui.observe()
        with patch('hdcctl_pc.interactive.hashlib') as hashes:
            second = ui.observe(since_hash=first['hash'])
            hashes.sha256.assert_not_called()
        self.assertEqual(first['hash'], second['hash'])
        self.assertNotEqual(first['id'], second['id'])

    def test_console_rejects_ambiguous_request_headers(self):
        server = Dashboard(self.api, port=0, model=object())
        server.start()
        self.addCleanup(server.close)
        for name, value, expected in [('Content-Length', '2', 400), ('X-HdcCtl-Token', server.token, 403)]:
            conn = http.client.HTTPConnection('127.0.0.1', server.server.server_port, timeout=3)
            try:
                conn.putrequest('POST', '/api/tool')
                conn.putheader('X-HdcCtl-Token', server.token)
                conn.putheader('Content-Length', '2')
                conn.putheader(name, value)
                conn.endheaders(b'{}')
                with conn.getresponse() as response:
                    self.assertEqual(response.status, expected)
                    response.read()
            finally:
                conn.close()
        self.assertEqual(self.phone.calls, [])

import http.client
import json
import tempfile
import threading
import time
import unittest
from pathlib import Path

from test_bridge import FakePhone, response
from hdcctl_pc.bridge import Bridge
from hdcctl_pc.server import API
from hdcctl_pc.agent import Agent
from hdcctl_pc.dashboard import Dashboard


class ScreenPhone(FakePhone):
    def __init__(self):
        super().__init__()
        self.pixels = 'aW1hZ2U='
        self.foreground = 'example.app'

    def call(self, name, args):
        if name == 'observe':
            return response({'bundle': 'example.app', 'tree': [{'text': 'Settings'}]})
        if name == 'current_app':
            return response('bundle=' + self.foreground + '\nability=Main')
        if name == 'screenshot':
            return {'content': [{'type': 'text', 'text': 'screen 1000×2000'},
                                {'type': 'image', 'mimeType': 'image/png', 'data': self.pixels}]}
        if name == 'list_runs':
            return response([dict(r, request={'idempotencyKey': key}) for key, rid in self.keys.items()
                             for r in [self.runs[rid]]])
        return super().call(name, args)


class InteractiveTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.phone = ScreenPhone()
        self.path = Path(self.tmp.name) / 'pc.db'
        self.b = Bridge(self.phone, self.path)
        self.api = API(self.b)
        self.ui = self.api.interactive
        self.s = self.ui.create('Test')

    def running(self):
        self.s = self.ui.control(self.s['id'], 'resume')
        return self.s

    def args(self, frame=None):
        frame = frame or self.ui.observe()
        return dict(session_id=self.s['id'], epoch=self.s['epoch'], observation_id=frame['id'],
                    action_id='action-1', action='tap', arguments={'x': .25, 'y': .8})

    def test_observe_hash_and_app_change(self):
        frame = self.ui.observe()
        same = self.ui.observe(since_hash=frame['hash'])
        self.assertNotIn('image', same)
        self.assertFalse(same['changed'])
        self.phone.foreground = 'different.app'
        with self.assertRaisesRegex(ValueError, 'APP_CHANGED'):
            self.ui.observe()

    def test_unknown_foreground_is_visible_but_not_coordinate_controllable(self):
        original = self.phone.call
        def call(name, args):
            if name == 'observe':
                return response({'bundle': '', 'nodes': []})
            return original(name, args)
        self.phone.call = call
        self.phone.foreground = ''
        self.running()
        frame = self.ui.observe()
        self.assertFalse(frame['app_known'])
        with self.assertRaisesRegex(ValueError, 'FOREGROUND_UNKNOWN'):
            self.ui.action(**self.args(frame))

    def test_stop_also_invalidates_manual_session(self):
        self.s = self.ui.control(self.s['id'], 'takeover')
        args = self.args()
        self.ui.stop_all()
        with self.assertRaisesRegex(ValueError, 'Take control'):
            self.ui.action(**args, manual=True)

    def test_full_export_keeps_older_messages(self):
        with self.b.store.connect() as db:
            db.executemany('INSERT INTO pc_messages(session_id,role,text,created) VALUES(?,?,?,?)',
                           [(self.s['id'], 'user', str(i), time.time()) for i in range(205)])
        self.assertEqual(len(self.b.store.session(self.s['id'])['messages']), 200)
        self.assertEqual(len(self.b.store.export_session(self.s['id'])['messages']), 205)

    def test_external_agent_reply_and_completion_are_generation_bound(self):
        self.running()
        args = {'session_id': self.s['id'], 'epoch': self.s['epoch'], 'text': 'Goal observed', 'completion_evidence': 'Current screen shows the result'}
        task = self.ui.action(**self.args())
        with self.assertRaisesRegex(ValueError, 'WAIT_FOR_PHONE_STOP'):
            self.api.call('pc_session_reply', args)
        self.phone.runs[task['run_id']]['state'] = 'succeeded'
        self.b.sync(task['id'])
        self.api.call('pc_session_reply', args)
        current = self.b.store.session(self.s['id'])
        self.assertEqual(current['state'], 'completed')
        self.assertEqual(current['messages'][-1]['role'], 'assistant')
        with self.assertRaisesRegex(ValueError, 'STALE_GENERATION'):
            self.api.call('pc_session_reply', args)

    def test_windows_hotkey_registration_and_message_dispatch(self):
        import os
        if os.name != 'nt':
            self.skipTest('Windows only')
        import ctypes
        from hdcctl_pc.hotkey import StopHotkey
        delivered = threading.Event()
        hotkey = StopHotkey(delivered.set)
        if not hotkey.start():
            self.skipTest('Hotkey is owned by another console')
        try:
            self.assertTrue(ctypes.windll.user32.PostThreadMessageW(hotkey.thread_id, 0x0312, 1, 0))
            self.assertTrue(delivered.wait(2))
        finally:
            hotkey.close()

    def test_durable_action_and_coordinate_conversion(self):
        self.running()
        args = self.args()
        task = self.ui.action(**args)
        self.assertEqual(self.ui.action(**args)['id'], task['id'])
        restored = API(Bridge(self.phone, self.path)).interactive
        self.assertEqual(restored.action(**args)['id'], task['id'])
        self.assertEqual(len(self.phone.runs), 1)
        source = self.b.store.get(task['id'])['execution']['source']
        self.assertIn('"x": 250', source)
        self.assertIn('"y": 1600', source)
        with self.assertRaisesRegex(ValueError, 'CONFLICT'):
            self.ui.action(**dict(args, arguments={'x': .2, 'y': .3}))

    def test_old_epoch_and_old_screen_rejected(self):
        self.running()
        args = self.args()
        self.phone.pixels = 'bmV3'
        self.ui.observe()
        with self.assertRaisesRegex(ValueError, 'STALE_OBSERVATION'):
            self.ui.action(**args)
        self.ui.message(self.s['id'], 'New direction')
        with self.assertRaisesRegex(ValueError, 'STALE_GENERATION'):
            self.ui.action(**args)
        self.assertFalse(self.phone.runs)

    def test_expired_frame_rejected(self):
        self.running()
        frame = self.ui.observe()
        self.ui.frames[frame['id']]['started_at'] -= 31
        with self.assertRaisesRegex(ValueError, 'STALE_OBSERVATION'):
            self.ui.action(**self.args(frame))

    def test_stop_persists_and_manual_is_explicit(self):
        self.running()
        self.ui.stop_all()
        other = API(Bridge(self.phone, self.path))
        with self.assertRaisesRegex(ValueError, 'PAUSED'):
            other.call('phone_execute_script', {})
        self.s = self.ui.control(self.s['id'], 'takeover')
        task = self.ui.action(**self.args(), manual=True)
        self.assertEqual(task['state'], 'running')
        with self.assertRaisesRegex(ValueError, 'WAIT_FOR_PHONE_STOP'):
            self.ui.control(self.s['id'], 'resume')
        self.b.cancel(task['id'])
        self.b.sync(task['id'])

    def test_lost_start_stop_reconciles_without_resubmission(self):
        self.running()
        self.phone.lost_start = True
        task = self.ui.action(**self.args())
        self.assertIsNone(task['run_id'])
        self.ui.stop_all()
        settled = self.b.sync(task['id'])
        self.assertEqual(settled['state'], 'cancelled')
        self.assertEqual(sum(n == 'execute_script' for n, _ in self.phone.calls), 1)
        self.ui.control(self.s['id'], 'resume')

    def test_unsent_cancellation_settles_locally(self):
        task = self.b.store.create('unsent', 'no-op', {'language': 'javascript', 'source': '0'})
        self.b.cancel(task['id'])
        self.b.store.block(True)
        self.assertEqual(self.b.sync(task['id'])['state'], 'cancelled')
        self.assertFalse(self.phone.runs)

    def test_history_and_session_exclusion(self):
        self.ui.message(self.s['id'], 'Remember this')
        self.running()
        other = self.ui.create('other')
        with self.assertRaisesRegex(ValueError, 'ANOTHER_SESSION'):
            self.ui.control(other['id'], 'resume')
        self.ui.control(self.s['id'], 'pause')
        self.b.store.edit_session(self.s['id'], title='Renamed', archived=True)
        restored = Bridge(self.phone, self.path).store
        self.assertEqual(restored.sessions(True)[0]['title'], 'Renamed')
        self.assertEqual(restored.session(self.s['id'])['messages'][0]['text'], 'Remember this')
        restored.delete_session(self.s['id'])
        self.assertEqual(restored.sessions(True), [])

    def test_session_process_lock(self):
        other = Bridge(self.phone, self.path)
        with self.b.store.session_claim(self.s['id']) as first:
            with other.store.session_claim(self.s['id']) as second:
                self.assertTrue(first)
                self.assertFalse(second)
        with other.store.session_claim(self.s['id']) as third:
            self.assertTrue(third)

    def test_stop_during_model_discards_result(self):
        entered, release = threading.Event(), threading.Event()
        class DelayedModel:
            def decide(self, *args):
                entered.set()
                release.wait(3)
                return {'kind': 'act', 'action': 'tap', 'arguments': {'x': .5, 'y': .5}}
        self.running()
        agent = Agent(self.ui, DelayedModel())
        agent.start(self.s['id'])
        self.assertTrue(entered.wait(2))
        self.ui.control(self.s['id'], 'pause')
        release.set()
        agent.workers[self.s['id']].join(3)
        self.assertFalse(agent.workers[self.s['id']].is_alive())
        self.assertFalse(self.phone.runs)

    def test_steer_during_model_uses_new_direction(self):
        entered, release = threading.Event(), threading.Event()
        class SteeringModel:
            calls = 0
            def decide(model, messages, *args):
                model.calls += 1
                if model.calls == 1:
                    entered.set(); release.wait(3)
                    return {'kind': 'act', 'action': 'tap', 'arguments': {'x': .5, 'y': .5}}
                self.assertEqual(messages[-1]['text'], 'Only observe')
                return {'kind': 'finish', 'message': 'Observed', 'evidence': 'Settings visible'}
        self.running()
        agent = Agent(self.ui, SteeringModel())
        agent.start(self.s['id'])
        self.assertTrue(entered.wait(2))
        self.ui.message(self.s['id'], 'Only observe')
        release.set()
        agent.workers[self.s['id']].join(3)
        self.assertEqual(self.b.store.session(self.s['id'])['state'], 'completed')
        self.assertFalse(self.phone.runs)

    def test_model_failure_keeps_history_and_attention(self):
        class BrokenModel:
            def decide(self, *args):
                raise ValueError('MODEL_REQUEST_FAILED: TimeoutError')
        self.running()
        agent = Agent(self.ui, BrokenModel())
        agent.run(self.s['id'])
        self.assertEqual(self.b.store.session(self.s['id'])['state'], 'needs_attention')
        self.assertFalse(self.phone.runs)

    def test_console_auth_origin_and_history_api(self):
        class DummyModel:
            model = 'test-only'
        dashboard = Dashboard(self.api, port=0, model=DummyModel())
        dashboard.start()
        self.addCleanup(dashboard.close)
        def request(path, token=None, origin=None, body=None, host=None):
            conn = http.client.HTTPConnection('127.0.0.1', dashboard.server.server_port, timeout=3)
            headers = {}
            if token: headers['X-HdcCtl-Token'] = token
            if origin: headers['Origin'] = origin
            if host: headers['Host'] = host
            conn.request('GET' if body is None else 'POST', path, body=None if body is None else json.dumps(body), headers=headers)
            reply = conn.getresponse(); value = reply.read(); status = reply.status; conn.close()
            return status, value
        self.assertEqual(request('/')[0], 200)
        self.assertEqual(request('/api/status')[0], 403)
        self.assertEqual(request('/api/status', dashboard.token, 'https://evil.example')[0], 403)
        self.assertEqual(request('/api/status', dashboard.token, host='evil.example')[0], 403)
        self.assertEqual(request('/api/status', dashboard.token)[0], 200)
        status, raw = request('/api/export', dashboard.token, body={'session_id': self.s['id']})
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(raw)['id'], self.s['id'])
        self.assertEqual(request('/api/tool', dashboard.token, body=[])[0], 400)


if __name__ == '__main__':
    unittest.main()

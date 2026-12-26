"""Live observation and generation-bound actions shared by MCP and dashboard."""
import hashlib
import json
import math
import re
import threading
import time
import uuid

from .bridge import TERMINAL
from .store import canonical
from .transport import RemoteError, data

ACTIONS = {'tap', 'swipe', 'press_key', 'input_text', 'launch_app'}
MAX_IMAGE_CHARS = 12 * 1024 * 1024
MAX_FRAME_BYTES = 24 * 1024 * 1024
READS = {'screenshot', 'screen_ocr', 'current_app', 'observe', 'device_info', 'check_javascript',
         'validate_script', 'wait', 'cancel_run', 'app_info', 'file_stat', 'clipboard_get'}
LIBRARY_EDITS = {'create_script', 'update_script', 'trash_script', 'restore_script', 'delete_script'}


def read_only(name):
    return name in READS or name.startswith(('get_', 'list_', 'read_'))


class Interactive:
    def __init__(self, bridge):
        self.b = bridge
        self.capture_lock = threading.Lock()
        self.frames_lock = threading.Lock()
        self.frames = {}
        self.latest = None
        self.annotations = []
        self.status = 'idle'
        self.error = ''
        self.agent = None

    def active_tasks(self):
        return self.b.store.unfinished()

    def preview(self, since_hash=''):
        # Browser observers can share an Agent capture, but never refresh its
        # timestamp. Old frames still fail the action freshness checks.
        with self.frames_lock:
            frame = self.latest
            if frame and time.time() - frame['received_at'] <= 2:
                return self.frame_result(frame, since_hash, cached=True)
        return self.observe(include_tree=False, since_hash=since_hash)

    @staticmethod
    def frame_result(frame, since_hash='', cached=False):
        changed = frame['hash'] != since_hash
        return {**{k: v for k, v in frame.items() if k != 'image' or changed},
                'changed': changed, 'cached': cached, 'age_ms': round((time.time() - frame['started_at']) * 1000)}

    def frame_image(self, frame_id):
        with self.frames_lock:
            frame = self.frames.get(frame_id)
            if not frame:
                raise ValueError('FRAME_EXPIRED: refresh the preview')
            return frame['image']

    def observe(self, include_tree=True, include_ocr=False, since_hash=''):
        if self.active_tasks():
            raise ValueError('DEVICE_BUSY: phone script owns the device; wait for completion')
        if not self.capture_lock.acquire(blocking=False):
            raise ValueError('CAPTURE_BUSY')
        self.status = 'capturing'
        started = time.time()
        try:
            observation = self.b.invoke('observe', {'include_tree': include_tree, 'max_nodes': 100})
            if not self.b.catalog:
                self.b.discover()
            conditional = any(t['name'] == 'screenshot' and 'if_hash' in t.get('inputSchema', {}).get('properties', {}) for t in self.b.catalog)
            with self.frames_lock:
                prior = self.latest
            screenshot_args = {'scale': .5}
            if conditional:
                screenshot_args['if_hash'] = prior.get('phone_hash', '') if prior else ''
            screenshot = self.b.phone.call('screenshot', screenshot_args)
            if screenshot.get('isError'):
                data(screenshot)
            images = [c for c in screenshot.get('content', []) if c.get('type') == 'image']
            text = '\n'.join(c.get('text', '') for c in screenshot['content'])
            match = re.search(r'^image_hash=([0-9a-f]{64})$', text, re.M)
            phone_hash = match[1] if match else ''
            if images:
                image = images[0]
            elif conditional and prior and phone_hash and phone_hash == screenshot_args['if_hash'] and 'unchanged=true' in text:
                image = prior['image']
            else:
                raise ValueError('NO_SCREEN_IMAGE')
            if len(image['data']) > MAX_IMAGE_CHARS:
                raise ValueError('SCREEN_IMAGE_TOO_LARGE')
            size = re.search(r'(\d+)\s*[×x]\s*(\d+)', text)
            if not size:
                raise ValueError('SCREEN_DIMENSIONS_UNAVAILABLE')
            width, height = map(int, size.groups())
            ocr = self.b.invoke('screen_ocr', {'max_dimension': 1500}) if include_ocr else None
            foreground = self.b.invoke('current_app', {})
            bundle = observation.get('bundle', '')
            if not re.search(r'^bundle=' + re.escape(bundle) + r'\s', foreground + '\n', re.M):
                raise ValueError('APP_CHANGED_DURING_CAPTURE')
            hasher = hashlib.sha256((bundle + ':' + str(width) + ':' + str(height)).encode())
            hasher.update(image['data'].encode('ascii'))
            digest = hasher.hexdigest()
            frame = {'id': str(uuid.uuid4()), 'hash': digest, 'started_at': started, 'received_at': time.time(),
                     'duration_ms': round((time.time() - started) * 1000), 'width': width, 'height': height,
                     'bundle': bundle, 'app_known': bool(bundle), 'tree': observation if include_tree else None, 'ocr': ocr,
                     'image': image, 'phone_hash': phone_hash, 'changed': digest != since_hash}
            with self.frames_lock:
                self.frames[frame['id']] = frame
                while len(self.frames) > 6 or sum(len(f['image']['data']) for f in self.frames.values()) > MAX_FRAME_BYTES:
                    del self.frames[next(iter(self.frames))]
                self.latest = frame
            self.status, self.error = 'online', ''
            return self.frame_result(frame, since_hash)
        except (RemoteError, ValueError) as error:
            self.status, self.error = 'unavailable', self.b.redact(str(error))
            raise
        finally:
            self.capture_lock.release()

    def create(self, title):
        if not isinstance(title, str) or not title.strip() or len(title) > 160:
            raise ValueError('Session title must be 1–160 characters')
        return self.b.store.new_session(self.b.redact(title))

    def check(self, session_id, epoch):
        session = self.b.store.session(session_id)
        if session['epoch'] != epoch or session['state'] != 'running' or self.b.store.blocked():
            raise ValueError('STALE_GENERATION_OR_PAUSED')
        return session

    def control(self, session_id, action):
        if action not in ('pause', 'stop', 'takeover', 'resume'):
            raise ValueError('Invalid session control')
        session = self.b.store.session(session_id)
        if action == 'resume':
            if session['archived']:
                raise ValueError('Restore the archived session first')
            if self.active_tasks():
                raise ValueError('WAIT_FOR_PHONE_STOP: synchronize pending tasks first')
            session = self.b.store.control_session(session_id, 'running')
        else:
            state = {'pause': 'paused', 'stop': 'stopped', 'takeover': 'manual'}[action]
            session = self.b.store.control_session(session_id, state)
            for task in self.active_tasks():
                self.b.cancel(task['id'])
        return session

    def stop_all(self):
        self.b.store.stop_sessions()
        for task in self.active_tasks():
            self.b.cancel(task['id'])
        return {'dispatch_blocked': True, 'pending_tasks': [t['id'] for t in self.active_tasks()]}

    def message(self, session_id, text):
        if not isinstance(text, str) or not text.strip() or len(text) > 8000:
            raise ValueError('Message must be 1–8000 characters')
        session = self.b.store.session(session_id)
        if session['archived']:
            raise ValueError('Restore the archived session first')
        # Invalidate in-flight model output before scheduling the next turn.
        session = self.b.store.steer(session_id, self.b.redact(text))
        for task in self.active_tasks():
            if task['id'] == session['task_id']:
                self.b.cancel(task['id'])
        return session

    def action(self, session_id, epoch, observation_id, action_id, action, arguments, manual=False):
        if action not in ACTIONS or not isinstance(action_id, str) or not 1 <= len(action_id) <= 160:
            raise ValueError('Invalid action or action_id')
        fingerprint = canonical([session_id, epoch, observation_id, action, arguments])
        with self.b.store.connect() as db:
            prior = db.execute('SELECT * FROM pc_actions WHERE scope=? AND action_id=?', (self.b.store.scope, action_id)).fetchone()
            if prior:
                if prior['fingerprint'] != fingerprint:
                    raise ValueError('ACTION_ID_CONFLICT')
                return self.b.view(self.b.store.get(prior['task_id']))
        if manual:
            session = self.b.store.session(session_id)
            if session['epoch'] != epoch or session['state'] != 'manual':
                raise ValueError('Take control before manual input')
        else:
            self.check(session_id, epoch)
        with self.frames_lock:
            frame = self.frames.get(observation_id)
        if not frame or time.time() - frame['started_at'] > 30:
            raise ValueError('STALE_OBSERVATION: capture a fresh screen')
        if self.latest and frame['hash'] != self.latest['hash']:
            raise ValueError('STALE_OBSERVATION: screen has changed')
        args = self.action_args(action, arguments, frame)
        if not frame['bundle'] and action not in ('press_key', 'launch_app'):
            raise ValueError('FOREGROUND_UNKNOWN: launch a known app before coordinate input')
        source = 'const f=(await deviceCall("current_app",{})).text;\n' + \
                 'if (!f.startsWith(' + json.dumps('bundle=' + frame['bundle'] + '\n') + ')) throw Error("APP_CHANGED");\n' + \
                 'console.log((await deviceCall(' + json.dumps(action) + ',' + json.dumps(args, ensure_ascii=False) + ')).text);'
        # The task record, action key, session generation check and association
        # commit together, before any phone request can be sent.
        task_id, now = str(uuid.uuid4()), time.time()
        execution = {'language': 'javascript', 'source': source, 'timeout_ms': 30000}
        if self.b.phone.token in source or self.b.phone.token in action_id:
            raise ValueError('Remove the device credential from action parameters')
        with self.b.store.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            prior = db.execute('SELECT * FROM pc_actions WHERE scope=? AND action_id=?', (self.b.store.scope, action_id)).fetchone()
            if prior:
                if prior['fingerprint'] != fingerprint:
                    raise ValueError('ACTION_ID_CONFLICT')
                return self.b.view(self.b.store.get(prior['task_id']))
            row = db.execute('SELECT epoch,state FROM pc_sessions WHERE id=? AND scope=?', (session_id, self.b.store.scope)).fetchone()
            blocked = db.execute('SELECT blocked FROM pc_control WHERE scope=?', (self.b.store.scope,)).fetchone()
            wanted = 'manual' if manual else 'running'
            if not row or row['epoch'] != epoch or row['state'] != wanted or (not manual and blocked and blocked[0]):
                raise ValueError('STALE_GENERATION_OR_PAUSED')
            if db.execute("SELECT id FROM tasks WHERE scope=? AND state NOT IN ('succeeded','failed','cancelled','timed_out','interrupted','needs_attention')", (self.b.store.scope,)).fetchone():
                raise ValueError('DEVICE_BUSY')
            db.execute('INSERT INTO pc_actions VALUES(?,?,?,?)', (self.b.store.scope, action_id, fingerprint, task_id))
            db.execute('INSERT INTO tasks(id,scope,request_key,goal,original,state,connection,created,updated) VALUES(?,?,?,?,?,?,?,?,?)',
                       (task_id, self.b.store.scope, 'action-' + action_id, action, canonical(execution), 'preparing', 'unknown', now, now))
            db.execute('UPDATE pc_sessions SET task_id=?,detail=?,updated=? WHERE id=?', (task_id, action, now, session_id))
        self.annotations = [{'kind': 'point', 'x': arguments.get('x', .5), 'y': arguments.get('y', .5), 'text': action,
                             'observation_id': observation_id, 'hash': frame['hash'], 'expires_at': time.time() + 4}]
        return self.b.sync(task_id, allow_blocked=manual)

    @staticmethod
    def action_args(action, args, frame):
        if not isinstance(args, dict):
            raise ValueError('Action arguments must be an object')
        allowed = {'tap': {'x', 'y'}, 'input_text': {'x', 'y', 'text'}, 'swipe': {'x1', 'y1', 'x2', 'y2'},
                   'press_key': {'key'}, 'launch_app': {'bundle'}}[action]
        if set(args) != allowed:
            raise ValueError('Unexpected action parameters')
        result = dict(args)
        for key in allowed & {'x', 'y', 'x1', 'y1', 'x2', 'y2'}:
            value = args[key]
            if type(value) not in (float, int) or not math.isfinite(value) or not 0 <= value <= 1:
                raise ValueError('Coordinates must be normalized between 0 and 1')
            size = frame['width'] if key.startswith('x') else frame['height']
            result[key] = min(size - 1, round(value * size))
        if action == 'press_key' and args['key'] not in ('Back', 'Home', 'Enter'):
            raise ValueError('Unsupported key')
        if action == 'launch_app' and (not isinstance(args['bundle'], str) or not re.fullmatch(r'[A-Za-z0-9_.]{1,200}', args['bundle'])):
            raise ValueError('Invalid bundle')
        if action == 'input_text' and (not isinstance(args['text'], str) or len(args['text']) > 4000):
            raise ValueError('Invalid input text')
        return result

    def annotate(self, observation_id, marks):
        with self.frames_lock:
            if observation_id not in self.frames:
                raise ValueError('Unknown observation')
            digest = self.frames[observation_id]['hash']
        if not isinstance(marks, list) or len(marks) > 20:
            raise ValueError('At most 20 annotations')
        clean = []
        for mark in marks:
            x, y = mark.get('x'), mark.get('y')
            if type(x) not in (int, float) or type(y) not in (int, float) or not 0 <= x <= 1 or not 0 <= y <= 1:
                raise ValueError('Invalid annotation coordinates')
            clean.append({'kind': 'point', 'x': x, 'y': y, 'text': str(mark.get('text', ''))[:120],
                          'observation_id': observation_id, 'hash': digest, 'expires_at': time.time() + 20})
        self.annotations = clean
        return {'count': len(clean)}

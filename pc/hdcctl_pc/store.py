import contextlib
import json
import sqlite3
import time
import uuid
import os
from pathlib import Path


def canonical(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(',', ':'))


class Store:
    def __init__(self, path, scope):
        self.path, self.scope = str(path), scope
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        with self.connect() as db:
            db.execute('PRAGMA journal_mode=WAL')
            db.executescript('''
                CREATE TABLE IF NOT EXISTS tasks (
                    id TEXT PRIMARY KEY, scope TEXT NOT NULL, request_key TEXT NOT NULL,
                    goal TEXT NOT NULL, original TEXT NOT NULL, execution TEXT,
                    run_id TEXT, state TEXT NOT NULL, connection TEXT NOT NULL,
                    cancel_requested INTEGER NOT NULL DEFAULT 0,
                    cursor INTEGER NOT NULL DEFAULT 0, snapshot TEXT, error TEXT NOT NULL DEFAULT '',
                    events_complete INTEGER NOT NULL DEFAULT 0,
                    created REAL NOT NULL, updated REAL NOT NULL, UNIQUE(scope, request_key));
                CREATE TABLE IF NOT EXISTS events (
                    task_id TEXT NOT NULL, sequence INTEGER NOT NULL, event TEXT NOT NULL,
                    PRIMARY KEY(task_id, sequence));
                CREATE TABLE IF NOT EXISTS notes (
                    task_id TEXT NOT NULL, id INTEGER PRIMARY KEY AUTOINCREMENT,
                    role TEXT NOT NULL, text TEXT NOT NULL, created REAL NOT NULL);
                CREATE TABLE IF NOT EXISTS pc_sessions (
                    id TEXT PRIMARY KEY, scope TEXT NOT NULL, title TEXT NOT NULL,
                    state TEXT NOT NULL, epoch INTEGER NOT NULL DEFAULT 0,
                    task_id TEXT, detail TEXT NOT NULL DEFAULT '', archived INTEGER NOT NULL DEFAULT 0,
                    created REAL NOT NULL, updated REAL NOT NULL);
                CREATE TABLE IF NOT EXISTS pc_messages (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL,
                    role TEXT NOT NULL, text TEXT NOT NULL, created REAL NOT NULL);
                CREATE TABLE IF NOT EXISTS pc_control (
                    scope TEXT PRIMARY KEY, blocked INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE IF NOT EXISTS pc_actions (
                    scope TEXT NOT NULL, action_id TEXT NOT NULL, fingerprint TEXT NOT NULL,
                    task_id TEXT NOT NULL, PRIMARY KEY(scope, action_id));
                CREATE INDEX IF NOT EXISTS pc_tasks_recent ON tasks(scope, updated DESC);
                CREATE INDEX IF NOT EXISTS pc_sessions_recent ON pc_sessions(scope, archived, updated DESC);
                CREATE INDEX IF NOT EXISTS pc_messages_recent ON pc_messages(session_id, id DESC);
                CREATE INDEX IF NOT EXISTS pc_notes_recent ON notes(task_id, id DESC);
            ''')
            if 'events_complete' not in {r[1] for r in db.execute('PRAGMA table_info(tasks)')}:
                db.execute('ALTER TABLE tasks ADD COLUMN events_complete INTEGER NOT NULL DEFAULT 0')

    @contextlib.contextmanager
    def connect(self):
        db = sqlite3.connect(self.path, timeout=10)
        db.row_factory = sqlite3.Row
        try:
            with db:
                yield db
        finally:
            db.close()

    @contextlib.contextmanager
    def claim(self, task_id):
        """Kernel lock shared by CLI and MCP processes, released on process exit."""
        self.get(task_id)
        with self._claim(task_id) as acquired:
            yield acquired

    @contextlib.contextmanager
    def session_claim(self, session_id):
        self.session(session_id)
        with self._claim('session-' + session_id) as acquired:
            yield acquired

    @contextlib.contextmanager
    def _claim(self, name):
        directory = Path(self.path).parent / 'pc-locks'
        directory.mkdir(exist_ok=True)
        with (directory / (name + '.lock')).open('a+b') as handle:
            handle.seek(0, 2)
            if handle.tell() == 0:
                handle.write(b'0')
                handle.flush()
            handle.seek(0)
            acquired = False
            try:
                if os.name == 'nt':
                    import msvcrt
                    msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
                else:
                    import fcntl
                    fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
            except OSError:
                pass
            try:
                yield acquired
            finally:
                if acquired:
                    handle.seek(0)
                    if os.name == 'nt':
                        msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
                    else:
                        fcntl.flock(handle.fileno(), fcntl.LOCK_UN)

    def create(self, key, goal, original):
        encoded, now = canonical(original), time.time()
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            row = db.execute('SELECT * FROM tasks WHERE scope=? AND request_key=?', (self.scope, key)).fetchone()
            if row:
                if row['original'] != encoded or row['goal'] != goal:
                    raise ValueError('REQUEST_KEY_CONFLICT: use the original request or a new key')
                return self.decode(row)
            task_id = str(uuid.uuid4())
            db.execute('INSERT INTO tasks(id,scope,request_key,goal,original,state,connection,created,updated) VALUES(?,?,?,?,?,?,?,?,?)',
                       (task_id, self.scope, key, goal, encoded, 'preparing', 'unknown', now, now))
        return self.get(task_id)

    @staticmethod
    def decode(row):
        item = dict(row)
        for key in ('original', 'execution', 'snapshot'):
            item[key] = json.loads(item[key]) if item[key] else None
        item.pop('scope', None)
        return item

    def get(self, task_id):
        with self.connect() as db:
            row = db.execute('SELECT * FROM tasks WHERE scope=? AND id=?', (self.scope, task_id)).fetchone()
            if not row:
                raise ValueError('TASK_NOT_FOUND')
            return self.decode(row)

    def list(self, limit=50):
        with self.connect() as db:
            return [self.decode(r) for r in db.execute('SELECT * FROM tasks WHERE scope=? ORDER BY updated DESC LIMIT ?',
                                                      (self.scope, limit))]

    def task_summaries(self, limit=30):
        # Do not deserialize sources/results just to paint the status list.
        with self.connect() as db:
            return [dict(row) for row in db.execute('SELECT id,goal,state,connection,cancel_requested,error,created,updated FROM tasks WHERE scope=? ORDER BY updated DESC LIMIT ?', (self.scope, limit))]

    def monitored(self):
        # Terminal history must not push an old active run outside a recent-items window.
        with self.connect() as db:
            return [self.decode(r) for r in db.execute('''SELECT * FROM tasks
                WHERE scope=? AND (run_id IS NOT NULL OR (cancel_requested=1 AND execution IS NULL)) AND (events_complete=0 OR
                state NOT IN ('succeeded','failed','cancelled','timed_out','interrupted','needs_attention'))
                ORDER BY updated ASC''', (self.scope,))]

    def unfinished(self):
        with self.connect() as db:
            return [self.decode(r) for r in db.execute("SELECT * FROM tasks WHERE scope=? AND state NOT IN ('succeeded','failed','cancelled','timed_out','interrupted','needs_attention') ORDER BY created", (self.scope,))]

    def patch(self, task_id, **values):
        allowed = {'execution', 'run_id', 'state', 'connection', 'cancel_requested', 'snapshot', 'error', 'events_complete'}
        if not values.keys() <= allowed:
            raise ValueError('Invalid task update')
        self.get(task_id)
        values['updated'] = time.time()
        for key in ('execution', 'snapshot'):
            if key in values:
                values[key] = canonical(values[key])
        with self.connect() as db:
            db.execute('UPDATE tasks SET ' + ','.join(k + '=?' for k in values) + ' WHERE id=? AND scope=?',
                       [*values.values(), task_id, self.scope])

    def append_events(self, task_id, events):
        self.get(task_id)
        with self.connect() as db:
            for event in events:
                seq = event.get('sequence')
                if type(seq) is not int or seq < 1:
                    raise ValueError('INVALID_EVENT_SEQUENCE')
                db.execute('INSERT OR IGNORE INTO events VALUES(?,?,?)', (task_id, seq, canonical(event)))
                db.execute('UPDATE tasks SET cursor=MAX(cursor,?) WHERE id=?', (seq, task_id))

    def history(self, task_id, after=0, limit=100):
        self.get(task_id)
        with self.connect() as db:
            return [json.loads(r[0]) for r in db.execute('SELECT event FROM events WHERE task_id=? AND sequence>? ORDER BY sequence LIMIT ?',
                                                        (task_id, after, limit))]

    def note(self, task_id, role, text):
        self.get(task_id)
        with self.connect() as db:
            db.execute('INSERT INTO notes(task_id,role,text,created) VALUES(?,?,?,?)', (task_id, role, text, time.time()))

    def notes(self, task_id):
        self.get(task_id)
        with self.connect() as db:
            return [dict(r) for r in db.execute('SELECT id,role,text,created FROM notes WHERE task_id=? ORDER BY id DESC LIMIT 100', (task_id,))][::-1]

    def blocked(self):
        with self.connect() as db:
            row = db.execute('SELECT blocked FROM pc_control WHERE scope=?', (self.scope,)).fetchone()
            return bool(row and row[0])

    def block(self, value):
        with self.connect() as db:
            db.execute('INSERT INTO pc_control VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET blocked=excluded.blocked',
                       (self.scope, int(value)))

    def session(self, session_id):
        with self.connect() as db:
            row = db.execute('SELECT * FROM pc_sessions WHERE scope=? AND id=?', (self.scope, session_id)).fetchone()
            if not row:
                raise ValueError('SESSION_NOT_FOUND')
            value = dict(row)
            value.pop('scope')
            value['messages'] = [dict(m) for m in db.execute('SELECT id,role,text,created FROM pc_messages WHERE session_id=? ORDER BY id DESC LIMIT 200',
                                                           (session_id,))][::-1]
            return value

    def sessions(self, archived=False):
        with self.connect() as db:
            return [dict(r) for r in db.execute('SELECT id,title,state,epoch,task_id,detail,archived,updated FROM pc_sessions WHERE scope=? AND archived=? ORDER BY updated DESC LIMIT 200',
                                               (self.scope, int(archived)))]

    def new_session(self, title):
        sid, now = str(uuid.uuid4()), time.time()
        with self.connect() as db:
            db.execute('INSERT INTO pc_sessions(id,scope,title,state,created,updated) VALUES(?,?,?,?,?,?)',
                       (sid, self.scope, title[:160], 'paused', now, now))
        return self.session(sid)

    def steer(self, session_id, text):
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            row = db.execute('SELECT archived FROM pc_sessions WHERE scope=? AND id=?', (self.scope, session_id)).fetchone()
            if not row or row['archived']:
                raise ValueError('Session missing or archived')
            db.execute('INSERT INTO pc_messages(session_id,role,text,created) VALUES(?,?,?,?)',
                       (session_id, 'user', text, time.time()))
            db.execute('UPDATE pc_sessions SET epoch=epoch+1,detail=?,updated=? WHERE id=?',
                       ('New user direction received', time.time(), session_id))
        return self.session(session_id)

    def control_session(self, session_id, state):
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            row = db.execute('SELECT archived FROM pc_sessions WHERE scope=? AND id=?', (self.scope, session_id)).fetchone()
            if not row:
                raise ValueError('SESSION_NOT_FOUND')
            if state == 'running':
                if row['archived']:
                    raise ValueError('Restore the archived session first')
                if db.execute("SELECT id FROM tasks WHERE scope=? AND state NOT IN ('succeeded','failed','cancelled','timed_out','interrupted','needs_attention')", (self.scope,)).fetchone():
                    raise ValueError('WAIT_FOR_PHONE_STOP: synchronize pending tasks first')
                if db.execute("SELECT id FROM pc_sessions WHERE scope=? AND id<>? AND state='running'", (self.scope, session_id)).fetchone():
                    raise ValueError('ANOTHER_SESSION_RUNNING')
            db.execute('INSERT INTO pc_control VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET blocked=excluded.blocked', (self.scope, int(state != 'running')))
            db.execute('UPDATE pc_sessions SET state=?,epoch=epoch+1,detail=?,updated=? WHERE id=?',
                       (state, 'Ready for the next observation' if state == 'running' else 'Dispatch stopped; phone cancellation may still be pending', time.time(), session_id))
        return self.session(session_id)

    def stop_sessions(self):
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            db.execute('INSERT INTO pc_control VALUES(?,1) ON CONFLICT(scope) DO UPDATE SET blocked=1', (self.scope,))
            db.execute("UPDATE pc_sessions SET state='stopped',epoch=epoch+1,detail='Global stop requested',updated=? WHERE scope=? AND state IN ('running','manual')", (time.time(), self.scope))

    def export_session(self, session_id):
        value = self.session(session_id)
        with self.connect() as db:
            value['messages'] = [dict(r) for r in db.execute('SELECT id,role,text,created FROM pc_messages WHERE session_id=? ORDER BY id', (session_id,))]
        return value

    def reply(self, session_id, epoch, text, evidence=None):
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            row = db.execute('SELECT state,epoch FROM pc_sessions WHERE scope=? AND id=?', (self.scope, session_id)).fetchone()
            blocked = db.execute('SELECT blocked FROM pc_control WHERE scope=?', (self.scope,)).fetchone()
            if not row or row['state'] != 'running' or row['epoch'] != epoch or (blocked and blocked[0]):
                raise ValueError('STALE_GENERATION_OR_PAUSED')
            if evidence is not None and db.execute("SELECT t.id FROM tasks t JOIN pc_sessions s ON s.task_id=t.id WHERE s.id=? AND t.state NOT IN ('succeeded','failed','cancelled','timed_out','interrupted','needs_attention')", (session_id,)).fetchone():
                raise ValueError('WAIT_FOR_PHONE_STOP')
            db.execute('INSERT INTO pc_messages(session_id,role,text,created) VALUES(?,?,?,?)', (session_id, 'assistant', text, time.time()))
            if evidence is not None:
                db.execute("UPDATE pc_sessions SET state='completed',epoch=epoch+1,detail=?,updated=? WHERE id=?", (evidence, time.time(), session_id))
        return self.session(session_id)

    def message(self, session_id, role, text):
        self.session(session_id)
        with self.connect() as db:
            db.execute('INSERT INTO pc_messages(session_id,role,text,created) VALUES(?,?,?,?)',
                       (session_id, role, text, time.time()))

    def transition(self, session_id, state, detail='', expected_epoch=None, task_id=None):
        self.session(session_id)
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            row = db.execute('SELECT epoch FROM pc_sessions WHERE id=?', (session_id,)).fetchone()
            if expected_epoch is not None and row['epoch'] != expected_epoch:
                raise ValueError('STALE_GENERATION')
            if state == 'running':
                other = db.execute("SELECT id FROM pc_sessions WHERE scope=? AND id<>? AND state='running'", (self.scope, session_id)).fetchone()
                if other:
                    raise ValueError('ANOTHER_SESSION_RUNNING')
            db.execute('UPDATE pc_sessions SET state=?,epoch=epoch+1,detail=?,updated=?,task_id=COALESCE(?,task_id) WHERE id=?',
                       (state, detail, time.time(), task_id, session_id))
        return self.session(session_id)

    def edit_session(self, session_id, title=None, archived=None):
        value = self.session(session_id)
        if value['state'] == 'running':
            raise ValueError('Pause the session before changing history')
        with self.connect() as db:
            db.execute('UPDATE pc_sessions SET title=?,archived=?,updated=? WHERE id=?',
                       (value['title'] if title is None else title[:160], value['archived'] if archived is None else int(archived), time.time(), session_id))
        return self.session(session_id)

    def delete_session(self, session_id):
        value = self.session(session_id)
        if value['state'] == 'running' or not value['archived']:
            raise ValueError('Archive a stopped session before deleting its conversation')
        with self.connect() as db:
            db.execute('DELETE FROM pc_messages WHERE session_id=?', (session_id,))
            db.execute('DELETE FROM pc_sessions WHERE id=? AND scope=?', (session_id, self.scope))
        return {'deleted': True}

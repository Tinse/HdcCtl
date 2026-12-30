import contextlib
import json
import sqlite3
import time
import uuid
import os
from pathlib import Path


TERMINAL = frozenset({'succeeded', 'failed', 'cancelled', 'timed_out', 'interrupted', 'needs_attention'})
# Only static placeholders are composed into SQL. State values are bound separately.
ACTIVE = 'state NOT IN (' + ','.join('?' for _ in TERMINAL) + ')'
# Literal *internal* states let SQLite use the same predicate for the partial
# index and its queries. No client-provided values enter this expression.
MONITORED = ("(run_id IS NOT NULL OR (cancel_requested=1 AND execution IS NULL)) "
             "AND (events_complete=0 OR state NOT IN (" + ','.join(map(repr, sorted(TERMINAL))) + "))")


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
            db.execute(f'CREATE INDEX IF NOT EXISTS pc_poll_queue ON tasks(scope,updated,id) WHERE {MONITORED}')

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
        with self.connect() as db:
            self._task_cursor(db, task_id)
        with self._claim(task_id) as acquired:
            yield acquired

    @contextlib.contextmanager
    def session_claim(self, session_id):
        self.session(session_id, limit=0)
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
            if key in item and item[key]:
                item[key] = json.loads(item[key])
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
            return [self.decode(r) for r in db.execute("""SELECT id,request_key,goal,run_id,state,connection,
                cancel_requested,cursor,snapshot,error,events_complete,created,updated
                FROM tasks WHERE scope=? ORDER BY updated DESC LIMIT ?""", (self.scope, limit))]

    def task_summaries(self, limit=30):
        # Do not deserialize sources/results just to paint the status list.
        with self.connect() as db:
            return [dict(row) for row in db.execute('SELECT id,goal,state,connection,cancel_requested,error,created,updated FROM tasks WHERE scope=? ORDER BY updated DESC LIMIT ?', (self.scope, limit))]

    def count_tasks(self):
        with self.connect() as db:
            return db.execute('SELECT COUNT(*) FROM tasks WHERE scope=?', (self.scope,)).fetchone()[0]

    def monitored_ids(self):
        # Poll only IDs. Loading full sources and snapshots here costs memory
        # even for tasks whose next poll is still seconds away.
        with self.connect() as db:
            return [r[0] for r in db.execute(f'SELECT id FROM tasks WHERE scope=? AND {MONITORED} ORDER BY updated',
                                             (self.scope,))]

    def unfinished_ids(self):
        with self.connect() as db:
            return [r[0] for r in db.execute(f'SELECT id FROM tasks WHERE scope=? AND {ACTIVE} ORDER BY created',
                                              (self.scope, *TERMINAL))]

    def _busy(self, db):
        return db.execute(f'SELECT 1 FROM tasks WHERE scope=? AND {ACTIVE} LIMIT 1',
                          (self.scope, *TERMINAL)).fetchone() is not None

    def busy(self):
        with self.connect() as db:
            return self._busy(db)

    def _task_cursor(self, db, task_id):
        row = db.execute('SELECT cursor FROM tasks WHERE scope=? AND id=?', (self.scope, task_id)).fetchone()
        if not row:
            raise ValueError('TASK_NOT_FOUND')
        return row[0]

    def patch(self, task_id, **values):
        allowed = {'execution', 'run_id', 'state', 'connection', 'cancel_requested', 'snapshot', 'error', 'events_complete'}
        if not values.keys() <= allowed:
            raise ValueError('Invalid task update')
        values['updated'] = time.time()
        for key in ('execution', 'snapshot'):
            if key in values:
                values[key] = canonical(values[key])
        with self.connect() as db:
            update = db.execute('UPDATE tasks SET ' + ','.join(k + '=?' for k in values) + ' WHERE id=? AND scope=?',
                                [*values.values(), task_id, self.scope])
            if not update.rowcount:
                raise ValueError('TASK_NOT_FOUND')

    def append_events(self, task_id, events):
        rows = []
        for event in events:
            seq = event.get('sequence') if isinstance(event, dict) else None
            if type(seq) is not int or seq < 1 or seq > 2**63 - 1:
                raise ValueError('INVALID_EVENT_SEQUENCE')
            rows.append((task_id, seq, canonical(event)))
        with self.connect() as db:
            if rows:
                db.execute('BEGIN IMMEDIATE')
            cursor = self._task_cursor(db, task_id)
            if rows:
                db.executemany('INSERT OR IGNORE INTO events VALUES(?,?,?)', rows)
                latest = max(row[1] for row in rows)
                if latest > cursor:
                    db.execute('UPDATE tasks SET cursor=? WHERE id=? AND scope=?', (latest, task_id, self.scope))
                    cursor = latest
            return cursor

    def history(self, task_id, after=0, limit=100):
        with self.connect() as db:
            self._task_cursor(db, task_id)
            return [json.loads(r[0]) for r in db.execute('SELECT event FROM events WHERE task_id=? AND sequence>? ORDER BY sequence LIMIT ?',
                                                        (task_id, after, limit))]

    def note(self, task_id, role, text):
        with self.connect() as db:
            self._task_cursor(db, task_id)
            db.execute('INSERT INTO notes(task_id,role,text,created) VALUES(?,?,?,?)', (task_id, role, text, time.time()))

    def notes(self, task_id):
        with self.connect() as db:
            self._task_cursor(db, task_id)
            return [dict(r) for r in db.execute('SELECT id,role,text,created FROM notes WHERE task_id=? ORDER BY id DESC LIMIT 100', (task_id,))][::-1]

    def blocked(self):
        with self.connect() as db:
            row = db.execute('SELECT blocked FROM pc_control WHERE scope=?', (self.scope,)).fetchone()
            return bool(row and row[0])

    def block(self, value):
        with self.connect() as db:
            db.execute('INSERT INTO pc_control VALUES(?,?) ON CONFLICT(scope) DO UPDATE SET blocked=excluded.blocked',
                       (self.scope, int(value)))

    def _session(self, db, session_id):
        row = db.execute('SELECT * FROM pc_sessions WHERE scope=? AND id=?', (self.scope, session_id)).fetchone()
        if not row:
            raise ValueError('SESSION_NOT_FOUND')
        value = dict(row)
        value.pop('scope')
        return value

    def session(self, session_id, limit=200):
        with self.connect() as db:
            value = self._session(db, session_id)
            if limit:
                value['messages'] = [dict(m) for m in db.execute(
                    'SELECT id,role,text,created FROM pc_messages WHERE session_id=? ORDER BY id DESC LIMIT ?',
                    (session_id, limit))][::-1]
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
                if self._busy(db):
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
        return self.session(session_id, limit=-1)

    def reply(self, session_id, epoch, text, evidence=None):
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            row = db.execute('SELECT state,epoch FROM pc_sessions WHERE scope=? AND id=?', (self.scope, session_id)).fetchone()
            blocked = db.execute('SELECT blocked FROM pc_control WHERE scope=?', (self.scope,)).fetchone()
            if not row or row['state'] != 'running' or row['epoch'] != epoch or (blocked and blocked[0]):
                raise ValueError('STALE_GENERATION_OR_PAUSED')
            if evidence is not None and db.execute(
                    f'SELECT 1 FROM tasks t JOIN pc_sessions s ON s.task_id=t.id WHERE s.id=? AND t.scope=? AND t.{ACTIVE}',
                    (session_id, self.scope, *TERMINAL)).fetchone():
                raise ValueError('WAIT_FOR_PHONE_STOP')
            db.execute('INSERT INTO pc_messages(session_id,role,text,created) VALUES(?,?,?,?)', (session_id, 'assistant', text, time.time()))
            if evidence is not None:
                db.execute("UPDATE pc_sessions SET state='completed',epoch=epoch+1,detail=?,updated=? WHERE id=?", (evidence, time.time(), session_id))
        return self.session(session_id)

    def message(self, session_id, role, text):
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            self._session(db, session_id)
            db.execute('INSERT INTO pc_messages(session_id,role,text,created) VALUES(?,?,?,?)',
                       (session_id, role, text, time.time()))

    def transition(self, session_id, state, detail='', expected_epoch=None, task_id=None):
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            row = self._session(db, session_id)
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
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            value = self._session(db, session_id)
            if value['state'] == 'running':
                raise ValueError('Pause the session before changing history')
            db.execute('UPDATE pc_sessions SET title=?,archived=?,updated=? WHERE id=? AND scope=?',
                       (value['title'] if title is None else title[:160], value['archived'] if archived is None else int(archived),
                        time.time(), session_id, self.scope))
        return self.session(session_id)

    def delete_session(self, session_id):
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            value = self._session(db, session_id)
            if value['state'] == 'running' or not value['archived']:
                raise ValueError('Archive a stopped session before deleting its conversation')
            db.execute('DELETE FROM pc_messages WHERE session_id=?', (session_id,))
            db.execute('DELETE FROM pc_sessions WHERE id=? AND scope=?', (session_id, self.scope))
        return {'deleted': True}

    def _prior_action(self, db, action_id, fingerprint):
        prior = db.execute('SELECT fingerprint,task_id FROM pc_actions WHERE scope=? AND action_id=?',
                           (self.scope, action_id)).fetchone()
        if not prior:
            return None
        if prior['fingerprint'] != fingerprint:
            raise ValueError('ACTION_ID_CONFLICT')
        return prior['task_id']

    def prior_action(self, action_id, fingerprint):
        with self.connect() as db:
            return self._prior_action(db, action_id, fingerprint)

    def reserve_action(self, session_id, epoch, action_id, fingerprint, action, execution, manual):
        # Recheck the ID and session in the same write transaction as the
        # task insertion. A racing client can only get the original task.
        with self.connect() as db:
            db.execute('BEGIN IMMEDIATE')
            prior = self._prior_action(db, action_id, fingerprint)
            if prior:
                return prior, False
            row = self._session(db, session_id)
            blocked = db.execute('SELECT blocked FROM pc_control WHERE scope=?', (self.scope,)).fetchone()
            wanted = 'manual' if manual else 'running'
            if row['epoch'] != epoch or row['state'] != wanted or row['archived'] or (not manual and blocked and blocked[0]):
                raise ValueError('STALE_GENERATION_OR_PAUSED')
            if self._busy(db):
                raise ValueError('DEVICE_BUSY')
            task_id, now = str(uuid.uuid4()), time.time()
            db.execute('INSERT INTO pc_actions VALUES(?,?,?,?)', (self.scope, action_id, fingerprint, task_id))
            db.execute('INSERT INTO tasks(id,scope,request_key,goal,original,state,connection,created,updated) VALUES(?,?,?,?,?,?,?,?,?)',
                       (task_id, self.scope, 'action-' + action_id, action, canonical(execution), 'preparing', 'unknown', now, now))
            db.execute('UPDATE pc_sessions SET task_id=?,detail=?,updated=? WHERE id=? AND scope=?',
                       (task_id, action, now, session_id, self.scope))
            return task_id, True

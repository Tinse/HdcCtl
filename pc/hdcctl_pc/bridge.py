import hashlib
import threading
import time
import weakref

from .store import Store, TERMINAL
from .transport import RemoteError, data


class Bridge:
    def __init__(self, phone, path):
        self.phone = phone
        scope = hashlib.sha256((phone.endpoint + '\0' + phone.token).encode()).hexdigest()
        self.store = Store(path, scope)
        self.locks, self.lock = weakref.WeakValueDictionary(), threading.Lock()
        self.stop = threading.Event()
        self.catalog = []

    def task_lock(self, task_id):
        with self.lock:
            return self.locks.setdefault(task_id, threading.Lock())

    def discover(self):
        self.catalog = self.phone.tools()
        return self.catalog

    def invoke(self, name, arguments):
        return data(self.phone.call(name, arguments))

    def redact(self, value):
        if isinstance(value, str):
            return value.replace(self.phone.token, '[REDACTED]')
        if isinstance(value, list):
            return [self.redact(v) for v in value]
        if isinstance(value, dict):
            return {k: self.redact(v) for k, v in value.items()}
        return value

    def view(self, task, include_source=False):
        task = dict(task)
        if not include_source:
            task.pop('original', None)
            task.pop('execution', None)
        return task

    def start(self, request_key, goal, execution):
        if self.store.blocked():
            raise ValueError('PC_DISPATCH_PAUSED: explicitly resume the interactive session first')
        if not request_key or len(request_key) > 160 or not goal or len(goal) > 4000:
            raise ValueError('request_key and goal must be nonempty and bounded')
        allowed = {'script_id', 'revision', 'language', 'source', 'parameters', 'timeout_ms'}
        if not isinstance(execution, dict) or not execution.keys() <= allowed:
            raise ValueError('Invalid execution fields')
        if 'script_id' in execution:
            if not execution['script_id'] or {'source', 'language'} & execution.keys():
                raise ValueError('Saved and inline sources are mutually exclusive')
        elif execution.get('language') not in ('javascript', 'steps-v1') or not execution.get('source') or 'revision' in execution:
            raise ValueError('Inline execution requires language and source')
        # The token is never persisted, including if accidentally pasted into code.
        if self.phone.token in str(execution) or self.phone.token in goal or self.phone.token in request_key:
            raise ValueError('Remove the device credential from the task')
        task = self.store.create(request_key, goal, execution)
        return self.sync(task['id'])

    def sync(self, task_id, allow_blocked=False):
        with self.task_lock(task_id), self.store.claim(task_id) as acquired:
            if not acquired:
                value = self.view(self.store.get(task_id))
                value['sync_in_progress'] = True
                return value
            task = self.store.get(task_id)
            try:
                if not task['run_id']:
                    if task['execution'] is None and task['cancel_requested']:
                        self.store.patch(task_id, state='cancelled', connection='local', events_complete=1)
                        return self.view(self.store.get(task_id))
                    if (self.store.blocked() or task['cancel_requested']) and not allow_blocked:
                        # Reconcile by reading the persisted phone key, never by
                        # submitting a cancelled/paused request again.
                        found = self.find_submission(task)
                        if not found:
                            raise ValueError('UNCONFIRMED_SUBMISSION: no matching phone run found; retained without replay')
                        self.store.patch(task_id, run_id=found['id'])
                    else:
                        self._submit(task, allow_blocked)
                    task = self.store.get(task_id)
                if task['cancel_requested'] and task['state'] not in TERMINAL:
                    self.invoke('cancel_run', {'run_id': task['run_id']})
                run = self.invoke('get_run', {'run_id': task['run_id']})
                if not isinstance(run, dict) or run.get('state') not in TERMINAL | {'queued', 'running', 'cancel_requested'}:
                    raise RemoteError('PHONE_INVALID_RUN')
                # Drain a bounded number of pages. A later sync continues at the cursor.
                events_complete = False
                for _ in range(5):
                    events = self.invoke('read_run_events', {'run_id': task['run_id'], 'after': task['cursor'], 'limit': 200})
                    if isinstance(events, dict):
                        events = events.get('events')
                    if not isinstance(events, list):
                        raise RemoteError('PHONE_INVALID_EVENTS')
                    cursor = self.store.append_events(task_id, self.redact(events))
                    if len(events) < 200:
                        events_complete = True
                        break
                    if cursor == task['cursor']:
                        break
                    task['cursor'] = cursor
                if isinstance(run.get('result'), dict):
                    run['result'].pop('imageB64', None)
                self.store.patch(task_id, state=run['state'], connection='online', snapshot=self.redact(run), error='',
                                 events_complete=int(events_complete and run['state'] in TERMINAL))
            except (RemoteError, OSError, ValueError, KeyError, TypeError) as error:
                self.store.patch(task_id, connection='unavailable', error=self.redact(str(error))[:2000])
            return self.view(self.store.get(task_id))

    def find_submission(self, task):
        before = 0
        for _ in range(20):
            runs = self.invoke('list_runs', {'limit': 100, 'before': before})
            if not isinstance(runs, list):
                raise RemoteError('PHONE_INVALID_RUN_LIST')
            for run in runs:
                if not isinstance(run, dict) or not isinstance(run.get('request', {}), dict):
                    raise RemoteError('PHONE_INVALID_RUN_LIST')
                if run.get('request', {}).get('idempotencyKey') == 'pc-' + task['id']:
                    return run
            if len(runs) < 100:
                return None
            cursor = min(r['updatedAt'] for r in runs)
            if before and cursor >= before:
                break
            before = cursor
        return None

    def _submit(self, task, allow_blocked):
        task_id, execution = task['id'], task['execution']
        if execution is None:
            execution = dict(task['original'])
            if 'script_id' in execution:
                script = self.invoke('get_script', {'id': execution['script_id'], **(
                    {'revision': execution['revision']} if 'revision' in execution else {})})
                execution['revision'] = script['revision']
            execution['idempotency_key'] = 'pc-' + task_id
            self.store.patch(task_id, execution=execution, state='submitting')
        if not allow_blocked and (self.store.blocked() or self.store.get(task_id)['cancel_requested']):
            raise ValueError('PC_DISPATCH_PAUSED')
        # The persisted execution and key are reused only for this specific
        # idempotent operation. Generic phone calls never retry.
        run = self.invoke('execute_script', execution)
        if not isinstance(run, dict) or not (run.get('id') or run.get('run_id')):
            raise RemoteError('PHONE_MISSING_RUN_ID')
        self.store.patch(task_id, run_id=run.get('id') or run['run_id'])

    def cancel(self, task_id):
        # Persist promptly even when a sync request is waiting on the phone.
        self.store.patch(task_id, cancel_requested=1)
        task = self.store.get(task_id)
        run_id = task['run_id']
        if not run_id:
            return self.view(task)  # Sync reconciles an unacknowledged submission.

        # The worker only delivers the request. Do not reopen the database
        # after the caller has returned and may be closing the bridge.
        def deliver():
            try:
                self.invoke('cancel_run', {'run_id': run_id})
            except (RemoteError, ValueError, OSError):
                pass  # Persisted intent is retried by monitor/sync.
        threading.Thread(target=deliver, daemon=True, name='phone-cancel').start()
        return self.view(task)

    def monitor(self):
        schedule = {}
        while not self.stop.wait(.5):
            pending = self.store.monitored_ids()
            schedule = {key: schedule[key] for key in pending if key in schedule}
            for task_id in pending:
                if self.stop.is_set():
                    return
                failures, due = schedule.get(task_id, (0, 0))
                if time.monotonic() < due:
                    continue
                result = self.sync(task_id)
                failures = min(5, failures + 1) if result['connection'] != 'online' else 0
                schedule[task_id] = failures, time.monotonic() + min(30, 2 ** (failures + 1))

    def start_monitor(self):
        worker = threading.Thread(target=self.monitor, daemon=True, name='phone-monitor')
        worker.start()
        return worker

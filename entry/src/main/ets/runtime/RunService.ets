import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { AppDatabase } from '../storage/AppDatabase';

// Zero means no deadline. A positive value must fit the ArkTS timer and native int32.
export function validJavaScriptTimeout(ms: number): boolean {
  return ms === 0 || (Number.isSafeInteger(ms) && ms >= 100 && ms <= 2147483647);
}

export class RunRequest {
  principalId: string = 'local';
  origin: string = 'app';
  kind: string = 'script';
  title: string = '';
  language: string = 'javascript';
  source: string = '';
  scriptId: string = '';
  revision: number = 0;
  parametersJson: string = '{}';
  idempotencyKey: string = '';
  timeoutMs: number = 0;
  requiresDevice: boolean = true;
  readOnly: boolean = false;
}

export class RunExecutionResult {
  text: string = '';
  imageB64: string = '';
  isError: boolean = false;
  code: string = '';
  effectStatus: string = 'none';
}

export class RunRecord {
  id: string = '';
  ownerId: string = '';
  request: RunRequest = new RunRequest();
  state: string = 'queued';
  createdAt: number = 0;
  updatedAt: number = 0;
  startedAt: number = 0;
  finishedAt: number = 0;
  cancelRequested: boolean = false;
  result: RunExecutionResult = new RunExecutionResult();
}

export class RunEvent {
  runId: string = '';
  sequence: number = 0;
  time: number = 0;
  type: string = '';
  message: string = '';
  dataJson: string = '{}';
}

export class RunReviewGuard {
  runId: string = '';
  message: string = '';
}

export function runIsTerminal(state: string): boolean {
  return state === 'succeeded' || state === 'failed' || state === 'needs_attention' || state === 'cancelled' ||
    state === 'timed_out' || state === 'interrupted';
}

/** One control is shared by a root AI/manual/script run and all its device calls. */
export class RunControl {
  runId: string;
  principalId: string;
  request: RunRequest;
  private cancelled: boolean = false;
  private timedOut: boolean = false;
  private dispatched: boolean = false;
  private dispatches: number = 0;
  private auditFailure: boolean = false;
  private auditTail: Promise<void> = Promise.resolve();
  private effect: string = 'none';
  private observer: (() => boolean) | null = null;
  private service: RunService;

  constructor(service: RunService, record: RunRecord) {
    this.service = service;
    this.runId = record.id;
    this.principalId = record.request.principalId;
    this.request = record.request;
  }

  setStopObserver(observer: () => boolean): void { this.observer = observer; }
  requestCancel(timeout: boolean = false): void { this.cancelled = true; this.timedOut = this.timedOut || timeout; }
  isCancelled(): boolean { return this.cancelled || (this.observer !== null && this.observer()); }
  isTimedOut(): boolean { return this.timedOut; }
  markDispatched(): void { this.dispatched = true; this.dispatches++; }
  didDispatch(): boolean { return this.dispatched; }
  dispatchCount(): number { return this.dispatches; }
  hasAuditFailure(): boolean { return this.auditFailure; }
  recordEffect(effect: string): void {
    const severity: string[] = ['none', 'confirmed', 'partial', 'unknown'];
    if (severity.indexOf(effect) > severity.indexOf(this.effect)) { this.effect = effect; }
  }
  effectStatus(): string { return this.effect; }
  async refresh(): Promise<void> {
    const record: RunRecord = await this.service.get(this.runId, this.principalId);
    if (record.cancelRequested) { this.cancelled = true; }
    this.checkpoint();
  }
  checkpoint(): void {
    if (this.auditFailure) { throw new Error('PERSISTENCE_FAILURE: 运行审计写入失败，已停止后续操作'); }
    if (this.isCancelled()) { throw new Error(this.timedOut ? 'RUN_TIMEOUT' : 'RUN_CANCELLED'); }
  }
  append(type: string, message: string, dataJson: string = '{}'): Promise<RunEvent> {
    if (this.auditFailure) { return Promise.reject(new Error('PERSISTENCE_FAILURE: 运行审计写入失败，已停止后续操作')); }
    const operation: Promise<RunEvent> = this.service.append(this.runId, type, message, dataJson).catch((): RunEvent => {
      this.auditFailure = true; this.cancelled = true;
      throw new Error('PERSISTENCE_FAILURE: 运行审计写入失败，已停止后续操作');
    });
    this.auditTail = operation.then((): void => {}, (): void => {});
    return operation;
  }
  async settleAudit(): Promise<void> { await this.auditTail; }
  async sleep(ms: number): Promise<void> {
    const deadline: number = Date.now() + ms;
    do {
      await this.refresh();
      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, Math.min(100, Math.max(0, deadline - Date.now()))); });
    } while (Date.now() < deadline);
    this.checkpoint();
  }
}

export type RunExecutor = (request: RunRequest, control: RunControl) => Promise<RunExecutionResult>;
export type RunLeaseAcquire = (request: RunRequest, control: RunControl) => Promise<string>;
export type RunLeaseRelease = (handle: string) => Promise<void>;

class PendingRun {
  record: RunRecord;
  control: RunControl;
  executor: RunExecutor;
  completion: Promise<void> = Promise.resolve();
  resolve: () => void = (): void => {};
  constructor(record: RunRecord, control: RunControl, executor: RunExecutor) {
    this.record = record; this.control = control; this.executor = executor;
    this.completion = new Promise<void>((resolve: () => void): void => { this.resolve = resolve; });
  }
}

/** Durable history plus a serial device queue. Cancellation never releases a lease
 * while an already dispatched native operation is still settling. */
export class RunService {
  private static instance: RunService | null = null;
  private db: AppDatabase;
  private ready: Promise<void> | null = null;
  private queue: Promise<void> = Promise.resolve();
  private pending: Map<string, PendingRun> = new Map<string, PendingRun>();
  private persistenceFailures: Map<string, string> = new Map<string, string>();
  private defaultExecutor: RunExecutor | null = null;
  private acquireLease: RunLeaseAcquire | null = null;
  private releaseLease: RunLeaseRelease | null = null;
  private heartbeat: number = -1;
  private ownerId: string = '';
  private isOwnerAlive: ((id: string) => boolean) | null = null;
  private pendingReviewGuard: RunReviewGuard | null = null;

  private constructor(context: common.Context) { this.db = AppDatabase.get(context); }
  deviceBusy(): boolean {
    for (const pending of this.pending.values()) {
      if (pending.record.request.requiresDevice && !runIsTerminal(pending.record.state)) { return true; }
    }
    return false;
  }

  static get(context: common.Context): RunService {
    if (RunService.instance === null) { RunService.instance = new RunService(context); }
    return RunService.instance;
  }
  setExecutor(executor: RunExecutor): void { this.defaultExecutor = executor; }
  setOwnerIdentity(ownerId: string, isAlive: (id: string) => boolean): void {
    this.ownerId = ownerId; this.isOwnerAlive = isAlive;
  }
  setLeaseHooks(acquire: RunLeaseAcquire, release: RunLeaseRelease): void {
    this.acquireLease = acquire; this.releaseLease = release;
  }

  initialize(): Promise<void> {
    if (this.ready === null) {
      this.ready = this.db.withStore(async (store: relationalStore.RdbStore): Promise<void> => {
        await store.executeSql('CREATE TABLE IF NOT EXISTS run_records (id TEXT PRIMARY KEY, principal TEXT NOT NULL, idem TEXT, fingerprint TEXT NOT NULL, state TEXT NOT NULL, updated INTEGER NOT NULL, record TEXT NOT NULL, UNIQUE(principal, idem))');
        await store.executeSql('CREATE TABLE IF NOT EXISTS run_events (run_id TEXT NOT NULL, sequence INTEGER NOT NULL, event TEXT NOT NULL, PRIMARY KEY(run_id, sequence))');
        await store.executeSql('CREATE TABLE IF NOT EXISTS run_device_guard (id INTEGER PRIMARY KEY CHECK(id=1), run_id TEXT NOT NULL, message TEXT NOT NULL)');
        await store.executeSql('CREATE INDEX IF NOT EXISTS run_records_updated ON run_records(updated DESC)');
      });
    }
    return this.ready;
  }

  private fingerprint(request: RunRequest): string {
    // Store the full immutable request rather than a collision-prone short hash.
    return JSON.stringify(request);
  }

  async start(request: RunRequest, executor?: RunExecutor): Promise<RunRecord> {
    await this.initialize();
    const js: boolean = request.kind === 'script' && request.language === 'javascript';
    const validTimeout: boolean = js ? validJavaScriptTimeout(request.timeoutMs) :
      Number.isSafeInteger(request.timeoutMs) && request.timeoutMs >= 100 && request.timeoutMs <= 3600000;
    if (!request.principalId || !validTimeout) {
      throw new Error('INVALID_RUN_REQUEST: invalid principalId or timeoutMs');
    }
    if (request.source.length > 60000 || request.parametersJson.length > 60000 || request.idempotencyKey.length > 200) {
      throw new Error('INVALID_RUN_REQUEST: payload too large');
    }
    const selected: RunExecutor | null = executor === undefined ? this.defaultExecutor : executor;
    if (selected === null) { throw new Error('RUN_EXECUTOR_UNAVAILABLE'); }
    const snapshot: RunRequest = JSON.parse(JSON.stringify(request)) as RunRequest;
    let inserted: boolean = false;
    const record: RunRecord = await this.db.transaction(async (store: relationalStore.RdbStore): Promise<RunRecord> => {
      if (snapshot.idempotencyKey) {
        const duplicate: relationalStore.ResultSet = await store.querySql('SELECT fingerprint, record FROM run_records WHERE principal=? AND idem=?', [snapshot.principalId, snapshot.idempotencyKey]);
        try {
          if (duplicate.goToFirstRow()) {
            if (duplicate.getString(0) !== this.fingerprint(snapshot)) { throw new Error('IDEMPOTENCY_CONFLICT'); }
            return JSON.parse(duplicate.getString(1)) as RunRecord;
          }
        } finally { duplicate.close(); }
      }
      const queued: relationalStore.ResultSet = await store.querySql('SELECT COUNT(*) FROM run_records WHERE principal=? AND state IN (\'queued\',\'running\',\'cancel_requested\')', [snapshot.principalId]);
      try { queued.goToFirstRow(); if (queued.getLong(0) >= 32) { throw new Error('RUN_QUEUE_FULL'); } }
      finally { queued.close(); }
      const item: RunRecord = new RunRecord();
      item.id = util.generateRandomUUID(true); item.request = snapshot;
      item.ownerId = this.ownerId;
      item.createdAt = Date.now(); item.updatedAt = item.createdAt;
      await store.executeSql('INSERT INTO run_records(id,principal,idem,fingerprint,state,updated,record) VALUES(?,?,?,?,?,?,?)',
        [item.id, snapshot.principalId, snapshot.idempotencyKey || null, this.fingerprint(snapshot), item.state, item.updatedAt, JSON.stringify(item)]);
      await this.writeEvent(store, item.id, 'queued', item.request.title || item.request.kind, '{}');
      inserted = true;
      return item;
    });
    if (inserted) {
      const pending: PendingRun = new PendingRun(record, new RunControl(this, record), selected);
      this.pending.set(record.id, pending);
      const work: Promise<void> = this.queue.then(async (): Promise<void> => { await this.execute(pending); });
      this.queue = work.catch((): void => {});
      this.startHeartbeat();
    }
    return JSON.parse(JSON.stringify(record)) as RunRecord;
  }

  async runAndWait(request: RunRequest, executor?: RunExecutor): Promise<RunRecord> {
    const run: RunRecord = await this.start(request, executor);
    return this.wait(run.id, request.principalId);
  }

  async wait(id: string, principalId: string = 'local'): Promise<RunRecord> {
    const active: PendingRun | undefined = this.pending.get(id);
    if (active !== undefined) { await active.completion; }
    const persistenceFailure: string | undefined = this.persistenceFailures.get(id);
    if (persistenceFailure !== undefined) { throw new Error(persistenceFailure); }
    let record: RunRecord = await this.get(id, principalId);
    while (!runIsTerminal(record.state)) {
      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 150); });
      if (record.ownerId && this.isOwnerAlive !== null && !this.isOwnerAlive(record.ownerId)) { await this.recoverInterrupted(false); }
      record = await this.get(id, principalId);
    }
    return record;
  }

  private async execute(active: PendingRun): Promise<void> {
    const run: RunRecord = active.record;
    if (runIsTerminal(run.state)) { active.resolve(); return; }
    let lease: string = '';
    let timer: number = -1;
    try {
      active.control.checkpoint();
      await this.requireReviewedDevice(run.request);
      if (run.request.timeoutMs > 0) {
        timer = setTimeout((): void => {
          active.control.requestCancel(true);
          this.cancel(run.id, run.request.principalId, true).catch((): void => {});
        }, run.request.timeoutMs);
      }
      if (run.request.requiresDevice && this.acquireLease !== null) { lease = await this.acquireLease(run.request, active.control); }
      // The lease hook may recover an interrupted owner and create the guard.
      // Recheck while owning the lease to close the pre-acquisition race.
      await this.requireReviewedDevice(run.request);
      await active.control.refresh();
      run.state = 'running'; run.startedAt = Date.now();
      await this.save(run, 'started', '运行开始');
      run.result = await active.executor(run.request, active.control);
      if (active.control.isCancelled()) {
        run.state = active.control.isTimedOut() ? 'timed_out' : 'cancelled';
        run.result.isError = true; run.result.code = active.control.isTimedOut() ? 'RUN_TIMEOUT' : 'RUN_CANCELLED';
        if (run.result.effectStatus === 'none' && active.control.didDispatch()) { run.result.effectStatus = 'unknown'; }
      } else { run.state = run.result.code === 'BUDGET_EXHAUSTED' ? 'needs_attention' : (run.result.isError ? 'failed' : 'succeeded'); }
    } catch (error) {
      run.state = active.control.isCancelled() ? (active.control.isTimedOut() ? 'timed_out' : 'cancelled') : 'failed';
      run.result.isError = true;
      run.result.code = active.control.isTimedOut() ? 'RUN_TIMEOUT' : (active.control.isCancelled() ? 'RUN_CANCELLED' : 'EXECUTION_FAILED');
      run.result.text = error instanceof Error ? error.message : String(error);
      if (run.result.text.startsWith('DEVICE_REVIEW_REQUIRED:')) { run.result.code = 'DEVICE_REVIEW_REQUIRED'; }
      run.result.effectStatus = active.control.didDispatch() ? 'unknown' : 'none';
    } finally {
      if (timer !== -1) { clearTimeout(timer); }
      await active.control.settleAudit();
      if (active.control.hasAuditFailure()) {
        run.state = 'interrupted'; run.result.isError = true; run.result.code = 'PERSISTENCE_FAILURE';
        run.result.effectStatus = active.control.didDispatch() ? 'unknown' : 'none';
        run.result.text = '运行审计写入失败，已停止后续操作';
      }
      active.control.recordEffect(run.result.effectStatus);
      run.result.effectStatus = active.control.effectStatus();
      run.finishedAt = Date.now();
      try {
        try { await this.save(run, run.state, run.result.text.substring(0, 2000)); }
        catch (error) {
          run.state = 'interrupted'; run.result.isError = true; run.result.code = 'PERSISTENCE_FAILURE';
          run.result.effectStatus = active.control.didDispatch() ? 'unknown' : 'none';
          run.result.text = '运行终态写入失败，外部结果不可确认';
          try { await this.save(run, 'interrupted', run.result.text); }
          catch (secondary) {
            this.persistenceFailures.set(run.id, 'PERSISTENCE_FAILURE: 运行终态无法写入');
            if (this.needsReview(run)) {
              this.pendingReviewGuard = this.reviewFor(run);
              try {
                await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => { await this.writeReviewGuard(store, run); });
              } catch (guardError) { /* The in-memory guard fails closed until durable storage recovers. */ }
            }
          }
        }
      }
      finally {
        try {
          if (lease && this.releaseLease !== null) {
            try { await this.releaseLease(lease); }
            catch (error) {
              await this.append(run.id, 'lease_release_failed', '设备执行锁释放失败；运行终态保持不变，请检查设备连接');
            }
          }
        }
        finally {
          this.pending.delete(run.id); active.resolve();
          if (this.pending.size === 0 && this.heartbeat !== -1) { clearInterval(this.heartbeat); this.heartbeat = -1; }
        }
      }
    }
  }

  private startHeartbeat(): void {
    if (this.heartbeat !== -1) { return; }
    this.heartbeat = setInterval((): void => {
      this.refreshActive().catch((): void => {});
    }, 10000);
  }

  private async refreshActive(): Promise<void> {
    for (const active of this.pending.values()) {
      // Observe cancellation issued by another app process before sending the next operation.
      const persisted: RunRecord = await this.get(active.record.id, active.record.request.principalId);
      if (persisted.cancelRequested) { active.control.requestCancel(); active.record.cancelRequested = true; }
      if (!runIsTerminal(active.record.state)) { await this.save(active.record); }
    }
  }

  private async save(record: RunRecord, event: string = '', message: string = ''): Promise<void> {
    record.updatedAt = Date.now();
    await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
      const saved: relationalStore.ResultSet = await store.querySql('SELECT record FROM run_records WHERE id=?', [record.id]);
      try {
        if (saved.goToFirstRow()) {
          const previous: RunRecord = JSON.parse(saved.getString(0)) as RunRecord;
          if (runIsTerminal(previous.state)) {
            record.state = previous.state; record.result = previous.result; record.finishedAt = previous.finishedAt;
            record.updatedAt = previous.updatedAt; record.cancelRequested = previous.cancelRequested;
            return;
          }
          record.cancelRequested = record.cancelRequested || previous.cancelRequested;
          if (record.cancelRequested && !runIsTerminal(record.state) && record.state !== 'queued') { record.state = 'cancel_requested'; }
        }
      } finally { saved.close(); }
      await store.executeSql('UPDATE run_records SET state=?,updated=?,record=? WHERE id=?', [record.state, record.updatedAt, JSON.stringify(record), record.id]);
      await this.writeReviewGuard(store, record);
      if (event) { await this.writeEvent(store, record.id, event, message, '{}'); }
    });
  }

  private needsReview(record: RunRecord): boolean {
    return record.request.requiresDevice && runIsTerminal(record.state) && record.result.effectStatus === 'unknown';
  }

  private reviewFor(record: RunRecord): RunReviewGuard {
    const guard: RunReviewGuard = new RunReviewGuard(); guard.runId = record.id;
    guard.message = '上次运行的设备操作结果未知。请先观察并核对实际界面，再允许新的操作。';
    return guard;
  }

  private async writeReviewGuard(store: relationalStore.RdbStore, record: RunRecord): Promise<void> {
    if (!this.needsReview(record)) { return; }
    const guard: RunReviewGuard = this.reviewFor(record);
    // A later observation or failure must never replace an unacknowledged guard.
    await store.executeSql('INSERT OR IGNORE INTO run_device_guard(id,run_id,message) VALUES(1,?,?)', [guard.runId, guard.message]);
  }

  private async requireReviewedDevice(request: RunRequest): Promise<void> {
    if (!request.requiresDevice || request.readOnly) { return; }
    const guard: RunReviewGuard | null = await this.getReviewGuard();
    if (guard !== null) { throw new Error('DEVICE_REVIEW_REQUIRED: ' + guard.runId + ' ' + guard.message); }
  }

  async getReviewGuard(): Promise<RunReviewGuard | null> {
    await this.initialize();
    try {
      const guard: RunReviewGuard | null = await this.db.withStore(async (store: relationalStore.RdbStore): Promise<RunReviewGuard | null> => {
        const rows: relationalStore.ResultSet = await store.querySql('SELECT run_id,message FROM run_device_guard WHERE id=1');
        try {
          if (!rows.goToFirstRow()) { return null; }
          const current: RunReviewGuard = new RunReviewGuard(); current.runId = rows.getString(0); current.message = rows.getString(1); return current;
        } finally { rows.close(); }
      });
      return guard === null ? this.pendingReviewGuard : guard;
    } catch (error) {
      if (this.pendingReviewGuard !== null) { return this.pendingReviewGuard; }
      throw error as Error;
    }
  }

  async acknowledgeReview(runId: string): Promise<void> {
    await this.initialize();
    await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT run_id FROM run_device_guard WHERE id=1');
      let current: string = '';
      try { if (rows.goToFirstRow()) { current = rows.getString(0); } } finally { rows.close(); }
      if (!current && this.pendingReviewGuard !== null) { current = this.pendingReviewGuard.runId; }
      if (!current || current !== runId) { throw new Error('REVIEW_GUARD_CHANGED: 请重新读取待核对的运行'); }
      await store.executeSql('DELETE FROM run_device_guard WHERE id=1 AND run_id=?', [runId]);
      await this.writeEvent(store, runId, 'review_acknowledged', '用户已核对实际界面，允许后续设备操作', '{}');
    });
    if (this.pendingReviewGuard?.runId === runId) { this.pendingReviewGuard = null; }
  }

  async get(id: string, principalId: string = 'local'): Promise<RunRecord> {
    await this.initialize();
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<RunRecord> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT record FROM run_records WHERE id=?', [id]);
      try {
        if (!rows.goToFirstRow()) { throw new Error('RUN_NOT_FOUND'); }
        const record: RunRecord = JSON.parse(rows.getString(0)) as RunRecord;
        if (principalId !== 'local' && record.request.principalId !== principalId) { throw new Error('RUN_NOT_FOUND'); }
        return record;
      } finally { rows.close(); }
    });
  }

  async list(principalId: string = 'local', limit: number = 50, before: number = 0): Promise<RunRecord[]> {
    await this.initialize();
    if (this.isOwnerAlive !== null) { await this.recoverInterrupted(false); }
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<RunRecord[]> => {
      const sql: string = 'SELECT record FROM run_records WHERE (?=\'local\' OR principal=?) AND (?=0 OR updated<?) ORDER BY updated DESC LIMIT ?';
      const rows: relationalStore.ResultSet = await store.querySql(sql, [principalId, principalId, before, before, Math.max(1, Math.min(100, limit))]);
      const results: RunRecord[] = [];
      try { while (rows.goToNextRow()) { results.push(JSON.parse(rows.getString(0)) as RunRecord); } }
      finally { rows.close(); }
      return results;
    });
  }

  async cancel(id: string, principalId: string = 'local', timedOut: boolean = false): Promise<RunRecord> {
    const record: RunRecord = await this.get(id, principalId);
    if (runIsTerminal(record.state) || record.cancelRequested) { return record; }
    record.cancelRequested = true;
    const active: PendingRun | undefined = this.pending.get(id);
    if (active !== undefined) {
      if (runIsTerminal(active.record.state)) { return active.record; }
      active.control.requestCancel(timedOut); active.record.cancelRequested = true;
      if (active.record.state === 'queued' && active.record.startedAt === 0) {
        active.record.state = timedOut ? 'timed_out' : 'cancelled'; active.record.finishedAt = Date.now();
        active.record.result.isError = true; active.record.result.code = timedOut ? 'RUN_TIMEOUT' : 'RUN_CANCELLED';
        await this.save(active.record, active.record.state, '排队运行已取消');
        active.resolve(); this.pending.delete(id);
        if (this.pending.size === 0 && this.heartbeat !== -1) { clearInterval(this.heartbeat); this.heartbeat = -1; }
        return active.record;
      }
      active.record.state = active.record.state === 'queued' ? 'queued' : 'cancel_requested';
      await this.save(active.record, 'cancel_requested', timedOut ? '运行超时，等待当前操作返回' : '取消已请求，等待当前操作返回');
      return active.record;
    }
    // A remote executor can finish between get() and this transaction. Re-read,
    // authorize and test terminal state under the same write transaction.
    return this.db.transaction(async (store: relationalStore.RdbStore): Promise<RunRecord> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT record FROM run_records WHERE id=?', [id]);
      let current: RunRecord;
      try {
        if (!rows.goToFirstRow()) { throw new Error('RUN_NOT_FOUND'); }
        current = JSON.parse(rows.getString(0)) as RunRecord;
      } finally { rows.close(); }
      if (principalId !== 'local' && current.request.principalId !== principalId) { throw new Error('RUN_NOT_FOUND'); }
      if (runIsTerminal(current.state) || current.cancelRequested) { return current; }
      current.cancelRequested = true; current.state = 'cancel_requested'; current.updatedAt = Date.now();
      await store.executeSql('UPDATE run_records SET state=?,updated=?,record=? WHERE id=?',
        [current.state, current.updatedAt, JSON.stringify(current), current.id]);
      await this.writeEvent(store, current.id, 'cancel_requested', '取消已请求', '{}');
      return current;
    });
  }

  async cancelPrincipal(principalId: string): Promise<void> {
    const runs: RunRecord[] = await this.activeRecords(principalId);
    for (const run of runs) { if (!runIsTerminal(run.state)) { await this.cancel(run.id, principalId); } }
  }

  async hasActiveScript(scriptId: string): Promise<boolean> {
    const runs: RunRecord[] = await this.activeRecords('local');
    return runs.some((run: RunRecord): boolean => run.request.scriptId === scriptId && !runIsTerminal(run.state));
  }

  private async activeRecords(principal: string): Promise<RunRecord[]> {
    await this.initialize();
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<RunRecord[]> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT record FROM run_records WHERE state IN (\'queued\',\'running\',\'cancel_requested\') AND (?=\'local\' OR principal=?)', [principal, principal]);
      const records: RunRecord[] = [];
      try { while (rows.goToNextRow()) { records.push(JSON.parse(rows.getString(0)) as RunRecord); } } finally { rows.close(); }
      return records;
    });
  }

  async append(id: string, type: string, message: string, dataJson: string = '{}'): Promise<RunEvent> {
    await this.initialize();
    return this.db.transaction(async (store: relationalStore.RdbStore): Promise<RunEvent> => {
      return this.writeEvent(store, id, type, message.substring(0, 20000), dataJson.substring(0, 60000));
    });
  }

  private async writeEvent(store: relationalStore.RdbStore, id: string, type: string, message: string, dataJson: string): Promise<RunEvent> {
    const rows: relationalStore.ResultSet = await store.querySql('SELECT COALESCE(MAX(sequence),0) FROM run_events WHERE run_id=?', [id]);
    const event: RunEvent = new RunEvent();
    try { rows.goToFirstRow(); event.sequence = rows.getLong(0) + 1; } finally { rows.close(); }
    event.runId = id; event.time = Date.now(); event.type = type; event.message = message; event.dataJson = dataJson;
    await store.executeSql('INSERT INTO run_events(run_id,sequence,event) VALUES(?,?,?)', [id, event.sequence, JSON.stringify(event)]);
    return event;
  }

  async events(id: string, after: number = 0, limit: number = 100, principalId: string = 'local'): Promise<RunEvent[]> {
    await this.get(id, principalId);
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<RunEvent[]> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT event FROM run_events WHERE run_id=? AND sequence>? ORDER BY sequence LIMIT ?', [id, after, Math.min(200, Math.max(1, limit))]);
      const result: RunEvent[] = [];
      try { while (rows.goToNextRow()) { result.push(JSON.parse(rows.getString(0)) as RunEvent); } } finally { rows.close(); }
      return result;
    });
  }

  /** Only call after acquiring the cross-process device lease. A heartbeat alone
   * can never prove a suspended process is dead and is not used to steal runs. */
  async recoverInterrupted(legacyMayBeRecovered: boolean = true): Promise<void> {
    await this.initialize();
    await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT record FROM run_records WHERE state IN (\'queued\',\'running\',\'cancel_requested\')');
      const stale: RunRecord[] = [];
      try { while (rows.goToNextRow()) { stale.push(JSON.parse(rows.getString(0)) as RunRecord); } } finally { rows.close(); }
      for (const record of stale) {
        if (this.pending.has(record.id)) { continue; }
        if (!legacyMayBeRecovered && record.state !== 'queued') { continue; }
        if (record.ownerId) {
          if (this.isOwnerAlive === null || this.isOwnerAlive(record.ownerId)) { continue; }
        } else if (!legacyMayBeRecovered || record.state === 'queued') { continue; }
        record.state = 'interrupted'; record.updatedAt = Date.now(); record.finishedAt = record.updatedAt;
        record.result.isError = true; record.result.code = 'PROCESS_INTERRUPTED'; record.result.effectStatus = record.startedAt > 0 ? 'unknown' : 'none';
        record.result.text = '运行进程未继续报告状态；外部操作结果未知，不会自动重放。';
        await store.executeSql('UPDATE run_records SET state=?,updated=?,record=? WHERE id=?', [record.state, record.updatedAt, JSON.stringify(record), record.id]);
        await this.writeReviewGuard(store, record);
        await this.writeEvent(store, record.id, 'interrupted', record.result.text, '{}');
      }
    });
  }
}

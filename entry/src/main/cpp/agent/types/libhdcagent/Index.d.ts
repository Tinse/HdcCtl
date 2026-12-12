export interface DshHostStartOptions {
  runtimeRoot: string;
  workspaceRoot: string;
  customNodePath?: string;
  env?: Record<string, string>;
  extraArgs?: string[];
}
export interface DshHostStartResult { ok: boolean; error?: string; }
export interface DshHostSnapshot {
  phase: string;
  port: number;
  bridgePort: number;
  baseUrl: string;
  token: string;
  exitCode: number;
  errorCode: string;
  errorMessage: string;
  pendingTools: number;
  claimedTools: number;
  stopRequested: boolean;
  restartRequired: boolean;
  cancelGeneration: number;
  cancelAcknowledgedGeneration: number;
}
export interface DshToolClaimResult { requestId: string; tool: string; argsJson: string; deadlineMs: number; }
export interface DshToolFinishInput { requestId: string; success: boolean; output: string; error: string; exitCode: number; }
export interface ScriptRunResult { ok: boolean; value: string; error: string; log: string; logTruncated: boolean; }
export interface ScheduleStoreResult { status: string; revision: string; json: string; }
export const scheduleRead: (directory: string) => Promise<ScheduleStoreResult>;
export const scheduleCompareSwap: (directory: string, revision: string, json: string) => Promise<ScheduleStoreResult>;
export const scheduleTryAcquire: (directory: string) => string | null;
export const scheduleRelease: (handle: string) => boolean;
export interface ImageMatchResult { valid: boolean; found: boolean; x: number; y: number; score: number; error: string; }
export const imageMatch: (screen: ArrayBuffer, w: number, h: number, pattern: ArrayBuffer, pw: number, ph: number,
  x: number, y: number, rw: number, rh: number, threshold: number) => Promise<ImageMatchResult>;
export interface ScriptDeviceRequest { id: string; method: string; args: string; }
export const scriptStart: (source: string, timeoutMs: number, token: string) => Promise<ScriptRunResult>;
export const scriptCheck: (source: string, timeoutMs: number) => Promise<ScriptRunResult>;
export interface ScriptLogSnapshot { text: string; truncated: boolean; }
export const scriptGetLog: (token: string) => ScriptLogSnapshot | null;
export const scriptCancel: () => boolean;
export const scriptClaim: () => ScriptDeviceRequest | null;
export const scriptComplete: (id: string, ok: boolean, json: string, error: string) => boolean;
export const dshHostStart: (options: DshHostStartOptions) => DshHostStartResult;
export const dshHostStop: () => Promise<boolean>;
export const dshHostCancelTasks: () => number;
export const dshHostGetSnapshot: () => DshHostSnapshot;
export const dshHostClaim: (waitMs: number) => Promise<DshToolClaimResult | null>;
export const dshHostFinish: (input: DshToolFinishInput) => boolean;
export const dshHostIsCancelled: (requestId: string) => boolean;
export const agentRealPath: (path: string) => string;
export const agentFdRealPath: (fd: number) => string;
export const dshHostTryLockFile: (fd: number) => number;
export const agentRemoveEmptyDirectory: (path: string) => void;
export const agentRenameNoReplace: (source: string, destination: string) => void;
export const agentPythonExecute: (optionsJson: string) => Promise<string>;
export const agentPythonCancel: (requestId: string) => boolean;
export const agentPythonAvailable: () => boolean;

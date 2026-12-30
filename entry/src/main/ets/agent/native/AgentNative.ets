/*
 * SPDX-License-Identifier: Apache-2.0
 * HdcCtl independent DSH host ABI. Adapted interface names from shuwei-ai/swai
 * NativeBridge.ets, cf77620bb6912bea1041b2d3b1082121ff2431d3.
 */
import agent from 'libhdcagent.so';

export interface DshHostStartOptions {
  runtimeRoot: string;
  workspaceRoot: string;
  customNodePath?: string;
  env?: Record<string, string>;
  extraArgs?: string[];
}

export interface DshHostStartResult {
  ok: boolean;
  error?: string;
}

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

export interface DshToolClaimResult {
  requestId: string;
  tool: string;
  argsJson: string;
  deadlineMs: number;
}

export interface DshToolFinishInput {
  requestId: string;
  success: boolean;
  output: string;
  error: string;
  exitCode: number;
}

export function dshHostStartNative(options: DshHostStartOptions): DshHostStartResult {
  return agent.dshHostStart(options) as DshHostStartResult;
}

/** Requests shutdown only. Observe snapshot.phase for actual exit/restart_required. */
export async function dshHostStopNative(): Promise<boolean> {
  return await agent.dshHostStop();
}

/** Cancels business tasks, preserving the engine, locks and lifecycle bridge. */
export function dshHostCancelTasksNative(): number {
  return agent.dshHostCancelTasks();
}

export function dshHostGetSnapshotNative(): DshHostSnapshot {
  return agent.dshHostGetSnapshot() as DshHostSnapshot;
}

export async function dshHostClaimNative(waitMs: number = 300): Promise<DshToolClaimResult | null> {
  return await agent.dshHostClaim(waitMs) as DshToolClaimResult | null;
}

export function dshHostFinishNative(input: DshToolFinishInput): boolean {
  return agent.dshHostFinish(input);
}

export function dshHostIsCancelled(requestId: string): boolean {
  return agent.dshHostIsCancelled(requestId);
}

export function dshHostIsCancelledNative(requestId: string): boolean {
  return agent.dshHostIsCancelled(requestId);
}

/** Resolves an existing absolute path. Throws when the target cannot be resolved. */
export function agentRealPathNative(path: string): string {
  return agent.agentRealPath(path);
}

/** Resolves the open object before destructive writes; does not require Node. */
export function agentFdRealPathNative(fd: number): string {
  return agent.agentFdRealPath(fd);
}

/** LOCK_EX | LOCK_NB on the original Node FD. Returns 0 or errno; never dup/close. */
export function dshHostTryLockFileNative(fd: number): number {
  return agent.dshHostTryLockFile(fd);
}

/** POSIX rmdir: a concurrent child creation causes failure, never recursive removal. */
export function agentRemoveEmptyDirectoryNative(path: string): void {
  agent.agentRemoveEmptyDirectory(path);
}

/** Atomic RENAME_NOREPLACE; throws rather than falling back to overwriting rename. */
export function agentRenameNoReplaceNative(source: string, destination: string): void {
  agent.agentRenameNoReplace(source, destination);
}

export async function agentPythonExecuteNative(optionsJson: string): Promise<string> {
  return await agent.agentPythonExecute(optionsJson);
}

export function agentPythonCancelNative(requestId: string): boolean {
  return agent.agentPythonCancel(requestId);
}

export function agentPythonAvailableNative(): boolean {
  return agent.agentPythonAvailable();
}

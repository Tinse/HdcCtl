/** Real process-shared POSIX locks via HdcCtl's native host. The fd belongs to
 * Node and stays open there; closing it releases the kernel lock normally.
 * Never replace session locking with a no-op or a JavaScript-only mutex.
 */
import { getSystemErrorName } from 'node:util';
import { dispatchAgentTool } from '../../../../bridge/bridge-client.mjs';

export async function tryLockExclusive(fd) {
  if (!Number.isInteger(fd) || fd < 0) throw new TypeError('flock requires an open file descriptor');
  const result = JSON.parse(await dispatchAgentTool('hdcctl_flock', { fd }, 10000));
  if (!Number.isInteger(result.errno) || result.errno < 0) throw new Error('Invalid native flock result');
  if (result.errno === 0) return;
  const code = getSystemErrorName(-result.errno);
  throw Object.assign(new Error(`${code}: flock failed`), { code, errno: result.errno, syscall: 'flock' });
}

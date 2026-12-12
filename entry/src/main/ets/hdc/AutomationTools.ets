import { Device, UiNode, ForegroundApp } from './Device';
import { JsonVal, JT_OBJ } from './Json';

class ObservedNode {
  text: string = '';
  id: string = '';
  type: string = '';
  bounds: number[] = [];
  clickable: boolean = false;
}
class Observation {
  bundle: string = '';
  ability: string = '';
  observed_at: number = 0;
  nodes: ObservedNode[] = [];
  total_nodes: number = 0;
  truncated: boolean = false;
}
class ActionObservation {
  action_result: string = '';
  elapsed_ms: number = 0;
  observation: Observation = new Observation();
}
export type AutomationRefresh = () => Promise<void>;
export type AutomationDispatch = (name: string, args: JsonVal) => Promise<string>;

function numeric(args: JsonVal, name: string, fallback: number): number {
  const value: JsonVal | null = args.get(name); return value === null ? fallback : value.num;
}
function summarize(app: ForegroundApp, nodes: UiNode[], max: number, text: string = ''): Observation {
  const result: Observation = new Observation();
  result.bundle = app.bundle; result.ability = app.ability; result.observed_at = Date.now();
  const useful: UiNode[] = nodes.filter((node: UiNode): boolean =>
    (node.text.length > 0 || node.id.length > 0 || node.clickable) && (!text || node.text.includes(text)));
  result.total_nodes = useful.length; result.truncated = useful.length > max;
  result.nodes = useful.slice(0, max).map((node: UiNode): ObservedNode => {
    const item: ObservedNode = new ObservedNode();
    item.text = node.text.substring(0, 512); item.id = node.id.substring(0, 256); item.type = node.type;
    item.bounds = [node.x1, node.y1, node.x2, node.y2]; item.clickable = node.clickable;
    if (item.text.length < node.text.length || item.id.length < node.id.length) { result.truncated = true; }
    return item;
  });
  return result;
}

/** One bounded observation instead of separate foreground/tree model turns. */
export async function observeDevice(device: Device, args: JsonVal, refresh: AutomationRefresh): Promise<string> {
  await refresh();
  const before: ForegroundApp = await device.foreground();
  const expected: string = args.getStr('expected_bundle');
  if (expected && before.bundle !== expected) { throw new Error('APP_CHANGED: 当前应用与预期不一致'); }
  const include: JsonVal | null = args.get('include_tree');
  const nodes: UiNode[] = include !== null && !include.bool ? [] : await device.uiTree();
  await refresh();
  const after: ForegroundApp = await device.foreground();
  if (before.bundle !== after.bundle || before.ability !== after.ability) { throw new Error('APP_CHANGED: 观察期间界面已切换，请重新观察'); }
  return JSON.stringify(summarize(after, nodes, Math.max(1, Math.min(200, numeric(args, 'max_nodes', 80))), args.getStr('match_text')));
}

/** A single authorized action followed by a bounded, stable UI-tree condition.
 * The caller supplies dispatch so this cannot bypass scopes or run ownership. */
export async function actAndWait(device: Device, args: JsonVal, dispatch: AutomationDispatch,
  refresh: AutomationRefresh): Promise<string> {
  const action: string = args.getStr('action');
  const expected: string = args.getStr('expected_bundle');
  const target: string = args.getStr('text');
  const parameters: JsonVal | null = args.get('arguments');
  if (!['tap', 'tap_text', 'input_text', 'press_key', 'launch_app'].includes(action) || !expected || !target ||
    parameters === null || parameters.type !== JT_OBJ) { throw new Error('INVALID_ARGUMENT: 动作、参数、应用包名和等待文本均需明确'); }
  const timeout: number = numeric(args, 'timeout_ms', 10000);
  const interval: number = numeric(args, 'interval_ms', 250);
  if (timeout < 100 || timeout > 30000 || interval < 100 || interval > 1000) { throw new Error('INVALID_ARGUMENT: 等待时间超出范围'); }
  await refresh();
  const before: ForegroundApp = await device.foreground();
  if (action === 'launch_app') {
    if (parameters.getStr('bundle') !== expected) { throw new Error('INVALID_ARGUMENT: 启动应用与预期包名不一致'); }
  } else if (before.bundle !== expected) { throw new Error('APP_CHANGED: 动作前应用已切换，尚未执行动作'); }
  const started: number = Date.now();
  const result: ActionObservation = new ActionObservation();
  result.action_result = await dispatch(action, parameters);
  let seen: boolean = action !== 'launch_app';
  let stable: number = 0;
  while (Date.now() - started < timeout) {
    await refresh();
    const app: ForegroundApp = await device.foreground();
    if (app.bundle === expected) {
      seen = true;
      const nodes: UiNode[] = await device.uiTree();
      await refresh();
      const after: ForegroundApp = await device.foreground();
      if (after.bundle !== expected) { throw new Error('APP_CHANGED: 动作后应用已切换，停止后续操作'); }
      const exact: boolean = args.getStr('match_mode') === 'exact';
      const matched: boolean = nodes.some((node: UiNode): boolean => exact ? node.text === target : node.text.includes(target));
      stable = matched ? stable + 1 : 0;
      if (stable >= 2) {
        result.elapsed_ms = Date.now() - started; result.observation = summarize(after, nodes, 80);
        return JSON.stringify(result);
      }
    } else {
      if (seen) { throw new Error('APP_CHANGED: 动作后应用已切换，停止后续操作'); }
      stable = 0;
    }
    const deadline: number = Math.min(started + timeout, Date.now() + interval);
    while (Date.now() < deadline) {
      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, Math.min(50, deadline - Date.now())); });
      await refresh();
    }
  }
  throw new Error('WAIT_TIMEOUT: 动作已派发，但等待条件未稳定满足；请先重新观察，不要自动重复动作');
}

"""Test the installed execution capsule's visible return/stop controls.

    python tools/test-capsule-ui.py --device 127.0.0.1:5555

Use an unlocked, disposable test emulator with no running AI/script/MCP task.
The execution capsule must already be enabled, with background protection on.
Existing active tasks or a disabled capsule are skipped rather than changed.
No AI configuration, clipboard, scripts, or real AI request is touched.

Starts a temporary MCP owner, presses Home from HOST hdc, verifies the capsule's
three control IDs, and taps its return button. On a second Home, taps stop and
checks MCP /status is unreachable BEFORE bringing the app foreground. Then
verifies stopped MCP UI and idle background state. Finally stops the temporary
MCP service and removes only this test's forwarding port.

Reports and credential-free screenshots go to shots/capsule-ui/<timestamp>/.
Pairing codes and raw UI trees are never printed or saved. This tests the
observed device's PiP lifecycle, not hidden-screen automation or long keepalive.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import re
import shutil
import time
import urllib.error
from datetime import datetime, timezone
from pathlib import Path


_spec = importlib.util.spec_from_file_location(
    '_hdcctl_background_helpers', Path(__file__).with_name('test-ai-background.py'))
assert _spec is not None and _spec.loader is not None
background = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(background)
BackgroundDevice = background.BackgroundDevice

CAPSULE_IDS = ('hdcctlCapsuleTask', 'hdcctlCapsuleReturn', 'hdcctlCapsuleStop')
IDLE_TEXT = '待机 · 无执行任务'


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec='milliseconds')


def visible_nodes(device) -> list[dict]:
    return [node for node in device.nodes() if node.get('visible') == 'true']


def wait_nodes(device, predicate, message: str, timeout: float) -> list[dict]:
    deadline = time.monotonic() + timeout
    while True:
        nodes = visible_nodes(device)
        if predicate(nodes):
            return nodes
        if time.monotonic() >= deadline:
            raise AssertionError(message)
        time.sleep(.25)


def has_text(nodes: list[dict], text: str) -> bool:
    return any(node.get('text') == text for node in nodes)


def mcp_page_top(device):
    device.dismiss_keyboard()
    device.tap('MCP')
    for attempt in range(8):
        nodes = visible_nodes(device)
        if has_text(nodes, '启动服务') or has_text(nodes, '停止服务'):
            return
        if attempt < 7:
            device.scroll_config(down=False)
    raise AssertionError('MCP service button is not reachable at page top')


def config_status(device, timeout: float) -> tuple[str, str]:
    device.config()
    deadline = time.monotonic() + timeout
    # The AI configuration Scroll retains its offset when switching tabs.
    # Search down first, then back up instead of assuming its initial position.
    for attempt in range(14):
        nodes = visible_nodes(device)
        by_id = {node.get('id'): node for node in nodes}
        if 'background-status' in by_id and 'capsule-status' in by_id:
            return (by_id['background-status'].get('text', ''),
                    by_id['capsule-status'].get('text', ''))
        if attempt < 13:
            device.scroll_config(down=attempt < 6)
        if time.monotonic() >= deadline and attempt >= 7:
            break
    raise AssertionError('background/capsule status controls are not visible in AI configuration')


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', required=True)
    parser.add_argument('--hdc', default=shutil.which('hdc'))
    parser.add_argument('--mcp-port', type=int, default=18904,
                        help='unused local port forwarded to the app MCP port 8899')
    parser.add_argument('--timeout', type=float, default=15,
                        help='maximum polling time per UI/status transition')
    parser.add_argument('--out', type=Path)
    args = parser.parse_args()
    if not args.hdc:
        parser.error('hdc must be on PATH or supplied via --hdc')
    if not 1024 <= args.mcp_port <= 65535 or args.timeout < 3:
        parser.error('--mcp-port must be 1024..65535 and --timeout must be >=3 seconds')
    out = args.out or (Path(__file__).resolve().parents[1] / 'shots' / 'capsule-ui' /
                       datetime.now().strftime('%Y%m%d-%H%M%S'))
    out.mkdir(parents=True, exist_ok=True)
    device = BackgroundDevice(args.hdc, args.device, out, args.mcp_port)
    passed: list[str] = []
    observations: dict = {'started_at': utc_now(), 'phase': 'preflight'}
    cleanup_errors: list[str] = []
    error = None
    skipped = None
    mcp_touched = False

    def sanitize(value):
        if isinstance(value, str):
            return value.replace(device.token, '[REDACTED]') if device.token else value
        if isinstance(value, list):
            return [sanitize(item) for item in value]
        if isinstance(value, dict):
            return {key: sanitize(item) for key, item in value.items()}
        return value

    def check(label: str):
        passed.append(label)
        print('PASS: ' + label, flush=True)

    def screenshot(name: str):
        # A failed return assertion can leave MCP credentials on-screen. Never
        # save that page; screenshots are evidence of the capsule or stopped UI.
        nodes = visible_nodes(device)
        if any(re.fullmatch(r'\d{6}', node.get('text', '')) for node in nodes):
            observations.setdefault('screenshots_skipped', []).append(name + ': pairing code visible')
            return
        if any(node.get('id') == 'ai-config-key' and node.get('text', '') not in
               ('', 'DeepSeek API Key（sk-…）') for node in nodes):
            observations.setdefault('screenshots_skipped', []).append(name + ': AI key field visible')
            return
        device.screenshot(name)

    def capsule_evidence(nodes: list[dict]) -> list[dict]:
        return [{key: node.get(key, '') for key in ('id', 'text', 'bounds', 'visible')}
                for node in nodes if node.get('id') in CAPSULE_IDS]

    try:
        device.foreground()
        mcp_page_top(device)
        if device.visible('停止服务'):
            skipped = 'existing MCP service detected; no active service was changed'
        else:
            initial_bg, initial_capsule = config_status(device, args.timeout)
            observations['initial_status'] = {'background': initial_bg, 'capsule': initial_capsule}
            if initial_bg != IDLE_TEXT or initial_capsule != '未执行任务':
                skipped = 'requires idle background protection and an enabled, idle capsule; settings were not changed'
        if skipped:
            print('SKIP: ' + skipped, flush=True)
            return 0

        # Do not replace a forwarding rule belonging to another test/process.
        forwards = device.run('fport', 'ls')
        if re.search(r'(?<!\d)tcp:' + str(args.mcp_port) + r'(?!\d)', forwards):
            raise AssertionError('requested local forwarding port is in use; choose --mcp-port')
        mcp_touched = True
        mcp_page_top(device)
        device.start_mcp()
        deadline = time.monotonic() + args.timeout
        while True:
            try:
                initial = device.status()
                break
            except (urllib.error.URLError, TimeoutError, ConnectionError):
                if time.monotonic() >= deadline:
                    raise AssertionError('temporary MCP service did not become reachable')
                time.sleep(.25)
        owners = initial.get('backgroundDetails', {}).get('owners', [])
        assert len(owners) == 1 and str(owners[0]).startswith('mcp'), 'expected only the temporary MCP owner'
        observations['mcp_started'] = {'utc': utc_now(), 'backgroundDetails': initial.get('backgroundDetails', {})}
        check('temporary MCP service started with only its own background owner')

        observations['phase'] = 'first_home'
        device.run('shell', 'uitest uiInput keyEvent Home')
        nodes = wait_nodes(device,
                           lambda ns: all(any(n.get('id') == key for n in ns) for key in CAPSULE_IDS),
                           'capsule task/return/stop controls did not all appear after Home', args.timeout)
        assert not has_text(nodes, '连接电脑 AI'), 'MCP main page remained foreground after Home'
        observations['first_capsule'] = {'utc': utc_now(), 'controls': capsule_evidence(nodes)}
        screenshot('01-capsule-after-home')
        check('host Home displayed visible capsule task, return, and stop controls')

        # The return control itself must restore the app: no aa start fallback.
        observations['phase'] = 'return_control'
        device.tap('hdcctlCapsuleReturn', 'id')
        wait_nodes(device, lambda ns: has_text(ns, '连接电脑 AI') and has_text(ns, '停止服务'),
                   'capsule return button did not restore the running MCP page', args.timeout)
        device.status()
        observations['returned_at'] = utc_now()
        check('capsule return button restored the MCP page and service remained reachable')

        observations['phase'] = 'second_home'
        device.run('shell', 'uitest uiInput keyEvent Home')
        nodes = wait_nodes(device,
                           lambda ns: all(any(n.get('id') == key for n in ns) for key in CAPSULE_IDS),
                           'capsule did not reappear after returning and pressing Home again', args.timeout)
        assert not has_text(nodes, '连接电脑 AI'), 'MCP main page remained foreground on second Home'
        device.status()  # Establish working transport immediately before stop.
        observations['second_capsule'] = {'utc': utc_now(), 'controls': capsule_evidence(nodes)}
        screenshot('02-capsule-before-stop')
        check('second Home reused the capsule while MCP stayed reachable')

        observations['phase'] = 'background_stop_control'
        device.tap('hdcctlCapsuleStop', 'id')
        nodes = wait_nodes(device, lambda ns: not any(n.get('id') in CAPSULE_IDS for n in ns),
                           'capsule remained visible after its stop control', args.timeout)
        assert not has_text(nodes, '连接电脑 AI'), 'stop unexpectedly restored the MCP main page'
        assert 'tcp:' + str(args.mcp_port) in device.run('fport', 'ls'), 'test forward disappeared before stop verification'
        deadline = time.monotonic() + args.timeout
        consecutive_unreachable = 0
        while consecutive_unreachable < 3:
            try:
                device.assert_mcp_stopped()
                consecutive_unreachable += 1
            except AssertionError:
                consecutive_unreachable = 0
                if time.monotonic() >= deadline:
                    raise AssertionError('MCP /status remained reachable after capsule stop')
            if time.monotonic() >= deadline and consecutive_unreachable < 3:
                raise AssertionError('MCP stop did not reach three consecutive unreachable observations')
            time.sleep(.25)
        # A responsive host UI dump rules out a lost device connection. It does
        # not foreground HdcCtl; only after this assertion may the test resume it.
        nodes = visible_nodes(device)
        assert not has_text(nodes, '连接电脑 AI'), 'app was foregrounded before background stop verification'
        observations['stop_verified_while_backgrounded_at'] = utc_now()
        screenshot('03-background-after-stop')
        check('stop removed capsule and made MCP /status unreachable while app stayed backgrounded')

        observations['phase'] = 'idle_verification'
        device.foreground()
        mcp_page_top(device)
        wait_nodes(device, lambda ns: has_text(ns, '启动服务') and not has_text(ns, '停止服务'),
                   'MCP page did not show stopped service after capsule stop', args.timeout)
        device.assert_mcp_stopped()
        screenshot('04-mcp-stopped')
        final_bg, final_capsule = config_status(device, args.timeout)
        deadline = time.monotonic() + args.timeout
        while final_bg != IDLE_TEXT or final_capsule != '未执行任务':
            if time.monotonic() >= deadline:
                raise AssertionError('background/capsule did not return to idle after MCP stop')
            time.sleep(.25)
            final_bg, final_capsule = config_status(device, args.timeout)
        observations['final_status'] = {'background': final_bg, 'capsule': final_capsule}
        screenshot('05-background-idle')
        check('foreground UI confirmed stopped MCP, no background execution task, and inactive capsule')
    except Exception as exc:
        error = sanitize(type(exc).__name__ + ': ' + (str(exc) or 'no exception detail'))
        if mcp_touched:
            try:
                screenshot('failure-before-cleanup')
            except Exception:
                pass
    finally:
        if mcp_touched:
            try:
                device.foreground()
                mcp_page_top(device)
                device.stop_mcp()
                device.assert_mcp_stopped()
            except Exception as exc:
                cleanup_errors.append('temporary MCP cleanup: ' + str(exc))
        if device.forwarded:
            try:
                device.run('fport', 'rm', 'tcp:' + str(args.mcp_port), 'tcp:8899')
            except Exception as exc:
                cleanup_errors.append('forward cleanup: ' + str(exc))
        observations['finished_at'] = utc_now()
        report = {'device': args.device, 'mcp_port': args.mcp_port, 'passed': passed,
                  'error': error, 'skipped': skipped, 'cleanup_errors': cleanup_errors,
                  'observations': observations,
                  'coverage_limitations': ['host Home and MCP owner only; no AI or app-side HDC command executed',
                                           'observed emulator/device only; not a physical-device or long-duration guarantee']}
        (out / 'results.json').write_text(json.dumps(sanitize(report), ensure_ascii=False, indent=2), encoding='utf-8')
    if error or cleanup_errors:
        print('FAIL: ' + sanitize(error or '; '.join(cleanup_errors)), flush=True)
        return 1
    print('ALL PASS: ' + str(len(passed)), flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

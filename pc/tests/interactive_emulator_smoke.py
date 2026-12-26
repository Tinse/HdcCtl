"""Opt-in emulator-only interactive end-to-end checks. Never chooses a target."""
import json
import os
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from hdcctl_pc.agent import Agent, CompatibleModel
from hdcctl_pc.bridge import Bridge, TERMINAL
from hdcctl_pc.server import API
from hdcctl_pc.transport import Phone


def main():
    if os.environ.get('HDCCTL_EMULATOR_TEST') != '1':
        raise SystemExit('Set HDCCTL_EMULATOR_TEST=1 for an explicitly selected emulator')
    checks, timings = [], []
    with tempfile.TemporaryDirectory() as directory:
        b = Bridge(Phone(os.environ['HDCCTL_ENDPOINT'], os.environ['HDCCTL_TOKEN'], 20), Path(directory) / 'test.db')
        api = API(b); ui = api.interactive
        session = ui.create('Interactive emulator check')
        # Leave any credential-bearing HdcCtl settings screen before model input.
        b.invoke('press_key', {'key': 'Home'})
        for attempt in range(4):
            try:
                frame = ui.observe()
                break
            except ValueError as error:
                if 'APP_CHANGED_DURING_CAPTURE' not in str(error) or attempt == 3:
                    raise
                time.sleep(.5)
        timings.append(frame['duration_ms'])
        assert frame['image']['data'] and frame['width'] > 0 and frame['tree']['nodes']
        checks.append('real screenshot + foreground + UI tree')
        session = ui.control(session['id'], 'takeover')
        action = dict(session_id=session['id'], epoch=session['epoch'], observation_id=frame['id'],
                      action_id='emulator-home', action='press_key', arguments={'key': 'Home'}, manual=True)
        task = ui.action(**action)
        end = time.monotonic() + 25
        while task['state'] not in TERMINAL and time.monotonic() < end:
            time.sleep(.3); task = b.sync(task['id'])
        assert task['state'] == 'succeeded', task
        assert ui.action(**action)['run_id'] == task['run_id']
        checks.append('manual control + foreground guard + idempotent phone action')
        ui.message(session['id'], '只观察当前手机桌面，不执行点击。用中文说明当前前台应用，返回 finish 和当前画面证据。')
        ui.control(session['id'], 'resume')
        model = CompatibleModel.environment()
        if model:
            agent = Agent(ui, model, max_steps=3)
            agent.start(session['id'])
            agent.workers[session['id']].join(65)
            current = b.store.session(session['id'])
            assert current['state'] == 'completed', current['detail']
            checks.append('real model observation-to-completion (' + model.model + ')')
        ui.stop_all()
        assert b.store.blocked()
        checks.append('persistent stop + session history')
        b.stop.set()
    print(json.dumps({'passed': checks, 'capture_ms': timings}, ensure_ascii=False))


if __name__ == '__main__':
    main()

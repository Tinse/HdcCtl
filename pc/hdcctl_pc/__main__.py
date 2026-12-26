import argparse
import json
import os
import sys
import time
import webbrowser
from pathlib import Path

from .bridge import Bridge
from .server import API, serve
from .transport import Phone, RemoteError


def main():
    parser = argparse.ArgumentParser(description='HdcCtl PC MCP bridge and task CLI')
    parser.add_argument('--endpoint', default=os.getenv('HDCCTL_ENDPOINT'))
    parser.add_argument('--db', default=os.getenv('HDCCTL_PC_DB', str(Path.home() / '.hdcctl' / 'pc.sqlite3')))
    parser.add_argument('--timeout', type=float, default=12)
    sub = parser.add_subparsers(dest='command', required=True)
    serve_parser = sub.add_parser('serve', help='stdio MCP server with background task monitoring')
    serve_parser.add_argument('--dashboard', action='store_true', help='share a loopback console with this MCP process')
    serve_parser.add_argument('--port', type=int, default=18900)
    console = sub.add_parser('console', help='interactive PC console and optional model agent')
    console.add_argument('--port', type=int, default=18900)
    console.add_argument('--open', action='store_true', help='open the local console in the default browser')
    sub.add_parser('doctor', help='query phone capabilities and local bridge status')
    sub.add_parser('monitor', help='poll known phone runs until interrupted')
    call = sub.add_parser('call', help='invoke a pc_ or phone_ tool once')
    call.add_argument('tool')
    group = call.add_mutually_exclusive_group()
    group.add_argument('--json', default='{}')
    group.add_argument('--file', help='UTF-8 JSON arguments, recommended for script source')
    args = parser.parse_args()
    if not args.endpoint or not 0.1 <= args.timeout <= 300:
        parser.error('Set HDCCTL_ENDPOINT or --endpoint, and timeout between 0.1 and 300 seconds')
    try:
        b = Bridge(Phone(args.endpoint, os.getenv('HDCCTL_TOKEN', ''), args.timeout), args.db)
        api = API(b)
        dashboard, hotkey = None, None
        if args.command == 'console' or (args.command == 'serve' and args.dashboard):
            from .dashboard import Dashboard
            from .hotkey import StopHotkey
            dashboard = Dashboard(api, args.port)
            url = dashboard.start()
            hotkey = StopHotkey(api.interactive.stop_all)
            print('Console: ' + url, file=sys.stderr)
            print('Ctrl+Alt+F10 stop: ' + ('registered' if hotkey.start() else 'unavailable; use console Stop'), file=sys.stderr)
        if args.command == 'serve':
            try:
                serve(api)
            finally:
                if dashboard:
                    api.interactive.stop_all()
                    dashboard.close()
                    hotkey.close()
        elif args.command == 'console':
            b.start_monitor()
            if args.open:
                webbrowser.open(url)
            try:
                while True:
                    time.sleep(.5)
            except KeyboardInterrupt:
                pass
            finally:
                api.interactive.stop_all()
                b.stop.set()
                hotkey.close()
                dashboard.close()
        elif args.command == 'monitor':
            try:
                b.monitor()
            except KeyboardInterrupt:
                b.stop.set()
        else:
            if args.command == 'doctor':
                output = api.refresh()
                output['local'] = json.loads(api.call('pc_status', {})['content'][0]['text'])
                code = 0 if output['online'] else 1
            else:
                arguments = json.loads(Path(args.file).read_text(encoding='utf-8-sig') if args.file else args.json)
                output = api.call(args.tool, arguments)
                if args.tool == 'pc_cancel':
                    output = api.call('pc_sync', {'task_id': arguments['task_id']})
                code = 1 if output.get('isError') else 0
            print(json.dumps(output, ensure_ascii=False, indent=2))
            return code
    except (ValueError, OSError, RemoteError) as exc:
        print(str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

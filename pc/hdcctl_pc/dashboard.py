"""Loopback-only control console. Capability token is carried in headers, never logs."""
import hmac
import base64
import json
import secrets
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from .agent import Agent, CompatibleModel
from .transport import RemoteError


class Dashboard:
    def __init__(self, api, port=18900, model=None):
        self.api, self.token = api, secrets.token_urlsafe(32)
        self.image_slots = threading.BoundedSemaphore(2)
        self.agent = Agent(api.interactive, CompatibleModel.environment() if model is None else model)
        owner = self
        root = Path(__file__).parent / 'web'

        class Handler(BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'

            def setup(self):
                super().setup()
                self.connection.settimeout(15)

            def log_message(self, *_):
                pass

            def respond(self, code, value, kind='application/json'):
                raw = json.dumps(value, ensure_ascii=False).encode() if kind == 'application/json' else value
                self.send_response(code)
                self.send_header('Content-Type', kind if kind.startswith('image/') else kind + '; charset=utf-8')
                self.send_header('Content-Length', str(len(raw)))
                self.send_header('Cache-Control', 'no-store')
                self.send_header('X-Content-Type-Options', 'nosniff')
                self.send_header('Referrer-Policy', 'no-referrer')
                self.send_header('Content-Security-Policy', "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self'; frame-ancestors 'none'")
                self.end_headers()
                try:
                    self.wfile.write(raw)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def authorized(self):
                expected = '127.0.0.1:' + str(owner.server.server_port)
                if self.headers.get('Host') != expected:
                    return False
                origins = self.headers.get_all('Origin', [])
                tokens = self.headers.get_all('X-HdcCtl-Token', [])
                return (len(self.headers.get_all('Host', [])) == 1 and origins in ([], ['http://' + expected])
                        and len(tokens) == 1 and tokens[0].isascii() and hmac.compare_digest(tokens[0], owner.token))

            def do_GET(self):
                if self.headers.get('Host') != '127.0.0.1:' + str(owner.server.server_port):
                    return self.respond(403, {'error': 'Invalid host'})
                paths = {'/': ('index.html', 'text/html'), '/app.js': ('app.js', 'text/javascript'), '/style.css': ('style.css', 'text/css')}
                if self.path in paths:
                    filename, kind = paths[self.path]
                    return self.respond(200, (root / filename).read_bytes(), kind)
                if not self.authorized():
                    return self.respond(403, {'error': 'Console token required'})
                if self.path.startswith('/api/frame/'):
                    if not owner.image_slots.acquire(blocking=False):
                        return self.respond(429, {'error': 'Image transfer busy; refresh preview'})
                    try:
                        picture = owner.api.interactive.frame_image(self.path[len('/api/frame/'):])
                        if picture['mimeType'] not in ('image/jpeg', 'image/png', 'image/webp'):
                            raise ValueError('Unsupported image')
                        return self.respond(200, base64.b64decode(picture['data'], validate=True), picture['mimeType'])
                    except ValueError:
                        return self.respond(404, {'error': 'Frame unavailable; refresh preview'})
                    finally:
                        owner.image_slots.release()
                if self.path == '/api/status':
                    ui = owner.api.interactive
                    return self.respond(200, {'sessions': ui.b.store.sessions(), 'tasks': ui.b.store.task_summaries(30),
                        'blocked': ui.b.store.blocked(), 'capture_status': ui.status, 'capture_error': ui.error,
                        'annotations': ui.annotations, 'model': owner.agent.model.model if owner.agent.model else None})
                return self.respond(404, {'error': 'Not found'})

            def do_POST(self):
                if not self.authorized():
                    self.close_connection = True
                    return self.respond(403, {'error': 'Console token required'})
                lengths = self.headers.get_all('Content-Length', [])
                if ('Transfer-Encoding' in self.headers or len(lengths) != 1 or len(lengths[0]) > 10
                        or not lengths[0].isascii() or not lengths[0].isdecimal()):
                    self.close_connection = True
                    return self.respond(400, {'error': 'Expected a single Content-Length'})
                size = int(lengths[0])
                if not 1 <= size <= 1024 * 1024:
                    self.close_connection = True
                    return self.respond(413, {'error': 'Invalid body size'})
                try:
                    raw = self.rfile.read(size)
                    if len(raw) != size:
                        self.close_connection = True
                        return self.respond(400, {'error': 'Incomplete request'})
                    args = json.loads(raw)
                    if not isinstance(args, dict):
                        raise ValueError('Expected JSON object')
                    if self.path == '/api/tool':
                        output = owner.api.call(args['name'], args.get('arguments', {}))
                    elif self.path == '/api/observe':
                        output = owner.api.interactive.preview(since_hash=args.get('since_hash', ''))
                        output.pop('tree', None)
                        output.pop('ocr', None)
                        if output.pop('image', None) is not None:
                            output['image_url'] = '/api/frame/' + output['id']
                    elif self.path == '/api/manual':
                        output = owner.api.interactive.action(**args, manual=True)
                    elif self.path == '/api/agent':
                        sid = args['session_id']
                        if owner.agent.model is None:
                            raise ValueError('未配置内置模型，可使用外部 MCP Agent，或设置 HDCCTL_MODEL_URL、HDCCTL_MODEL_KEY、HDCCTL_MODEL')
                        owner.api.interactive.control(sid, 'resume')
                        owner.agent.start(sid)
                        output = owner.api.bridge.store.session(sid)
                    elif self.path == '/api/export':
                        output = owner.api.bridge.store.export_session(args['session_id'])
                    else:
                        return self.respond(404, {'error': 'Not found'})
                    return self.respond(200, output)
                except (ValueError, KeyError, TypeError, RemoteError) as error:
                    return self.respond(400, {'error': owner.api.bridge.redact(str(error))})
                except Exception:
                    return self.respond(500, {'error': 'Console operation failed; inspect task state before retrying'})

        self.server = ThreadingHTTPServer(('127.0.0.1', port), Handler)
        self.server.daemon_threads = True
        self.url = 'http://127.0.0.1:' + str(self.server.server_port) + '/#' + self.token

    def start(self):
        worker = threading.Thread(target=self.server.serve_forever, daemon=True, name='pc-console')
        worker.start()
        return self.url

    def close(self):
        self.server.shutdown()
        self.server.server_close()

"""Bounded Streamable HTTP requests. Mutating requests are never retried here."""
import json
import http.client
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

VERSION = '2025-06-18'
MAX_BYTES = 16 * 1024 * 1024


class RemoteError(Exception):
    pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def data(result):
    if result.get('isError'):
        text = ' '.join(c.get('text', '') for c in result.get('content', []))
        raise RemoteError(text[:2000])
    structured = result.get('structuredContent', {})
    if structured.get('data') is not None:
        return structured['data']
    texts = [c['text'] for c in result.get('content', []) if c.get('type') == 'text']
    text = '\n'.join(texts)
    try:
        return json.loads(text)
    except ValueError:
        return text


class Phone:
    def __init__(self, endpoint, token, timeout=12):
        parsed = urllib.parse.urlsplit(endpoint)
        if parsed.scheme not in ('http', 'https') or not parsed.hostname or parsed.username or parsed.password or parsed.query or parsed.fragment:
            raise ValueError('Endpoint must be an http(s) URL without credentials, query or fragment')
        if not token or '\n' in token or '\r' in token:
            raise ValueError('HDCCTL_TOKEN is required')
        self.endpoint, self.token, self.timeout = endpoint, token, timeout
        self.session = None
        self.ready = False
        self.lock = threading.Lock()
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

    def request(self, method, params=None, notification=False):
        deadline = time.monotonic() + self.timeout
        request_id = str(uuid.uuid4())
        payload = {'jsonrpc': '2.0', 'method': method, 'params': params or {}}
        if not notification:
            payload['id'] = request_id
        encoded = json.dumps(payload, ensure_ascii=False).encode('utf-8')
        headers = {'Authorization': 'Bearer ' + self.token, 'Content-Type': 'application/json',
                   'Accept': 'application/json, text/event-stream', 'MCP-Protocol-Version': VERSION}
        if self.session:
            headers['Mcp-Session-Id'] = self.session
        request = urllib.request.Request(self.endpoint, encoded, headers)
        try:
            with self.opener.open(request, timeout=self.timeout) as response:
                if method == 'initialize':
                    self.session = response.headers.get('Mcp-Session-Id')
                if notification and response.status in (200, 202, 204):
                    return {}
                if 'text/event-stream' in response.headers.get('Content-Type', ''):
                    result = self._sse(response, request_id, deadline)
                else:
                    raw = b''.join(self._chunks(response, deadline))
                    result = json.loads(raw)
                if not isinstance(result, dict) or result.get('id') != request_id:
                    raise RemoteError('PHONE_RESPONSE_ID_MISMATCH')
                if 'error' in result:
                    raise RemoteError('PHONE_RPC_ERROR: ' + str(result['error'].get('message', ''))[:2000])
                if 'result' not in result:
                    raise RemoteError('PHONE_INVALID_RESPONSE')
                return result['result']
        except urllib.error.HTTPError as error:
            if error.code == 404:
                self.ready, self.session = False, None
            raise RemoteError('PHONE_HTTP_' + str(error.code)) from None
        except (OSError, ValueError, urllib.error.URLError, http.client.HTTPException) as error:
            # Do not expose URLs, headers, token or server response bodies.
            raise RemoteError('PHONE_UNAVAILABLE: ' + type(error).__name__) from None

    def _chunks(self, response, deadline):
        size = 0
        while True:
            if time.monotonic() >= deadline:
                raise RemoteError('PHONE_RESPONSE_DEADLINE')
            # read1 returns available data. read(n)/readline can wait forever
            # when a peer drips bytes faster than the socket's idle timeout.
            chunk = response.read1(64 * 1024)
            if time.monotonic() >= deadline:
                raise RemoteError('PHONE_RESPONSE_DEADLINE')
            if not chunk:
                return
            size += len(chunk)
            if size > MAX_BYTES:
                raise RemoteError('PHONE_RESPONSE_TOO_LARGE')
            yield chunk

    def _sse(self, response, request_id, deadline=None):
        event, pending = [], []
        for chunk in self._chunks(response, deadline if deadline is not None else time.monotonic() + self.timeout):
            lines = chunk.split(b'\n')
            for index, line in enumerate(lines):
                pending.append(line)
                if index == len(lines) - 1:
                    break
                message = self._sse_line(b''.join(pending) + b'\n', event, request_id)
                pending = []
                if message is not None:
                    return message
        raise RemoteError('PHONE_INCOMPLETE_SSE')

    @staticmethod
    def _sse_line(line, event, request_id):
        if line.strip() == b'':
            if event:
                message = json.loads(b'\n'.join(event))
                if message.get('id') == request_id:
                    return message
                event.clear()
        elif line.startswith(b'data:'):
            event.append(line[5:].lstrip().rstrip(b'\r\n'))

    def initialize(self):
        with self.lock:
            if self.ready:
                return
            result = self.request('initialize', {'protocolVersion': VERSION, 'capabilities': {},
                'clientInfo': {'name': 'hdcctl-pc', 'version': '0.1.0'}})
            if result.get('protocolVersion') != VERSION:
                raise RemoteError('PHONE_PROTOCOL_UNSUPPORTED')
            self.request('notifications/initialized', notification=True)
            self.ready = True

    def tools(self):
        self.initialize()
        result, cursor, seen = [], None, set()
        for _ in range(100):
            page = self.request('tools/list', {'cursor': cursor} if cursor else {})
            result.extend(page['tools'])
            cursor = page.get('nextCursor')
            if not cursor:
                return result
            if cursor in seen:
                break
            seen.add(cursor)
        raise RemoteError('PHONE_TOOL_PAGINATION_INVALID')

    def call(self, name, arguments):
        self.initialize()
        return self.request('tools/call', {'name': name, 'arguments': arguments})

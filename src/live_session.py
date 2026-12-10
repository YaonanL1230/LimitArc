"""Account RPC over the shared Codex daemon's local WebSocket control socket."""
import base64
import hashlib
import json
import os
from pathlib import Path
import select
import socket
import struct
import threading
import time

import codex_routing
from app_version import VERSION
from runtime import file_stamp

_IDENTITY_LOCK = threading.Lock()
_REUSE_CLIENTS = False
_CLIENT_POOL = {}
_ROUTING_CACHE = {}
_IDENTITY_CACHE = {}
_IDENTITY_TTL_SECONDS = 1.5


def socket_path(home=None):
    return (home or Path.home() / '.codex') / 'app-server-control/app-server-control.sock'


class Client:
    def __init__(self, home=None, timeout=5):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.timeout = timeout
        self.counter = 0
        self.on_request = None
        self._buf = bytearray()
        try:
            self.socket.settimeout(timeout)
            self.socket.connect(str(socket_path(home)))
            key = base64.b64encode(os.urandom(16)).decode()
            self.socket.sendall((
                'GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n'
                'Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n'
                f'Sec-WebSocket-Key: {key}\r\n\r\n').encode())
            header = bytearray()
            deadline = time.monotonic() + timeout
            while True:
                sep = header.find(b'\r\n\r\n')
                if sep != -1:
                    if sep + 4 < len(header):
                        self._buf.extend(header[sep + 4:])
                    header = bytes(header[:sep + 4])
                    break
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError('Codex 响应超时。')
                self.socket.settimeout(remaining)
                try:
                    chunk = self.socket.recv(4096)
                except socket.timeout:
                    raise TimeoutError('Codex 响应超时。') from None
                if not chunk:
                    raise ConnectionError('Codex 连接已断开。')
                header.extend(chunk)
                if len(header) > 16384 and b'\r\n\r\n' not in header:
                    raise ValueError('Codex 连接响应无效。')
            lines = header.decode('ascii').split('\r\n')
            fields = dict(line.split(':', 1) for line in lines[1:] if ':' in line)
            fields = {key.lower(): value.strip() for key, value in fields.items()}
            expected = base64.b64encode(hashlib.sha1(
                (key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
            if lines[0] != 'HTTP/1.1 101 Switching Protocols' or fields.get('sec-websocket-accept') != expected:
                raise ValueError('Codex 连接握手失败。')
            self.call('initialize', {'clientInfo': {'name': 'limitarc', 'version': VERSION},
                                     'capabilities': {'experimentalApi': True}})
            self.send({'method': 'initialized'})
        except Exception:
            self.close()
            raise

    def close(self):
        self.socket.close()

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()

    def _read(self, count, deadline):
        buf = getattr(self, '_buf', None)
        if buf:
            if len(buf) >= count:
                out = bytes(buf[:count])
                del buf[:count]
                return out
            data = bytearray(buf)
            buf.clear()
        else:
            data = bytearray()
        while len(data) < count:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError('Codex 响应超时。')
            self.socket.settimeout(remaining)
            try:
                chunk = self.socket.recv(count - len(data))
            except socket.timeout:
                raise TimeoutError('Codex 响应超时。') from None
            if not chunk:
                raise ConnectionError('Codex 连接已断开。')
            data.extend(chunk)
        return bytes(data)

    def _send_frame(self, data, opcode=1):
        mask = os.urandom(4)
        size = len(data)
        if size < 126:
            header = bytes([128 | opcode, 128 | size])
        elif size <= 65535:
            header = bytes([128 | opcode, 254]) + struct.pack('!H', size)
        else:
            header = bytes([128 | opcode, 255]) + struct.pack('!Q', size)
        self.socket.settimeout(self.timeout)
        if size:
            repeated = (mask * ((size + 3) // 4))[:size]
            masked = (int.from_bytes(data, 'big') ^ int.from_bytes(repeated, 'big')).to_bytes(size, 'big')
        else:
            masked = b''
        self.socket.sendall(header + mask + masked)

    def send(self, value):
        self._send_frame(json.dumps(value).encode())

    def receive(self):
        deadline = time.monotonic() + self.timeout
        message = bytearray()
        while True:
            first, second = self._read(2, deadline)
            opcode = first & 15
            size = second & 127
            if size == 126:
                size = struct.unpack('!H', self._read(2, deadline))[0]
            elif size == 127:
                size = struct.unpack('!Q', self._read(8, deadline))[0]
            if size + len(message) > 4 * 1024 * 1024 or second & 128 or first & 112:
                raise ValueError('Codex 响应格式无效。')
            data = self._read(size, deadline)
            if opcode == 8:
                raise ConnectionError('Codex 连接已关闭。')
            if opcode == 9:
                self._send_frame(data, 10)
                continue
            if opcode == 10:
                continue
            if opcode not in (0, 1):
                raise ValueError('Codex 响应格式无效。')
            message.extend(data)
            if first & 128:
                value = json.loads(message)
                if not isinstance(value, dict):
                    raise ValueError('Codex 响应格式无效。')
                return value

    def dispatch(self, message):
        if 'method' in message and 'id' in message:
            if self.on_request:
                self.on_request(message)
            else:
                self.send({'id': message['id'], 'error': {'code': -32601, 'message': 'Unsupported request'}})

    def call(self, method, params):
        self.counter += 1
        request_id = self.counter
        self.send({'id': request_id, 'method': method, 'params': params})
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            response = self.receive()
            if response.get('id') == request_id and 'method' not in response:
                if 'error' in response:
                    # Never expose raw errors from authentication endpoints.
                    raise ValueError('Codex 未接受账户操作，请检查登录状态后重试。')
                return response['result']
            self.dispatch(response)
        raise TimeoutError('Codex 响应超时。')

    def identity(self):
        result = self.call('account/read', {'refreshToken': False})
        account = result.get('account') or {}
        routing = result.get('workspaceRouting') or {}
        return {'email': account.get('email'), 'accountId': routing.get('chatgptAccountId'),
                'plan': account.get('planType', ''), 'authType': account.get('type')}

    def has_active_thread(self):
        cursor = None
        while True:
            page = self.call('thread/loaded/list', {'cursor': cursor, 'limit': 20})
            for thread_id in page['data']:
                try:
                    thread = self.call('thread/read', {'threadId': thread_id, 'includeTurns': False})['thread']
                except ValueError:
                    continue  # A loaded thread can close while we inspect it.
                if thread['status']['type'] == 'active':
                    return True
            cursor = page.get('nextCursor')
            if not cursor:
                return False


_ORIG_CLIENT = Client
_ORIG_ROUTING_READ = codex_routing.read


def enable_identity_cache(enabled=True):
    global _REUSE_CLIENTS
    with _IDENTITY_LOCK:
        _REUSE_CLIENTS = bool(enabled)
        if not enabled:
            for client, _ in _CLIENT_POOL.values():
                try:
                    client.close()
                except OSError:
                    pass
            _CLIENT_POOL.clear()
            _ROUTING_CACHE.clear()
            _IDENTITY_CACHE.clear()


def close_cached_clients():
    enable_identity_cache(False)


def _read_identity_on_client(client, home, home_str, sock_stamp, config_stamp, use_routing_cache):
    if config_stamp is not None:
        routing = None
        if use_routing_cache:
            cached_r = _ROUTING_CACHE.get(home_str)
            if cached_r is not None and cached_r[0] == (sock_stamp, config_stamp):
                routing = cached_r[1]
        if routing is None:
            routing = codex_routing.read(client.call)
            if use_routing_cache:
                _ROUTING_CACHE[home_str] = ((sock_stamp, config_stamp), routing)
        if not routing['official']:
            return {'officialProvider': False, 'provider': routing['provider'],
                    'connectionName': codex_routing.connection_name(routing)}
    return client.identity()


def identity(home=None):
    home = home or Path.home() / '.codex'
    sock = socket_path(home)
    sock_stamp = file_stamp(sock)
    if sock_stamp is None:
        return None
    can_cache = (
        _REUSE_CLIENTS and Client is _ORIG_CLIENT and codex_routing.read is _ORIG_ROUTING_READ
    )
    if not can_cache:
        with Client(home, timeout=2) as client:
            if (home / 'config.toml').exists():
                routing = codex_routing.read(client.call)
                if not routing['official']:
                    return {'officialProvider': False, 'provider': routing['provider'],
                            'connectionName': codex_routing.connection_name(routing)}
            return client.identity()

    home_str = str(home)
    config_stamp = file_stamp(home / 'config.toml')
    auth_stamp = file_stamp(home / 'auth.json')
    state_key = (sock_stamp, config_stamp, auth_stamp)
    now_mono = time.monotonic()
    with _IDENTITY_LOCK:
        cached = _IDENTITY_CACHE.get(home_str)
        if cached is not None and cached[0] == state_key and now_mono < cached[1]:
            return dict(cached[2])
        entry = _CLIENT_POOL.get(home_str)
        client = None
        if entry is not None:
            pooled, pooled_stamp = entry
            if pooled_stamp == sock_stamp:
                # Drop stale pooled connection if unexpected data/EOF is already pending.
                try:
                    readable, _, _ = select.select([pooled.socket], [], [], 0)
                except (OSError, ValueError):
                    readable = [pooled.socket]
                if not readable and not getattr(pooled, '_buf', None):
                    client = pooled
                else:
                    try:
                        pooled.close()
                    except OSError:
                        pass
                    _CLIENT_POOL.pop(home_str, None)
            else:
                try:
                    pooled.close()
                except OSError:
                    pass
                _CLIENT_POOL.pop(home_str, None)
        for attempt in range(2):
            if client is None:
                client = Client(home, timeout=2)
                _CLIENT_POOL[home_str] = (client, sock_stamp)
            try:
                result = _read_identity_on_client(client, home, home_str, sock_stamp, config_stamp, True)
                _IDENTITY_CACHE[home_str] = (state_key, time.monotonic() + _IDENTITY_TTL_SECONDS, dict(result))
                return result
            except (OSError, ValueError, KeyError, TimeoutError):
                _CLIENT_POOL.pop(home_str, None)
                try:
                    client.close()
                except OSError:
                    pass
                client = None
                if attempt == 1:
                    raise

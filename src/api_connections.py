"""Store Codex API connections privately and expose only their display metadata."""
from contextlib import suppress
import hashlib
import ipaddress
import json
from pathlib import Path
import re
from urllib.parse import urlsplit, urlunsplit

import wake
from runtime import locked

NAME_PREFIX = 'limitarc-api-'
VALID_NAME = re.compile(re.escape(NAME_PREFIX) + r'[0-9a-f]{24}')
STATE_PATH = '.local/state/api-connections.json'
KEYS_PATH = '.local/state/api-keys'
AUTHORITY = re.compile(r'(?:\[[0-9a-fA-F:.]+\]|[^:\[\]@]+)(?::[0-9]+)?')
DNS_LABEL = re.compile(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?')
URL_ERROR = '请输入有效的 HTTP 或 HTTPS API 基础 URL。URL 不能包含凭据、查询参数或片段。'
STATE_ERROR = '无法读取已保存的 API 连接。'
TRANSPORT_ERROR = 'API 地址必须使用 HTTPS。本机回环地址可以使用 HTTP。'
MAX_KEY_LENGTH = 4096
KEY_ERROR = 'API 密钥必须是 1–4096 个可见 ASCII 字符，且不能包含空白。请从提供方重新复制密钥。'


def _normalize_url(url):
    if not isinstance(url, str):
        raise ValueError(URL_ERROR)
    url = url.strip()
    if (not 1 <= len(url) <= 4096 or any(char in url for char in '?#\\')
            or any(char.isspace() or not char.isprintable() for char in url)):
        raise ValueError(URL_ERROR)
    try:
        parts = urlsplit(url)
        if parts.scheme not in {'http', 'https'} or not AUTHORITY.fullmatch(parts.netloc):
            raise ValueError
        port = parts.port
        if port == 0:
            raise ValueError
        if parts.netloc.startswith('['):
            hostname = f'[{ipaddress.IPv6Address(parts.hostname)}]'
        else:
            hostname = parts.hostname.encode('idna').decode('ascii').lower().removesuffix('.')
            if re.fullmatch(r'[0-9.]+', hostname):
                hostname = str(ipaddress.IPv4Address(hostname))
            elif len(hostname) > 253 or not all(DNS_LABEL.fullmatch(label) for label in hostname.split('.')):
                raise ValueError
    except ValueError:
        raise ValueError(URL_ERROR) from None
    host = hostname if port is None else f'{hostname}:{port}'
    return urlunsplit((parts.scheme, host, parts.path.rstrip('/'), '', '')), host


def _connection(url):
    url, host = _normalize_url(url)
    name = NAME_PREFIX + hashlib.sha256(url.encode()).hexdigest()[:24]
    return {'name': name, 'url': url, 'host': host}


def name_for_url(url):
    return _connection(url)['name']


def _validate_key(key):
    if (not isinstance(key, str) or not 1 <= len(key) <= MAX_KEY_LENGTH
            or not key.isascii() or not key.isprintable() or ' ' in key):
        raise ValueError(KEY_ERROR)


def read_key(path):
    # The auth command trims its stdout. Allow the customary trailing newline
    # on an edited key file, while bounding reads and rejecting invalid headers.
    with Path(path).open('rb') as source:
        raw = source.read(MAX_KEY_LENGTH + 3)
    if len(raw) > MAX_KEY_LENGTH + 2:
        raise ValueError(KEY_ERROR)
    try:
        key = raw.decode('ascii').strip()
    except UnicodeDecodeError:
        raise ValueError(KEY_ERROR) from None
    _validate_key(key)
    return key


def _require_secure_transport(url):
    route = urlsplit(url)
    if route.scheme == 'https' or route.hostname == 'localhost':
        return
    try:
        loopback = ipaddress.ip_address(route.hostname).is_loopback
    except ValueError:
        loopback = False
    if not loopback:
        raise ValueError(TRANSPORT_ERROR)


def _display_name(value):
    if not isinstance(value, str):
        raise ValueError('请输入 API 显示名称。')
    value = value.strip()
    if len(value) > 40 or not all(char.isprintable() for char in value):
        raise ValueError('API 显示名称最多 40 个字符，且不能包含换行或控制字符。')
    return value or None


def _read(path):
    try:
        data = json.loads(path.read_text(encoding='utf-8'))
        if not isinstance(data, dict):
            raise ValueError
        connections = {}
        for name, entry in data.items():
            connection = _connection(entry.get('url') if isinstance(entry, dict) else entry)
            if connection['name'] != name:
                raise ValueError
            if isinstance(entry, dict):
                connection['displayName'] = _display_name(entry.get('displayName', ''))
            connections[name] = connection
        return connections
    except FileNotFoundError:
        return {}
    except (OSError, ValueError):
        raise ValueError(STATE_ERROR) from None


def _public(root, connection):
    result = {field: connection[field] for field in ('name', 'host', 'url', 'displayName') if field in connection}
    try:
        metadata = _key_path(root, connection['name']).stat()
    except OSError:
        return result
    # Invalidates connectivity observations after key replacement without reading the key.
    revision = f'{metadata.st_ino}:{metadata.st_mtime_ns}:{metadata.st_ctime_ns}'
    return {**result, 'healthRevision': hashlib.sha256(revision.encode()).hexdigest()}


def _write(path, connections):
    data = {}
    for name, entry in connections.items():
        label = entry.get('displayName')
        data[name] = {'url': entry['url'], 'displayName': label} if label else entry['url']
    wake.atomic_write(path, (json.dumps(data, ensure_ascii=False, indent=2) + '\n').encode())


def _key_path(root, name):
    return (root / KEYS_PATH / (name + '.key')).absolute()


def add(root, url, key, display_name=''):
    connection = _connection(url)
    _require_secure_transport(connection['url'])
    label = _display_name(display_name)
    _validate_key(key)
    name = connection['name']
    path = root / STATE_PATH
    key_path = _key_path(root, name)
    try:
        with locked(path.with_suffix('.lock')):
            connections = _read(path)
            previous = connections.get(name)
            connection = previous.copy() if previous else connection
            if label:
                connection['displayName'] = label
            key_path.parent.mkdir(exist_ok=True, mode=0o700)
            old_key = key_path.read_bytes() if connection != previous and key_path.exists() else None
            wake.atomic_write(key_path, key.encode())
            if connection != previous:
                connections[name] = connection
                try:
                    _write(path, connections)
                except OSError:
                    if old_key is None:
                        with suppress(OSError):
                            key_path.unlink(missing_ok=True)
                    else:
                        wake.atomic_write(key_path, old_key)
                    raise
    except BlockingIOError:
        raise ValueError('API 连接正在保存，请稍后重试。') from None
    return _public(root, connection)


def rename(root, name, display_name):
    label = _display_name(display_name)
    path = root / STATE_PATH
    try:
        with locked(path.with_suffix('.lock')):
            connections = _read(path)
            connection = connections.get(name)
            if connection is None:
                raise ValueError('找不到已保存的 API 连接。')
            if label != connection.get('displayName'):
                if label:
                    connection['displayName'] = label
                else:
                    connection.pop('displayName', None)
                _write(path, connections)
    except BlockingIOError:
        raise ValueError('API 连接正在保存，请稍后重试。') from None
    return _public(root, connection)


def remove(root, name):
    if not isinstance(name, str) or not VALID_NAME.fullmatch(name):
        raise ValueError('找不到已保存的 API 连接。')
    path = root / STATE_PATH
    try:
        with locked(path.with_suffix('.lock')):
            connections = _read(path)
            if name not in connections:
                raise ValueError('找不到已保存的 API 连接。')
            removed = connections.pop(name)
            _write(path, connections)
            with suppress(OSError):
                _key_path(root, name).unlink(missing_ok=True)
            models_dir = root / '.local/state/api-models'
            if models_dir.is_dir():
                for artifact in models_dir.glob(f'{name}-*'):
                    with suppress(OSError):
                        artifact.unlink()
    except BlockingIOError:
        raise ValueError('API 连接正在保存，请稍后重试。') from None
    return _public(root, removed)


def list_connections(root):
    return [_public(root, connection) for connection in _read(root / STATE_PATH).values()]


def find(root, name):
    connection = _read(root / STATE_PATH).get(name)
    if connection is None:
        return None
    _require_secure_transport(connection['url'])
    key_path = _key_path(root, name)
    if not key_path.is_file():
        raise ValueError('找不到此 API 连接的密钥，请重新添加连接。')
    return {**connection, 'key_path': str(key_path)}

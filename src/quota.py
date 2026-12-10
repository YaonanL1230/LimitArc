"""Read account limits through Codex app-server; never start a model turn."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import hashlib
import json
import math
import os
from pathlib import Path
import selectors
import re
import subprocess
import sqlite3
import datetime as dt
import threading
import time

import wake
from app_version import VERSION
from runtime import file_stamp, locked, resolve_run_folder, stop_group

TTL = 20
RETRY_DELAY = 30
TIMEOUT = 10
_CACHE_LOCK = threading.Lock()
_HOME_CACHE = {}
_CACHE_PATH_CACHE = {}
_FINGERPRINT_CACHE = {}
_QUOTA_CACHE = {}
_AUTH_401_RE = re.compile(r'\b401\s+unauthorized\b|\bhttp\s+401\b')


class QuotaAuthenticationError(ValueError):
    pass


def home_for(account):
    raw = account.get('codex_home')
    root_str = str(wake.ROOT)
    home_env = os.environ.get('HOME', '')
    key = (root_str, raw, home_env)
    with _CACHE_LOCK:
        cached = _HOME_CACHE.get(key)
    if cached is not None:
        return cached
    if raw is None:
        resolved = Path(os.path.realpath(os.path.join(home_env or str(Path.home()), '.codex')))
    else:
        expanded = os.path.expanduser(raw)
        joined = expanded if os.path.isabs(expanded) else os.path.join(root_str, expanded)
        resolved = Path(os.path.realpath(joined))
    with _CACHE_LOCK:
        if len(_HOME_CACHE) >= 64:
            _HOME_CACHE.clear()
        _HOME_CACHE[key] = resolved
    return resolved


def cache_path(account):
    home = home_for(account)
    root_str = str(wake.ROOT)
    key = (root_str, str(home))
    with _CACHE_LOCK:
        cached = _CACHE_PATH_CACHE.get(key)
    if cached is not None:
        return cached
    digest = hashlib.sha256(str(home).encode()).hexdigest()[:24]
    path = wake.ROOT / '.local/quota' / (digest + '.json')
    with _CACHE_LOCK:
        if len(_CACHE_PATH_CACHE) >= 64:
            _CACHE_PATH_CACHE.clear()
        _CACHE_PATH_CACHE[key] = path
    return path


def fingerprint(account):
    auth_path = os.path.join(str(home_for(account)), 'auth.json')
    stamp = file_stamp(auth_path)
    if stamp is None:
        return None
    key = (auth_path, stamp)
    with _CACHE_LOCK:
        cached = _FINGERPRINT_CACHE.get(key)
    if cached is not None:
        return cached
    try:
        with open(auth_path, 'rb') as source:
            digest = hashlib.sha256(source.read()).hexdigest()
    except OSError:
        return None
    with _CACHE_LOCK:
        if len(_FINGERPRINT_CACHE) >= 32:
            _FINGERPRINT_CACHE.clear()
        _FINGERPRINT_CACHE[key] = digest
    return digest


def read_cache(account):
    path = cache_path(account)
    path_str = str(path)
    stamp = file_stamp(path_str)
    if stamp is None:
        return {}
    key = (path_str, stamp)
    with _CACHE_LOCK:
        value = _QUOTA_CACHE.get(key)
    if value is None:
        try:
            with open(path_str, 'r', encoding='utf-8') as source:
                loaded = json.load(source)
        except (OSError, ValueError):
            return {}
        if not isinstance(loaded, dict):
            return {}
        value = loaded
        with _CACHE_LOCK:
            if len(_QUOTA_CACHE) >= 32:
                _QUOTA_CACHE.clear()
            _QUOTA_CACHE[key] = value
    if value.get('fingerprint') == fingerprint(account):
        return dict(value)
    return {}


def stale(value, now):
    fetched = value.get('updatedAt', 0)
    if value.get('error') or not fetched or now < fetched or now - fetched >= TTL:
        return True
    if any(isinstance(window, dict) and isinstance(window.get('resetsAt'), (int, float))
           and fetched < window['resetsAt'] <= now for window in value.get('windows', [])):
        return True
    try:
        if os.stat(os.path.join(str(wake.ROOT), '.local/state/runs.sqlite3')).st_mtime > fetched:
            return True
    except OSError:
        pass
    return False


def snapshot(account):
    value = read_cache(account)
    return {key: value.get(key, default) for key, default in (
        ('windows', []), ('updatedAt', None), ('error', ''))} | {
            'stale': stale(value, time.time())}


def normalize(result):
    if not isinstance(result, dict):
        raise ValueError('额度服务响应格式无效。')
    buckets = result.get('rateLimitsByLimitId') or {}
    if not isinstance(buckets, dict):
        raise ValueError('额度服务响应格式无效。')
    bucket = buckets.get('codex') or result.get('rateLimits') or {}
    if not isinstance(bucket, dict):
        raise ValueError('额度服务响应格式无效。')
    # Do not silently substitute a different model's quota bucket.
    if bucket.get('limitId') not in (None, 'codex'):
        return []
    windows = []
    for key in ('primary', 'secondary'):
        row = bucket.get(key)
        if not isinstance(row, dict):
            continue
        minutes, used, reset = (row.get(k) for k in ('windowDurationMins', 'usedPercent', 'resetsAt'))
        if minutes not in (300, 10080) or type(used) not in (int, float) or not math.isfinite(used):
            continue
        if any(w['minutes'] == minutes for w in windows):
            continue
        windows.append({'minutes': minutes, 'remainingPercent': max(0, min(100, 100 - used)),
                        'resetsAt': reset if type(reset) in (int, float) and math.isfinite(reset) and reset > 0 else None})
    return sorted(windows, key=lambda w: w['minutes'])


def fetch(cfg, account, timeout=TIMEOUT):
    return normalize(request(cfg, account, 'account/rateLimits/read', timeout=timeout))


def request(cfg, account, method, params=None, timeout=TIMEOUT):
    with app_server(cfg, account, timeout) as call:
        return call(method, params)


@contextmanager
def app_server(cfg, account, timeout=TIMEOUT):
    account = {**account, 'codex_home': str(home_for(account))} if account.get('codex_home') else account
    env, flags = wake.auth_environment(account)
    process = subprocess.Popen([wake.binary(cfg), *flags, 'app-server', '--listen', 'stdio://'],
                               env=env, cwd=wake.ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, start_new_session=True)
    deadline = time.monotonic() + timeout
    buffer = b''
    def send(value):
        process.stdin.write((json.dumps(value) + '\n').encode())
        process.stdin.flush()
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            def receive(request_id):
                nonlocal buffer
                while True:
                    while b'\n' in buffer:
                        line, buffer = buffer.split(b'\n', 1)
                        data = json.loads(line)
                        if not isinstance(data, dict):
                            raise ValueError('额度服务响应格式无效。')
                        if data.get('id') == request_id:
                            if 'error' in data:
                                # Server error strings can contain private request details.
                                rpc_error = data['error']
                                if isinstance(rpc_error, dict):
                                    message = str(rpc_error.get('message', '')).lower()
                                    if (rpc_error.get('code') == 401
                                            or 'authentication required to read rate limits' in message
                                            or _AUTH_401_RE.search(message)):
                                        raise QuotaAuthenticationError('额度查询失败，请重新授权。')
                                raise ValueError('额度查询失败，请检查网络或重新授权。')
                            return data['result']
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not selector.select(remaining):
                        raise TimeoutError('额度查询超时，请稍后刷新。')
                    chunk = os.read(process.stdout.fileno(), 65536)
                    if not chunk:
                        raise ValueError('额度服务已退出，请检查 Codex 登录状态。')
                    buffer += chunk
                    if len(buffer) > 4 * 1024 * 1024:
                        raise ValueError('额度服务响应过大。')
            send({'id': 1, 'method': 'initialize', 'params': {'clientInfo': {
                'name': 'limitarc', 'title': 'LimitArc', 'version': VERSION}}})
            receive(1)
            send({'method': 'initialized'})
            request_id = 1

            def call(method, params=None, budget=None):
                nonlocal request_id, deadline
                request_id += 1
                if request_id > 2 or budget is not None:
                    deadline = time.monotonic() + (timeout if budget is None else budget)
                send({'id': request_id, 'method': method, 'params': params})
                return receive(request_id)

            yield call
    finally:
        try:
            process.stdin.close()
        except OSError:
            pass
        stop_group(process)
        try:
            process.stdout.close()
        except OSError:
            pass


def save_confirmed_read(account, response, identity):
    """Save the quota read after redemption. Caller holds the quota lock."""
    windows = normalize(response)
    if not windows or not identity or fingerprint(account) != identity:
        return False
    now = time.time()
    wake.atomic_write(cache_path(account), json.dumps({
        'windows': windows, 'updatedAt': now, 'attemptedAt': now,
        'fingerprint': identity, 'error': '',
    }).encode())
    return True


def refresh_account(cfg, account, force=False, observe=None):
    path = cache_path(account)
    try:
        with locked(path.with_suffix('.lock')):
            value = read_cache(account)
            now = time.time()
            elapsed = now - value.get('attemptedAt', 0)
            if not force and (not stale(value, now) or 0 <= elapsed < RETRY_DELAY):
                return
            value['attemptedAt'] = now
            identity_before = fingerprint(account)
            response = None
            read_error = None
            try:
                if observe is None:
                    windows = fetch(cfg, account)
                else:
                    response = request(cfg, account, 'account/rateLimits/read')
                    windows = normalize(response)
                if windows:
                    value['windows'] = windows
                    value['updatedAt'] = time.time()
                    value['error'] = ''
                else:
                    value['error'] = '服务器暂未提供 5 小时／每周额度。'
            except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
                read_error = error
                value['error'] = str(error) if isinstance(error, (ValueError, TimeoutError)) else '额度查询失败，请检查网络与 Codex 登录状态。'
            identity_after = fingerprint(account)
            if identity_before != identity_after:
                value = {'attemptedAt': now, 'error': '登录信息已更新，请重新刷新额度。'}
            value['fingerprint'] = identity_after
            wake.atomic_write(path, json.dumps(value).encode())
            if not value.get('error'):
                record_wake_observations(account, value)
            if observe is not None and identity_before and identity_before == identity_after:
                observe(account, response, read_error if response is None else None, identity_before)
    except BlockingIOError:
        pass  # Another menu process owns this account's refresh.


def record_wake_observations(account, snapshot):
    """Retain the first timely post-run quota sample without additional queries."""
    path = wake.ROOT / '.local/state/runs.sqlite3'
    if not path.exists():
        return
    try:
        with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True) as db:
            rows = db.execute("SELECT finished,log FROM runs WHERE account=? AND status='succeeded' ORDER BY finished DESC LIMIT 4",
                              (account['name'],)).fetchall()
        root = wake.ROOT / 'work/runs'
        for finished, log in rows:
            if not finished or not 0 <= snapshot['updatedAt'] - dt.datetime.fromisoformat(finished).timestamp() <= 90:
                continue
            folder = resolve_run_folder(root, log)
            if folder is None:
                continue
            result_path = folder / 'result.json'
            if result_path.is_symlink() or not result_path.is_file():
                continue
            result = json.loads(result_path.read_text())
            before = result.get('quota_before') or {}
            if result.get('quota_after') or not before.get('fingerprint') or before['fingerprint'] != snapshot['fingerprint']:
                continue
            result['quota_after'] = {key: snapshot[key] for key in ('windows', 'updatedAt', 'fingerprint')}
            wake.atomic_write(result_path, json.dumps(result, indent=2).encode())
    except (OSError, sqlite3.Error, ValueError, KeyError, TypeError):
        pass  # Diagnostic evidence must not prevent quota refresh.


def refresh_all(cfg, accounts, force=False, observe=None):
    if not accounts:
        return
    with ThreadPoolExecutor(max_workers=min(8, max(1, len(accounts)))) as pool:
        list(pool.map(lambda account: refresh_account(cfg, account, force, observe), accounts))

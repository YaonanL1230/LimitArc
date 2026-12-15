"""Read account limits through Codex app-server; never start a model turn."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, suppress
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
import time

import codex_auth
import wake
from app_version import VERSION
from runtime import BoundedCache, file_stamp, locked, open_sqlite_ro, resolve_run_folder, stop_group

TTL = 20
RETRY_DELAY = 30
TIMEOUT = 10
_HOME_CACHE = BoundedCache(64)
_CACHE_PATH_CACHE = BoundedCache(64)
_FINGERPRINT_CACHE = BoundedCache(32)
_QUOTA_CACHE = BoundedCache(32)
_AUTH_401_RE = re.compile(r'\b401\s+unauthorized\b|\bhttp\s+401\b')
_AUTH_REQUIRED_MESSAGE = '额度查询失败，请重新授权。'


class QuotaAuthenticationError(ValueError):
    pass


def home_for(account):
    raw = account.get('codex_home')
    root_str = str(wake.ROOT)
    home_env = os.environ.get('HOME', '')
    key = (root_str, raw, home_env)
    cached = _HOME_CACHE.get(key)
    if cached is not None:
        return cached
    if raw is None:
        resolved = Path(os.path.realpath(os.path.join(home_env or str(Path.home()), '.codex')))
    else:
        expanded = os.path.expanduser(raw)
        joined = expanded if os.path.isabs(expanded) else os.path.join(root_str, expanded)
        resolved = Path(os.path.realpath(joined))
    return _HOME_CACHE.set(key, resolved)


def cache_path(account):
    home = home_for(account)
    key = (str(wake.ROOT), str(home))
    cached = _CACHE_PATH_CACHE.get(key)
    if cached is not None:
        return cached
    digest = hashlib.sha256(str(home).encode()).hexdigest()[:24]
    return _CACHE_PATH_CACHE.set(key, wake.ROOT / '.local/quota' / (digest + '.json'))


def fingerprint(account):
    auth_path = os.path.join(str(home_for(account)), 'auth.json')
    stamp = file_stamp(auth_path)
    if stamp is None:
        return None
    key = (auth_path, stamp)
    cached = _FINGERPRINT_CACHE.get(key)
    if cached is not None:
        return cached
    try:
        with open(auth_path, 'rb') as source:
            digest = hashlib.sha256(source.read()).hexdigest()
    except OSError:
        return None
    return _FINGERPRINT_CACHE.set(key, digest)


def read_cache(account):
    path_str = str(cache_path(account))
    stamp = file_stamp(path_str)
    if stamp is None:
        return {}
    key = (path_str, stamp)
    value = _QUOTA_CACHE.get(key)
    if value is None:
        try:
            with open(path_str, 'r', encoding='utf-8') as source:
                loaded = json.load(source)
        except (OSError, ValueError):
            return {}
        if not isinstance(loaded, dict):
            return {}
        value = _QUOTA_CACHE.set(key, loaded)
    if not value.get('fingerprint') or value['fingerprint'] != fingerprint(account):
        return {}
    if value.get('error') == _AUTH_REQUIRED_MESSAGE:
        # Earlier releases recorded only this message for a rejected login.
        return {'fingerprint': value['fingerprint'], 'authRequired': True,
                'error': _AUTH_REQUIRED_MESSAGE, 'attemptedAt': value.get('attemptedAt', 0)}
    return dict(value)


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


def snapshot(account, *, info=None):
    value = read_cache(account)
    if info is None:
        info = codex_auth.read_auth_info(home_for(account))
    now = time.time()
    until = info.get('subscriptionActiveUntil')
    plan = value.get('planType')
    claimed_plan = (info.get('plan') or '').lower()
    expired = (until is not None and until <= now and (plan or claimed_plan) != 'free'
               and (not codex_auth.plan_label(plan) or value.get('planCheckedAt', 0) < until))
    auth_required = value.get('authRequired', False)
    hidden = expired or auth_required
    error = value.get('error', '')
    if auth_required:
        error = _AUTH_REQUIRED_MESSAGE
    elif expired:
        error = error or '订阅已到期，请刷新以确认当前套餐和额度。'
    return {
        'planType': None if hidden else plan, 'subscriptionExpired': expired, 'authRequired': auth_required,
        'windows': [] if hidden else value.get('windows', []),
        'updatedAt': None if hidden else value.get('updatedAt'),
        'error': error, 'stale': hidden or stale(value, now),
    }


def _codex_bucket(result):
    if not isinstance(result, dict):
        raise ValueError('额度服务响应格式无效。')
    buckets = result.get('rateLimitsByLimitId') or {}
    if not isinstance(buckets, dict):
        raise ValueError('额度服务响应格式无效。')
    bucket = buckets.get('codex', result.get('rateLimits')) or {}
    if not isinstance(bucket, dict):
        raise ValueError('额度服务响应格式无效。')
    # Do not silently substitute a different model's quota bucket.
    if bucket.get('limitId') not in (None, 'codex'):
        return {}
    return bucket


def _windows(bucket):
    windows = []
    for key in ('primary', 'secondary'):
        row = bucket.get(key)
        if not isinstance(row, dict):
            continue
        minutes, used, reset = (row.get(k) for k in ('windowDurationMins', 'usedPercent', 'resetsAt'))
        if minutes not in (300, 10080, 43200) or type(used) not in (int, float) or not math.isfinite(used):
            continue
        if any(w['minutes'] == minutes for w in windows):
            continue
        windows.append({'minutes': minutes, 'remainingPercent': max(0, min(100, 100 - used)),
                        'resetsAt': reset if type(reset) in (int, float) and math.isfinite(reset) and reset > 0 else None})
    return sorted(windows, key=lambda w: w['minutes'])


def normalize(result):
    return _windows(_codex_bucket(result))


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
                                        raise QuotaAuthenticationError(_AUTH_REQUIRED_MESSAGE)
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
        with suppress(OSError):
            process.stdin.close()
        stop_group(process)
        with suppress(OSError):
            process.stdout.close()


def _apply_reading(value, account, response, now):
    bucket = _codex_bucket(response)
    reported_id = response.get('accountId')
    if reported_id is not None:
        account_id = codex_auth.read_auth_info(home_for(account)).get('accountId')
        if account_id and reported_id != account_id:
            raise ValueError('额度响应与登录账户不匹配，请重新刷新。')
    windows = _windows(bucket)
    plan = codex_auth.plan_code(bucket.get('planType'))
    if plan:
        value.update(planType=plan, planCheckedAt=now)
    elif not windows:
        value['error'] = '服务器暂未提供可显示的 Codex 额度。'
        return False
    # A confirmed tier can legitimately have no supported windows. Replace the
    # windows together so an older subscription cannot supply a missing value.
    value.update(windows=windows, updatedAt=now, error='')
    value.pop('authRequired', None)
    return True


def save_confirmed_read(account, response, identity):
    """Save the quota read after redemption. Caller holds the quota lock."""
    if not identity or fingerprint(account) != identity:
        return False
    now = time.time()
    value = read_cache(account)
    if not _apply_reading(value, account, response, now) or fingerprint(account) != identity:
        return False
    value.update(attemptedAt=now, fingerprint=identity)
    wake.atomic_write(cache_path(account), json.dumps(value).encode())
    return True


def refresh_account(cfg, account, force=False, observe=None):
    path = cache_path(account)
    try:
        with locked(path.with_suffix('.lock')):
            value = read_cache(account)
            now = time.time()
            elapsed = now - value.get('attemptedAt', 0)
            if not force and (not stale(value, now) or (value.get('error') and 0 <= elapsed < RETRY_DELAY)):
                return
            home = home_for(account)
            identity_before = fingerprint(account)
            if value.get('fingerprint') != identity_before:
                value = {}
            owner = codex_auth.read_auth_info(home)
            # The CLI may renew its own login during a read. Discard the first
            # response and retry once only for the same user AND workspace.
            for attempt in range(2):
                response = None
                read_error = None
                value['attemptedAt'] = now
                try:
                    if fingerprint(account) != identity_before:
                        raise ValueError('登录信息已更新，请重新刷新额度。')
                    response = request(cfg, account, 'account/rateLimits/read')
                    _apply_reading(value, account, response, time.time())
                except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
                    read_error = error
                    if isinstance(error, QuotaAuthenticationError):
                        value = {'attemptedAt': now, 'authRequired': True}
                    value['error'] = str(error) if isinstance(error, (ValueError, TimeoutError)) else '额度查询失败，请检查网络与 Codex 登录状态。'
                identity_after = fingerprint(account)
                if identity_before == identity_after:
                    break
                if (attempt or not identity_before or not identity_after
                        or not codex_auth.same_workspace_login(owner, codex_auth.read_auth_info(home))):
                    value = {'attemptedAt': now, 'error': '登录信息已更新，请重新刷新额度。'}
                    break
                identity_before = identity_after
                value = {}
                now = time.time()
            value['fingerprint'] = identity_after
            wake.atomic_write(path, json.dumps(value).encode())
            if not value.get('error'):
                record_wake_observations(account, value)
            if observe is not None and identity_before and identity_before == identity_after:
                observe(account, response, read_error, identity_before)
    except BlockingIOError:
        pass  # Another menu process owns this account's refresh.


def record_wake_observations(account, snapshot):
    """Retain the first timely post-run quota sample without additional queries."""
    path = wake.ROOT / '.local/state/runs.sqlite3'
    if not path.exists():
        return
    try:
        with open_sqlite_ro(path) as db:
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

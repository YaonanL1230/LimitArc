#!/usr/bin/env python3
"""Daily Codex and Antigravity requests with isolated accounts and durable results."""
import argparse
import copy
import datetime as dt
import json
import os
from pathlib import Path
import plistlib
import random
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from zoneinfo import ZoneInfo
import agy_wake
import scheduling
from app_identifiers import DAILY_LABEL as LABEL, daily_agent_path

from runtime import (
    Cancelled, FIXED_ZONE, Ledger, atomic_write, event_result, execute, file_stamp, locked,
    network_ready, now_fixed, prune_run_dirs, rotate_log, signals, stamp,
)

ROOT = Path(__file__).resolve().parent.parent
PROMPT = 'Reply with exactly: OK. Do not use tools.'
MAX_ACCOUNTS = 8
VALID_WAKE_REASONING_EFFORTS = ('minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra')
_EFFORT_ORDER = {level: index for index, level in enumerate(VALID_WAKE_REASONING_EFFORTS)}
_LIGHTWEIGHT_SLUGS = ('luna', 'mini', 'nano', 'flash', 'spark', 'lite', 'haiku', 'small')
_LIGHTWEIGHT_SLUGS_SET = frozenset(_LIGHTWEIGHT_SLUGS)
_LIGHTWEIGHT_DESCS = ('affordable', 'easier tasks', 'simpler tasks', 'lightweight', 'light-weight')
_BALANCED_DESCS = ('efficient', 'balanced')
_HHMM_RE = re.compile(r'(?:[01]\d|2[0-3]):[0-5]\d')
_ACCOUNT_NAME_RE = re.compile(r'[a-zA-Z0-9_-]{1,40}')
_SLUG_SPLIT_RE = re.compile(r'[-_.\s]+')
_CACHE_LOCK = threading.Lock()
_CONFIG_CACHE = {}
_MODELS_CACHE = {}
_BINARY_CACHE = {}
_ORIG_SYSTEM_ZONE_NAME = scheduling.system_zone_name


def _clone_config(cfg):
    cloned = dict(cfg)
    cloned['accounts'] = [dict(a) for a in cfg['accounts']]
    if 'target_times' in cfg:
        cloned['target_times'] = list(cfg['target_times'])
    if 'disabled_target_times' in cfg:
        cloned['disabled_target_times'] = list(cfg['disabled_target_times'])
    if isinstance(cfg.get('agy_wake'), dict):
        agy = dict(cfg['agy_wake'])
        if isinstance(agy.get('targets'), list):
            agy['targets'] = [dict(t) for t in agy['targets']]
        cloned['agy_wake'] = agy
    return cloned


def config():
    root = ROOT
    defaults_path = root / 'config/defaults.json'
    local_path = root / 'config/local.json'
    use_cache = scheduling.system_zone_name is _ORIG_SYSTEM_ZONE_NAME
    cache_key = None
    if use_cache:
        _, _, tz_key = scheduling._localtime_state()
        cache_key = (str(root), file_stamp(defaults_path), file_stamp(local_path), tz_key)
        with _CACHE_LOCK:
            cached = _CONFIG_CACHE.get(cache_key)
        if cached is not None:
            return _clone_config(cached)
    value = json.loads(defaults_path.read_text())
    local = local_path
    extra = {}
    if local.exists():
        extra = json.loads(local.read_text())
        if not isinstance(extra, dict):
            raise ValueError('config/local.json must contain a JSON object')
        unknown = extra.keys() - (value.keys() | {'codex_bin', 'schedule', 'wake_lead_minutes', 'target_times', 'target_time', 'disabled_target_times', 'expected_emails', 'codex_wake_model', 'codex_wake_reasoning_effort'})
        if unknown:
            raise ValueError(f'Unknown configuration keys: {sorted(unknown)}')
        value.update(extra)
    # Old single-time settings were expressed in fixed UTC-06:00.
    if 'schedule' in extra and not {'target_time', 'target_times'}.intersection(extra):
        value['target_time'] = extra['schedule']
        value['target_timezone'] = 'Etc/GMT+6'
    if value.get('target_timezone') == 'system':
        value['target_timezone'] = scheduling.system_zone_name()
    try:
        scheduling._zone(value['target_timezone'])
    except (KeyError, TypeError, ValueError) as error:
        raise ValueError('target_timezone must be a valid IANA time zone') from error
    # Explicit legacy single-time overrides remain supported.
    if 'target_times' not in extra and ('target_time' in extra or 'schedule' in extra):
        value.pop('target_times', None)
    times = value.get('target_times', [value.get('target_time')])
    if not isinstance(times, list) or len(times) > 2 or any(
            not isinstance(t, str) or not _HHMM_RE.fullmatch(t) for t in times):
        raise ValueError('Configure up to two HH:MM target times')
    if len(set(times)) != len(times):
        raise ValueError('Target times must be distinct')
    value['target_times'] = sorted(times)
    value['target_time'] = value['target_times'][0] if times else None
    disabled = value.get('disabled_target_times', [])
    if not isinstance(disabled, list) or any(t not in times for t in disabled):
        raise ValueError('Disabled periods must belong to target_times')
    value['disabled_target_times'] = disabled
    for key in ('timeout_seconds', 'network_wait_seconds', 'total_timeout_seconds'):
        if type(value[key]) is not int or not 1 <= value[key] <= 3600:
            raise ValueError(f'{key} must be an integer from 1 to 3600')
    if not isinstance(value['network_url'], str) or not value['network_url'].startswith('https://'):
        raise ValueError('network_url must be an HTTPS URL')
    accounts = value['accounts']
    if not isinstance(accounts, list) or len(accounts) > MAX_ACCOUNTS:
        raise ValueError(f'Configure up to {MAX_ACCOUNTS} accounts')
    names, homes = set(), set()
    default_codex_home = (Path.home() / '.codex').resolve()
    for account in accounts:
        if not isinstance(account, dict) or set(account) - {'name', 'codex_home', 'enabled'}:
            raise ValueError('Each account accepts name, codex_home and enabled')
        account.setdefault('enabled', True)
        if type(account['enabled']) is not bool:
            raise ValueError('enabled must be a boolean')
        name = account.get('name', '')
        if not isinstance(name, str) or not _ACCOUNT_NAME_RE.fullmatch(name) or name in names:
            raise ValueError('Account names must be distinct safe aliases')
        names.add(name)
        home = account.get('codex_home')
        if home is not None:
            if not isinstance(home, str) or not home:
                raise ValueError('codex_home must be a nonempty path')
            path = Path(home).expanduser()
            path = (root / path).resolve() if not path.is_absolute() else path.resolve()
            if path == default_codex_home:
                raise ValueError('Isolated accounts must not use the default .codex directory')
            account['codex_home'] = str(path)
        elif len(accounts) > 1:
            raise ValueError('Multi-account mode requires an explicit isolated codex_home for each account')
        if home is not None:
            if account['codex_home'] in homes:
                raise ValueError('Accounts must use different codex_home directories')
            homes.add(account['codex_home'])
    raw_wake_model = value.get('codex_wake_model')
    if raw_wake_model is not None:
        if not isinstance(raw_wake_model, str):
            raise ValueError('codex_wake_model must be a string')
        value['codex_wake_model'] = raw_wake_model.strip() or None
    raw_wake_effort = value.get('codex_wake_reasoning_effort')
    if raw_wake_effort is not None:
        if not isinstance(raw_wake_effort, str):
            raise ValueError('codex_wake_reasoning_effort must be a string')
        cleaned_effort = raw_wake_effort.strip().lower()
        if cleaned_effort and cleaned_effort not in VALID_WAKE_REASONING_EFFORTS:
            raise ValueError(f'Invalid codex_wake_reasoning_effort: {raw_wake_effort!r}')
        value['codex_wake_reasoning_effort'] = cleaned_effort or None
    if cache_key is not None:
        with _CACHE_LOCK:
            if len(_CONFIG_CACHE) >= 8:
                _CONFIG_CACHE.clear()
            _CONFIG_CACHE[cache_key] = _clone_config(value)
    return value


def binary(cfg):
    candidate = cfg.get('codex_bin') or 'codex'
    if not isinstance(candidate, str):
        raise ValueError('codex_bin must be a string')
    path_env = os.environ.get('PATH', '')
    cache_key = (candidate, path_env)
    with _CACHE_LOCK:
        cached = _BINARY_CACHE.get(cache_key)
    if cached and os.access(cached, os.X_OK):
        return cached
    found = shutil.which(candidate, path=f'{Path.home()}/.local/bin:/opt/homebrew/bin:/usr/local/bin:' + path_env)
    if not found:
        raise ValueError('Codex executable not found')
    with _CACHE_LOCK:
        if len(_BINARY_CACHE) >= 16:
            _BINARY_CACHE.clear()
        _BINARY_CACHE[cache_key] = found
    return found


def auth_environment(account):
    env = os.environ.copy()
    for key in ('OPENAI_API_KEY', 'CODEX_API_KEY', 'CODEX_ACCESS_TOKEN', 'CODEX_HOME'):
        env.pop(key, None)
    # The menu can outlive a launcher that supplied a temporary CA bundle.
    # Let the CLI use its normal trust store once that file is gone.
    for key in ('SSL_CERT_FILE', 'CURL_CA_BUNDLE', 'REQUESTS_CA_BUNDLE', 'NODE_EXTRA_CA_CERTS', 'GIT_SSL_CAINFO'):
        path = env.get(key)
        if path and os.path.isabs(path):
            try:
                os.stat(path)
            except FileNotFoundError:
                del env[key]
            except OSError:
                pass
    flags = ['-c', 'forced_login_method="chatgpt"']
    if account.get('codex_home'):
        env['CODEX_HOME'] = account['codex_home']
        flags += ['-c', 'cli_auth_credentials_store="file"']
    return env, flags


def occurrence(cfg, now=None):
    now = now or dt.datetime.now(dt.timezone.utc)
    due = scheduling.due_slots(cfg, now)
    return due[-1] if due else None


DARKWAKE_BRIDGE_SECONDS = 90
MAX_WAKE_LOG_BYTES = 5 * 1024 * 1024
SCHEDULED_INITIAL_JITTER_SECONDS = (5.0, 30.0)
SCHEDULED_ACCOUNT_JITTER_SECONDS = (4.0, 15.0)
JITTER_DEADLINE_RESERVE_SECONDS = 60.0


def _sleep_jitter(bounds, deadline):
    low, high = bounds
    remaining = deadline - time.monotonic() - JITTER_DEADLINE_RESERVE_SECONDS
    if remaining <= 0 or high <= 0:
        return 0.0
    delay = min(random.uniform(low, high), remaining)
    if delay > 0:
        time.sleep(delay)
    return delay


def legacy_occurrence(slot):
    try:
        target = dt.datetime.fromisoformat(slot)
    except ValueError:  # Manual and unrecognized occurrence IDs have no legacy slot.
        return None
    if target.tzinfo is not None:
        return target.astimezone(FIXED_ZONE).strftime('%Y-%m-%dT%H:%M')
    return None


def _slot_recorded(state, accounts, slot):
    path = state / 'runs.sqlite3'
    if not path.exists():
        return False
    candidates = [slot]
    legacy = legacy_occurrence(slot)
    if legacy is not None:
        candidates.append(legacy)
    try:
        with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True, timeout=1.0) as db:
            for account in accounts:
                placeholders = ','.join('?' for _ in candidates)
                row = db.execute(
                    f"SELECT 1 FROM runs WHERE account=? AND occurrence IN ({placeholders}) AND status!='running' LIMIT 1",
                    (account['name'], *candidates),
                ).fetchone()
                if not row:
                    return False
        return True
    except (OSError, sqlite3.Error, ValueError):
        return False


_rotate_log = rotate_log


def _stop_keeper(keeper):
    if not keeper:
        return
    keeper.terminate()
    try:
        keeper.wait(timeout=5)
    except subprocess.TimeoutExpired:
        keeper.kill()
        keeper.wait()


def _prune_backups(directory, limit=50):
    try:
        if not directory.is_dir():
            return
        files = sorted(
            (p for p in directory.iterdir() if p.is_file() and (p.suffix == '.plist' or p.name.startswith('accounts-'))),
            key=lambda p: p.stat().st_mtime,
            reverse=True,
        )
        for stale_file in files[limit:]:
            stale_file.unlink(missing_ok=True)
    except OSError:
        pass


def run(mode='scheduled', account_name=None, run_id=None):
    cfg = config()
    import power_schedule
    report = power_schedule.sync(cfg, backoff_seconds=3600 if mode == 'scheduled' else 0)
    if not report['synced'] and not report.get('throttled'):
        print(report['message'], flush=True)
    accounts = [a for a in cfg['accounts'] if a.get('enabled', True) and (not account_name or a['name'] == account_name)]
    if not accounts and account_name:
        raise ValueError('Account is unknown or disabled')
    if not accounts and mode != 'scheduled':
        return 0
    state = ROOT / '.local/state'
    now = dt.datetime.now(dt.timezone.utc)
    bridging_target = None
    codex_bridge = False
    agy_slot = None
    if mode == 'scheduled':
        due = scheduling.due_slots(cfg, now)
        slots = [slot for slot in due if accounts and not _slot_recorded(state, accounts, slot)]
        upcoming = scheduling.next_request(cfg, now)
        if upcoming is None or (upcoming - now).total_seconds() > DARKWAKE_BRIDGE_SECONDS:
            upcoming = None
        upcoming_slot = upcoming.isoformat(timespec='minutes') if upcoming else None
        if upcoming_slot and accounts and not _slot_recorded(state, accounts, upcoming_slot):
            codex_bridge = True
            bridging_target = upcoming
        if not account_name:
            try:
                plan = agy_wake.settings(cfg)
                if agy_wake.pending(ROOT, plan, upcoming_slot):
                    agy_slot = upcoming_slot
                    bridging_target = upcoming
                elif due and agy_wake.pending(ROOT, plan, due[-1]):
                    agy_slot = due[-1]
            except (OSError, ValueError, sqlite3.Error) as error:
                print(f'Antigravity schedule unavailable: {error}', file=sys.stderr)
        if not slots and bridging_target is None and agy_slot is None:
            # Silent no-op for the 60-second scheduler check.
            rotate_log(ROOT / 'work/launcher.log')
            return 0
    else:
        slots = [f'manual-{run_id or uuid.uuid4().hex}']
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        with locked(state / 'run.lock'), signals():
            result = 0
            bridge_keeper = None
            try:
                if bridging_target is not None or agy_slot is not None:
                    # Hold a system-sleep assertion across the T-1min DarkWake lead gap
                    # so macOS cannot re-sleep before the target minute arrives.
                    try:
                        bridge_keeper = subprocess.Popen(
                            ['/usr/bin/caffeinate', '-i', '-s', '-w', str(os.getpid())],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        )
                    except OSError as error:
                        raise RuntimeError('Cannot acquire caffeinate sleep protection') from error
                for slot in slots:
                    if mode == 'scheduled':
                        result |= run_locked(cfg, accounts, state, slot, refresh_observations=True, jitter=True)
                    else:
                        result |= run_locked(cfg, accounts, state, slot)
                if bridging_target is not None:
                    wait_seconds = (bridging_target - dt.datetime.now(dt.timezone.utc)).total_seconds()
                    if wait_seconds > 0:
                        time.sleep(wait_seconds)
                    if codex_bridge:
                        result |= run_locked(cfg, accounts, state, upcoming_slot, refresh_observations=True, jitter=True)
                    post_report = power_schedule.sync(cfg, backoff_seconds=3600)
                    if not post_report['synced'] and not post_report.get('throttled'):
                        print(post_report['message'], flush=True)
                if agy_slot is not None:
                    latest = occurrence(cfg)
                    if agy_slot == latest:
                        try:
                            result |= agy_wake.run_slot(ROOT, plan, agy_slot, jitter=(mode == 'scheduled'))
                        except (OSError, sqlite3.Error) as error:
                            print(f'Antigravity run unavailable: {error}', file=sys.stderr)
                            result |= 1
            finally:
                _stop_keeper(bridge_keeper)
                if mode == 'scheduled':
                    rotate_log(ROOT / 'work/launcher.log')
            return result
    except BlockingIOError:
        print('Another run is active; no request sent.', file=sys.stderr)
        return 75


def batch_timeout(cfg, count):
    base = cfg['total_timeout_seconds']
    return base if count <= 2 else max(base, min(1800, (base // 2) * count))


def run_locked(cfg, accounts, state, slot, *, refresh_observations=False, jitter=False):
    ledger = Ledger(state / 'runs.sqlite3')
    keeper = None
    deadline = time.monotonic() + batch_timeout(cfg, len(accounts))
    overall = 0
    executed_any = False
    try:
        try:
            keeper = subprocess.Popen(['/usr/bin/caffeinate', '-i', '-s', '-w', str(os.getpid())],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError as error:
            raise RuntimeError('Cannot acquire caffeinate sleep protection') from error
        for account in accounts:
            migrate_legacy_slot(ledger, account['name'], slot)
            existing = ledger.db.execute(
                'SELECT status FROM runs WHERE account=? AND occurrence=?',
                (account['name'], slot),
            ).fetchone()
            if existing:
                previous = existing[0]
                overall |= int(previous != 'succeeded')
                print(f'{account["name"]}: occurrence already recorded ({previous}); no duplicate request.')
                continue
            if jitter:
                _sleep_jitter(
                    SCHEDULED_ACCOUNT_JITTER_SECONDS if executed_any else SCHEDULED_INITIAL_JITTER_SECONDS,
                    deadline,
                )
            executed_any = True
            folder = ROOT / 'work/runs' / (now_fixed().strftime('%Y%m%dT%H%M%S') + '-' + uuid.uuid4().hex[:8])
            folder.mkdir(parents=True, mode=0o700)
            if not ledger.claim(account['name'], slot, folder):
                folder.rmdir()
                previous = ledger.db.execute('SELECT status FROM runs WHERE account=? AND occurrence=?', (account['name'], slot)).fetchone()[0]
                overall |= int(previous != 'succeeded')
                print(f'{account["name"]}: occurrence already recorded ({previous}); no duplicate request.')
                continue
            result, code, attempts = 'failed', 1, 0
            import quota
            quota_before = quota.read_cache(account)
            if refresh_observations and (not quota_before or quota.stale(quota_before, time.time())) and deadline - time.monotonic() > 25:
                try:
                    quota.refresh_account(cfg, account, force=True)
                    quota_before = quota.read_cache(account)
                except Exception:
                    pass
            if quota_before.get('error'):
                quota_before = {}
            quota_started_at = time.time()
            wake_model, wake_effort = resolve_wake_model(cfg, account)
            try:
                result, code, attempts = run_account(cfg, account, folder, deadline)
            except Cancelled:
                result, code = 'unknown', 130
                raise
            except (OSError, ValueError) as error:
                (folder / 'error.txt').write_text(str(error))
            finally:
                quota_finished_at = time.time()
                ledger.finish(account['name'], slot, result, code, attempts)
                summary = dict(account=account['name'], occurrence=slot, status=result,
                               exit_code=code, attempts=attempts, finished=stamp(), quota_timer_verified=False,
                               wake_model=wake_model, wake_reasoning_effort=wake_effort)
                summary['quota_before'] = {key: quota_before.get(key) for key in ('windows', 'updatedAt', 'fingerprint')}
                summary['quota_started_at'] = quota_started_at
                summary['quota_finished_at'] = quota_finished_at
                (folder / 'result.json').write_text(json.dumps(summary, indent=2) + '\n')
                if refresh_observations and result == 'succeeded' and deadline - time.monotonic() > 12:
                    try:
                        quota.refresh_account(cfg, account, force=True)
                    except Exception:
                        pass
                wake_log = ROOT / 'work/wake.log'
                rotate_log(wake_log)
                with wake_log.open('a') as log:
                    log.write(json.dumps({**summary, 'log': str(folder)}) + '\n')
                print(f'{account["name"]}: {result} (exit {code}); logs: {folder}', flush=True)
            overall |= int(result != 'succeeded')
        return overall
    finally:
        ledger.close()
        prune_run_dirs(ROOT / 'work/runs')
        _stop_keeper(keeper)


def _parse_supported_efforts(entry):
    raw = entry.get('supported_reasoning_levels')
    efforts = []
    if isinstance(raw, list):
        for item in raw:
            effort = item.get('effort') if isinstance(item, dict) else item
            if isinstance(effort, str):
                cleaned = effort.strip().lower()
                if cleaned and cleaned not in efforts:
                    efforts.append(cleaned)
    if not efforts:
        default_effort = str(entry.get('default_reasoning_level') or '').strip().lower()
        if default_effort:
            efforts.append(default_effort)
    return efforts


def _read_codex_models_cache(cache_path):
    stamp_val = file_stamp(cache_path)
    if stamp_val is None:
        return []
    key = (str(cache_path), stamp_val)
    with _CACHE_LOCK:
        cached = _MODELS_CACHE.get(key)
    if cached is not None:
        return list(cached)
    try:
        payload = json.loads(cache_path.read_text(encoding='utf-8'))
    except (OSError, json.JSONDecodeError):
        return []
    raw_models = payload.get('models') if isinstance(payload, dict) else None
    if not isinstance(raw_models, list):
        return []
    visible = []
    fallback = []
    for item in raw_models:
        if not isinstance(item, dict):
            continue
        slug = str(item.get('slug') or '').strip()
        if not slug:
            continue
        entry = {
            'slug': slug,
            'displayName': str(item.get('display_name') or slug).strip(),
            'description': str(item.get('description') or '').strip(),
            'priority': item.get('priority') if isinstance(item.get('priority'), (int, float)) else 0,
            'efforts': _parse_supported_efforts(item),
            'defaultEffort': str(item.get('default_reasoning_level') or '').strip().lower() or None,
        }
        fallback.append(entry)
        if item.get('visibility', 'list') == 'list':
            visible.append(entry)
    result = tuple(visible or fallback)
    with _CACHE_LOCK:
        if len(_MODELS_CACHE) >= 16:
            _MODELS_CACHE.clear()
        _MODELS_CACHE[key] = result
    return list(result)


def available_codex_models(codex_home=None, cfg=None):
    candidates = []
    if codex_home:
        home_path = Path(codex_home).expanduser()
        if not home_path.is_absolute():
            home_path = ROOT / home_path
        candidates.append(home_path / 'models_cache.json')
    if isinstance(cfg, dict):
        for account in cfg.get('accounts') or ():
            home = account.get('codex_home') if isinstance(account, dict) else None
            if home:
                path = Path(home).expanduser()
                if not path.is_absolute():
                    path = ROOT / path
                candidates.append(path / 'models_cache.json')
    candidates.append(Path.home() / '.codex/models_cache.json')
    seen = set()
    for path in candidates:
        resolved = str(path)
        if resolved in seen:
            continue
        seen.add(resolved)
        models = _read_codex_models_cache(path)
        if models:
            return models
    return []


def lowest_reasoning_effort(model_entry=None):
    efforts = (model_entry or {}).get('efforts') or []
    valid = [e for e in efforts if e in _EFFORT_ORDER]
    if valid:
        return min(valid, key=lambda e: _EFFORT_ORDER[e])
    return 'low'


def lightest_codex_model(models):
    if not models:
        return None
    def rank(pair):
        index, item = pair
        slug = item.get('slug', '').lower()
        desc = item.get('description', '').lower()
        tokens = set(_SLUG_SPLIT_RE.split(slug))
        if (tokens & _LIGHTWEIGHT_SLUGS_SET) or any(hint in desc for hint in _LIGHTWEIGHT_DESCS):
            tier = 0
        elif 'terra' in tokens or any(hint in desc for hint in _BALANCED_DESCS):
            tier = 1
        else:
            tier = 2
        is_legacy = 1 if ('legacy' in desc or 'previous generation' in desc) else 0
        raw_priority = item.get('priority')
        priority = raw_priority if isinstance(raw_priority, (int, float)) else 999
        return (tier, is_legacy, priority, index)
    return min(enumerate(models), key=rank)[1]


def resolve_wake_model(cfg, account=None, *, models=None):
    cfg = cfg if isinstance(cfg, dict) else {}
    if models is None:
        codex_home = account.get('codex_home') if isinstance(account, dict) else None
        models = available_codex_models(codex_home=codex_home, cfg=cfg)
    by_slug = {item['slug']: item for item in models}
    explicit_model = (cfg.get('codex_wake_model') or '').strip() or None
    explicit_effort = (cfg.get('codex_wake_reasoning_effort') or '').strip().lower() or None

    if explicit_model:
        entry = by_slug.get(explicit_model)
        chosen_model = explicit_model
    else:
        entry = lightest_codex_model(models)
        chosen_model = entry['slug'] if entry else None

    if explicit_effort:
        if entry and entry.get('efforts') and explicit_effort not in entry['efforts']:
            chosen_effort = lowest_reasoning_effort(entry)
        else:
            chosen_effort = explicit_effort
    elif entry:
        chosen_effort = lowest_reasoning_effort(entry)
    else:
        chosen_effort = 'low'
    return chosen_model, chosen_effort


def run_account(cfg, account, folder, deadline):
    exe = binary(cfg)
    env, flags = auth_environment(account)
    with (folder / 'auth.log').open('wb') as log:
        code = execute([exe, *flags, 'login', 'status'], env, folder, log,
                       min(15, deadline - time.monotonic()))
    if code != 0:
        return 'auth_failed', code, 0
    if not network_ready(cfg['network_url'], env, folder, cfg['network_wait_seconds'], deadline):
        return 'network_failed', 69, 0
    wake_model, wake_effort = resolve_wake_model(cfg, account)
    exec_flags = list(flags)
    if wake_model:
        exec_flags.extend(['--model', wake_model])
    if wake_effort:
        exec_flags.extend(['-c', f'model_reasoning_effort="{wake_effort}"'])
    for attempt in (1, 2):
        if time.monotonic() >= deadline:
            return 'deadline_exceeded', 124, attempt - 1
        path = folder / f'attempt-{attempt}.jsonl'
        with tempfile.TemporaryDirectory(prefix='request-', dir=folder) as cwd, path.open('wb') as log:
            code = execute([exe, 'exec', '--ignore-user-config', '--skip-git-repo-check',
                            '--ephemeral', '--sandbox', 'read-only', '--json', *exec_flags, PROMPT],
                           env, cwd, log, min(cfg['timeout_seconds'], deadline - time.monotonic()))
        result, retry = event_result(path, code)
        if not retry or attempt == 2:
            return result, code, attempt
        time.sleep(max(0, min(5, deadline - time.monotonic())))
    raise AssertionError('unreachable')


def rendered():
    from xml.sax.saxutils import escape
    data = plistlib.loads((ROOT / 'config/daily.plist.template').read_text().replace('__PROJECT__', escape(str(ROOT))).encode())
    data['Label'] = LABEL
    data.pop('StartCalendarInterval', None)
    data['StartInterval'] = 60
    data['RunAtLoad'] = True
    return plistlib.dumps(data).decode()


def install(target, domain, service, data):
    old = target.read_bytes() if target.exists() else None
    loaded = subprocess.run(['launchctl', 'print', service], capture_output=True).returncode == 0
    if loaded and old is None:
        raise ValueError('Loaded job has no installed plist to restore; refusing replacement')
    # Stage and validate permissions before touching the loaded service.
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as f:
        staged = Path(f.name)
        f.write(data)
    if old:
        backups = ROOT / '.local/backups'
        backups.mkdir(parents=True, exist_ok=True, mode=0o700)
        (backups / f'{uuid.uuid4().hex}.plist').write_bytes(old)
        _prune_backups(backups)
    unloaded = False
    try:
        if loaded:
            subprocess.run(['launchctl', 'bootout', service], check=True)
            unloaded = True
        os.replace(staged, target)
        try:
            subprocess.run(['launchctl', 'bootstrap', domain, str(target)], check=True)
        except subprocess.CalledProcessError:
            if old is None:
                target.unlink(missing_ok=True)
            else:
                atomic_write(target, old)
            if unloaded:
                subprocess.run(['launchctl', 'bootstrap', domain, str(target)], check=True)
            raise
    except OSError:
        if unloaded:
            if old is not None:
                atomic_write(target, old)
            subprocess.run(['launchctl', 'bootstrap', domain, str(target)], check=True)
        raise
    finally:
        staged.unlink(missing_ok=True)


def migrate_legacy_slot(ledger, account, slot):
    legacy = legacy_occurrence(slot)
    if legacy is None:
        return
    ledger.db.execute(
        'INSERT OR IGNORE INTO runs SELECT account,?,status,started,finished,attempts,exit_code,log '
        'FROM runs WHERE account=? AND occurrence=?', (slot, account, legacy))
    ledger.db.commit()


def manage(action):
    cfg = config()
    domain = f'gui/{os.getuid()}'
    service = f'{domain}/{LABEL}'
    target = daily_agent_path()
    if action in ('status', 'power-plan', 'power-install'):
        import power_schedule
        report = power_schedule.sync(cfg, interactive=(action == 'power-install'))
        print(scheduling.display(cfg))
        print(report['message'])
    if action == 'render':
        print(rendered(), end='')
    elif action == 'status':
        subprocess.run(['launchctl', 'print', service])
        subprocess.run(['pmset', '-g', 'sched'])
        print(f'Configured schedule: {", ".join(scheduling.times(cfg))} {cfg["target_timezone"]}; clock: {stamp()}')
        path = ROOT / '.local/state/runs.sqlite3'
        if path.exists():
            with sqlite3.connect(f'file:{path}?mode=ro', uri=True) as db:
                for row in db.execute('SELECT account,occurrence,status,finished,exit_code,log FROM runs ORDER BY started DESC LIMIT 10'):
                    print(row)
                due = occurrence(cfg)
                if due:
                    for a in cfg['accounts']:
                        if not a['enabled']:
                            continue
                        row = db.execute('SELECT status FROM runs WHERE account=? AND occurrence=?', (a['name'], due)).fetchone()
                        if not row or row[0] != 'succeeded':
                            print(f'{a["name"]}: today\'s due slot has no confirmed success')
        else:
            print('No execution ledger yet; scheduled execution is unverified.')
    elif action == 'install':
        if any(account['enabled'] for account in cfg['accounts']):
            binary(cfg)
        (ROOT / 'work').mkdir(exist_ok=True)
        if not os.access(ROOT / 'src/wake.sh', os.X_OK):
            raise ValueError('src/wake.sh is not executable')
        data = rendered().encode()
        target.parent.mkdir(parents=True, exist_ok=True)
        install(target, domain, service, data)
        import power_schedule
        print(scheduling.display(cfg))
        print(power_schedule.sync(cfg)['message'])
        print(f'Installed daily at {", ".join(scheduling.times(cfg))} {cfg["target_timezone"]}; checked every 60 seconds.')
    elif action == 'remove':
        if subprocess.run(['launchctl', 'print', service], capture_output=True).returncode == 0:
            subprocess.run(['launchctl', 'bootout', service], check=True)
        target.unlink(missing_ok=True)
        print('Job removed; credentials, ledger, backups and logs preserved. Power events unchanged.')
    elif action in ('power-plan', 'power-install'):
        return 0 if report['synced'] else 1
    return 0


def login(name):
    cfg = config()
    account = next((a for a in cfg['accounts'] if a['name'] == name), None)
    if not account or not account.get('codex_home'):
        raise ValueError('login requires a configured isolated account alias')
    home = Path(account['codex_home'])
    home.mkdir(parents=True, exist_ok=True, mode=0o700)
    home.chmod(0o700)
    env, flags = auth_environment(account)
    print(f'Sign in to the intended account for alias {name}. No credentials will be printed.')
    return subprocess.run([binary(cfg), *flags, 'login'], env=env).returncode


def manage_agy(action):
    cfg = config()
    plan = agy_wake.settings(cfg)
    if action == 'agy-preview':
        report = [{**target.summary(), **agy_wake.invoke(ROOT, 'preview', target)} for target in plan.targets]
    else:
        now = dt.datetime.now(dt.timezone.utc)
        next_target = scheduling.next_target(cfg, now)
        history = agy_wake.history(ROOT)
        report = {'enabled': plan.enabled, 'only_slot': plan.only_slot or None,
                  'next_scheduled_slot': next_target.isoformat(timespec='minutes') if next_target else None,
                  'targets': [target.summary() for target in plan.targets], 'records': history}
        if plan.enabled and plan.only_slot:
            slot = dt.datetime.fromisoformat(plan.only_slot)
            records = [row for row in history if row['slot'] == plan.only_slot]
            if records:
                report['pilot_state'] = 'running' if any(row['status'] == 'running' for row in records) else 'recorded'
            elif not any(value.isoformat(timespec='minutes') == plan.only_slot
                         for value in scheduling.targets_today(cfg, slot)):
                report['pilot_state'] = 'disabled_or_rescheduled'
            elif now < slot:
                report['pilot_state'] = 'waiting'
            else:
                report['pilot_state'] = 'due' if occurrence(cfg, now) == plan.only_slot else 'missed'
    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['run', 'render', 'install', 'status', 'remove', 'login', 'power-plan',
                                           'power-install', 'agy-preview', 'agy-status'])
    parser.add_argument('--manual', action='store_true', help='send an explicit test independently of the daily slot')
    parser.add_argument('--account')
    parser.add_argument('--run-id', help='idempotency key for a manual test')
    args = parser.parse_args()
    try:
        if args.action == 'run':
            return run('manual' if args.manual else 'scheduled', args.account, args.run_id)
        if args.action == 'login':
            return login(args.account)
        if args.action.startswith('agy-'):
            with signals():
                return manage_agy(args.action)
        return manage(args.action)
    except Cancelled as error:
        print(error, file=sys.stderr)
        return 130
    except (OSError, ValueError, RuntimeError, sqlite3.Error, subprocess.SubprocessError) as error:
        print(f'Error: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())

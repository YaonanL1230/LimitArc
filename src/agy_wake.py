"""Schedule isolated Antigravity requests and keep their verification evidence."""
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
from app_identifiers import BUNDLE_ID
import random
import re
import shutil
import sqlite3
import stat
import subprocess
import tempfile
import threading
import time
import uuid

import scheduling
from runtime import (
    Cancelled, Ledger, atomic_write, execute, file_stamp, locked, make_action_token,
    prune_run_dirs, resolve_run_folder, signals, sqlite_stamp, stamp, valid_action_token,
)

_CACHE_LOCK = threading.Lock()
_PREFS_CACHE = {}
_MODELS_CACHE = {}
_TODAY_CACHE = {}


DATABASE = '.local/state/agy-runs.sqlite3'
PREFS = '.local/state/agy-wake-prefs.json'
MODELS_CACHE = '.local/state/agy-models-cache.json'
RUNS = 'work/agy-runs'
TARGET_TIMEOUT = 210
MAX_ACCOUNTS = 1
CURRENT_ACCOUNT_ID = 'current'
MAX_OUTPUT = 64 * 1024
INSTALLED_APP = Path('/Applications/LimitArc.app')
SCHEDULED_INITIAL_JITTER_SECONDS = (5.0, 25.0)
SCHEDULED_POOL_JITTER_SECONDS = (4.0, 12.0)
JITTER_DEADLINE_RESERVE_SECONDS = 60.0

DEFAULT_MODELS = {
    'gemini': 'gemini-4-hydrogen-low',
    'claude_gpt': 'claude-sonnet-5-5-low',
}
POOL_ORDER = ('gemini', 'claude_gpt')
_MODEL_SLUG_RE = re.compile(r'[a-z][a-z0-9.-]{0,79}')
_ANSI_RE = re.compile(r'\x1b\[[0-9;]*m')
POOL_TITLES = {
    'gemini': 'Gemini',
    'claude_gpt': 'Claude / GPT',
}
REASON_LABELS = {
    'window_already_active': '窗口已开启',
    'quota_exhausted': '额度不足',
    'quota_unavailable': '额度不可读',
    'authentication_required': '登录失效',
    'access_denied': '无访问权限',
    'provider_restricted': '服务商限制，已暂停自动请求',
    'rate_limited': '服务商限流，冷却中',
    'request_in_progress': '同一账号已有请求在运行',
    'protection_unavailable': '无法读取或保存账号保护状态',
    'agy_unavailable': 'CLI 不可用',
    'unsupported_agy_version': 'CLI 版本过旧',
    'model_unavailable': '模型不可用',
    'model_list_failed': '模型列表读取失败',
    'model_pool_mismatch': '模型池不匹配',
    'saved_account_access': '账号凭据待授权',
    'identity_mismatch': '账号身份不匹配',
    'timeout': '请求超时',
    'network_error': '网络异常',
    'batch_deadline': '超出总时限',
    'helper_unavailable': '唤醒助手未安装',
    'helper_timeout_or_interrupted': '执行超时或中断',
    'helper_result_unavailable': '结果无法解析',
    'completion_unverified': '响应未通过校验',
    'unexpected_tool_step': '触发了非预期工具调用',
    'request_failed': '请求返回错误',
}
RETRYABLE_REASONS = {
    'quota_unavailable', 'authentication_required', 'agy_unavailable', 'model_list_failed',
    'saved_account_access', 'timeout', 'network_error', 'batch_deadline', 'helper_unavailable',
    'helper_io_failed', 'request_failed', 'preflight_failed',
}


@dataclass(frozen=True)
class Target:
    account_id: str
    pool: str
    model: str

    @property
    def key(self):
        return hashlib.sha256(self.account_id.encode()).hexdigest() + ':' + self.pool

    def summary(self):
        return {'account': self.key[:12], 'pool': self.pool, 'model': self.model}


@dataclass(frozen=True)
class Settings:
    enabled: bool
    targets: tuple[Target, ...]
    only_slot: str


def settings(cfg):
    value = cfg.get('agy_wake', {})
    if not isinstance(value, dict) or value.keys() - {'enabled', 'targets', 'only_slot'}:
        raise ValueError('agy_wake accepts enabled, targets and only_slot')
    enabled = value.get('enabled', False)
    targets = value.get('targets', [])
    if type(enabled) is not bool or not isinstance(targets, list) or len(targets) > MAX_ACCOUNTS * len(POOL_ORDER):
        raise ValueError('agy_wake requires boolean enabled and a valid target list')
    selected, accounts, pairs = [], set(), set()
    for item in targets:
        if not isinstance(item, dict) or item.keys() != {'account_id', 'pool', 'model'}:
            raise ValueError('Each agy target requires account_id, pool and model')
        subject, pool, model = (item[k] for k in ('account_id', 'pool', 'model'))
        if (not isinstance(subject, str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,128}', subject)
                or pool not in ('gemini', 'claude_gpt')
                or not isinstance(model, str) or not re.fullmatch(r'[a-z][a-z0-9.-]{0,79}', model)):
            raise ValueError('Invalid agy account ID, model pool or model slug')
        if (subject, pool) in pairs:
            raise ValueError('Configure one agy model per account and pool')
        accounts.add(subject)
        pairs.add((subject, pool))
        selected.append(Target(subject, pool, model))
    if len(accounts) > MAX_ACCOUNTS or (enabled and not targets):
        raise ValueError('Enable agy with at least one saved account')

    only_slot = value.get('only_slot', '')
    if only_slot:
        try:
            date = datetime.fromisoformat(only_slot)
        except (TypeError, ValueError) as error:
            raise ValueError('agy_wake.only_slot must be an offset-bearing ISO timestamp') from error
        if date.tzinfo is None or date.isoformat(timespec='minutes') != only_slot:
            raise ValueError('agy_wake.only_slot must use minute precision with an offset')
    elif not isinstance(only_slot, str):
        raise ValueError('agy_wake.only_slot must be a string')
    return Settings(enabled, tuple(selected), only_slot)


def account_protection_reason(root, account_id):
    # With enrolled profiles the Swift helper resolves the live Keychain revision.
    # This local-only check also runs before claiming a slot in the ledger.
    profiles_path = root / '.local/antigravity-accounts/profiles.json'
    if profiles_path.exists() or profiles_path.is_symlink():
        try:
            helper_path = helper(root)
        except FileNotFoundError:
            return 'helper_unavailable'
        try:
            probe = subprocess.run([str(helper_path), 'protection', str(root), account_id, 'gemini', ''],
                                   capture_output=True, timeout=8, check=True)
            status = json.loads(probe.stdout)
        except (OSError, subprocess.SubprocessError, ValueError):
            return 'protection_unavailable'
        if isinstance(status, dict):
            if status.get('status') == 'ready':
                return None
            if status.get('reason') in {'provider_restricted', 'rate_limited'}:
                return status['reason']
        return 'protection_unavailable'
    # The active CLI has no saved profile. Older plans may carry an account label.
    if account_id != CURRENT_ACCOUNT_ID:
        current = account_protection_reason(root, CURRENT_ACCOUNT_ID)
        if current:
            return current
    base = root / '.local/state/antigravity-restrictions' / account_id.encode().hex()
    marker = base.with_suffix('.lock')
    try:
        info = marker.lstat()
    except FileNotFoundError:
        pass
    else:
        if not stat.S_ISREG(info.st_mode):
            raise OSError('Invalid Antigravity account protection file')
        if info.st_size:
            return 'provider_restricted'
    try:
        expires = float(base.with_suffix('.retry-at').read_text(encoding='utf-8'))
    except FileNotFoundError:
        return None
    except ValueError as error:
        raise OSError('Invalid Antigravity cooldown deadline') from error
    if not math.isfinite(expires):
        raise OSError('Invalid Antigravity cooldown deadline')
    return 'rate_limited' if expires > time.time() else None


def _slot_records(db, slot):
    cursor = db.cursor()
    cursor.row_factory = sqlite3.Row
    return {row['account']: row for row in cursor.execute('SELECT * FROM runs WHERE occurrence=?', (slot,))}


def _deferred_preflight(root, row):
    if row['status'] != 'skipped' or row['attempts'] != 0:
        return False
    evidence = _load_evidence(root, row)
    return (evidence.get('attempted') is False and evidence.get('slot') == row['occurrence']
            and evidence.get('reason') in ('request_in_progress', 'rate_limited', 'protection_unavailable'))


def pending(root, plan, slot):
    if not slot or not plan.enabled or (plan.only_slot and plan.only_slot != slot):
        return False
    path = root / DATABASE
    rows = {}
    if path.exists():
        with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True, timeout=1) as db:
            if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='runs'").fetchone():
                rows = _slot_records(db, slot)
    for target in plan.targets:
        row = rows.get(target.key)
        if row is None or row['status'] == 'running' or _deferred_preflight(root, row):
            if not account_protection_reason(root, target.account_id):
                return True
    return False


def helper(root):
    for bundle in (INSTALLED_APP, root / 'exports/LimitArc.app'):
        path = bundle / 'Contents/Helpers/AntigravityWake'
        if not os.access(path, os.X_OK):
            continue
        try:
            with (bundle / 'Contents/Info.plist').open('rb') as source:
                info = plistlib.load(source)
        except (OSError, ValueError):
            continue
        if info.get('CFBundleIdentifier') == BUNDLE_ID and info.get('ProjectRoot') == str(root):
            return path
    raise FileNotFoundError('Build or install LimitArc to use its Antigravity wake helper.')


def invoke(root, action, target=None, timeout=TARGET_TIMEOUT):
    if target:
        try:
            if reason := account_protection_reason(root, target.account_id):
                return {'status': 'skipped', 'reason': reason, 'attempted': False}
        except OSError:
            return {'status': 'skipped', 'reason': 'protection_unavailable', 'attempted': False}
    command = [str(helper(root)), action, str(root)]
    if target:
        command += [target.account_id, target.pool, target.model]
    with tempfile.TemporaryFile() as capture:
        code = execute(command, os.environ.copy(), root, capture, timeout)
        if code == 124 or code < 0:
            return {'status': 'unknown', 'reason': 'helper_timeout_or_interrupted', 'attempted': action == 'run'}
        capture.seek(0)
        output = capture.read(MAX_OUTPUT + 1)
    if code == 0 and len(output) <= MAX_OUTPUT:
        try:
            result = json.loads(output)
            if isinstance(result, (list, dict)):
                return result
        except ValueError:
            pass
    return {'status': 'unknown', 'reason': 'helper_result_unavailable', 'attempted': action == 'run'}


def _verification_verdict(status, window):
    if status != 'succeeded':
        return 'inconclusive' if status in ('skipped', 'unknown') else 'failed'
    if window in ('advanced', 'appeared'):
        return 'passed'
    return 'failed' if window == 'unchanged' else 'inconclusive'


def _execute_target(root, ledger, target, occurrence, folder, deadline):
    result = {'status': 'unknown', 'reason': 'interrupted', 'attempted': True}
    transient_preflight = {'timeout', 'network_error', 'quota_unavailable', 'model_list_failed'}
    try:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            result = {'status': 'skipped', 'reason': 'batch_deadline', 'attempted': False}
        else:
            received = invoke(root, 'run', target, timeout=min(TARGET_TIMEOUT, remaining))
            if (isinstance(received, dict) and received.get('status') == 'skipped'
                    and not received.get('attempted') and received.get('reason') in transient_preflight):
                remaining_after = deadline - time.monotonic()
                if remaining_after >= 60:
                    pause = min(5.0, remaining_after - 50.0)
                    if pause > 0:
                        time.sleep(pause)
                    remaining = deadline - time.monotonic()
                    if remaining > 0:
                        received = invoke(root, 'run', target, timeout=min(TARGET_TIMEOUT, remaining))
            if isinstance(received, dict) and received.get('status') in ('succeeded', 'failed', 'skipped', 'unknown'):
                result = received
            else:
                result['reason'] = 'helper_result_unavailable'
    except Cancelled:
        result = {'status': 'unknown', 'reason': 'helper_timeout_or_interrupted', 'attempted': True}
        raise
    except FileNotFoundError:
        result = {'status': 'skipped', 'reason': 'helper_unavailable', 'attempted': False}
    except OSError:
        result = {'status': 'unknown', 'reason': 'helper_io_failed', 'attempted': True}
    finally:
        status = result['status']
        window = result.get('window', 'unverified')
        verdict = _verification_verdict(status, window)
        summary = {**result, **target.summary(), 'slot': occurrence, 'finished': stamp(), 'verification': verdict}
        (folder / 'result.json').write_text(json.dumps(summary, indent=2) + '\n')
        ledger.finish(target.key, occurrence, status, int(status not in ('succeeded', 'skipped')),
                      int(bool(result.get('attempted'))))
    return summary


def _sleep_jitter(bounds, deadline):
    low, high = bounds
    remaining = deadline - time.monotonic() - JITTER_DEADLINE_RESERVE_SECONDS
    if remaining <= 0:
        return 0.0
    delay = min(random.uniform(low, high), remaining)
    if delay > 0:
        time.sleep(delay)
    return max(0.0, delay)


def batch_timeout(target_count):
    return max(360, min(1800, 180 * target_count))


def run_slot(root, plan, slot, jitter=False):
    """The daily runner holds its singleton lock and sleep assertion."""
    ledger = Ledger(root / DATABASE)
    deadline = time.monotonic() + batch_timeout(len(plan.targets))
    overall = 0
    executed_any = False
    try:
        records = _slot_records(ledger.db, slot)
        for target in plan.targets:
            previous = records.get(target.key)
            if previous is not None and not _deferred_preflight(root, previous):
                continue
            try:
                reason = account_protection_reason(root, target.account_id)
            except OSError:
                reason = 'protection_unavailable'
            if reason in ('request_in_progress', 'rate_limited', 'protection_unavailable'):
                continue
            folder = root / RUNS / uuid.uuid4().hex
            folder.mkdir(parents=True, mode=0o700)
            if previous is None:
                claimed = ledger.claim(target.key, slot, folder)
            else:
                # The singleton lock protects this evidence check; claim before invoking the helper.
                with ledger.db:
                    claimed = ledger.db.execute(
                        "UPDATE runs SET status='running', started=?, finished=NULL, exit_code=NULL, log=? "
                        "WHERE account=? AND occurrence=? AND status='skipped' AND attempts=0",
                        (stamp(), str(folder), target.key, slot),
                    ).rowcount == 1
            if not claimed:
                folder.rmdir()
                continue
            if jitter:
                _sleep_jitter(
                    SCHEDULED_POOL_JITTER_SECONDS if executed_any else SCHEDULED_INITIAL_JITTER_SECONDS,
                    deadline,
                )
            executed_any = True
            summary = _execute_target(root, ledger, target, slot, folder, deadline)
            status = summary['status']
            window = summary.get('window', 'unverified')
            verdict = summary['verification']
            print(f'agy {summary["account"]} {target.pool}: {status}, window {window}, verification {verdict}', flush=True)
            overall |= int(status in ('failed', 'unknown'))
    finally:
        ledger.close()
        prune_run_dirs(root / RUNS)
    return overall


def history(root, limit=20):
    path = root / DATABASE
    if not path.exists():
        return []
    with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True, timeout=1) as db:
        if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='runs'").fetchone():
            return []
        db.row_factory = sqlite3.Row
        rows = db.execute('SELECT * FROM runs ORDER BY started DESC, rowid DESC LIMIT ?', (limit,)).fetchall()
    entries = []
    for row in rows:
        evidence = _load_evidence(root, row)
        entries.append({**evidence, 'account': row['account'][:12], 'key': row['account'], 'slot': row['occurrence'],
                        'status': row['status'], 'started': row['started'], 'finished': row['finished']})
    return entries


def _resolve_run_folder(root, raw_log):
    return resolve_run_folder(root / RUNS, raw_log)


def _load_evidence(root, row):
    folder = _resolve_run_folder(root, row['log'])
    evidence = {}
    if folder is not None:
        try:
            evidence = json.loads((folder / 'result.json').read_text())
        except (OSError, ValueError):
            pass
    if not isinstance(evidence, dict) or evidence.get('status') != row['status']:
        return {}
    return evidence


def _target_label(target):
    pool_title = POOL_TITLES.get(target.pool, target.pool)
    return f'当前 CLI · {pool_title}'


def _key_label(key, plan):
    for target in plan.targets:
        if target.key == key:
            return f'{_target_label(target)} ({target.model})'
    _, _, pool = key.partition(':')
    return f'当前 CLI · {POOL_TITLES.get(pool, pool or "未知模型池")}'


def period_rows(root, cfg, time_str, now=None):
    target = scheduling.target_today({**cfg, 'target_time': time_str, 'target_times': [time_str], 'disabled_target_times': []}, now)
    slot = target.isoformat(timespec='minutes')
    path = root / DATABASE
    rows = {}
    if path.exists():
        with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True, timeout=1) as db:
            if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='runs'").fetchone():
                db.row_factory = sqlite3.Row
                for row in db.execute('SELECT * FROM runs WHERE occurrence=?', (slot,)):
                    data = dict(row)
                    data['evidence'] = _load_evidence(root, data)
                    rows[row['account']] = data
                if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='agy_wake_retries'").fetchone():
                    for row in db.execute('''SELECT r.*, t.source_occurrence FROM runs r JOIN agy_wake_retries t
                            ON r.account=t.account AND r.occurrence=t.occurrence
                            WHERE t.parent_occurrence=? ORDER BY r.started, r.rowid''', (slot,)):
                        data = dict(row)
                        data['evidence'] = _load_evidence(root, data)
                        data['retried'] = True
                        rows[row['account']] = data
    return target, slot, rows


def _row_outcome(row):
    if not row:
        return 'pending', '未执行'
    status = row.get('status')
    evidence = row.get('evidence') or {}
    reason = evidence.get('reason')
    window = evidence.get('window', 'unverified')
    if status == 'succeeded':
        if window == 'unchanged':
            return 'succeeded', '已执行 · 未重置'
        if row.get('retried'):
            return 'succeeded', '已执行 · 重试成功'
        return 'succeeded', '已执行'
    if status == 'running':
        return 'running', '执行中'
    if status == 'skipped':
        if reason == 'window_already_active':
            return 'succeeded', '窗口已开启'
        return 'failed', REASON_LABELS.get(reason, '已跳过')
    if status == 'failed':
        return 'failed', REASON_LABELS.get(reason, '执行失败')
    return 'unknown', REASON_LABELS.get(reason, '结果待确认')


def period_status(root, cfg, time_str, now=None):
    now = now or datetime.now(timezone.utc)
    plan = settings(cfg)
    target = scheduling.target_today({**cfg, 'target_time': time_str, 'target_times': [time_str], 'disabled_target_times': []}, now)
    slot = target.isoformat(timespec='minutes')
    details = f'{target:%Y-%m-%d} · {cfg["target_timezone"]} · {time_str}'

    def make(state, text, extra='', active_slot=True):
        return {'state': state, 'text': text, 'details': details + ('\n' + extra if extra else ''), 'activeSlot': active_slot}

    if not plan.enabled or not plan.targets:
        return make('disabled', '未启用', '尚未开启 Antigravity 自动唤醒。', active_slot=False)

    if plan.only_slot and plan.only_slot != slot:
        try:
            pilot_dt = datetime.fromisoformat(plan.only_slot)
            pilot_label = f'试运行 {pilot_dt:%m-%d %H:%M}'
        except ValueError:
            pilot_label = '未计划'
        return make('skipped', pilot_label if time_str == cfg['target_time'] else '未计划',
                    f'当前处于单次试运行模式，仅计划在 {plan.only_slot} 执行。切换下方自动唤醒开关可改为每日定时运行。',
                    active_slot=False)

    try:
        _, _, rows = period_rows(root, cfg, time_str, now)
    except sqlite3.Error:
        return make('unknown', '状态不可用', '暂时无法读取 Antigravity 执行记录。')

    outcomes = []
    lines = []
    for item in plan.targets:
        row = rows.get(item.key)
        state, label = _row_outcome(row)
        outcomes.append((state, label, row))
        lines.append(f'{_target_label(item)}: {label}')
    extra = '\n'.join(lines)

    states = [o[0] for o in outcomes]
    labels = [o[1] for o in outcomes]
    done = states.count('succeeded')
    if done == len(plan.targets):
        if all(lbl == '窗口已开启' for lbl in labels):
            text = '窗口已开启'
        elif '已执行 · 未重置' in labels:
            text = '已执行 · 未重置'
        elif any((o[2] or {}).get('retried') for o in outcomes):
            text = '已执行 · 重试成功'
        else:
            text = '已执行'
        return make('succeeded', text, extra)
    if 'running' in states:
        return make('running', '执行中', extra)
    if 'failed' in states:
        first_fail = next(lbl for st, lbl, _ in outcomes if st == 'failed')
        return make('failed', first_fail, extra)
    if 'unknown' in states:
        return make('unknown', '结果待确认', extra)
    if done:
        return make('partial', f'部分完成 {done}/{len(plan.targets)}', extra)
    return make('pending', '未到点' if now < target else '待执行', extra)


def today_status(root, cfg, now=None):
    now = now or datetime.now(timezone.utc)
    periods = cfg.get('target_times', [cfg['target_time']])
    disabled_times = set(cfg.get('disabled_target_times', []))
    plan = settings(cfg)
    day_targets = [scheduling.target_today({**cfg, 'target_time': t}, now) for t in periods]
    day_key = day_targets[0].date().isoformat() if day_targets else ''
    due_mask = tuple(now >= t for t in day_targets)
    db_stamp = sqlite_stamp(root / DATABASE)
    cache_key = (
        str(root), db_stamp, plan, tuple(periods),
        tuple(sorted(disabled_times)), cfg['target_timezone'], day_key, due_mask,
    )
    with _CACHE_LOCK:
        cached = _TODAY_CACHE.get(cache_key)
    if cached is not None:
        return {**cached, 'periods': [dict(p) for p in cached['periods']]}
    results = []
    for time_str, target_dt in zip(periods, day_targets):
        if not scheduling.exists(target_dt):
            res = {'state': 'skipped', 'text': '已跳过', 'details': f'{time_str} · 当地时钟跳过此时段', 'activeSlot': False}
        elif time_str in disabled_times:
            res = {'state': 'skipped', 'text': '已跳过', 'details': f'{time_str} · 时段已停用', 'activeSlot': False}
        else:
            res = period_status(root, cfg, time_str, now=now)
        results.append({'time': time_str, 'state': res['state'], 'text': res['text'],
                        'details': res['details'], '_active': res.get('activeSlot', True)})

    active = [r for r in results if r['_active']]
    done = sum(r['state'] == 'succeeded' for r in active)
    if not active:
        state = 'disabled'
    else:
        state = next((s for s in ('failed', 'unknown', 'running') if any(r['state'] == s for r in active)),
                     'succeeded' if done == len(active) else 'partial' if done else 'pending')
    public_periods = [{k: v for k, v in r.items() if k != '_active'} for r in results]
    header_note = '按目标时区的今日 Antigravity 唤醒统计；所有已启用模型池完成唤醒（或窗口已在运行）计为完成。'
    if plan.enabled and plan.only_slot:
        header_note += f'\n当前单次试运行时间：{plan.only_slot}'
    result = {
        'state': state,
        'text': f'今日完成 {done}/{len(active)}',
        'completed': done,
        'total': len(active),
        'details': header_note + '\n' + '\n\n'.join(r['details'] for r in public_periods),
        'periods': public_periods,
    }
    with _CACHE_LOCK:
        if len(_TODAY_CACHE) >= 16:
            _TODAY_CACHE.clear()
        _TODAY_CACHE[cache_key] = {**result, 'periods': [dict(p) for p in result['periods']]}
    return result


def _read_prefs(root):
    path = root / PREFS
    st = file_stamp(path)
    if st is None:
        return {}
    key = (str(path), st)
    with _CACHE_LOCK:
        cached = _PREFS_CACHE.get(key)
    if cached is not None:
        return json.loads(cached)
    if not path.is_file():
        return {}
    try:
        raw = path.read_text()
        data = json.loads(raw)
        if isinstance(data, dict):
            with _CACHE_LOCK:
                if len(_PREFS_CACHE) >= 8:
                    _PREFS_CACHE.clear()
                _PREFS_CACHE[key] = raw
            return data
        return {}
    except (OSError, ValueError):
        return {}


def _write_prefs(root, data):
    atomic_write(root / PREFS, (json.dumps(data, ensure_ascii=False, indent=2) + '\n').encode())


def pool_for_model(slug):
    cleaned = str(slug or '').strip()
    if not _MODEL_SLUG_RE.fullmatch(cleaned):
        return None
    if cleaned.startswith('gemini-') and 'orchestrator' not in cleaned:
        return 'gemini'
    if cleaned.startswith(('claude-', 'gpt-')):
        return 'claude_gpt'
    return None


def parse_models_output(text):
    models = []
    seen = set()
    for raw_line in str(text or '').splitlines():
        line = _ANSI_RE.sub('', raw_line).strip()
        if not line or line.lower().startswith('fetching '):
            continue
        if '\t' in line:
            parts = [part.strip() for part in line.split('\t', 1)]
        else:
            parts = re.split(r'\s{2,}', line, maxsplit=1)
        if not parts:
            continue
        slug = parts[0].strip()
        if slug in seen:
            continue
        pool = pool_for_model(slug)
        if pool is None:
            continue
        label = (parts[1].strip() if len(parts) > 1 else '') or slug
        seen.add(slug)
        models.append({'slug': slug, 'label': label, 'pool': pool})
    return models


def lightest_model(models, pool):
    candidates = [
        (index, item)
        for index, item in enumerate(models or ())
        if isinstance(item, dict) and (item.get('pool') or pool_for_model(item.get('slug'))) == pool
    ]
    if not candidates:
        return None

    def rank(entry):
        index, item = entry
        slug = str(item.get('slug') or '').lower()
        label = str(item.get('label') or '').lower()
        tokens = set(re.split(r'[-_.\s]+', slug))
        if tokens & {'hydrogen', 'flash', 'lite', 'mini', 'nano', 'haiku', 'spark', 'small'}:
            model_tier = 0
        elif tokens & {'carbon', 'sonnet', 'oss', 'balanced'}:
            model_tier = 1
        elif tokens & {'neon', 'argon', 'opus', 'ultra', 'pro'}:
            model_tier = 3
        else:
            model_tier = 2
        if tokens & {'minimal', 'none', 'low'}:
            effort_rank = 0
        elif 'medium' in tokens:
            effort_rank = 1
        elif 'high' in tokens:
            effort_rank = 3
        elif tokens & {'xhigh', 'max', 'ultra'}:
            effort_rank = 4
        else:
            effort_rank = 2
        legacy = 1 if ('legacy' in label or 'gemini-3.' in slug) else 0
        return (model_tier, effort_rank, legacy, index)

    _, picked = min(candidates, key=rank)
    return picked.get('slug')


def _read_models_cache(root):
    path = root / MODELS_CACHE
    st = file_stamp(path)
    if st is None:
        return {'updatedAt': None, 'models': []}
    key = (str(path), st)
    with _CACHE_LOCK:
        cached = _MODELS_CACHE.get(key)
    if cached is not None:
        return {
            'updatedAt': cached['updatedAt'],
            'models': list(cached['models']),
            'recommendedModels': dict(cached['recommendedModels']),
        }
    if not path.is_file():
        return {'updatedAt': None, 'models': []}
    try:
        payload = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return {'updatedAt': None, 'models': []}
    if not isinstance(payload, dict):
        return {'updatedAt': None, 'models': []}
    raw_models = payload.get('models') if isinstance(payload.get('models'), list) else []
    models = []
    for item in raw_models:
        if not isinstance(item, dict):
            continue
        slug = str(item.get('slug') or '').strip()
        pool = item.get('pool') or pool_for_model(slug)
        if pool not in POOL_ORDER or not _MODEL_SLUG_RE.fullmatch(slug):
            continue
        models.append({
            'slug': slug,
            'label': str(item.get('label') or slug).strip(),
            'pool': pool,
        })
    updated_at = payload.get('updatedAt')
    models_tuple = tuple(models)
    rec = {pool: lightest_model(models_tuple, pool) or DEFAULT_MODELS[pool] for pool in POOL_ORDER}
    result = {
        'updatedAt': updated_at if isinstance(updated_at, str) and updated_at else None,
        'models': models_tuple,
        'recommendedModels': rec,
    }
    with _CACHE_LOCK:
        if len(_MODELS_CACHE) >= 8:
            _MODELS_CACHE.clear()
        _MODELS_CACHE[key] = result
    return {'updatedAt': result['updatedAt'], 'models': list(result['models']), 'recommendedModels': dict(rec)}


def cached_models(root):
    return _read_models_cache(root)['models']


def recommended_models(root, models=None):
    source = cached_models(root) if models is None else models
    return {pool: lightest_model(source, pool) or DEFAULT_MODELS[pool] for pool in POOL_ORDER}


def _resolve_agy_binary(agy_bin='agy'):
    if os.path.isabs(agy_bin) or '/' in str(agy_bin):
        path = Path(agy_bin).expanduser()
        return str(path) if os.access(path, os.X_OK) else None
    found = shutil.which(agy_bin)
    if found:
        return found
    for candidate in (Path('/opt/homebrew/bin/agy'), Path('/usr/local/bin/agy'), Path.home() / '.local/bin/agy'):
        if os.access(candidate, os.X_OK):
            return str(candidate)
    return None


def refresh_models_cache(root, agy_bin='agy', timeout=30):
    resolved = _resolve_agy_binary(agy_bin)
    if not resolved:
        raise FileNotFoundError('未找到 Antigravity CLI（agy）。')
    proc = subprocess.run([resolved, 'models'], capture_output=True, text=True, timeout=timeout, check=False)
    output = proc.stdout or proc.stderr or ''
    models = parse_models_output(output)
    if proc.returncode != 0 or not models:
        detail = (proc.stderr or proc.stdout or '').strip() or f'exit {proc.returncode}'
        raise ValueError(f'无法获取 Antigravity 模型列表：{detail}')
    updated_at = stamp()
    payload = {'updatedAt': updated_at, 'models': models}
    atomic_write(root / MODELS_CACHE, (json.dumps(payload, ensure_ascii=False, indent=2) + '\n').encode())
    return {
        'updatedAt': updated_at,
        'models': models,
        'recommendedModels': recommended_models(root, models=models),
    }


def ui_snapshot(root, cfg, now=None):
    plan = settings(cfg)
    cache = _read_models_cache(root)
    prefs = _read_prefs(root)
    acct_prefs = prefs.get(CURRENT_ACCOUNT_ID) if isinstance(prefs.get(CURRENT_ACCOUNT_ID), dict) else {}
    saved_models = acct_prefs.get('models') if isinstance(acct_prefs.get('models'), dict) else {}
    configured = {
        pool: saved_models[pool]
        for pool in POOL_ORDER
        if isinstance(saved_models.get(pool), str) and saved_models[pool]
    }
    return {
        'enabled': plan.enabled,
        'onlySlot': plan.only_slot or None,
        'targets': [{'accountID': t.account_id, 'pool': t.pool, 'model': t.model} for t in plan.targets],
        'today': today_status(root, cfg, now=now),
        'models': cache['models'],
        'recommendedModels': cache.get('recommendedModels') or recommended_models(root, models=cache['models']),
        'configuredModels': configured,
        'modelsUpdatedAt': cache['updatedAt'],
    }


def _resolved_saved_models(root, plan, acct_prefs, recommended, account_id):
    raw_saved = acct_prefs.get('models') if isinstance(acct_prefs.get('models'), dict) else {}
    saved_models = {
        pool: raw_saved[pool]
        for pool in POOL_ORDER
        if isinstance(raw_saved.get(pool), str) and raw_saved[pool]
    }
    existing = {(t.account_id, t.pool): t.model for t in plan.targets}
    for pool in POOL_ORDER:
        if pool not in saved_models and (account_id, pool) in existing:
            if existing[(account_id, pool)] != recommended[pool]:
                saved_models[pool] = existing[(account_id, pool)]
    return saved_models


def set_pool_model(root, pool, model=None, account_id=CURRENT_ACCOUNT_ID):
    if pool not in POOL_ORDER:
        raise ValueError('无效的模型池名称。')
    if account_id is None:
        account_id = CURRENT_ACCOUNT_ID
    if not isinstance(account_id, str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,128}', account_id):
        raise ValueError('无效的 Antigravity 标识。')
    account_id = CURRENT_ACCOUNT_ID

    cleaned_model = str(model).strip() if model is not None else ''
    if cleaned_model:
        detected_pool = pool_for_model(cleaned_model)
        if detected_pool != pool:
            raise ValueError(f'模型 {cleaned_model} 不属于 {pool} 模型池。')
    else:
        cleaned_model = None

    import power_schedule
    import wake

    with locked(root / '.local/state/config.lock'):
        local_path = root / 'config/local.json'
        local = json.loads(local_path.read_text()) if local_path.exists() else {}
        cfg = wake.config()
        try:
            plan = settings(cfg)
        except ValueError:
            plan = Settings(False, (), '')
        prefs = _read_prefs(root)
        acct_prefs = prefs.get(account_id) if isinstance(prefs.get(account_id), dict) else {}
        recommended = recommended_models(root)
        saved_models = _resolved_saved_models(root, plan, acct_prefs, recommended, account_id)
        saved_pools = [p for p in (acct_prefs.get('pools') or []) if p in POOL_ORDER]

        if cleaned_model is not None:
            saved_models[pool] = cleaned_model
        else:
            saved_models.pop(pool, None)

        effective_model = saved_models.get(pool) or recommended[pool]
        if plan.targets:
            updated_targets = []
            for t in plan.targets:
                target_model = effective_model if (t.account_id == account_id and t.pool == pool) else t.model
                updated_targets.append({'account_id': t.account_id, 'pool': t.pool, 'model': target_model})
            updated_agy = {'enabled': plan.enabled, 'targets': updated_targets}
            if plan.only_slot:
                updated_agy['only_slot'] = plan.only_slot
            settings({'agy_wake': updated_agy})
            local['agy_wake'] = updated_agy
            wake.atomic_write(local_path, (json.dumps(local, indent=2) + '\n').encode())

        prefs[account_id] = {'pools': saved_pools or ['gemini'], 'models': saved_models}
        _write_prefs(root, prefs)

    fresh_cfg = wake.config()
    power_schedule.sync(fresh_cfg, backoff_seconds=3600)
    return ui_snapshot(root, fresh_cfg)


def set_wake_toggle(root, account_id=CURRENT_ACCOUNT_ID, enabled=True, pool=None):
    if account_id is None:
        account_id = CURRENT_ACCOUNT_ID
    if not isinstance(account_id, str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,128}', account_id):
        raise ValueError('无效的 Antigravity 标识。')
    if pool is not None and pool not in POOL_ORDER:
        raise ValueError('无效的模型池名称。')
    account_id = CURRENT_ACCOUNT_ID

    import power_schedule
    import wake

    with locked(root / '.local/state/config.lock'):
        local_path = root / 'config/local.json'
        local = json.loads(local_path.read_text()) if local_path.exists() else {}
        cfg = wake.config()
        try:
            plan = settings(cfg)
        except ValueError:
            plan = Settings(False, (), '')
        prefs = _read_prefs(root)
        acct_prefs = prefs.get(account_id) if isinstance(prefs.get(account_id), dict) else {}
        recommended = recommended_models(root)
        saved_models = _resolved_saved_models(root, plan, acct_prefs, recommended, account_id)
        saved_pools = [p for p in (acct_prefs.get('pools') or []) if p in POOL_ORDER]

        current_pools = [t.pool for t in plan.targets if t.account_id == account_id]

        if pool is not None:
            next_pools = [p for p in POOL_ORDER if (p in current_pools and (p != pool or enabled)) or (p == pool and enabled)]
            if next_pools:
                saved_pools = next_pools
        else:
            if enabled:
                next_pools = saved_pools or current_pools or ['gemini']
                saved_pools = next_pools
            else:
                if current_pools:
                    saved_pools = current_pools
                next_pools = []

        merged_targets = [
            {'account_id': account_id, 'pool': p, 'model': saved_models.get(p) or recommended[p]}
            for p in POOL_ORDER if p in next_pools
        ]
        updated_agy = {
            'enabled': bool(merged_targets),
            'targets': merged_targets,
        }
        # Validate before writing.
        settings({'agy_wake': updated_agy})
        local['agy_wake'] = updated_agy
        wake.atomic_write(local_path, (json.dumps(local, indent=2) + '\n').encode())
        prefs[account_id] = {'pools': saved_pools or ['gemini'], 'models': saved_models}
        _write_prefs(root, prefs)

    fresh_cfg = wake.config()
    power_schedule.sync(fresh_cfg, backoff_seconds=3600)
    return ui_snapshot(root, fresh_cfg)


def _format_sample(sample):
    if not isinstance(sample, dict):
        return None
    five = sample.get('fiveHourRemaining')
    weekly = sample.get('weeklyRemaining')
    parts = []
    if isinstance(five, (int, float)):
        parts.append(f'5h {five * 100:.0f}%')
    if isinstance(weekly, (int, float)):
        parts.append(f'每周 {weekly * 100:.0f}%')
    if sample.get('resetAt'):
        parts.append(f'重置 {sample["resetAt"]}')
    return ' · '.join(parts) if parts else None


def execution_details(root, cfg, time_str=None):
    plan = settings(cfg)
    if time_str is not None and time_str not in cfg.get('target_times', [cfg['target_time']]):
        raise ValueError('未知时段。')

    if time_str is None:
        rows = {}
        path = root / DATABASE
        if path.exists():
            with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True, timeout=1) as db:
                if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='runs'").fetchone():
                    db.row_factory = sqlite3.Row
                    for row in db.execute('SELECT * FROM runs ORDER BY started DESC, rowid DESC'):
                        if row['account'] not in rows:
                            data = dict(row)
                            data['evidence'] = _load_evidence(root, data)
                            rows[row['account']] = data
        parts = ['Antigravity 各模型池最近执行（含定时、重试及手动请求）']
    else:
        target, _, rows = period_rows(root, cfg, time_str)
        parts = [f'{target:%Y-%m-%d %H:%M} · {cfg["target_timezone"]} · Antigravity']

    targets_to_show = list(plan.targets)
    seen_keys = {t.key for t in targets_to_show}
    extra_keys = [k for k in rows if k not in seen_keys]

    if not targets_to_show and not extra_keys:
        parts.append('\n尚未配置 Antigravity 自动唤醒模型池。可在面板“定时与自动唤醒”中开启当前 CLI 的模型池开关。')
        return '\n'.join(parts)

    for item in targets_to_show:
        row = rows.get(item.key)
        parts.append(f'\n{_target_label(item)} ({item.model})')
        if not row:
            if not plan.enabled or time_str in cfg.get('disabled_target_times', []):
                parts.append('已跳过（当前定时已停用）')
            elif plan.only_slot and time_str is not None:
                parts.append(f'尚无执行记录（单次试运行计划：{plan.only_slot}）')
            else:
                parts.append('尚无执行记录')
            continue
        parts.extend(_format_row_details(root, row))

    for key in extra_keys:
        row = rows[key]
        parts.append('\n' + _key_label(key, plan))
        parts.extend(_format_row_details(root, row))

    return '\n'.join(parts)


def _format_row_details(root, row):
    lines = []
    _, label = _row_outcome(row)
    lines.append(f'结果：{label}')
    for key in ('occurrence', 'status', 'started', 'finished', 'attempts', 'exit_code'):
        lines.append(f'{key}: {row.get(key)}')
    if row.get('retried'):
        lines.append(f'重试来源：{row.get("source_occurrence")}')
    evidence = row.get('evidence') or {}
    if evidence.get('reason'):
        lines.append(f'原因：{REASON_LABELS.get(evidence["reason"], evidence["reason"])} ({evidence["reason"]})')
    if evidence.get('window'):
        lines.append(f'窗口核验：{evidence.get("window")} (verification: {evidence.get("verification", "n/a")})')
    before_text = _format_sample(evidence.get('before'))
    after_text = _format_sample(evidence.get('after') or evidence.get('firstAfter'))
    if before_text:
        lines.append(f'请求前额度：{before_text}')
    if after_text:
        lines.append(f'请求后额度：{after_text}')
    folder = _resolve_run_folder(root, row.get('log'))
    if folder is not None and (folder / 'result.json').is_file():
        lines.append('记录目录：' + str(folder))
    return lines


def wake_records(root, cfg):
    plan = settings(cfg)
    path = root / DATABASE
    parts = ['最近 30 条 Antigravity 唤醒记录（含定时、重试及手动执行）']
    if path.exists():
        with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True, timeout=1) as db:
            if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='runs'").fetchone():
                db.row_factory = sqlite3.Row
                for row in db.execute('SELECT * FROM runs ORDER BY started DESC, rowid DESC LIMIT 30'):
                    data = dict(row)
                    data['evidence'] = _load_evidence(root, data)
                    kind = '手动' if row['occurrence'].startswith('manual-') else '重试' if row['occurrence'].startswith('retry-') else '定时'
                    _, label = _row_outcome(data)
                    name = _key_label(row['account'], plan)
                    parts.append(f'{row["started"]} · {name} · {kind} · {label}\n{row["occurrence"]}')
    if len(parts) == 1:
        parts.append('暂无 Antigravity 唤醒执行记录。')
    parts.append('\n各模型池最近执行详情\n' + execution_details(root, cfg, None))
    return '\n\n'.join(parts)


def _is_retryable_row(row):
    if not row:
        return False
    status = row.get('status')
    if status == 'failed':
        return True
    if status == 'skipped':
        reason = (row.get('evidence') or {}).get('reason')
        return reason in RETRYABLE_REASONS
    return False


def _action_context(root, cfg, time_str=None, now=None):
    now = now or datetime.now(timezone.utc)
    plan = settings(cfg)
    rows, slot, target_dt = {}, None, None
    if time_str is not None:
        if time_str not in cfg.get('target_times', [cfg['target_time']]):
            raise ValueError('未知时段。')
        target_dt, slot, rows = period_rows(root, cfg, time_str, now)
    candidates = []
    for item in plan.targets:
        row = rows.get(item.key, {})
        reason = ''
        if not plan.enabled:
            reason = 'Antigravity 自动唤醒已关闭'
        elif time_str in cfg.get('disabled_target_times', []):
            reason = '此时段已停用'
        elif time_str is not None and plan.only_slot and plan.only_slot != slot:
            reason = f'单次试运行仅针对 {plan.only_slot}'
        elif time_str is not None and target_dt > now:
            reason = '此时段尚未到点'
        elif time_str is not None and not _is_retryable_row(row):
            state, label = _row_outcome(row) if row else ('pending', '没有可重试的失败记录')
            reason = '已完成或窗口已开启，无需重试' if state == 'succeeded' else (
                '正在执行，不重复发送请求' if state == 'running' else
                '结果不确定，不能安全重试' if state == 'unknown' else label
            )
        candidates.append({'target': item, 'source': row, 'reason': reason})
    identity_payload = {
        'slot': slot,
        'enabled': plan.enabled,
        'targets': [
            (c['target'].account_id, c['target'].pool, c['target'].model, c['reason'],
             {k: c['source'].get(k) for k in ('occurrence', 'status', 'started', 'log')})
            for c in candidates
        ],
    }
    digest = hashlib.sha256(json.dumps(identity_payload, sort_keys=True).encode()).hexdigest()
    return plan, slot, candidates, digest


def _preflight_target(root, item):
    preview = invoke(root, 'preview', item, timeout=30)
    status = preview.get('status')
    sample_text = _format_sample(preview.get('before'))
    if status == 'ready':
        note = (sample_text + f' · 模型 {item.model} 就绪') if sample_text else f'模型 {item.model} 就绪'
        return True, note
    reason = preview.get('reason') or 'preflight_failed'
    label = REASON_LABELS.get(reason, reason)
    if reason == 'window_already_active':
        note = (sample_text + '；当前 5 小时窗口已在运行，无需额外消耗请求') if sample_text else '当前 5 小时窗口已在运行，无需发送请求'
        return False, note
    note = f'{label}（未发送请求）' + (f' · {sample_text}' if sample_text else '')
    return False, note


def wake_preview(root, cfg, time_str=None):
    title = (time_str + (' 早间唤醒' if time_str < '10:00' else ' 午间唤醒' if time_str < '15:00' else ' 定时唤醒') + ' · Antigravity') if time_str else '手动运行 Antigravity 唤醒'
    details = ['只对满足条件且 5 小时窗口尚未开启的模型池发送最小请求（禁用工具与 AI 积分回退）；预览阶段不发送任何模型提示词。']
    checks = []
    show_action = time_str is None
    token = ''
    budget = None
    try:
        with locked(root / '.local/state/run.lock'):
            plan, slot, candidates, digest = _action_context(root, cfg, time_str)
            budget = batch_timeout(sum(not c['reason'] for c in candidates))
            if not candidates:
                details.append('尚未启用任何 Antigravity 自动唤醒模型池。请先在“定时与自动唤醒”中开启当前 CLI 的自动唤醒。')
            else:
                show_action = show_action or any(_is_retryable_row(c['source']) for c in candidates)
                token = make_action_token(digest, bool(time_str))
                # Both pools share the active login's nonblocking request lock.
                for candidate in candidates:
                    item, reason = candidate['target'], candidate['reason']
                    allowed, quota_note = _preflight_target(root, item) if not reason else (False, '')
                    checks.append({'name': item.key[:12], 'eligible': allowed, 'reason': reason or quota_note})
                    details.append(f'{_target_label(item)} ({item.model})\n{reason or quota_note}')
    except BlockingIOError:
        details.append('已有唤醒任务正在执行，请等待结束后再查看条件。')

    if time_str:
        state_text = '此时段已停用' if time_str in cfg.get('disabled_target_times', []) else period_status(root, cfg, time_str)['text']
        details.insert(0, state_text)
        details.append('\n执行详情与核验记录\n' + execution_details(root, cfg, time_str))
    else:
        details.append('\n手动运行用于测试或按需开启 5 小时窗口，不计入今日定时时段。')
    return {
        'title': title,
        'time': time_str,
        'token': token,
        'canRun': any(c['eligible'] for c in checks),
        'showAction': show_action,
        'details': '\n\n'.join(details),
        'accounts': checks,
        'executionBudgetSeconds': budget,
    }


def wake_execute(root, cfg, time_str=None, token=None):
    state_dir = root / '.local/state'
    state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    results = []
    try:
        with locked(state_dir / 'run.lock'), signals():
            plan, slot, candidates, digest = _action_context(root, cfg, time_str)
            if not valid_action_token(digest, token, bool(time_str)):
                return {'title': '未执行 Antigravity 唤醒', 'details': '模型池配置或时段记录已变化，请重新打开详情检查条件。', 'sent': 0}
            token = token or make_action_token(digest, False)
            occurrence = 'retry-' + token[:24] if time_str else 'manual-' + token
            db_path = root / DATABASE
            ledger = Ledger(db_path)
            active_count = sum(not c['reason'] for c in candidates)
            deadline = time.monotonic() + batch_timeout(active_count)
            try:
                for candidate in candidates:
                    item, reason = candidate['target'], candidate['reason']
                    label = f'{_target_label(item)} ({item.model})'
                    if not reason and ledger.db.execute(
                        'SELECT 1 FROM runs WHERE account=? AND occurrence=?', (item.key, occurrence)
                    ).fetchone():
                        reason = '此操作已有执行记录，不重复发送请求'
                    if not reason and time.monotonic() >= deadline:
                        reason = '本次操作已达到总时限，未发送请求'
                    if reason:
                        results.append({'label': label, 'status': 'skipped', 'attempted': 0, 'note': reason, 'outcome': '未发送请求'})
                        continue

                    folder = root / RUNS / uuid.uuid4().hex
                    folder.mkdir(parents=True, mode=0o700)
                    if not ledger.claim(item.key, occurrence, folder):
                        folder.rmdir()
                        results.append({'label': label, 'status': 'skipped', 'attempted': 0, 'note': '已有相同执行记录', 'outcome': '未发送请求'})
                        continue

                    if time_str and slot and candidate['source'].get('occurrence'):
                        ledger.db.execute('''CREATE TABLE IF NOT EXISTS agy_wake_retries(
                            account TEXT, occurrence TEXT, parent_occurrence TEXT, source_occurrence TEXT,
                            PRIMARY KEY(account, occurrence))''')
                        ledger.db.execute('INSERT OR IGNORE INTO agy_wake_retries VALUES(?,?,?,?)',
                                          (item.key, occurrence, slot, candidate['source']['occurrence']))
                        ledger.db.commit()

                    summary = _execute_target(root, ledger, item, occurrence, folder, deadline)
                    status = summary['status']
                    window = summary.get('window', 'unverified')
                    verdict = summary['verification']
                    attempted = int(bool(summary.get('attempted')))
                    _, outcome_label = _row_outcome({'status': status, 'evidence': summary, 'retried': bool(time_str)})
                    after_sample = _format_sample(summary.get('after') or summary.get('firstAfter') or summary.get('before'))
                    results.append({
                        'label': label,
                        'status': status,
                        'attempted': attempted,
                        'note': after_sample or '',
                        'outcome': f'{outcome_label} · 窗口核验 {window} ({verdict})',
                    })
            finally:
                ledger.close()
                prune_run_dirs(root / RUNS)
    except BlockingIOError:
        return {'title': '未执行 Antigravity 唤醒', 'details': '已有唤醒任务正在执行，未发送重复请求。', 'sent': 0}

    sent = sum(r['attempted'] for r in results)
    lines = ['请求完成状态与 Google 服务端 5 小时窗口核验分别记录。']
    for item in results:
        detail_lines = [f'{item["label"]}：{item["outcome"]}']
        if item['note']:
            detail_lines.append(item['note'])
        lines.append('\n'.join(detail_lines))
    return {
        'title': 'Antigravity 重试唤醒结果' if time_str else 'Antigravity 手动唤醒结果',
        'details': '\n\n'.join(lines),
        'sent': sent,
    }

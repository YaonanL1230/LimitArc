"""Read-only local Codex usage summary derived from Codex SQLite logs."""
from bisect import bisect_left, bisect_right
from contextlib import ExitStack, closing
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import threading
import time

from runtime import atomic_write, sqlite_stamp


TARGET = 'codex_http_client::client'
HTTP_EVENT = 'api.path="/responses"}: Request '
HTTP_RESULT = re.compile(r'^Request (completed|failed) method=POST url=(\S+) (status|is_timeout)=(\S+)')
TURN_ID = re.compile(r'\bturn\.id="([^"]+)"')
TOKEN_PATTERNS = {
    'input': re.compile(r'\binput_tokens[=:]\s*(\d+)'),
    'output': re.compile(r'\boutput_tokens[=:]\s*(\d+)'),
    'total': re.compile(r'\btotal_tokens[=:]\s*(\d+)'),
}

_CACHE_VERSION = 2
_USAGE_ROWS = """(target = ? OR instr(feedback_log_body, 'total_tokens') > 0
                  OR instr(feedback_log_body, 'input_tokens') > 0
                  OR instr(feedback_log_body, 'output_tokens') > 0)"""
_CACHE_LOCK = threading.Lock()
_INDEX_CACHE = {}
_RESULT_CACHE = {}


def _open_read_only(database):
    return closing(sqlite3.connect(Path(database).resolve().as_uri() + '?mode=ro', uri=True, timeout=0.2))


def default_database():
    home = Path(os.environ.get('CODEX_HOME') or Path.home() / '.codex').expanduser()
    return home / 'logs_2.sqlite'


def _disk_cache_path():
    return Path(__file__).resolve().parent.parent / '.local/state/usage-stats-cache.json'


def _short_hash(text):
    return hashlib.blake2b(text.encode('utf-8', 'replace'), digest_size=8).hexdigest()


def _parse_row(ts, thread_id, target, body):
    if not isinstance(ts, (int, float)):
        return None
    body = body or ''
    is_req = 0
    succeeded = 0
    t_hash = None
    turn_hash = None
    if target == TARGET:
        prefix, _, message = body.partition('}: ')
        if not prefix.endswith('api.path="/responses"'):
            return None
        match = HTTP_RESULT.match(message)
        if not match:
            return None
        action, _url, field, value = match.groups()
        if action == 'failed' and 'cancel' in message.lower():
            return None
        is_req = 1
        if action == 'completed' and field == 'status' and value.isdigit() and 200 <= int(value) < 300:
            succeeded = 1
        if thread_id:
            t_hash = _short_hash(str(thread_id))
        tmatch = TURN_ID.search(prefix)
        if tmatch:
            turn_hash = _short_hash(f'{thread_id or ""}\0{tmatch.group(1)}')

    has_tokens = 0
    in_val = 0
    out_val = 0
    tot_val = 0
    if any(field + '_tokens' in body for field in TOKEN_PATTERNS):
        inp = TOKEN_PATTERNS['input'].search(body)
        out = TOKEN_PATTERNS['output'].search(body)
        tot = TOKEN_PATTERNS['total'].search(body)
        if inp or out or tot:
            has_tokens = 1
            in_val = int(inp.group(1)) if inp else 0
            out_val = int(out.group(1)) if out else 0
            tot_val = int(tot.group(1)) if tot else (in_val + out_val)

    if not is_req and not has_tokens:
        return None
    return (ts, is_req, succeeded, t_hash, turn_hash, has_tokens, in_val, out_val, tot_val)


def _load_disk_index(cache_path, dev, ino):
    try:
        raw = json.loads(cache_path.read_text(encoding='utf-8'))
        if (isinstance(raw, dict) and raw.get('v') == _CACHE_VERSION
                and raw.get('dev') == dev and raw.get('ino') == ino
                and isinstance(raw.get('last_rowid'), int)
                and isinstance(raw.get('events'), list)):
            events = [tuple(e) for e in raw['events']]
            return {
                'dev': dev,
                'ino': ino,
                'stamp': None,
                'last_rowid': raw['last_rowid'],
                'events': events,
                'ts_list': [e[0] for e in events],
            }
    except (OSError, ValueError, TypeError):
        pass
    return None


def _save_disk_index(cache_path, index):
    try:
        payload = {
            'v': _CACHE_VERSION,
            'dev': index['dev'],
            'ino': index['ino'],
            'last_rowid': index['last_rowid'],
            'events': index['events'],
        }
        atomic_write(cache_path, json.dumps(payload, separators=(',', ':')).encode('utf-8'))
    except OSError:
        pass


def _load_events(database, stamp, persist_disk):
    db_str = os.fspath(database)
    main_stamp = stamp[0]
    dev, ino = main_stamp[0], main_stamp[1]
    key = (db_str, dev, ino)
    with _CACHE_LOCK:
        cached = _INDEX_CACHE.get(key)
        if cached is not None and cached['stamp'] == stamp:
            return cached['events'], cached['ts_list']

    if cached is None and persist_disk:
        cached = _load_disk_index(_disk_cache_path(), dev, ino)

    with ExitStack() as stack:
        db = stack.enter_context(_open_read_only(database))
        row = db.execute('SELECT max(rowid) FROM logs').fetchone()
        max_rowid = row[0] if row and row[0] is not None else 0

        if cached is not None and 0 <= cached['last_rowid'] <= max_rowid:
            last_rowid = cached['last_rowid']
            events = list(cached['events'])
            dirty = False
            if max_rowid > last_rowid:
                rows = db.execute(
                    f"""SELECT ts, thread_id, target, feedback_log_body
                       FROM logs
                       WHERE rowid > ? AND rowid <= ? AND {_USAGE_ROWS}""",
                    (last_rowid, max_rowid, TARGET),
                )
                added = False
                for ts, thread_id, target, body in rows:
                    ev = _parse_row(ts, thread_id, target, body)
                    if ev is not None:
                        events.append(ev)
                        added = True
                if added:
                    events.sort(key=lambda e: e[0])
                dirty = True
            ts_list = [e[0] for e in events] if dirty or 'ts_list' not in cached else cached['ts_list']
            updated = {
                'dev': dev,
                'ino': ino,
                'stamp': stamp,
                'last_rowid': max_rowid,
                'events': events,
                'ts_list': ts_list,
            }
        else:
            events = []
            rows = db.execute(
                f"""SELECT ts, thread_id, target, feedback_log_body
                   FROM logs
                   WHERE rowid <= ? AND {_USAGE_ROWS}""",
                (max_rowid, TARGET),
            )
            for ts, thread_id, target, body in rows:
                ev = _parse_row(ts, thread_id, target, body)
                if ev is not None:
                    events.append(ev)
            events.sort(key=lambda e: e[0])
            ts_list = [e[0] for e in events]
            updated = {
                'dev': dev,
                'ino': ino,
                'stamp': stamp,
                'last_rowid': max_rowid,
                'events': events,
                'ts_list': ts_list,
            }
            dirty = True

    with _CACHE_LOCK:
        if len(_INDEX_CACHE) >= 8:
            _INDEX_CACHE.clear()
        _INDEX_CACHE[key] = updated
    if persist_disk and dirty:
        _save_disk_index(_disk_cache_path(), updated)
    return updated['events'], updated['ts_list']


def _clone_summary(summary):
    return {
        **summary,
        'totals': dict(summary['totals']),
        'daily': [dict(row) for row in summary['daily']],
    }


def summarize(days=7, database=None, now=None, tz=None):
    days = max(1, min(int(days), 90))
    now = time.time() if now is None else float(now)
    tz = tz or dt.datetime.now().astimezone().tzinfo
    since = int(now - days * 86400)
    until = int(now)
    use_default = database is None
    database = Path(database) if not use_default else default_database()

    today = dt.datetime.fromtimestamp(now, tz=tz).date()
    day_dates = [today - dt.timedelta(days=offset) for offset in range(days - 1, -1, -1)]
    day_strs = [d.isoformat() for d in day_dates]

    stamp = sqlite_stamp(database)
    has_database = stamp[0] is not None
    tz_key = getattr(tz, 'key', None) or str(tz)
    result_key = (os.fspath(database), stamp, days, since, until, day_strs[-1], tz_key) if has_database else None
    if result_key is not None:
        with _CACHE_LOCK:
            cached_summary = _RESULT_CACHE.get(result_key)
        if cached_summary is not None:
            return _clone_summary(cached_summary)

    buckets = [
        {
            'date': day_str,
            'requests': 0,
            'succeeded': 0,
            'failed': 0,
            'threads': set(),
            'turns': set(),
            'inputTokens': 0,
            'outputTokens': 0,
            'totalTokens': 0,
        }
        for day_str in day_strs
    ]
    day_starts = [
        dt.datetime(d.year, d.month, d.day, tzinfo=tz, fold=0).timestamp()
        for d in day_dates
    ]
    tomorrow = today + dt.timedelta(days=1)
    end_boundary = dt.datetime(tomorrow.year, tomorrow.month, tomorrow.day, tzinfo=tz, fold=0).timestamp()

    total_threads = set()
    total_turns = set()
    tokens_found = False

    if has_database:
        try:
            events, ts_list = _load_events(database, stamp, persist_disk=use_default)
            lo = bisect_left(ts_list, since)
            hi = bisect_right(ts_list, min(until, now))
            first_start = day_starts[0]
            for idx in range(lo, hi):
                ts, is_req, succeeded, t_hash, turn_hash, has_tokens, in_val, out_val, tot_val = events[idx]
                if ts < first_start or ts >= end_boundary:
                    continue
                b_idx = bisect_right(day_starts, ts) - 1
                if b_idx < 0 or b_idx >= days:
                    continue
                bucket = buckets[b_idx]
                if is_req:
                    bucket['requests'] += 1
                    if succeeded:
                        bucket['succeeded'] += 1
                    else:
                        bucket['failed'] += 1
                    if t_hash is not None:
                        bucket['threads'].add(t_hash)
                        total_threads.add(t_hash)
                    if turn_hash is not None:
                        bucket['turns'].add(turn_hash)
                        total_turns.add(turn_hash)
                if has_tokens:
                    tokens_found = True
                    bucket['inputTokens'] += in_val
                    bucket['outputTokens'] += out_val
                    bucket['totalTokens'] += tot_val
        except (OSError, sqlite3.Error, ValueError, TypeError):
            has_database = False

    days_list = []
    total_requests = 0
    total_succeeded = 0
    total_failed = 0
    total_input_tokens = 0
    total_output_tokens = 0
    total_tokens = 0
    for b in buckets:
        total_requests += b['requests']
        total_succeeded += b['succeeded']
        total_failed += b['failed']
        total_input_tokens += b['inputTokens']
        total_output_tokens += b['outputTokens']
        total_tokens += b['totalTokens']
        days_list.append({
            'date': b['date'],
            'requests': b['requests'],
            'succeeded': b['succeeded'],
            'failed': b['failed'],
            'threads': len(b['threads']),
            'turns': len(b['turns']),
            'inputTokens': b['inputTokens'],
            'outputTokens': b['outputTokens'],
            'totalTokens': b['totalTokens'],
        })

    summary = {
        'days': days,
        'databaseAvailable': has_database,
        'tokensAvailable': tokens_found,
        'totals': {
            'requests': total_requests,
            'succeeded': total_succeeded,
            'failed': total_failed,
            'threads': len(total_threads),
            'turns': len(total_turns),
            'inputTokens': total_input_tokens,
            'outputTokens': total_output_tokens,
            'totalTokens': total_tokens,
        },
        'daily': days_list,
    }
    if result_key is not None and has_database:
        with _CACHE_LOCK:
            if len(_RESULT_CACHE) >= 16:
                _RESULT_CACHE.clear()
            _RESULT_CACHE[result_key] = _clone_summary(summary)
    return summary


def format_report(summary):
    days = summary['days']
    totals = summary['totals']
    lines = [f'最近 {days} 天 Codex 本地使用统计（只读本地日志，不发送网络请求）']
    if not summary.get('databaseAvailable'):
        lines.append('')
        lines.append('未检测到本地 Codex 日志数据库（~/.codex/logs_2.sqlite）。')
        return '\n'.join(lines)

    rate = f"{(totals['succeeded'] / totals['requests'] * 100):.1f}%" if totals['requests'] else '–'
    lines.append(
        f"总计：请求 {totals['requests']} 次（成功 {totals['succeeded']} / 失败 {totals['failed']}，成功率 {rate}）"
        f" · 会话 {totals['threads']} 个 · 轮次 {totals['turns']} 次"
    )
    if summary.get('tokensAvailable'):
        lines.append(
            f"Token 汇总：总计 {totals['totalTokens']:,}（输入 {totals['inputTokens']:,} / 输出 {totals['outputTokens']:,}）"
        )
    else:
        lines.append('Token 汇总：当前 Codex 日志未记录明细 Token 数，仅统计请求与会话活跃度。')

    lines.append('')
    header = '日期         请求   成功   失败   会话   轮次'
    if summary.get('tokensAvailable'):
        header += '      Tokens'
    lines.append(header)
    lines.append('-' * len(header))
    for row in reversed(summary['daily']):
        line = (
            f"{row['date']}  {row['requests']:>5d}  {row['succeeded']:>5d}  "
            f"{row['failed']:>5d}  {row['threads']:>5d}  {row['turns']:>5d}"
        )
        if summary.get('tokensAvailable'):
            line += f"  {row['totalTokens']:>10,d}"
        lines.append(line)
    return '\n'.join(lines)

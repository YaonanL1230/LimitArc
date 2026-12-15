"""Read-only local Codex usage summary derived from Codex SQLite logs."""
from bisect import bisect_left, bisect_right
import datetime as dt
import hashlib
from heapq import merge
import json
from operator import itemgetter
import os
from pathlib import Path
import re
import sqlite3
import time

from api_response_health import HTTP_EVENT, HTTP_RESULT, TARGET, TURN_ID
from runtime import BoundedCache, atomic_write, default_codex_home, open_sqlite_ro, sqlite_stamp

TOKEN_PATTERNS = {
    'input': re.compile(r'\binput_tokens[=:]\s*(\d+)'),
    'output': re.compile(r'\boutput_tokens[=:]\s*(\d+)'),
    'total': re.compile(r'\btotal_tokens[=:]\s*(\d+)'),
}

_CACHE_VERSION = 3
_MAX_DAYS = 90
_EVENT_TIME = itemgetter(0)
_USAGE_ROWS = """(target = ? OR instr(feedback_log_body, 'total_tokens') > 0
                  OR instr(feedback_log_body, 'input_tokens') > 0
                  OR instr(feedback_log_body, 'output_tokens') > 0)"""
_INDEX_CACHE = BoundedCache(8)
_RESULT_CACHE = BoundedCache(
    16, copy_fn=lambda s: {**s, 'totals': dict(s['totals']), 'daily': [dict(row) for row in s['daily']]},
)


def default_database():
    return default_codex_home() / 'logs_2.sqlite'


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
                and isinstance(raw.get('row_count'), int)
                and isinstance(raw.get('since'), int)
                and isinstance(raw.get('stamp'), list)
                and isinstance(raw.get('events'), list)):
            events = [tuple(e) for e in raw['events']]
            if any(len(e) != 9 or not isinstance(e[0], (int, float)) for e in events):
                return None
            ts_list = [e[0] for e in events]
            if any(ts_list[i] < ts_list[i - 1] for i in range(1, len(ts_list))):
                return None
            return {
                'dev': dev,
                'ino': ino,
                'stamp': tuple(tuple(s) if s else None for s in raw['stamp']),
                'last_rowid': raw['last_rowid'],
                'row_count': raw['row_count'],
                'since': raw['since'],
                'events': events,
                'ts_list': ts_list,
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
            'stamp': index['stamp'],
            'last_rowid': index['last_rowid'],
            'row_count': index['row_count'],
            'since': index['since'],
            'events': index['events'],
        }
        atomic_write(cache_path, json.dumps(payload, separators=(',', ':')).encode('utf-8'))
    except OSError:
        pass


def _scan_events(db, cached, since):
    # Inspect the high-water mark and read events from the same SQLite snapshot.
    db.execute('BEGIN')
    max_rowid = db.execute('SELECT max(rowid) FROM logs').fetchone()[0] or 0
    row_count = db.execute('SELECT count(*) FROM logs').fetchone()[0]
    # A log trim can coincide with new writes. Only resume if the old rows are
    # still present. A changed DB with no append can also be an in-place edit.
    resume = cached is not None and since >= cached['since'] and max_rowid > cached['last_rowid']
    if resume:
        appended = db.execute('SELECT count(*) FROM logs WHERE rowid > ?', (cached['last_rowid'],)).fetchone()[0]
        resume = row_count == cached['row_count'] + appended

    where = 'rowid > ? AND ts >= ?' if resume else 'ts >= ?'
    params = (cached['last_rowid'], since, TARGET) if resume else (since, TARGET)
    additions = []
    for row in db.execute(
        f'SELECT ts, thread_id, target, feedback_log_body FROM logs WHERE {where} AND {_USAGE_ROWS}', params
    ):
        event = _parse_row(*row)
        if event is not None:
            additions.append(event)
    db.commit()
    additions.sort(key=_EVENT_TIME)
    events, timestamps = _merge_events(cached if resume else None, additions, since)
    return {'last_rowid': max_rowid, 'row_count': row_count, 'since': since,
            'events': events, 'ts_list': timestamps}


def _merge_events(cached, additions, since):
    if cached is None:
        return additions, [e[0] for e in additions]
    previous, timestamps = cached['events'], cached['ts_list']
    lo = bisect_left(timestamps, since)
    if lo:
        previous, timestamps = previous[lo:], timestamps[lo:]
    if not additions:
        return previous, timestamps
    if previous and previous[-1][0] > additions[0][0]:
        events = list(merge(previous, additions, key=_EVENT_TIME))
        return events, [e[0] for e in events]
    return previous + additions, timestamps + [e[0] for e in additions]


def _load_events(database, stamp, persist_disk, since):
    dev, ino = stamp[0][0], stamp[0][1]
    key = (os.fspath(database), dev, ino)
    cached = _INDEX_CACHE.get(key)
    if cached is None and persist_disk:
        cached = _load_disk_index(_disk_cache_path(), dev, ino)
        if cached is not None:
            _INDEX_CACHE.set(key, cached)
    if cached is not None and cached['stamp'] == stamp and since >= cached['since']:
        # Retention applies even if the CLI has stopped writing to its logs.
        events, timestamps = _merge_events(cached, [], since)
        if events is cached['events']:
            return events, timestamps
        updated = {**cached, 'since': since, 'events': events, 'ts_list': timestamps}
    else:
        with open_sqlite_ro(database, timeout=0.2) as db:
            updated = _scan_events(db, cached, since)
        updated.update(dev=dev, ino=ino, stamp=stamp)
    _INDEX_CACHE.set(key, updated)
    if persist_disk:
        _save_disk_index(_disk_cache_path(), updated)
    return updated['events'], updated['ts_list']


def summarize(days=7, database=None, now=None, tz=None):
    days = max(1, min(int(days), _MAX_DAYS))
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
        cached_summary = _RESULT_CACHE.get(result_key)
        if cached_summary is not None:
            return cached_summary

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
            events, ts_list = _load_events(database, stamp, persist_disk=use_default, since=int(now - _MAX_DAYS * 86400))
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

    scalar_fields = ('requests', 'succeeded', 'failed', 'inputTokens', 'outputTokens', 'totalTokens')
    totals = {field: sum(b[field] for b in buckets) for field in scalar_fields}
    totals.update(threads=len(total_threads), turns=len(total_turns))
    days_list = [
        {'date': b['date'], **{field: b[field] for field in scalar_fields},
         'threads': len(b['threads']), 'turns': len(b['turns'])}
        for b in buckets
    ]
    summary = {'days': days, 'databaseAvailable': has_database, 'tokensAvailable': tokens_found,
               'totals': totals, 'daily': days_list}
    if result_key is not None and has_database:
        _RESULT_CACHE.set(result_key, summary)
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

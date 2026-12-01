"""Read-only local Codex usage summary derived from Codex SQLite logs."""
from contextlib import ExitStack, closing
import datetime as dt
import os
from pathlib import Path
import re
import sqlite3
import time


TARGET = 'codex_http_client::client'
HTTP_EVENT = 'api.path="/responses"}: Request '
HTTP_RESULT = re.compile(r'^Request (completed|failed) method=POST url=(\S+) (status|is_timeout)=(\S+)')
TURN_ID = re.compile(r'\bturn\.id="([^"]+)"')
TOKEN_PATTERNS = {
    'input': re.compile(r'\binput_tokens[=:]\s*(\d+)'),
    'output': re.compile(r'\boutput_tokens[=:]\s*(\d+)'),
    'total': re.compile(r'\btotal_tokens[=:]\s*(\d+)'),
}


def _open_read_only(database):
    return closing(sqlite3.connect(Path(database).resolve().as_uri() + '?mode=ro', uri=True, timeout=0.2))


def default_database():
    home = Path(os.environ.get('CODEX_HOME') or Path.home() / '.codex').expanduser()
    return home / 'logs_2.sqlite'


def summarize(days=7, database=None, now=None, tz=None):
    days = max(1, min(int(days), 90))
    now = time.time() if now is None else float(now)
    tz = tz or dt.datetime.now().astimezone().tzinfo
    since = int(now - days * 86400)
    until = int(now)
    database = Path(database) if database is not None else default_database()

    daily = {}
    today = dt.datetime.fromtimestamp(now, tz=tz).date()
    for offset in range(days - 1, -1, -1):
        day_str = (today - dt.timedelta(days=offset)).isoformat()
        daily[day_str] = {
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

    total_threads = set()
    total_turns = set()
    has_database = database.exists()
    tokens_found = False

    if has_database:
        try:
            with ExitStack() as stack:
                db = stack.enter_context(_open_read_only(database))
                rows = db.execute(
                    """SELECT ts, thread_id, target, feedback_log_body
                       FROM logs
                       WHERE ts BETWEEN ? AND ?
                         AND (target = ? OR instr(feedback_log_body, 'total_tokens') > 0)""",
                    (since, until, TARGET),
                )
                for ts, thread_id, target, body in rows:
                    if not isinstance(ts, (int, float)) or ts > now:
                        continue
                    day_str = dt.datetime.fromtimestamp(ts, tz=tz).date().isoformat()
                    bucket = daily.get(day_str)
                    if bucket is None:
                        continue
                    body = body or ''
                    if target == TARGET:
                        prefix, _, message = body.partition('}: ')
                        if not prefix.endswith('api.path="/responses"'):
                            continue
                        match = HTTP_RESULT.match(message)
                        if not match:
                            continue
                        action, _url, field, value = match.groups()
                        if action == 'failed' and 'cancel' in message.lower():
                            continue
                        bucket['requests'] += 1
                        if action == 'completed' and field == 'status' and value.isdigit() and 200 <= int(value) < 300:
                            bucket['succeeded'] += 1
                        else:
                            bucket['failed'] += 1
                        if thread_id:
                            bucket['threads'].add(thread_id)
                            total_threads.add(thread_id)
                        tmatch = TURN_ID.search(prefix)
                        if tmatch:
                            turn_key = (thread_id or '', tmatch.group(1))
                            bucket['turns'].add(turn_key)
                            total_turns.add(turn_key)
                    if 'total_tokens' in body or 'input_tokens' in body:
                        inp = TOKEN_PATTERNS['input'].search(body)
                        out = TOKEN_PATTERNS['output'].search(body)
                        tot = TOKEN_PATTERNS['total'].search(body)
                        if inp or out or tot:
                            tokens_found = True
                            in_val = int(inp.group(1)) if inp else 0
                            out_val = int(out.group(1)) if out else 0
                            tot_val = int(tot.group(1)) if tot else (in_val + out_val)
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
    for day_str in sorted(daily):
        b = daily[day_str]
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

    return {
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

"""Read Codex transport and turn evidence without sending requests or reading transcripts."""
from contextlib import ExitStack, closing
from dataclasses import dataclass, replace
import json
import os
from typing import Optional
from pathlib import Path
import re
import sqlite3
import threading
import time

from runtime import file_stamp, sqlite_stamp


FRESH_SECONDS = 600
LOOKBACK_SECONDS = 86400
TARGET = 'codex_http_client::client'
HTTP_EVENT = 'api.path="/responses"}: Request '
RETRY_TARGET = 'codex_core::responses_retry'
RETRY_EVENT = '}: stream disconnected - retrying sampling request'
UUID = re.compile(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', re.I)
_HTTP_STATUS_RE = re.compile(r'[1-5][0-9]{2}')
_CACHED_INC_LOCK = threading.Lock()
_CACHED_INC_STATE = {}


@dataclass(frozen=True)
class Request:
    order: tuple
    thread: Optional[str]
    turn: Optional[str]
    process: Optional[str]
    status: Optional[int]
    outcome: str

    @property
    def at(self):
        return self.order[0] + self.order[1] / 1_000_000_000

    def public(self):
        return dict(observedAt=self.at, expiresAt=self.at + FRESH_SECONDS,
                    httpStatus=self.status, outcome=self.outcome)


def _http_outcome(status):
    if 200 <= status < 300:
        return 'responded'
    if status in (401, 403, 407):
        return 'access'
    if status == 429:
        return 'limited'
    if status == 400:
        return 'incompatible'
    if status == 408:
        return 'timeout'
    if status == 504:
        return 'gatewayTimeout'
    if 500 <= status < 600:
        return 'upstreamError'
    return 'requestError'


def _requests(db, url, now):
    responded = HTTP_EVENT + f'completed method=POST url={url} status='
    failed = HTTP_EVENT + f'failed method=POST url={url} is_timeout='
    # Extract only join identifiers, HTTP status, and a classified transport error.
    # Request payloads, headers, and error strings never leave the database.
    rows = db.execute(
        """WITH matching AS (
             SELECT ts, ts_nanos, id, thread_id, process_uuid,
                    substr(feedback_log_body, instr(feedback_log_body, 'turn.id="') + 9, 36) AS turn_id,
                    CASE WHEN instr(feedback_log_body, :responded) > 0
                         THEN substr(feedback_log_body, instr(feedback_log_body, :responded) + length(:responded), 3)
                    END AS code,
                    CASE WHEN instr(feedback_log_body, :failed) > 0
                         THEN lower(substr(feedback_log_body, instr(feedback_log_body, :failed) + length(:failed)))
                    END AS failure
             FROM logs
             WHERE target = :target AND ts BETWEEN :since AND :until
               AND (instr(feedback_log_body, :responded) > 0 OR instr(feedback_log_body, :failed) > 0)
             ORDER BY ts DESC, ts_nanos DESC, id DESC LIMIT 128
           )
           SELECT ts, ts_nanos, id, thread_id, process_uuid, turn_id, code,
             CASE WHEN instr(failure, 'cancelled') > 0 OR instr(failure, 'canceled') > 0 THEN 'cancelled'
                  WHEN substr(failure, 1, 4) = 'true' THEN 'timeout'
                  WHEN instr(failure, 'dns error') > 0 OR instr(failure, 'lookup address') > 0 THEN 'dns'
                  WHEN instr(failure, 'certificate') > 0 OR instr(failure, 'tls') > 0 THEN 'tls'
                  WHEN instr(failure, 'is_connect=true') > 0 THEN 'connection'
                  WHEN failure IS NOT NULL THEN 'transportUnknown'
             END
           FROM matching ORDER BY ts DESC, ts_nanos DESC, id DESC""",
        dict(responded=responded, failed=failed, target=TARGET, since=int(now - LOOKBACK_SECONDS), until=int(now)),
    )
    for seconds, nanos, event_id, thread, process, turn, code, failure in rows:
        if seconds + nanos / 1_000_000_000 > now:
            continue
        if code is not None:
            if not code.isascii() or not code.isdigit() or not 100 <= int(code) <= 599:
                continue
            status = int(code)
            outcome = _http_outcome(status)
        else:
            status = None
            outcome = failure
        if outcome != 'cancelled':
            yield Request((seconds, nanos, event_id), thread, turn if UUID.fullmatch(turn or '') else None,
                          process, status, outcome)


_TURN_STATUS_CASE = """
                 CASE WHEN error_json IS NULL THEN NULL
                      WHEN instr(lower(error_json), 'stream disconnected before completion') > 0
                        OR instr(lower(error_json), '"responsestreamdisconnected"') > 0
                        OR instr(lower(error_json), '"responsestreamconnectionfailed"') > 0 THEN 'stream'
                      WHEN instr(lower(error_json), 'httpconnectionfailed') > 0
                        OR instr(lower(error_json), 'connection failed: error sending request') > 0 THEN 'connection'
                      WHEN instr(lower(error_json), 'unexpected status 504') > 0 THEN 'gatewayTimeout'
                      WHEN instr(lower(error_json), 'unexpected status 500') > 0
                        OR instr(lower(error_json), 'unexpected status 502') > 0
                        OR instr(lower(error_json), 'unexpected status 503') > 0
                        OR instr(lower(error_json), '"serveroverloaded"') > 0
                        OR instr(lower(error_json), '"internalservererror"') > 0 THEN 'upstreamError'
                      WHEN instr(lower(error_json), 'inputitemwire') > 0
                        OR instr(lower(error_json), 'badrequesterror') > 0
                        OR instr(lower(error_json), 'invalid json data') > 0
                        OR instr(lower(error_json), 'failed to deserialize the json body') > 0 THEN 'incompatible'
                      WHEN instr(lower(error_json), '"usagelimitexceeded"') > 0 THEN 'limited'
                      WHEN instr(lower(error_json), '"unauthorized"') > 0 THEN 'access'
                 END"""


def _turn_status(history, request):
    if history is None:
        return None
    try:
        # The structured error payload stays inside SQLite.
        return history.execute(
            f"""SELECT status, completed_at, {_TURN_STATUS_CASE}
                FROM thread_turns WHERE thread_id=? AND turn_id=?""",
            (request.thread, request.turn),
        ).fetchone()
    except sqlite3.Error:
        return None


def _batch_turn_statuses(history, keys):
    if history is None or not keys:
        return {}
    result = {key: None for key in keys}
    threads = sorted({thread for thread, _ in keys})
    try:
        # Chunk thread_id IN (...) to stay well below SQLite's parameter limit.
        for start in range(0, len(threads), 200):
            chunk = threads[start:start + 200]
            placeholders = ','.join('?' for _ in chunk)
            rows = history.execute(
                f"""SELECT thread_id, turn_id, status, completed_at, {_TURN_STATUS_CASE}
                    FROM thread_turns WHERE thread_id IN ({placeholders})""",
                chunk,
            )
            for thread_id, turn_id, status, completed_at, err_kind in rows:
                pair = (thread_id, turn_id)
                if pair in result:
                    result[pair] = (status, completed_at, err_kind)
    except sqlite3.Error:
        return {key: None for key in keys}
    return result


def _after_response(db, request, until, *, include_retry=True, include_http_retry=False):
    """Find the next relevant event for this turn, including requests on other routes."""
    return db.execute(
        """SELECT ts, ts_nanos, CASE WHEN target = :retry THEN 'retry' ELSE 'request' END
           FROM logs
           WHERE thread_id = :thread AND ts BETWEEN :second AND :until
             AND (ts, ts_nanos, id) > (:second, :nanos, :event)
             AND instr(feedback_log_body, :turn) > 0
             AND ((target = :http AND instr(feedback_log_body, :http_event) > 0)
                   OR target = 'codex_api::endpoint::responses_websocket'
                   OR (:include_retry AND target = :retry AND process_uuid = :process
                       AND instr(feedback_log_body, :retry_event) > 0
                       AND (:include_http_retry OR instr(lower(feedback_log_body), 'unexpected status ') = 0)
                       AND instr(lower(feedback_log_body), 'cancelled') = 0
                       AND instr(lower(feedback_log_body), 'canceled') = 0))
           ORDER BY ts, ts_nanos, id LIMIT 1""",
        dict(thread=request.thread, second=request.order[0], nanos=request.order[1],
             event=request.order[2], until=until, turn=f'turn.id="{request.turn}"',
             process=request.process, http=TARGET, http_event=HTTP_EVENT,
             retry=RETRY_TARGET, retry_event=RETRY_EVENT, include_retry=include_retry,
             include_http_retry=include_http_retry),
    ).fetchone()


def _finish_request(db, history, request, now):
    return _resolve_request(request, now, lambda item: _turn_status(history, item),
                            lambda item, until, **options: _after_response(db, item, until, **options))


def _resolve_request(request, now, turn_status, next_event, *, require_terminal=False):
    if request.outcome not in ('responded', 'transportUnknown'):
        return request
    if not request.thread or not request.turn:
        return replace(request, outcome='stream') if request.outcome == 'transportUnknown' else request
    turn = turn_status(request)
    if turn and turn[0] == 'interrupted':
        return None
    completed_at = turn[1] if turn and isinstance(turn[1], int) else None
    terminal_time = completed_at if completed_at is not None and int(request.at) <= completed_at <= now else None
    if request.outcome == 'transportUnknown':
        if (terminal_time is not None and turn[0] == 'failed' and turn[2]
                and not next_event(request, terminal_time)):
            return replace(request, order=max(request.order, (terminal_time, 0, request.order[2])), outcome=turn[2])
        return replace(request, outcome='stream')
    followup = next_event(request, terminal_time if terminal_time is not None else int(now))
    if followup:
        if followup[2] == 'retry':
            return replace(request, order=(followup[0], followup[1], request.order[2]), outcome='stream')
        return request
    if terminal_time is not None:
        if turn[0] == 'completed':
            return replace(request, order=max(request.order, (terminal_time, 0, request.order[2])), outcome='completed')
        if turn[0] == 'failed' and turn[2]:
            return replace(request, order=max(request.order, (terminal_time, 0, request.order[2])), outcome=turn[2])
    return request


def _activity(db, history, request, now):
    return _resolve_activity(request, now, lambda item: _turn_status(history, item),
                             lambda item, until, **options: _after_response(db, item, until, **options))


def _resolve_activity(request, now, turn_status, next_event):
    if not request.thread or not request.turn:
        return None
    turn = turn_status(request)
    if not turn or turn[0] != 'inProgress':
        return None
    # Only an observable request or retry on this route can establish activity.
    # A newer transport record elsewhere in the turn makes the linkage ambiguous.
    if next_event(request, int(now), include_retry=False):
        return None
    retry = next_event(request, int(now), include_http_retry=True)
    if retry and retry[2] == 'retry':
        return replace(request, order=(retry[0], retry[1], request.order[2]), outcome='retrying')
    if request.outcome == 'responded':
        return replace(request, outcome='streaming')
    return None


def _recent(db, history, url, now):
    unique = {request.order[2]: request for request in _requests(db, url, now)}
    observations = sorted(
        (result for request in unique.values() if (result := _finish_request(db, history, request, now)) is not None),
        key=lambda request: request.order, reverse=True)
    if not observations:
        return None
    latest = observations[0]
    last_failure = None
    for request in observations:
        if request.outcome == 'completed':
            break
        if request.outcome not in ('responded', 'unverified'):
            last_failure = request
            break
    activity = _activity(db, history, max(unique.values(), key=lambda request: request.order), now)
    return dict(latest=latest.public(), lastFailure=last_failure.public() if last_failure else None,
                activity=activity.public() if activity and latest.at <= activity.at <= now else None)


def _open_read_only(database):
    return closing(sqlite3.connect(Path(database).resolve().as_uri() + '?mode=ro', uri=True, timeout=0.2))


def read_observations(connections, database=None, now=None):
    if not connections:
        return {}
    if database is None:
        home = Path(os.environ.get('CODEX_HOME') or Path.home() / '.codex').expanduser()
        database = home / 'logs_2.sqlite'
    database = Path(database)
    now = time.time() if now is None else now
    try:
        with ExitStack() as stack:
            db = stack.enter_context(_open_read_only(database))
            try:
                history = stack.enter_context(_open_read_only(database.with_name('thread_history_1.sqlite')))
            except (OSError, sqlite3.Error):
                history = None
            results = {}
            for connection in connections:
                url = connection['url'].rstrip('/') + '/responses'
                result = _recent(db, history, url, now)
                if result is not None:
                    results[connection['name']] = result
            return results
    except (OSError, sqlite3.Error, TypeError, ValueError):
        return {}  # Missing or incompatible logs leave inference unverified.


WEBSOCKET_TARGET = 'codex_api::endpoint::responses_websocket'
TURN_ID = re.compile(r'\bturn\.id="([^"]+)"')
HTTP_RESULT = re.compile(r'^Request (completed|failed) method=POST url=(\S+) (status|is_timeout)=(\S+)')


@dataclass(frozen=True)
class LogEvent:
    seconds: int
    nanos: int
    id: int
    thread: Optional[str]
    turn: Optional[str]
    process: Optional[str]
    connection: Optional[str]
    status: Optional[int]
    kind: str

    @property
    def order(self):
        return self.seconds, self.nanos, self.id

    @property
    def at(self):
        return self.seconds + self.nanos / 1_000_000_000


def _transport_outcome(timeout, details):
    if 'cancelled' in details or 'canceled' in details:
        return 'cancelled'
    if timeout == 'true':
        return 'timeout'
    if 'dns error' in details or 'lookup address' in details:
        return 'dns'
    if 'certificate' in details or 'tls' in details:
        return 'tls'
    if 'is_connect=true' in details:
        return 'connection'
    return 'transportUnknown'


def _parse_event(row, routes):
    seconds, nanos, event_id, thread, process, target, body = row
    # Match the tracing event itself. Text embedded in an HTTP payload or an
    # unrelated tool log is never accepted as a request.
    prefix, _, message = body.partition('}: ')
    match = TURN_ID.search(prefix)
    turn = match[1].lower() if match and UUID.fullmatch(match[1]) else None
    connection, status = None, None
    if target == TARGET:
        match = HTTP_RESULT.match(message) if prefix.endswith('api.path="/responses"') else None
        if not match:
            return None
        action, url, field, value = match.groups()
        connection = routes.get(url)
        if action == 'completed' and field == 'status' and _HTTP_STATUS_RE.fullmatch(value):
            status = int(value)
            kind = _http_outcome(status)
        elif action == 'failed' and field == 'is_timeout' and value in ('true', 'false'):
            kind = _transport_outcome(value, message[match.end():].lower())
        else:
            return None
    elif target == RETRY_TARGET and message.startswith('stream disconnected - retrying sampling request'):
        details = message.lower()
        if 'cancelled' in details or 'canceled' in details:
            return None
        kind = 'httpRetry' if 'unexpected status ' in details else 'streamRetry'
    elif target == WEBSOCKET_TARGET:
        kind = 'websocket'
    else:
        return None
    if connection is None and not (thread and turn):
        return None
    return LogEvent(seconds, nanos, event_id, thread, turn, process, connection, status, kind)


_ORIG_PARSE_EVENT = _parse_event


def _summarize_events(events, history, now):
    by_turn = {}
    by_connection = {}
    ordered = events
    for i in range(1, len(events)):
        if events[i].order < events[i - 1].order:
            ordered = sorted(events, key=lambda item: item.order)
            break
    for event in ordered:
        if event.at > now:
            continue
        if event.thread and event.turn:
            by_turn.setdefault((event.thread, event.turn), []).append(event)
        if event.connection and event.kind != 'cancelled':
            request = Request(event.order, event.thread, event.turn, event.process, event.status, event.kind)
            by_connection.setdefault(event.connection, []).append(request)

    needed_turns = set()
    for requests in by_connection.values():
        for item in requests:
            if item.thread and item.turn and item.outcome in ('responded', 'transportUnknown'):
                needed_turns.add((item.thread, item.turn))
        if requests:
            last_req = requests[-1]
            if last_req.thread and last_req.turn:
                needed_turns.add((last_req.thread, last_req.turn))
    statuses = _batch_turn_statuses(history, needed_turns)

    def turn_status(request):
        key = request.thread, request.turn
        if key not in statuses:
            statuses[key] = _turn_status(history, request)
        return statuses[key]

    def next_event(request, until, *, include_retry=True, include_http_retry=False):
        for event in by_turn.get((request.thread, request.turn), ()):
            if event.seconds > until:
                break
            if event.order <= request.order:
                continue
            if event.kind not in ('httpRetry', 'streamRetry'):
                return event.seconds, event.nanos, 'request'
            if (include_retry and event.process == request.process and request.process is not None
                    and (include_http_retry or event.kind == 'streamRetry')):
                return event.seconds, event.nanos, 'retry'
        return None

    results = {}
    for name, requests in by_connection.items():
        resolved = (_resolve_request(item, now, turn_status, next_event, require_terminal=True) for item in requests)
        observations = sorted((item for item in resolved if item), key=lambda item: item.order, reverse=True)
        if not observations:
            continue
        latest = observations[0]
        result = next((item for item in observations if item.outcome not in ('responded', 'unverified')), None)
        activity = _resolve_activity(requests[-1], now, turn_status, next_event)
        failure = result if result and result.outcome != 'completed' else None
        results[name] = dict(latest=latest.public(), lastResult=result.public() if result else None,
                             lastFailure=failure.public() if failure else None,
                             activity=activity.public() if activity and latest.order <= activity.order else None)
    has_future_completion = any(
        isinstance(row[1], int) and row[1] > now
        for row in statuses.values() if row is not None
    )
    return results, has_future_completion


def _event_to_list(event):
    return [
        event.seconds, event.nanos, event.id, event.thread, event.turn,
        event.process, event.connection, event.status, event.kind,
    ]


def _read_incremental_impl(connections, state=None, database=None, now=None):
    """Read new committed log IDs and return a cursor containing only classified evidence."""
    if database is None:
        home = Path(os.environ.get('CODEX_HOME') or Path.home() / '.codex').expanduser()
        database = home / 'logs_2.sqlite'
    database = Path(database)
    now = time.time() if now is None else now
    since = now - LOOKBACK_SECONDS
    routes = {connection['url'].rstrip('/') + '/responses': connection['name'] for connection in connections}
    if not routes:
        return dict(state=None, observations={}), False
    try:
        stat = database.stat()
    except FileNotFoundError:
        return dict(state=None, observations={}), False
    source = [stat.st_dev, stat.st_ino, [list(route) for route in sorted(routes.items())]]
    with ExitStack() as stack:
        try:
            history = stack.enter_context(_open_read_only(database.with_name('thread_history_1.sqlite')))
            history.execute('BEGIN')
            # Pin the history snapshot first so it cannot see a terminal event
            # for an attempt whose transport record was missed by the log snapshot.
            history.execute('SELECT name FROM sqlite_master LIMIT 1').fetchall()
        except (OSError, sqlite3.Error):
            history = None
        db = stack.enter_context(_open_read_only(database))
        db.execute('BEGIN')
        last_id = db.execute('SELECT max(id) FROM logs').fetchone()[0] or 0
        resumes = state and state['source'] == source and 0 <= state['lastID'] <= last_id
        events = [LogEvent(*event) for event in state['events']] if resumes else []
        events = [event for event in events if event.at >= since]
        where = 'id > ? AND id <= ? AND ts >= ?' if resumes else 'ts >= ?'
        bounds = (state['lastID'], last_id, int(since)) if resumes else (int(since),)
        if not resumes or state['lastID'] != last_id:
            rows = db.execute(f"""SELECT ts, ts_nanos, id, thread_id, process_uuid, target, feedback_log_body
                                  FROM logs WHERE {where} AND target IN (?, ?, ?)
                                    AND feedback_log_body IS NOT NULL""",
                              (*bounds, TARGET, RETRY_TARGET, WEBSOCKET_TARGET))
            for row in rows:
                event = _parse_event(row, routes)
                if event is not None and event.at >= since:
                    events.append(event)
        db.rollback()  # Release the log snapshot before reading turn history.
        if len(events) > 2048:
            events = sorted(events, key=lambda item: item.order)[-2048:]
        observations, has_future_completion = _summarize_events(events, history, now)
    return dict(state=dict(source=source, lastID=last_id, events=[_event_to_list(event) for event in events]),
                observations=observations), has_future_completion


def read_incremental(connections, state=None, database=None, now=None):
    """Read new committed log IDs and return a cursor containing only classified evidence."""
    return _read_incremental_impl(connections, state=state, database=database, now=now)[0]


def _clone_observations(observations):
    return {
        name: {
            k: (dict(v) if isinstance(v, dict) else v)
            for k, v in obs.items()
        }
        for name, obs in observations.items()
    }


def read_cached_incremental(root, connections, database=None, now=None):
    """Persist the incremental log cursor locally to avoid large cross-process pipe payloads."""
    import wake
    from runtime import locked
    if database is None:
        home = Path(os.environ.get('CODEX_HOME') or Path.home() / '.codex').expanduser()
        db_path = home / 'logs_2.sqlite'
    else:
        db_path = Path(database)
    now_val = time.time() if now is None else now
    since = now_val - LOOKBACK_SECONDS
    cursor_path = Path(root) / '.local/state/api-health-cursor.json'
    routes_key = tuple(sorted((c['url'].rstrip('/') + '/responses', c['name']) for c in (connections or ())))
    logs_stamp = sqlite_stamp(db_path)
    hist_stamp = sqlite_stamp(db_path.with_name('thread_history_1.sqlite'))
    cursor_stamp = file_stamp(cursor_path)
    cache_key = (os.fspath(cursor_path), os.fspath(db_path), routes_key)

    can_fast_hit = _parse_event is _ORIG_PARSE_EVENT
    if can_fast_hit:
        with _CACHED_INC_LOCK:
            cached = _CACHED_INC_STATE.get(cache_key)
        if (cached is not None
                and cached['logs_stamp'] == logs_stamp
                and cached['hist_stamp'] == hist_stamp
                and cached['cursor_stamp'] == cursor_stamp
                and not cached['has_future']
                and (cached['min_at'] is None or cached['min_at'] >= since)
                and now_val >= cached['now']):
            return _clone_observations(cached['observations'])

    cursor_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        with locked(cursor_path.with_suffix('.lock')):
            previous = None
            with _CACHED_INC_LOCK:
                cached = _CACHED_INC_STATE.get(cache_key)
            if cached is not None and cached['cursor_stamp'] == file_stamp(cursor_path):
                previous = cached['state']
            else:
                try:
                    previous = json.loads(cursor_path.read_text(encoding='utf-8')) if cursor_path.exists() else None
                    if not isinstance(previous, dict):
                        previous = None
                except (OSError, ValueError, TypeError):
                    previous = None
            result, has_future_completion = _read_incremental_impl(connections, previous, database=db_path, now=now_val)
            new_state = result['state']
            if new_state is None:
                cursor_path.unlink(missing_ok=True)
            elif new_state != previous:
                wake.atomic_write(cursor_path, json.dumps(new_state, separators=(',', ':')).encode())
            new_cursor_stamp = file_stamp(cursor_path)
            events_raw = new_state['events'] if isinstance(new_state, dict) else ()
            min_at = None
            has_future = has_future_completion
            for ev in events_raw:
                ev_at = ev[0] + ev[1] / 1_000_000_000
                if min_at is None or ev_at < min_at:
                    min_at = ev_at
                if ev_at > now_val:
                    has_future = True
            with _CACHED_INC_LOCK:
                if len(_CACHED_INC_STATE) >= 8:
                    _CACHED_INC_STATE.clear()
                _CACHED_INC_STATE[cache_key] = {
                    # A commit after the scan must invalidate these observations.
                    'logs_stamp': logs_stamp,
                    'hist_stamp': hist_stamp,
                    'cursor_stamp': new_cursor_stamp,
                    'state': new_state,
                    'observations': _clone_observations(result['observations']),
                    'min_at': min_at,
                    'has_future': has_future,
                    'now': now_val,
                }
            return result['observations']
    except BlockingIOError:
        return read_observations(connections, database=db_path, now=now_val)

"""Bounded subprocesses and durable per-account execution records."""
import contextlib
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import sqlite3
import subprocess
import tempfile
import threading
import time
import uuid


class Cancelled(BaseException):
    pass


FIXED_ZONE = dt.timezone(dt.timedelta(hours=-6), 'UTC-06:00')


def now_fixed():
    return dt.datetime.now(dt.timezone.utc).astimezone(FIXED_ZONE)


def stamp():
    return now_fixed().isoformat(timespec='seconds')


@contextlib.contextmanager
def signals():
    def stop(signum, frame):
        raise Cancelled(f'Interrupted by signal {signum}')
    previous = {s: signal.signal(s, stop) for s in (signal.SIGINT, signal.SIGTERM)}
    try:
        yield
    finally:
        for s, handler in previous.items():
            signal.signal(s, handler)


def stop_group(process):
    # Descendants can outlive the group leader, so signal the group even if it exited.
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(process.pid, sig)
        except ProcessLookupError:
            break
        if sig == signal.SIGTERM:
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
    process.wait()


def execute(command, env, cwd, output, timeout):
    if timeout <= 0:
        return 124
    process = subprocess.Popen(command, env=env, cwd=cwd, stdin=subprocess.DEVNULL,
                               stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
    try:
        return process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        stop_group(process)
        return 124
    except BaseException:
        stop_group(process)
        raise


@contextlib.contextmanager
def locked(path):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with path.open('a') as handle:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def file_stamp(path):
    """Return a fast metadata stamp for cache invalidation, or None if unavailable."""
    try:
        st = os.stat(path)
        return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
    except OSError:
        return None


def sqlite_stamp(path):
    """Return a combined metadata stamp covering both a SQLite DB and its WAL file."""
    path_str = os.fspath(path)
    return (file_stamp(path_str), file_stamp(path_str + '-wal'))


class BoundedCache:
    """Thread-safe bounded dict cache with optional value cloning and TTL helpers."""

    def __init__(self, max_size=16, copy_fn=None):
        self._lock = threading.Lock()
        self._data = {}
        self._max_size = max_size
        self._copy = copy_fn

    def _clone(self, value):
        return self._copy(value) if self._copy is not None else value

    def get(self, key, default=None):
        with self._lock:
            if key not in self._data:
                return default
            return self._clone(self._data[key])

    def set(self, key, value):
        with self._lock:
            if len(self._data) >= self._max_size:
                self._data.clear()
            self._data[key] = self._clone(value)
        return value

    def get_ttl(self, key, now_mono=None):
        now_mono = time.monotonic() if now_mono is None else now_mono
        with self._lock:
            entry = self._data.get(key)
            if entry is None or now_mono >= entry[0]:
                return None
            return self._clone(entry[1])

    def set_ttl(self, key, value, ttl, now_mono=None):
        expires = (time.monotonic() if now_mono is None else now_mono) + ttl
        with self._lock:
            if len(self._data) >= self._max_size:
                self._data.clear()
            self._data[key] = (expires, self._clone(value))
        return value

    def clear(self):
        with self._lock:
            self._data.clear()


@contextlib.contextmanager
def open_sqlite_ro(path, *, timeout=1.0, row_factory=None):
    """Open an existing SQLite database in read-only URI mode and close it on exit."""
    conn = sqlite3.connect(Path(path).resolve().as_uri() + '?mode=ro', uri=True, timeout=timeout)
    if row_factory is not None:
        conn.row_factory = row_factory
    try:
        yield conn
    finally:
        conn.close()


def has_table(db, name):
    return db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (name,)).fetchone() is not None


def default_codex_home():
    return Path(os.environ.get('CODEX_HOME') or Path.home() / '.codex').expanduser()


def http_outcome(status, *, include_success=True):
    if include_success and 200 <= status < 300:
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
    if 500 <= status <= 599:
        return 'upstreamError'
    return 'requestError'


def sleep_jitter(bounds, deadline, reserve, *, uniform_fn, sleep_fn, monotonic_fn):
    low, high = bounds
    remaining = deadline - monotonic_fn() - reserve
    if remaining <= 0 or high <= 0:
        return 0.0
    delay = min(uniform_fn(low, high), remaining)
    if delay > 0:
        sleep_fn(delay)
    return max(0.0, delay)


def wake_slot_title(time_str, suffix=''):
    if not time_str:
        return None
    label = ' 早间唤醒' if time_str < '10:00' else ' 午间唤醒' if time_str < '15:00' else ' 定时唤醒'
    return time_str + label + suffix


def occurrence_kind_label(occurrence):
    return '手动' if occurrence.startswith('manual-') else '重试' if occurrence.startswith('retry-') else '定时'


def aggregate_today_status(periods, day_targets, disabled_times, evaluate_period, header_note,
                           *, exists_fn, active_filter=None):
    results = []
    for time_str, target_dt in zip(periods, day_targets):
        if not exists_fn(target_dt):
            res = {'state': 'skipped', 'text': '已跳过', 'details': f'{time_str} · 当地时钟跳过此时段', 'activeSlot': False}
        elif time_str in disabled_times:
            res = {'state': 'skipped', 'text': '已跳过', 'details': f'{time_str} · 时段已停用', 'activeSlot': False}
        else:
            res = evaluate_period(time_str)
        results.append({**res, 'time': time_str})

    active = active_filter(results) if active_filter is not None else [r for r in results if r.get('activeSlot', True)]
    done = sum(r['state'] == 'succeeded' for r in active)
    if not active:
        state = 'disabled'
    else:
        state = next((s for s in ('failed', 'unknown', 'running') if any(r['state'] == s for r in active)),
                     'succeeded' if done == len(active) else 'partial' if done else 'pending')
    public_periods = [{k: v for k, v in r.items() if k != 'activeSlot'} for r in results]
    return {
        'state': state,
        'text': f'今日完成 {done}/{len(active)}',
        'completed': done,
        'total': len(active),
        'details': header_note + '\n' + '\n\n'.join(r['details'] for r in public_periods),
        'periods': public_periods,
    }


def atomic_write(path, data):
    """Atomically write private state with 0600 permissions."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as handle:
        staged = Path(handle.name)
        handle.write(data)
    try:
        os.chmod(staged, 0o600)
        os.replace(staged, path)
    finally:
        staged.unlink(missing_ok=True)


def resolve_run_folder(runs_root, raw_log):
    """Resolve a recorded run log directory only if it stays inside runs_root."""
    if not raw_log:
        return None
    root = Path(runs_root).resolve()
    raw = Path(raw_log)
    resolved = raw.resolve()
    if root in resolved.parents and resolved.is_dir():
        return resolved
    if raw.parent.name == root.name:
        candidate = root / raw.name
        if not candidate.is_symlink() and candidate.is_dir() and root in candidate.resolve().parents:
            return candidate.resolve()
    return None


def rotate_log(path, max_bytes=5 * 1024 * 1024):
    """Rotate a single backup copy once a log file exceeds max_bytes."""
    try:
        path = Path(path)
        if path.is_file() and path.stat().st_size > max_bytes:
            os.replace(path, path.with_name(path.name + '.1'))
    except OSError:
        pass


def prune_run_dirs(directory, keep=200):
    """Retain the newest keep non-symlink run directories under directory."""
    import shutil
    try:
        directory = Path(directory)
        if not directory.is_dir():
            return
        entries = sorted(
            (p for p in directory.iterdir() if p.is_dir() and not p.is_symlink()),
            key=lambda p: p.stat().st_mtime,
            reverse=True,
        )
        for stale_dir in entries[keep:]:
            shutil.rmtree(stale_dir, ignore_errors=True)
    except OSError:
        pass


def make_action_token(digest, is_retry):
    """Create a retry context digest token or a one-time manual run token."""
    return digest if is_retry else f'{digest[:16]}-{uuid.uuid4().hex}'


def valid_action_token(digest, token, is_retry):
    """Validate a preview-issued retry or manual action token against context."""
    if is_retry:
        return token == digest
    return not token or bool(re.fullmatch(digest[:16] + r'-[0-9a-f]{32}', token))


class Ledger:
    def __init__(self, path):
        self.db = sqlite3.connect(path, timeout=5.0)
        self.db.execute('PRAGMA journal_mode=WAL')
        self.db.execute('''CREATE TABLE IF NOT EXISTS runs (
            account TEXT, occurrence TEXT, status TEXT, started TEXT, finished TEXT,
            attempts INTEGER DEFAULT 0, exit_code INTEGER, log TEXT,
            PRIMARY KEY(account, occurrence))''')
        self.db.execute('CREATE INDEX IF NOT EXISTS runs_account_started ON runs(account,started)')
        # Caller holds the singleton lock: no earlier running record can be live.
        self.db.execute("UPDATE runs SET status='unknown', finished=? WHERE status='running'", (stamp(),))
        self.db.commit()

    def claim(self, account, occurrence, log):
        try:
            self.db.execute('INSERT INTO runs(account,occurrence,status,started,log) VALUES(?,?,?,?,?)',
                            (account, occurrence, 'running', stamp(), str(log)))
            self.db.commit()
            return True
        except sqlite3.IntegrityError:
            return False

    def finish(self, account, occurrence, status, code, attempts):
        self.db.execute('UPDATE runs SET status=?,finished=?,exit_code=?,attempts=? WHERE account=? AND occurrence=?',
                        (status, stamp(), code, attempts, account, occurrence))
        self.db.commit()

    def record_retry(self, table, account, occurrence, parent_occurrence, source_occurrence):
        self.db.execute(f'''CREATE TABLE IF NOT EXISTS {table}(
            account TEXT, occurrence TEXT, parent_occurrence TEXT, source_occurrence TEXT,
            PRIMARY KEY(account, occurrence))''')
        self.db.execute(
            f'INSERT OR IGNORE INTO {table} VALUES(?,?,?,?)',
            (account, occurrence, parent_occurrence, source_occurrence),
        )
        self.db.commit()

    def close(self):
        self.db.close()


def event_result(path, code):
    """Retry only explicit structured transient errors, never text guesses."""
    if code == 124 or code < 0:
        return 'unknown', False
    completed = False
    errors = []
    for line in path.read_text(errors='replace').splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        completed |= event.get('type') == 'turn.completed'
        error = event.get('error')
        if isinstance(error, dict) and isinstance(error.get('code'), str):
            errors.append(error['code'])
    if code == 0 and completed:
        return 'succeeded', False
    if any(e in {'insufficient_quota', 'quota_exceeded', 'rate_limit_exceeded', 'usage_limit_reached'} for e in errors):
        return 'quota_failed', False
    if any(e in {'unauthorized', 'invalid_api_key', 'authentication_error'} for e in errors):
        return 'auth_failed', False
    return ('failed' if code else 'unknown'), bool(errors) and all(e in {'service_unavailable', 'connection_refused'} for e in errors)


def network_ready(url, env, folder, seconds, deadline):
    end = min(deadline, time.monotonic() + seconds)
    attempt = 0
    while time.monotonic() < end:
        attempt += 1
        with (folder / 'network.log').open('ab') as output:
            # Any HTTP response proves transport readiness, not application health.
            code = execute(['/usr/bin/curl', '--silent', '--show-error', '--head',
                            '--output', '/dev/null', '--connect-timeout', '5', '--max-time', '10', url],
                           env, folder, output, min(10, end - time.monotonic()))
        if code == 0:
            return True
        time.sleep(max(0, min(2 ** min(attempt, 3), end - time.monotonic())))
    return False

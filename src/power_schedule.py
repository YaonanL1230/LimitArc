"""Synchronize a project-owned repeating wake to the next target-zone slot."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import threading
import time
from xml.parsers.expat import ExpatError

import scheduling
from app_identifiers import DAILY_LABEL, daily_agent_path
from runtime import file_stamp, locked

ROOT = Path(__file__).resolve().parents[1]
STATE = ROOT / '.local/power'
AUTOWAKE_PLIST = Path('/Library/Preferences/SystemConfiguration/com.apple.AutoWake.plist')
_SYNC_CACHE_LOCK = threading.Lock()
_SYNC_CACHE = {}
_ORIG_SUBPROCESS_RUN = subprocess.run


def schedule():
    return subprocess.run(['/usr/bin/pmset', '-g', 'sched'], check=True,
                          capture_output=True, text=True, timeout=10,
                          env={**os.environ, 'LC_ALL': 'C'}).stdout


_ORIG_SCHEDULE = schedule


def repeating(text):
    if 'Repeating power events:' not in text:
        return ''
    return text.split('Repeating power events:', 1)[1].split('Scheduled power events:', 1)[0].strip()


def wake_time(text):
    match = re.fullmatch(r'wake(?:or)?poweron at (\d{1,2}):(\d{2})(?::\d{2})?(AM|PM)? every day',
                         ' '.join(repeating(text).split()), re.IGNORECASE)
    if not match:
        return None
    hour, minute = int(match[1]), int(match[2])
    if match[3]:
        hour = hour % 12 + (12 if match[3].upper() == 'PM' else 0)
    return f'{hour:02}:{minute:02}'


def owned_time(marker):
    if not marker.exists():
        return None
    # Also understands the original fixed-time installer ownership marker.
    match = re.search(r'pmset repeat wakeorpoweron MTWRFSU (\d{2}:\d{2}):\d{2}$', marker.read_text().strip())
    return match[1] if match else None


def _backoff_active(path, desired, actual, seconds):
    if seconds <= 0 or not path.exists():
        return False
    try:
        state = json.loads(path.read_text())
        return (state.get('desired') == desired and state.get('actual') == actual
                and 0 <= time.time() - float(state.get('at', 0)) < seconds)
    except (OSError, ValueError, TypeError):
        return False


def _daily_agent_installed():
    try:
        with daily_agent_path().open('rb') as source:
            job = plistlib.load(source)
        return (isinstance(job, dict) and job.get('Label') == DAILY_LABEL
                and job.get('ProgramArguments') == [str(ROOT / 'src/wake.sh')])
    except (OSError, ValueError, ExpatError):
        return False


def sync(cfg, interactive=False, now=None, local_zone=None, *, backoff_seconds=0):
    next_wake = scheduling.next_wake(cfg, now, local_zone)
    desired = next_wake.strftime('%H:%M') if next_wake else None
    if desired is None and not STATE.is_dir():
        return {'synced': True, 'local_wake': None, 'message': '每日唤醒已停用。'}
    can_cache = (
        not interactive and backoff_seconds > 0 and now is None and local_zone is None
        and schedule is _ORIG_SCHEDULE and subprocess.run is _ORIG_SUBPROCESS_RUN
    )
    cache_key = None
    if can_cache:
        plist_stamp = file_stamp(AUTOWAKE_PLIST)
        cache_key = (
            str(STATE), desired, plist_stamp, file_stamp(daily_agent_path()),
            file_stamp(STATE / 'owned-wake.txt'),
            file_stamp(STATE / 'sync-backoff.json'),
        )
        now_mono = time.monotonic()
        with _SYNC_CACHE_LOCK:
            cached = _SYNC_CACHE.get(cache_key)
        if cached is not None and now_mono < cached[0]:
            return dict(cached[1])
    elif interactive or backoff_seconds == 0:
        with _SYNC_CACHE_LOCK:
            _SYNC_CACHE.clear()
    command = ['sudo', '/usr/bin/pmset', 'repeat', 'wakeorpoweron', 'MTWRFSU', desired + ':00'] if desired else ['sudo', '/usr/bin/pmset', 'repeat', 'cancel']
    prompt = 'Power wake needs synchronization. Run in Terminal: python3 src/wake.py power-install'
    report = {'synced': False, 'local_wake': desired, 'message': prompt}
    def _remember(result):
        if cache_key is not None and result.get('local_wake') == desired:
            # Refresh file stamps after any potential state update, and bound TTL if plist absent or throttled.
            final_plist = file_stamp(AUTOWAKE_PLIST)
            final_key = (
                str(STATE), desired, final_plist, file_stamp(daily_agent_path()),
                file_stamp(STATE / 'owned-wake.txt'),
                file_stamp(STATE / 'sync-backoff.json'),
            )
            ttl = 60.0 if (final_plist is None or not result.get('synced')) else 300.0
            with _SYNC_CACHE_LOCK:
                if len(_SYNC_CACHE) >= 8:
                    _SYNC_CACHE.clear()
                _SYNC_CACHE[final_key] = (time.monotonic() + ttl, dict(result))
        return result
    try:
        with locked(STATE / 'management.lock'):
            marker = STATE / 'owned-wake.txt'
            # Uninstall removes the daily job before clearing its owned plan under this lock.
            # A menu process may still be polling with the saved schedule intact.
            if not interactive and not owned_time(marker) and not _daily_agent_installed():
                report.update(synced=desired is None, local_wake=None,
                              message='每日唤醒代理尚未安装。' if desired else '每日唤醒已停用。')
                return report
            before = schedule()
            backoff = STATE / 'sync-backoff.json'
            actual = wake_time(before)
            if desired is None:
                if not repeating(before):
                    backoff.unlink(missing_ok=True)
                    report.update(synced=True, message='每日唤醒已停用。')
                    return _remember(report)
                if actual is None or actual != owned_time(marker):
                    report['message'] = '其他应用的电源计划已保留。'
                    return _remember(report)
            if actual == desired:
                backoff.unlink(missing_ok=True)
                report.update(synced=True, message=f'Power wake synchronized at local {desired}.')
                return _remember(report)
            if repeating(before) and actual != owned_time(marker):
                report['message'] = 'Power wake conflicts with another repeating schedule; review pmset -g sched before synchronization.'
                return _remember(report)
            if repeating(before) and actual is None:
                report['message'] = 'Power wake has additional/unrecognized repeating events; review pmset -g sched.'
                return _remember(report)
            if not interactive and _backoff_active(backoff, desired, actual, backoff_seconds):
                report['throttled'] = True
                return _remember(report)
            (STATE / 'before-install.txt').write_text(before)
            invocation = command if interactive else ['sudo', '-n', *command[1:]]
            result = subprocess.run(invocation, capture_output=not interactive, text=True,
                                    timeout=None if interactive else 10)
            if result.returncode != 0:
                if not interactive and backoff_seconds > 0:
                    backoff.write_text(json.dumps({'desired': desired, 'actual': actual, 'at': time.time()}))
                return _remember(report)
            backoff.unlink(missing_ok=True)
            # Preserve ownership if verification is interrupted or fails.
            if desired:
                marker.write_text(' '.join(command))
            after = schedule()
            (STATE / 'after-install.txt').write_text(after)
            if wake_time(after) != desired or (desired is None and repeating(after)):
                report['message'] = 'pmset write could not be verified. ' + prompt
                return report
            if desired is None:
                marker.unlink(missing_ok=True)
            report.update(synced=True, message=f'Power wake synchronized at local {desired}.')
            return _remember(report)
    except BlockingIOError:
        try:
            current = schedule()
            actual = wake_time(current)
            has_repeat = bool(repeating(current))
            if desired is None and not has_repeat:
                report.update(synced=True, throttled=True, message='每日唤醒已停用。')
            elif desired is not None and actual == desired:
                report.update(synced=True, throttled=True, message=f'Power wake synchronized at local {desired}.')
            else:
                report.update(synced=False, throttled=True, message='')
        except (OSError, subprocess.SubprocessError):
            report.update(synced=False, throttled=True, message='')
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        report['message'] = f'{prompt} ({error})'
    return report


def manage(action):
    import wake
    if action != 'remove':
        report = sync(wake.config(), interactive=(action == 'install'))
        print(scheduling.display(wake.config()))
        print(report['message'])
        return 0 if report['synced'] else 1
    with locked(STATE / 'management.lock'):
        before = schedule()
        marker = STATE / 'owned-wake.txt'
        if not repeating(before):
            marker.unlink(missing_ok=True)
            return 0
        actual = wake_time(before)
        if actual is None or actual != owned_time(marker):
            raise ValueError('Repeating schedule is unowned or changed; events preserved.')
        (STATE / 'before-remove.txt').write_text(before)
        subprocess.run(['sudo', '/usr/bin/pmset', 'repeat', 'cancel'], check=True)
        after = schedule()
        (STATE / 'after-remove.txt').write_text(after)
        if repeating(after):
            raise ValueError('Repeating schedule removal could not be verified.')
        marker.unlink()
        return 0


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=['check', 'install', 'remove'])
    try:
        sys.exit(manage(parser.parse_args().action))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f'Error: {error}', file=sys.stderr)
        sys.exit(1)

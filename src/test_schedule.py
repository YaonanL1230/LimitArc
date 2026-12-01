"""Run an isolated interval-trigger test and retain evidence under work/."""
import argparse
import datetime
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import time
import uuid

from wake import LABEL, ROOT, rendered, config
from runtime import now_fixed


def completion(state):
    """Only count a completed run, never an idle job that has not run."""
    runs = re.search(r'^\s*runs = (\d+)\s*$', state, re.M)
    code = re.search(r'^\s*last exit code = (-?\d+)\s*$', state, re.M)
    running = re.search(r'^\s*state = running\s*$', state, re.M)
    if runs and int(runs[1]) > 0 and code and not running:
        return int(code[1])
    return None


def calendar_time(now):
    # Allow two full minutes, rounding upward rather than shortening the lead time.
    return (now + datetime.timedelta(minutes=3)).replace(second=0, microsecond=0)


def capture(folder, name, command):
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=15)
        output = result.stdout + result.stderr
        (folder / name).write_text(f'exit={result.returncode}\n{output}')
        return result.returncode, output
    except (OSError, subprocess.TimeoutExpired) as error:
        (folder / name).write_text(str(error))
        return 1, str(error)


def main(request_mode=False):
    work = ROOT / 'work'
    work.mkdir(exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix='calendar-test-', dir=work))
    label = f'{LABEL}-test.' + uuid.uuid4().hex[:12]
    domain = f'gui/{os.getuid()}'
    service = f'{domain}/{label}'
    when = now_fixed() + datetime.timedelta(seconds=60)
    data = plistlib.loads(rendered().encode())
    data['Label'] = label
    # Match the production calendar shape exactly: Hour and Minute only.
    data.pop('StartCalendarInterval', None)
    data['StartInterval'] = 60
    data['RunAtLoad'] = False
    data['StandardOutPath'] = str(folder / 'launcher.log')
    data['StandardErrorPath'] = str(folder / 'launcher.log')
    if request_mode:
        data['ProgramArguments'] = [str(ROOT / 'src/wake.sh'), '--manual', '--run-id', label]
    else:
        data['ProgramArguments'] = ['/bin/date', '-u', '+%Y-%m-%dT%H:%M:%SZ']
    grace = config()['total_timeout_seconds'] + 30 if request_mode else 60
    path = folder / 'test.plist'
    path.write_bytes(plistlib.dumps(data))
    (folder / 'schedule.txt').write_text(f'Created: {now_fixed().isoformat()}\nExpected interval trigger (UTC-06:00): {when}\nService: {service}\n')
    print(f'Diagnostics: {folder}', flush=True)
    loaded = False
    keeper = None
    outcome = 1
    try:
        code, output = capture(folder, 'bootstrap.txt', ['launchctl', 'bootstrap', domain, str(path)])
        if code:
            print(f'Could not register test: {output}', flush=True)
            return 1
        loaded = True
        try:
            keeper = subprocess.Popen(['/usr/bin/caffeinate', '-i', '-t', str(grace + 240)])
        except OSError:
            print('Could not prevent idle sleep; keep the Mac awake.', flush=True)
        print(f'Interval test: expected around {when}. Keep the lid open. No immediate request is sent.', flush=True)
        # Allow the normal request deadline plus scheduling grace after the target.
        deadline = time.monotonic() + (when - now_fixed()).total_seconds() + grace
        last_progress = 0
        while time.monotonic() < deadline:
            code, state = capture(folder, 'latest-state.txt', ['launchctl', 'print', service])
            if code:
                print('Test job could not be inspected; see latest-state.txt.', flush=True)
                break
            result = completion(state)
            if result is not None:
                outcome = 0 if result == 0 else 1
                print(f'Interval job completed with exit code {result}.', flush=True)
                break
            if time.monotonic() - last_progress >= 30:
                print(f'{now_fixed():%H:%M:%S}: waiting for interval job completion...', flush=True)
                last_progress = time.monotonic()
            time.sleep(2)
        else:
            print('FAILED: interval job did not complete before the deadline.', flush=True)
        capture(folder, 'final-state.txt', ['launchctl', 'print', service])
        if outcome:
            capture(folder, 'disabled-services.txt', ['launchctl', 'print-disabled', domain])
            capture(folder, 'power-assertions.txt', ['pmset', '-g', 'assertions'])
            capture(folder, 'system-log.txt', ['/usr/bin/log', 'show', '--last', '10m', '--style', 'compact', '--predicate', f'eventMessage CONTAINS "{label}"'])
        for name in ('wake.log', 'launcher.log'):
            if (folder / name).exists():
                print((folder / name).read_text(errors='replace'), flush=True)
    except KeyboardInterrupt:
        print('Test interrupted.', flush=True)
        outcome = 130
    finally:
        if loaded:
            code, output = capture(folder, 'cleanup.txt', ['launchctl', 'bootout', service])
            if code:
                outcome = 1
                print(f'Cleanup FAILED. Run: launchctl bootout {service}\n{output}', flush=True)
            else:
                print('Temporary job removed; daily job unchanged.', flush=True)
        if keeper:
            keeper.terminate()
            keeper.wait()
        (folder / 'result.txt').write_text(f'exit={outcome}\n')
        print(f'Evidence retained in {folder}', flush=True)
    return outcome


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--request', action='store_true', help='send real Codex requests instead of the date-only probe')
    sys.exit(main(parser.parse_args().request))

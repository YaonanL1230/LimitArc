"""Login launch agent for the menu application."""
import os
from pathlib import Path
import plistlib
import subprocess

import wake
from app_identifiers import BUNDLE_ID, LOGIN_LABEL as LABEL
from runtime import locked

def target():
    return Path.home() / 'Library/LaunchAgents' / f'{LABEL}.plist'


def configured():
    try:
        data = plistlib.loads(target().read_bytes())
        return data.get('Label') == LABEL and data.get('RunAtLoad') is True
    except (OSError, ValueError, plistlib.InvalidFileException):
        return False


def set_enabled(enabled):
    path = target()
    domain = f'gui/{os.getuid()}'
    service = f'{domain}/{LABEL}'
    with locked(wake.ROOT / '.local/state/menu-login.lock'):
        if enabled:
            app = Path('/Applications/LimitArc.app')
            try:
                info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
            except (OSError, ValueError, plistlib.InvalidFileException):
                info = {}
            if info.get('CFBundleIdentifier') != BUNDLE_ID or info.get('ProjectRoot') != str(wake.ROOT):
                app = wake.ROOT / 'exports/LimitArc.app'
            if not (app / 'Contents/MacOS/LimitArc').is_file():
                raise ValueError('请先运行 src/menu.sh 构建菜单栏应用。')
            path.parent.mkdir(parents=True, exist_ok=True)
            # open delegates to Launch Services, so unloading this agent does not
            # terminate the menu app that the user is currently interacting with.
            data = plistlib.dumps({'Label': LABEL,
                                   'ProgramArguments': ['/usr/bin/open', '-g', str(app)],
                                   'RunAtLoad': True})
            wake.install(path, domain, service, data)
        else:
            loaded = subprocess.run(['/bin/launchctl', 'print', service], capture_output=True).returncode == 0
            if loaded:
                subprocess.run(['/bin/launchctl', 'bootout', service], check=True)
            path.unlink(missing_ok=True)
    return '已开启登录时启动。' if enabled else '已关闭登录时启动。'

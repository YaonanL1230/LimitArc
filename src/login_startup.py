"""Login launch agent for the menu application."""
import os
import plistlib
import subprocess

import wake
from app_identifiers import LOGIN_LABEL as LABEL, login_agent_path, resolve_app_bundle
from runtime import BoundedCache, file_stamp, locked

_CONFIGURED_CACHE = BoundedCache(8)


def target():
    return login_agent_path()


def configured():
    path = target()
    stamp = file_stamp(path)
    if stamp is None:
        return False
    key = (str(path), LABEL, stamp)
    cached = _CONFIGURED_CACHE.get(key)
    if cached is not None:
        return cached
    try:
        data = plistlib.loads(path.read_bytes())
        result = data.get('Label') == LABEL and data.get('RunAtLoad') is True
    except (OSError, ValueError, plistlib.InvalidFileException):
        result = False
    return _CONFIGURED_CACHE.set(key, result)


def set_enabled(enabled):
    path = target()
    domain = f'gui/{os.getuid()}'
    service = f'{domain}/{LABEL}'
    with locked(wake.ROOT / '.local/state/menu-login.lock'):
        if enabled:
            app = resolve_app_bundle(wake.ROOT)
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

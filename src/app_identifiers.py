"""Identifiers shared by the app builder and macOS launch agents."""
import json
from pathlib import Path
import plistlib
import re


def valid_identifier(value):
    return isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', value) is not None


_config = json.loads((Path(__file__).resolve().parent.parent / 'config/identifiers.json').read_text())
BUNDLE_ID = _config['bundle_id']
LAUNCHD_PREFIX = _config['launchd_prefix']
if not all(map(valid_identifier, (BUNDLE_ID, LAUNCHD_PREFIX))):
    raise ValueError('Invalid identifier in config/identifiers.json')

DAILY_LABEL = f'{LAUNCHD_PREFIX}.daily'
LOGIN_LABEL = f'{LAUNCHD_PREFIX}.login'


def daily_agent_path():
    return Path.home() / 'Library/LaunchAgents' / f'{DAILY_LABEL}.plist'


def login_agent_path():
    return Path.home() / 'Library/LaunchAgents' / f'{LOGIN_LABEL}.plist'


def resolve_app_bundle(root, installed_app=Path('/Applications/LimitArc.app')):
    """Return installed LimitArc.app if it matches this checkout, else exports/LimitArc.app."""
    root = Path(root)
    try:
        info = plistlib.loads((installed_app / 'Contents/Info.plist').read_bytes())
    except (OSError, ValueError, plistlib.InvalidFileException):
        info = {}
    if info.get('CFBundleIdentifier') == BUNDLE_ID and info.get('ProjectRoot') == str(root):
        return installed_app
    return root / 'exports/LimitArc.app'


if __name__ == '__main__':
    print(BUNDLE_ID)
    print(LAUNCHD_PREFIX)

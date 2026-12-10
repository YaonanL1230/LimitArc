"""Identifiers shared by the app builder and macOS launch agents."""
import json
from pathlib import Path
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


if __name__ == '__main__':
    print(BUNDLE_ID)
    print(LAUNCHD_PREFIX)

"""One-time migration of Preferences and this checkout's LaunchAgents."""
import argparse
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

from app_identifiers import BUNDLE_ID, DAILY_LABEL, LOGIN_LABEL, valid_identifier

CARD_KEYS = frozenset({
    'desktopCardMode', 'desktopCardSize', 'desktopCardHidden', 'desktopCardLocked',
    'desktopCardPosition', 'desktopOrbPosition', 'cardOpacity', 'restoreOpacityOnHover', 'orbTriggerMode',
})
APP_KEYS = frozenset({
    'monitored_route_id', 'emeraldAutomaticHealthEnabled', 'emeraldHealthLastStart',
    'emeraldHealthLastResult', 'emeraldStatsLocalZone', 'emeraldStatsWeeks', 'emeraldStatsMetric',
    'emeraldStatsRaw', 'panelAppearance', 'panelPalette', 'menuBarDisplayMode', 'popoverLastCodexSubscription',
    'notificationsEnabled', 'notificationsLowQuota', 'notificationsResetRecovery',
    'notificationsWakeFailures', 'notificationsEmeraldOutage',
})
MIGRATION_KEY = 'legacyIdentifiersMigrated'


def legacy_prefix(raw):
    if not valid_identifier(raw):
        raise ValueError('The legacy app ID must be a reverse-DNS identifier.')
    prefix = raw.removesuffix('.menu')
    if f'{prefix}.menu' == BUNDLE_ID or not valid_identifier(prefix):
        raise ValueError('The legacy app ID must differ from the new ID.')
    return prefix


def merged_preferences(old, current):
    if current.get(MIGRATION_KEY) is True:
        return current
    result = {**{key: old[key] for key in APP_KEYS & old.keys()}, **current}
    if CARD_KEYS.isdisjoint(current) and not CARD_KEYS.isdisjoint(old):
        result.update({key: old[key] for key in CARD_KEYS & old.keys()})
        result.setdefault('orbTriggerMode', 'hover')  # Existing orbs were hover-only.
    result[MIGRATION_KEY] = True
    return result


def defaults(domain):
    command = subprocess.run(['/usr/bin/defaults', 'export', domain, '-'], capture_output=True)
    return plistlib.loads(command.stdout) if command.returncode == 0 else {}


def migrate_preferences(prefix):
    old, current = defaults(f'{prefix}.menu'), defaults(BUNDLE_ID)
    result = merged_preferences(old, current)
    if result != current:
        subprocess.run(['/usr/bin/defaults', 'import', BUNDLE_ID, '-'], input=plistlib.dumps(result), check=True)
    copied = sum(result.get(key) == old[key] and key not in current for key in CARD_KEYS & old.keys())
    print(f'Preferences migration copied {copied} desktop-card settings.')


def launchctl(*args, check=False):
    return subprocess.run(['/bin/launchctl', *args], capture_output=True, text=True, check=check)


def read_agent(path, label, valid_program):
    if not path.exists():
        return None
    if path.is_symlink():
        raise ValueError(f'Refusing a linked LaunchAgent file ({label}).')
    data = plistlib.loads(path.read_bytes())
    if data.get('Label') != label or not valid_program(data.get('ProgramArguments', [])):
        raise ValueError(f'Refusing to replace an unrecognized LaunchAgent ({label}).')
    return data


def replace_job(agents, domain, old_label, new_label, payload, valid_program):
    old = agents / f'{old_label}.plist'
    new = agents / f'{new_label}.plist'
    old_data = read_agent(old, old_label, valid_program)
    old_loaded = launchctl('print', f'{domain}/{old_label}').returncode == 0
    if old_data is None and not old_loaded:
        return False
    if old_data is None:
        raise ValueError(f'Old job {old_label} has no verified plist to restore on failure.')

    new_data = read_agent(new, new_label, valid_program)
    new_loaded = launchctl('print', f'{domain}/{new_label}').returncode == 0
    if new_loaded and new_data is None:
        raise ValueError(f'New job {new_label} is loaded without a verified plist.')
    with tempfile.NamedTemporaryFile(dir=agents, delete=False) as file:
        staged = Path(file.name)
        file.write(plistlib.dumps(payload))
    bootstrapped = False
    try:
        if old_loaded:
            launchctl('bootout', f'{domain}/{old_label}', check=True)
        try:
            if new_data is None:
                os.replace(staged, new)
            if not new_loaded:
                launchctl('bootstrap', domain, str(new), check=True)
                bootstrapped = True
            launchctl('print', f'{domain}/{new_label}', check=True)
            old.unlink()
        except (OSError, subprocess.CalledProcessError):
            if bootstrapped:
                launchctl('bootout', f'{domain}/{new_label}', check=True)
            if new_data is None:
                new.unlink(missing_ok=True)
            if old_loaded:
                launchctl('bootstrap', domain, str(old), check=True)
            raise
    finally:
        staged.unlink(missing_ok=True)
    print(f'Migrated LaunchAgent to {new_label}.')
    return True


def migrate_agents(prefix, installed_app):
    import wake

    namespace = prefix.rsplit('.', 1)[0]
    agents = Path.home() / 'Library/LaunchAgents'
    domain = f'gui/{os.getuid()}'
    daily = plistlib.loads(wake.rendered().encode())
    daily['RunAtLoad'] = False  # Keep interval polling, without forcing an execution during installation.
    login = {'Label': LOGIN_LABEL, 'ProgramArguments': ['/usr/bin/open', '-g', str(installed_app)], 'RunAtLoad': True}

    def daily_program(args):
        if len(args) != 1:
            return False
        executable = Path(args[0])
        return (executable == wake.ROOT / 'src/wake.sh' or
                executable == wake.ROOT.with_name(prefix.rsplit('.', 1)[-1]) / 'src/wake.sh')

    def login_program(args):
        if len(args) < 2 or args[0] != '/usr/bin/open':
            return False
        target = Path(args[-1])
        return target in (installed_app, installed_app.with_name('Codex Wake.app'), wake.ROOT / 'exports/LimitArc.app')

    if f'{namespace}.codex-daily' != DAILY_LABEL:
        replace_job(agents, domain, f'{namespace}.codex-daily', DAILY_LABEL, daily, daily_program)
    if f'{prefix}.menu-login' != LOGIN_LABEL:
        replace_job(agents, domain, f'{prefix}.menu-login', LOGIN_LABEL, login, login_program)

    # Retire leftover test/pilot jobs from the same legacy LimitArc namespace.
    # These have no portable schedule equivalent and the daily job already covers both providers.
    pattern = re.compile(rf'{re.escape(namespace)}\.(?:codex-daily-test\.[a-f0-9]+|limitArc\.agy-wake-pilot)', re.I)
    loaded = {line.split()[-1] for line in launchctl('list', check=True).stdout.splitlines() if line.split()}
    files = {path.stem for path in agents.glob('*.plist')}
    for label in sorted(loaded | files):
        if not pattern.fullmatch(label):
            continue
        path = agents / f'{label}.plist'
        if path.exists():
            if path.is_symlink() or plistlib.loads(path.read_bytes()).get('Label') != label:
                raise ValueError(f'Refusing to remove an unrecognized LaunchAgent ({label}).')
        if label in loaded:
            launchctl('bootout', f'{domain}/{label}', check=True)
        path.unlink(missing_ok=True)
        print('Retired an obsolete LimitArc pilot or test job.')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('phase', choices=['validate', 'preferences', 'agents'])
    parser.add_argument('legacy_id', type=legacy_prefix)
    parser.add_argument('--app', type=Path, default=Path('/Applications/LimitArc.app'))
    args = parser.parse_args()
    if args.phase == 'validate':
        print(f'{args.legacy_id}.menu')
    elif args.phase == 'preferences':
        migrate_preferences(args.legacy_id)
    else:
        migrate_agents(args.legacy_id, args.app)


if __name__ == '__main__':
    main()

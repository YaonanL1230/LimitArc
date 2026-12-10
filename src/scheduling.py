"""Target-zone scheduling and DST-aware conversion to macOS local time."""
import datetime as dt
import os
from pathlib import Path
import time
from zoneinfo import ZoneInfo

UTC = dt.timezone.utc
MINUTE = dt.timedelta(minutes=1)
_ZONE_CACHE = {}
_LOCALTIME_CACHE = None


def _zone(name):
    cached = _ZONE_CACHE.get(name)
    if cached is None:
        cached = ZoneInfo(name)
        _ZONE_CACHE[name] = cached
    return cached


def _localtime_state():
    global _LOCALTIME_CACHE
    now_mono = time.monotonic()
    cached = _LOCALTIME_CACHE
    if cached is not None and now_mono < cached[3]:
        return cached[1], cached[2], cached[0]
    try:
        link = os.readlink('/etc/localtime')
        key = link
    except OSError:
        try:
            st = os.stat('/etc/localtime')
            link = None
            key = (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns)
        except OSError:
            return None, None, None
    if cached is not None and cached[0] == key:
        _LOCALTIME_CACHE = (key, cached[1], cached[2], now_mono + 2.0)
        return cached[1], cached[2], key
    target = os.path.realpath('/etc/localtime')
    name = target.partition('/zoneinfo/')[2]
    try:
        zone_name = _zone(name).key if name else 'Etc/UTC'
    except (ValueError, KeyError):
        zone_name = 'Etc/UTC'
    with open('/etc/localtime', 'rb') as source:
        tz = ZoneInfo.from_file(source)
    _LOCALTIME_CACHE = (key, tz, zone_name, now_mono + 2.0)
    return tz, zone_name, key


def times(cfg):
    configured = cfg['target_times'] if 'target_times' in cfg else [cfg.get('target_time')]
    return [t for t in configured if t and t not in cfg.get('disabled_target_times', [])]


def _at_time(day, hhmm, zone):
    return dt.datetime.combine(day, dt.time.fromisoformat(hhmm), tzinfo=zone).replace(fold=0)


def exists(target):
    # A spring-forward gap cannot round-trip. A repeated time uses its first occurrence.
    return target.astimezone(UTC).astimezone(target.tzinfo) == target


def _clock(cfg, now):
    now = now or dt.datetime.now(UTC)
    if now.tzinfo is None:
        raise ValueError('A timezone-aware clock is required')
    return now.astimezone(_zone(cfg['target_timezone']))


def targets_today(cfg, now=None):
    clock = _clock(cfg, now)
    candidates = (_at_time(clock.date(), value, clock.tzinfo) for value in times(cfg))
    return [target for target in candidates if exists(target)]


def target_today(cfg, now=None):
    # A nominal period is also needed to label a skipped time in the menu.
    clock = _clock(cfg, now)
    return _at_time(clock.date(), cfg['target_time'], clock.tzinfo)


def due_slots(cfg, now):
    return [t.isoformat(timespec='minutes') for t in targets_today(cfg, now) if t.astimezone(UTC) <= now.astimezone(UTC)]


def next_target(cfg, now=None):
    clock = _clock(cfg, now)
    daily = times(cfg)
    if not daily:
        return None
    day = clock.date()
    while True:
        for hhmm in daily:
            target = _at_time(day, hhmm, clock.tzinfo)
            if exists(target) and target.astimezone(UTC) > clock.astimezone(UTC):
                return target
        day += dt.timedelta(days=1)


def system_zone():
    tz, _, _ = _localtime_state()
    if tz is not None:
        return tz
    with Path('/etc/localtime').open('rb') as source:
        return ZoneInfo.from_file(source)


def system_zone_name():
    # macOS points /etc/localtime into the IANA zoneinfo tree. Use the name
    # rather than a current offset so future slots still follow DST.
    _, name, _ = _localtime_state()
    if name is not None:
        return name
    location = str(Path('/etc/localtime').resolve())
    parsed = location.partition('/zoneinfo/')[2]
    try:
        return _zone(parsed).key if parsed else 'Etc/UTC'
    except (ValueError, KeyError):
        return 'Etc/UTC'


def next_request(cfg, now=None):
    """Next future slot eligible for at least one configured provider."""
    clock = _clock(cfg, now)
    if any(a.get('enabled', True) for a in cfg.get('accounts', [{}])):
        return next_target(cfg, clock)
    agy = cfg.get('agy_wake')
    if not isinstance(agy, dict) or agy.get('enabled') is not True or not agy.get('targets'):
        return None
    pilot = agy.get('only_slot')
    if not pilot:
        return next_target(cfg, clock)
    try:
        slot = dt.datetime.fromisoformat(pilot)
    except (ValueError, TypeError):
        return None
    if slot.tzinfo is None or slot <= clock.astimezone(UTC):
        return None
    return next((t for t in targets_today(cfg, slot) if t.isoformat(timespec='minutes') == pilot), None)


def _wake_for(target, local_zone):
    return (target.astimezone(UTC) - MINUTE).astimezone(local_zone or system_zone())


def next_wake(cfg, now=None, local_zone=None):
    target = next_request(cfg, now)
    return _wake_for(target, local_zone) if target else None


def display(cfg, now=None, local_zone=None):
    target = next_request(cfg, now)
    if target is None:
        return '每日唤醒已停用'
    local = _wake_for(target, local_zone)
    offset = target.utcoffset().total_seconds() / 3600
    return f'Target: {target:%H:%M} UTC{offset:+g} (local wake at {local:%H:%M})'

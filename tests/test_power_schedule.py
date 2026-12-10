import datetime as dt
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from zoneinfo import ZoneInfo

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import power_schedule as power
import scheduling

EMPTY = "Scheduled power events:\n [0] wake at 11/12/2026 17:58:20 by 'Apple'\n"
OURS = 'Repeating power events:\n  wakepoweron at 4:29PM every day\n' + EMPTY
CFG = {'target_timezone': 'Asia/Shanghai', 'target_time': '06:30'}
NOW = dt.datetime(2026, 11, 12, 12, tzinfo=dt.timezone.utc)


class PowerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.state = Path(temp.name)
        patcher = patch.object(power, 'STATE', self.state)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.agent = self.state / 'daily.plist'
        self.agent.write_bytes(plistlib.dumps({'Label': power.DAILY_LABEL,
                                              'ProgramArguments': [str(power.ROOT / 'src/wake.sh')]}))
        agent_path = patch.object(power, 'daily_agent_path', return_value=self.agent)
        agent_path.start()
        self.addCleanup(agent_path.stop)

    def own(self):
        (self.state / 'owned-wake.txt').write_text('sudo /usr/bin/pmset repeat wakeorpoweron MTWRFSU 16:29:45')

    def sync(self):
        return power.sync(CFG, now=NOW, local_zone=ZoneInfo('America/Chicago'))

    def test_minute_precision_and_wrong_schedules(self):
        self.assertEqual(power.wake_time(OURS), '16:29')
        self.assertEqual(power.wake_time(OURS.replace('4:29PM','4:29:45PM')), '16:29')
        self.assertEqual(power.wake_time(OURS.replace('4:29PM','16:29')), '16:29')
        self.assertIsNone(power.wake_time(OURS.replace('every day','weekdays')))
        self.assertIsNone(power.wake_time(OURS.replace('wakepoweron','shutdown')))

    def test_matching_schedule_is_noop(self):
        self.own()
        with patch.object(power, 'schedule', return_value=OURS), patch.object(power.subprocess, 'run') as run:
            self.assertTrue(self.sync()['synced'])
        run.assert_not_called()

    def test_install_verifies_and_retains_evidence(self):
        with patch.object(power, 'schedule', side_effect=[EMPTY, OURS]), patch.object(power.subprocess, 'run', return_value=subprocess.CompletedProcess([],0)) as run:
            self.assertTrue(self.sync()['synced'])
        self.assertEqual(run.call_args.args[0], ['sudo','-n','/usr/bin/pmset','repeat','wakeorpoweron','MTWRFSU','16:29:00'])
        self.assertEqual((self.state / 'before-install.txt').read_text(), EMPTY)

    def test_refuses_unowned_mismatch_and_cancellation(self):
        with patch.object(power, 'schedule', return_value=OURS.replace('4:29PM','5:29PM')), patch.object(power.subprocess, 'run') as run:
            self.assertFalse(self.sync()['synced'])
            with self.assertRaises(ValueError):
                power.manage('remove')
        run.assert_not_called()

    def test_extra_shutdown_prevents_global_cancel(self):
        self.own()
        changed = OURS.replace('Scheduled power events:', '  shutdown at 11:00PM every day\nScheduled power events:')
        with patch.object(power, 'schedule', return_value=changed), patch.object(power.subprocess, 'run') as run:
            self.assertFalse(self.sync()['synced'])
            with self.assertRaises(ValueError):
                power.manage('remove')
        run.assert_not_called()

    def test_remove_only_owned_repeat(self):
        self.own()
        with patch.object(power, 'schedule', side_effect=[OURS, EMPTY]), patch.object(power.subprocess, 'run') as run:
            power.manage('remove')
        run.assert_called_once_with(['sudo', '/usr/bin/pmset', 'repeat', 'cancel'], check=True)
        self.assertFalse((self.state / 'owned-wake.txt').exists())
        self.assertIn('Apple', (self.state / 'after-remove.txt').read_text())

    def test_uninstall_preserves_saved_times_without_recreating_power_events(self):
        self.own()
        self.agent.unlink()
        with patch.object(power, 'schedule', side_effect=[OURS, EMPTY]), patch.object(power.subprocess, 'run') as run:
            power.manage('remove')
            self.assertIsNone(self.sync()['local_wake'])
            # The app may restart with the same configuration or another checkout's job.
            self.agent.write_bytes(plistlib.dumps({'Label': power.DAILY_LABEL,
                                                   'ProgramArguments': ['/other/src/wake.sh']}))
            self.assertIsNone(self.sync()['local_wake'])
            self.agent.write_bytes(b'<plist>')
            self.assertIsNone(self.sync()['local_wake'])
        run.assert_called_once_with(['sudo', '/usr/bin/pmset', 'repeat', 'cancel'], check=True)

    def test_explicit_install_without_daily_agent_keeps_its_own_plan(self):
        self.agent.unlink()
        with patch.object(power, 'schedule', side_effect=[EMPTY, OURS, OURS]), patch.object(
                power.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)) as run:
            self.assertTrue(power.sync(CFG, interactive=True, now=NOW, local_zone=ZoneInfo('America/Chicago'))['synced'])
            self.assertTrue(self.sync()['synced'])
        self.assertEqual(run.call_count, 1)

    def test_sudo_and_verification_failure_reports_prompt(self):
        with patch.object(power, 'schedule', return_value=EMPTY), patch.object(power.subprocess, 'run', return_value=subprocess.CompletedProcess([],1)):
            result = self.sync()
            self.assertFalse(result['synced'])
            self.assertIn('power-install', result['message'])
        with patch.object(power, 'schedule', return_value=EMPTY), patch.object(power.subprocess, 'run', return_value=subprocess.CompletedProcess([],0)):
            self.assertFalse(self.sync()['synced'])

    def test_owned_schedule_adjusts_for_dst(self):
        self.own()
        with patch.object(power, 'schedule', side_effect=[OURS, OURS.replace('4:29PM','5:29PM')]), patch.object(power.subprocess, 'run', return_value=subprocess.CompletedProcess([],0)) as run:
            result = power.sync(CFG, now=NOW.replace(month=7), local_zone=ZoneInfo('America/Chicago'))
            self.assertTrue(result['synced'])
        self.assertEqual(run.call_args.args[0][-1], '17:29:00')

    def test_timezone_dates_and_dst_transitions(self):
        chicago = ZoneInfo('America/Chicago')
        for date, hour in [('2026-01-12',16),('2026-07-12',17),('2026-03-07',16),('2026-03-08',17),('2026-10-31',17),('2026-11-01',16)]:
            now = dt.datetime.fromisoformat(date+'T12:00:00+00:00')
            actual = scheduling.next_wake(CFG, now, chicago)
            self.assertEqual((actual.hour,actual.minute), (hour,29))
        # At 06:31 Shanghai on DST-transition day, the next slot uses tomorrow's offset.
        now = dt.datetime.fromisoformat('2026-03-08T06:31:00+08:00')
        self.assertEqual(scheduling.next_wake(CFG, now, chicago).isoformat(), '2026-03-08T17:29:00-05:00')
        self.assertEqual(scheduling.next_wake(CFG, NOW, ZoneInfo('Asia/Tokyo')).hour,7)

    def test_noninteractive_backoff_suppresses_repeated_sudo_attempts_until_target_changes(self):
        with patch.object(power, 'schedule', return_value=EMPTY), patch.object(
            power.subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)
        ) as run:
            first = power.sync(CFG, now=NOW, local_zone=ZoneInfo('America/Chicago'), backoff_seconds=3600)
            self.assertFalse(first['synced'])
            self.assertFalse(first.get('throttled', False))
            second = power.sync(CFG, now=NOW, local_zone=ZoneInfo('America/Chicago'), backoff_seconds=3600)
            self.assertFalse(second['synced'])
            self.assertTrue(second.get('throttled'))
            self.assertEqual(run.call_count, 1)
            # Changing desired wake time bypasses the old slot's backoff immediately.
            other_cfg = {'target_timezone': 'Asia/Shanghai', 'target_time': '11:30'}
            third = power.sync(other_cfg, now=NOW, local_zone=ZoneInfo('America/Chicago'), backoff_seconds=3600)
            self.assertFalse(third.get('throttled', False))
            self.assertEqual(run.call_count, 2)

    def test_dst_target_timezone_constructs_clean_tomorrow_wall_time(self):
        dst_cfg = {'target_timezone': 'America/Chicago', 'target_time': '06:00', 'target_times': ['06:00']}
        after_today = dt.datetime.fromisoformat('2026-03-07T15:00:00-06:00')
        nxt = scheduling.next_target(dst_cfg, after_today)
        self.assertEqual((nxt.hour, nxt.minute, nxt.fold), (6, 0, 0))
        self.assertEqual(nxt.utcoffset(), dt.timedelta(hours=-5))

    def test_lock_contention_does_not_emit_false_sudo_prompt(self):
        with power.locked(self.state / 'management.lock'):
            with patch.object(power, 'schedule', return_value=OURS):
                synced = self.sync()
                self.assertTrue(synced['synced'])
                self.assertTrue(synced['throttled'])
                self.assertNotIn('power-install', synced['message'])
            with patch.object(power, 'schedule', return_value=EMPTY):
                mismatched = self.sync()
                self.assertFalse(mismatched['synced'])
                self.assertTrue(mismatched['throttled'])
                self.assertEqual(mismatched['message'], '')

    def test_next_wake_pauses_when_all_targets_disabled(self):
        disabled_cfg = {
            **CFG,
            'accounts': [{'name': 'a', 'enabled': False}],
            'agy_wake': {'enabled': False, 'targets': []},
        }
        self.assertIsNone(scheduling.next_wake(disabled_cfg, NOW, ZoneInfo('America/Chicago')))
        agy_only_cfg = {
            **disabled_cfg,
            'agy_wake': {'enabled': True, 'targets': [{'account_id': 'sub', 'pool': 'gemini', 'model': 'gemini-3.8-flash-medium'}]},
        }
        self.assertIsNotNone(scheduling.next_wake(agy_only_cfg, NOW, ZoneInfo('America/Chicago')))

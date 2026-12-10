import datetime as dt
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from zoneinfo import ZoneInfo

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import scheduling
import wake
import menu_backend as menu

CFG = {'target_timezone': 'Asia/Shanghai', 'target_time': '06:00',
       'target_times': ['06:00', '11:30'], 'accounts': [{'name': 'a', 'enabled': True}]}


class PeriodTests(unittest.TestCase):
    def test_unchecked_periods_are_skipped_and_all_off_has_no_next_wake(self):
        cfg = {**CFG, 'disabled_target_times': ['06:00']}
        now = dt.datetime.fromisoformat('2026-11-16T07:00:00+08:00')
        self.assertIsNone(wake.occurrence(cfg, now))
        self.assertEqual(scheduling.next_target(cfg, now).strftime('%H:%M'), '11:30')
        cfg['disabled_target_times'] = ['06:00', '11:30']
        self.assertIsNone(scheduling.next_wake(cfg, now))
        self.assertEqual(menu.today_status(cfg, now)['state'], 'disabled')

    def test_boundaries_and_next_wake(self):
        for clock, due, next_time in [('05:59', None, '06:00'), ('06:00', '06:00', '11:30'),
                                      ('11:29', '06:00', '11:30'), ('11:30', '11:30', '06:00')]:
            now = dt.datetime.fromisoformat('2026-11-16T' + clock + ':00+08:00')
            occurrence = wake.occurrence(CFG, now)
            self.assertEqual(occurrence[11:16] if occurrence else None, due)
            self.assertEqual(scheduling.next_target(CFG, now).strftime('%H:%M'), next_time)
            self.assertEqual(scheduling.next_wake(CFG, now, ZoneInfo('Asia/Shanghai')),
                             scheduling.next_target(CFG, now) - dt.timedelta(minutes=1))

    def test_delayed_check_visits_each_slot_under_one_lock(self):
        class Clock(dt.datetime):
            @classmethod
            def now(cls, tz=None):
                return cls(2026, 11, 16, 12, tzinfo=ZoneInfo('Asia/Shanghai')).astimezone(tz)
        with patch.object(wake.dt, 'datetime', Clock), tempfile.TemporaryDirectory() as directory, patch.object(wake, 'ROOT', Path(directory)), patch.object(
                wake, 'config', return_value=CFG), patch('power_schedule.sync', return_value={'synced': True}), patch.object(
                wake, 'run_locked', return_value=0) as run:
            wake.run()
        # Both periods have passed on the current Shanghai date.
        self.assertEqual([call.args[3][11:16] for call in run.call_args_list], ['06:00', '11:30'])

    def test_daily_brief_requires_both_periods(self):
        with patch.object(menu, 'period_status', side_effect=[
                {'state': 'succeeded', 'text': 'done', 'details': '06:00'},
                {'state': 'pending', 'text': 'pending', 'details': '11:30'}]):
            result = menu.today_status(CFG)
        self.assertEqual(result['state'], 'partial')
        self.assertIn('1/2', result['text'])
        self.assertIn('11:30', result['details'])


class ExecutionEvidenceTests(unittest.TestCase):
    def setUp(self):
        import sqlite3
        import json
        self.json = json
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        patcher = patch.object(wake, 'ROOT', self.root)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.cfg = {**CFG, 'accounts': [{'name': 'a', 'codex_home': str(self.root / 'auth'), 'enabled': True}]}
        home = self.root / 'auth'
        home.mkdir()
        (home / 'auth.json').write_text('{}')
        self.now = dt.datetime.now(dt.timezone.utc)
        self.target = scheduling.targets_today(self.cfg, self.now)[0]
        self.folder = self.root / 'work/runs/test-run'
        self.folder.mkdir(parents=True)
        state = self.root / '.local/state'
        state.mkdir(parents=True)
        self.db = sqlite3.connect(state / 'runs.sqlite3')
        self.addCleanup(self.db.close)
        self.db.execute('CREATE TABLE runs(account TEXT,occurrence TEXT,status TEXT,started TEXT,finished TEXT,attempts INTEGER,exit_code INTEGER,log TEXT)')
        self.started = self.now - dt.timedelta(seconds=4)
        self.finished = self.now - dt.timedelta(seconds=2)
        self.db.execute('INSERT INTO runs VALUES(?,?,?,?,?,?,?,?)', ('a',self.target.isoformat(timespec='minutes'),'quota_failed',self.started.isoformat(),self.finished.isoformat(),1,1,str(self.folder)))
        self.db.commit()

    def test_quota_failure_is_labeled_and_details_read_only_matching_run(self):
        (self.folder / 'attempt-1.jsonl').write_text('{"error":{"code":"quota_exceeded"}}\n')
        with patch.object(wake, 'config', return_value=self.cfg):
            brief = menu.today_status(self.cfg, self.now)
            detail = menu.execution_details('06:00')
            with self.assertRaises(ValueError):
                menu.execution_details('../auth')
        self.assertEqual(brief['periods'][0]['text'], '额度不足')
        self.assertEqual(brief['completed'], 0)
        self.assertEqual(brief['total'], 2)
        self.assertIn('quota_exceeded', detail)
        self.assertIn('重置未验证', detail)
        self.assertNotIn('额度窗口未重置', detail)

    def test_window_not_reset_requires_matching_identity_and_before_after_samples(self):
        import quota
        account = self.cfg['accounts'][0]
        window = {'minutes': 300, 'remainingPercent': 45, 'resetsAt': self.now.timestamp() + 500}
        before = {'windows': [window], 'updatedAt': self.started.timestamp() - 2, 'fingerprint': quota.fingerprint(account)}
        after = {**before, 'updatedAt': self.now.timestamp(), 'error': ''}
        (self.folder / 'result.json').write_text(self.json.dumps({'quota_before': before}))
        cache = quota.cache_path(account)
        cache.parent.mkdir(parents=True)
        cache.write_text(self.json.dumps(after))
        self.db.execute("UPDATE runs SET status='succeeded',exit_code=0")
        self.db.commit()
        brief = menu.today_status(self.cfg, self.now)
        self.assertEqual(brief['completed'], 1)
        self.assertEqual(brief['periods'][0]['text'], '已执行 · 未重置')
        quota.record_wake_observations(account, after)
        cache.write_text(self.json.dumps({**after, 'updatedAt': self.now.timestamp() + 1000, 'windows': []}))
        self.assertEqual(menu.today_status(self.cfg, self.now)['periods'][0]['text'], '已执行 · 未重置')
        (self.root / 'auth/auth.json').write_text('{"changed":true}')
        # A retained historical sample remains valid after later credential changes.
        brief = menu.today_status(self.cfg, self.now)
        self.assertEqual(brief['periods'][0]['text'], '已执行 · 未重置')

    def test_historical_runs_without_samples_do_not_infer_quota_reset(self):
        self.db.execute("UPDATE runs SET status='succeeded'")
        self.db.commit()
        brief = menu.today_status(self.cfg, self.now)
        self.assertEqual(brief['periods'][0]['text'], '已执行')
        self.assertIn('重置未验证', brief['periods'][0]['details'])

    def test_disabled_period_is_skipped_and_excluded_from_denominator(self):
        cfg = {**self.cfg, 'disabled_target_times': ['11:30']}
        brief = menu.today_status(cfg, self.now)
        self.assertEqual(brief['total'], 1)
        self.assertEqual(brief['periods'][1]['state'], 'skipped')
        self.assertIn('时段已停用', brief['periods'][1]['details'])

    def test_log_paths_outside_run_directory_are_not_exposed(self):
        outside = self.root / 'private'
        outside.mkdir()
        (outside / 'error.txt').write_text('do not expose')
        self.db.execute('UPDATE runs SET log=?', (str(outside),))
        self.db.commit()
        with patch.object(wake, 'config', return_value=self.cfg):
            detail = menu.execution_details('06:00')
        self.assertNotIn('do not expose', detail)

    def test_latest_details_include_manual_occurrence(self):
        self.db.execute("UPDATE runs SET occurrence='manual-check'")
        self.db.commit()
        with patch.object(wake, 'config', return_value=self.cfg):
            detail = menu.execution_details(None)
        self.assertIn('manual-check', detail)
        self.assertIn('quota_failed', detail)

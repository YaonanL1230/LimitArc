import datetime as dt
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import menu_backend as menu
import quota
import wake
from runtime import Ledger, FIXED_ZONE, locked


class WakeActionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.cfg = json.loads((Path(__file__).resolve().parents[1] / 'config/defaults.json').read_text())
        self.cfg.update(target_timezone='Etc/UTC', target_time='00:00', target_times=['00:00', '23:59'], accounts=[
            {'name': name, 'codex_home': str(self.root / name), 'enabled': True} for name in ('a', 'b')])
        for account in self.cfg['accounts']:
            Path(account['codex_home']).mkdir()
            (Path(account['codex_home']) / 'auth.json').write_text('{}')
        self.state = self.root / '.local/state'
        self.state.mkdir(parents=True)
        self.path = self.state / 'runs.sqlite3'
        self.patch(patch.object(wake, 'ROOT', self.root))
        self.patch(patch.object(wake, 'config', return_value=self.cfg))
        ledger = Ledger(self.path)
        ledger.close()
        self.slot = menu.scheduling.target_today(self.cfg).isoformat(timespec='minutes')
        self.started = (dt.datetime.now(FIXED_ZONE) - dt.timedelta(minutes=2)).isoformat()
        self.finished = (dt.datetime.now(FIXED_ZONE) - dt.timedelta(minutes=1)).isoformat()
        with sqlite3.connect(self.path) as db:
            for name, status in [('a', 'network_failed'), ('b', 'succeeded')]:
                folder = self.root / 'work/runs' / ('original-' + name)
                folder.mkdir(parents=True)
                (folder / 'result.json').write_text('{}')
                (folder / 'network.log').write_text('network failure evidence')
                db.execute('INSERT INTO runs VALUES(?,?,?,?,?,?,?,?)',
                           (name, self.slot, status, self.started, self.finished, 1, 1 if name == 'a' else 0, str(folder)))
        self.remaining = 60
        self.weekly = 85
        self.reset = time.time() + 15000
        self.fetches = 0
        self.post_mode = 'unchanged'
        self.refresh = self.patch(patch.object(quota, 'refresh_account', side_effect=self.refresh_quota))
        self.request = self.patch(patch.object(wake, 'run_account', return_value=('succeeded', 0, 1)))
        self.patch(patch.object(wake.subprocess, 'Popen', return_value=Mock()))

    def patch(self, patcher):
        value = patcher.start()
        self.addCleanup(patcher.stop)
        return value

    def refresh_quota(self, cfg, account, force=False):
        self.assertTrue(force)
        self.fetches += 1
        if self.post_mode == 'error' and self.fetches >= 3:
            raise ValueError('post-run quota unavailable')
        value = {'fingerprint': quota.fingerprint(account), 'updatedAt': time.time(), 'error': '', 'windows': [
            {'minutes': 300, 'remainingPercent': self.remaining,
             'resetsAt': self.reset + (18000 if self.post_mode == 'changed' and self.fetches >= 3 else 0)},
            {'minutes': 10080, 'remainingPercent': self.weekly, 'resetsAt': self.reset + 604800}]}
        path = quota.cache_path(account)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(value))
        quota.record_wake_observations(account, value)

    def set_status(self, account, status):
        with sqlite3.connect(self.path) as db:
            db.execute('UPDATE runs SET status=? WHERE account=? AND occurrence=?', (status, account, self.slot))

    def test_retry_targets_failed_account_and_preserves_original_and_successes(self):
        preview = menu.wake_action_preview('00:00')
        self.assertTrue(preview['canRun'])
        self.assertTrue(preview['showAction'])
        self.assertIn('network failure evidence', preview['details'])
        self.assertEqual([c['name'] for c in preview['accounts'] if c['eligible']], ['a'])
        result = menu.execute_wake_action('00:00', preview['token'])
        self.assertEqual(result['sent'], 1)
        self.assertEqual(self.request.call_count, 1)
        self.assertEqual(self.request.call_args.args[1]['name'], 'a')
        self.assertEqual(result['accounts'][0]['quotaOutcome'], '额度窗口未重置')
        with sqlite3.connect(self.path) as db:
            self.assertEqual(db.execute('SELECT status FROM runs WHERE account=? AND occurrence=?', ('a', self.slot)).fetchone()[0], 'network_failed')
            self.assertEqual(db.execute('SELECT source_occurrence,parent_occurrence FROM wake_retries').fetchone(), (self.slot, self.slot))
        brief = menu.today_status(self.cfg)
        self.assertEqual(brief['completed'], 1)
        self.assertIn('未重置', brief['periods'][0]['text'])
        self.assertEqual(menu.execute_wake_action('00:00', preview['token'])['sent'], 0)
        self.assertEqual(self.request.call_count, 1)
        self.assertIn('重试', menu.wake_records())

    def test_quota_not_reset_zero_or_weekly_exhausted_prevents_requests(self):
        for remaining, weekly in [(0, 85), (60, 0)]:
            with self.subTest(remaining=remaining, weekly=weekly):
                self.remaining, self.weekly = remaining, weekly
                self.reset = time.time() - 10  # A passed reset timestamp cannot override server quota.
                preview = menu.wake_action_preview('00:00')
                self.assertFalse(preview['canRun'])
                self.assertIn('额度不足', preview['details'])
                self.assertEqual(menu.execute_wake_action('00:00', preview['token'])['sent'], 0)
        self.request.assert_not_called()

    def test_quota_is_rechecked_after_user_reviews_details(self):
        preview = menu.wake_action_preview('00:00')
        self.assertTrue(preview['canRun'])
        self.remaining = 0
        self.assertEqual(menu.execute_wake_action('00:00', preview['token'])['sent'], 0)
        self.request.assert_not_called()

    def test_failed_stale_missing_or_unknown_quota_does_not_authorize_request(self):
        for value in [{}, {'updatedAt': time.time() - 100, 'fingerprint': 'old'},
                      {'updatedAt': time.time() + 1, 'fingerprint': 'x', 'windows': []},
                      {'error': 'quota service failed', 'windows': []}]:
            with self.subTest(value=value), patch.object(quota, 'refresh_account'), patch.object(quota, 'read_cache', return_value=value):
                self.assertFalse(menu.wake_action_preview('00:00')['canRun'])
        self.request.assert_not_called()

    def test_running_unknown_skipped_and_successful_records_have_no_retry_action(self):
        for status in ('running', 'unknown', 'skipped', 'succeeded'):
            with self.subTest(status=status):
                self.set_status('a', status)
                preview = menu.wake_action_preview('00:00')
                self.assertFalse(preview['canRun'])
                self.assertFalse(preview['showAction'])
        self.refresh.assert_not_called()
        self.request.assert_not_called()

    def test_disabled_account_or_period_does_not_send_request(self):
        self.cfg['accounts'][0]['enabled'] = False
        self.assertFalse(menu.wake_action_preview('00:00')['canRun'])
        self.cfg['accounts'][0]['enabled'] = True
        self.cfg['disabled_target_times'] = ['00:00']
        self.assertFalse(menu.wake_action_preview('00:00')['canRun'])
        self.refresh.assert_not_called()

    def test_manual_run_is_distinct_and_idempotent_and_does_not_complete_period(self):
        preview = menu.wake_action_preview()
        self.assertTrue(preview['canRun'])
        result = menu.execute_wake_action(None, preview['token'])
        self.assertEqual(result['sent'], 2)
        self.assertEqual(self.request.call_count, 2)
        self.assertEqual(menu.today_status(self.cfg)['completed'], 0)
        self.assertEqual(menu.execute_wake_action(None, preview['token'])['sent'], 0)
        self.assertEqual(self.request.call_count, 2)
        self.assertIn('手动', menu.wake_records())

    def test_preview_carries_execution_budget_and_invalidates_stale_timeout(self):
        self.cfg['accounts'].append({'name': 'c', 'codex_home': str(self.root / 'c'), 'enabled': True})
        with patch.object(menu, 'fresh_wake_quota', return_value=(True, 'ready')):
            preview = menu.wake_action_preview()
            self.assertEqual(preview['executionBudgetSeconds'], 540)
            self.cfg['total_timeout_seconds'] = 600
            self.assertEqual(menu.execute_wake_action(None, preview['token'])['sent'], 0)
            self.assertEqual(menu.wake_action_preview()['executionBudgetSeconds'], 900)
        self.request.assert_not_called()

    def test_changed_context_or_next_calendar_day_rejects_stale_retry(self):
        preview = menu.wake_action_preview('00:00')
        original = menu.wake_action_context
        tomorrow = dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=1)
        with patch.object(menu, 'wake_action_context', side_effect=lambda cfg, time: original(cfg, time, tomorrow)):
            self.assertEqual(menu.execute_wake_action('00:00', preview['token'])['sent'], 0)
        self.cfg['accounts'][0]['enabled'] = False
        self.assertEqual(menu.execute_wake_action('00:00', preview['token'])['sent'], 0)
        self.request.assert_not_called()

    def test_active_run_lock_blocks_preview_and_execution(self):
        with locked(self.state / 'run.lock'):
            self.assertFalse(menu.wake_action_preview('00:00')['canRun'])
            self.assertEqual(menu.execute_wake_action('00:00', 'unused')['sent'], 0)
        self.refresh.assert_not_called()
        self.request.assert_not_called()

    def test_post_success_quota_failure_is_reported_as_unverified(self):
        self.post_mode = 'error'
        preview = menu.wake_action_preview('00:00')
        result = menu.execute_wake_action('00:00', preview['token'])
        self.assertEqual(result['accounts'][0]['status'], 'succeeded')
        self.assertEqual(result['accounts'][0]['quotaOutcome'], '重置未验证')

    def test_window_change_requires_observed_server_reset_change(self):
        self.post_mode = 'changed'
        preview = menu.wake_action_preview('00:00')
        result = menu.execute_wake_action('00:00', preview['token'])
        self.assertEqual(result['accounts'][0]['quotaOutcome'], '额度窗口已更新')

    def test_failed_retry_can_be_explicitly_retried_without_replaying_other_accounts(self):
        self.request.return_value = ('network_failed', 69, 0)
        first = menu.wake_action_preview('00:00')
        first_result = menu.execute_wake_action('00:00', first['token'])
        self.assertEqual(first_result['sent'], 0)
        self.assertEqual(first_result['accounts'][0]['status'], 'network_failed')
        self.assertEqual(menu.execute_wake_action('00:00', first['token'])['sent'], 0)
        second = menu.wake_action_preview('00:00')
        self.assertNotEqual(first['token'], second['token'])
        self.request.return_value = ('succeeded', 0, 1)
        self.assertEqual(menu.execute_wake_action('00:00', second['token'])['sent'], 1)
        self.assertEqual(self.request.call_count, 2)
        self.assertTrue(all(call.args[1]['name'] == 'a' for call in self.request.call_args_list))

    def test_unknown_time_is_rejected_before_queries(self):
        with self.assertRaises(ValueError):
            menu.wake_action_preview('not-a-slot')
        self.refresh.assert_not_called()


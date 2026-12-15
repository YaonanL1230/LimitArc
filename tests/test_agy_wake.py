import datetime as dt
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import agy_wake
import wake


EARLY = '2026-11-27T06:00+08:00'
LATE = '2026-11-27T11:30+08:00'
TARGET = {'account_id': 'current', 'pool': 'gemini', 'model': 'gemini-3.8-flash-medium'}
CFG = {'target_timezone': 'Asia/Shanghai', 'target_time': '06:00', 'target_times': ['06:00', '11:30'],
       'accounts': [{'name': 'codex-test', 'enabled': True}],
       'agy_wake': {'enabled': True, 'targets': [TARGET]}}


class AntigravityWakeTests(unittest.TestCase):
    def test_enrolled_profile_uses_helpers_local_protection_check_before_claim(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            registry = root / '.local/antigravity-accounts/profiles.json'
            registry.parent.mkdir(parents=True)
            registry.write_text('{"activeProfileID":"A","profiles":[{"id":"A"}]}')
            plan = agy_wake.settings(CFG)
            offline = Mock(stdout=b'{"status":"skipped","reason":"rate_limited"}')
            with patch.object(agy_wake, 'helper', return_value=root / 'helper'), patch.object(
                    agy_wake.subprocess, 'run', return_value=offline) as check:
                self.assertFalse(agy_wake.pending(root, plan, LATE))
                target, = plan.targets
                self.assertEqual(agy_wake.invoke(root, 'preview', target)['reason'], 'rate_limited')
                self.assertTrue(all(c.args[0][1] == 'protection' for c in check.call_args_list))
                offline.stdout = b''
                self.assertEqual(agy_wake.account_protection_reason(root, 'current'), 'protection_unavailable')
            with patch.object(agy_wake, 'helper', side_effect=FileNotFoundError('missing')):
                self.assertEqual(agy_wake.account_protection_reason(root, 'current'), 'helper_unavailable')

    def test_restricted_account_never_starts_helper_or_rejects_multiple_accounts(self):
        plan = agy_wake.settings(CFG)
        with tempfile.TemporaryDirectory() as folder, patch.object(agy_wake, 'helper') as helper:
            root = Path(folder)
            target, = plan.targets
            marker = root / '.local/state/antigravity-restrictions' / (target.account_id.encode().hex() + '.lock')
            marker.parent.mkdir(parents=True)
            marker.write_text('0')
            self.assertFalse(agy_wake.pending(root, plan, LATE))
            for action in ('preview', 'run'):
                self.assertEqual(agy_wake.invoke(root, action, target), {
                    'status': 'skipped', 'reason': 'provider_restricted', 'attempted': False,
                })
            helper.assert_not_called()
            another = {**TARGET, 'account_id': 'another-subject', 'pool': 'claude_gpt', 'model': 'gpt-oss-120b-medium'}
            with self.assertRaises(ValueError):
                agy_wake.settings({'agy_wake': {'enabled': True, 'targets': [TARGET, another]}})

    def test_rate_limit_skips_without_claiming_slot_and_expires_automatically(self):
        plan = agy_wake.settings(CFG)
        with tempfile.TemporaryDirectory() as folder, patch.object(agy_wake, 'helper') as helper:
            root = Path(folder)
            target, = plan.targets
            deadline = root / '.local/state/antigravity-restrictions' / (target.account_id.encode().hex() + '.retry-at')
            deadline.parent.mkdir(parents=True)
            deadline.write_text('1800.5')
            with patch.object(agy_wake.time, 'time', return_value=1800.4):
                self.assertFalse(agy_wake.pending(root, plan, LATE))
                self.assertEqual(agy_wake.invoke(root, 'run', target), {
                    'status': 'skipped', 'reason': 'rate_limited', 'attempted': False,
                })
                self.assertEqual(agy_wake.run_slot(root, plan, LATE), 0)
                self.assertFalse(agy_wake.history(root))
                helper.assert_not_called()
            with patch.object(agy_wake.time, 'time', return_value=1800.5):
                self.assertTrue(agy_wake.pending(root, plan, LATE))

    def test_one_shot_cannot_backfill_or_repeat_at_another_slot(self):
        plan = agy_wake.settings({'agy_wake': {**CFG['agy_wake'], 'only_slot': LATE}})
        with tempfile.TemporaryDirectory() as root:
            self.assertFalse(agy_wake.pending(Path(root), plan, EARLY))
            self.assertTrue(agy_wake.pending(Path(root), plan, LATE))
            self.assertFalse(agy_wake.pending(Path(root), plan, '2026-11-28T11:30+08:00'))
        with self.assertRaises(ValueError):
            agy_wake.settings({'agy_wake': {**CFG['agy_wake'], 'targets': [TARGET, TARGET]}})

    def test_guard_after_claim_preserves_only_confirmed_unattempted_slots(self):
        plan = agy_wake.settings(CFG)
        for reason in ('request_in_progress', 'rate_limited', 'protection_unavailable'):
            with self.subTest(reason=reason), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                (root / '.local/state').mkdir(parents=True)
                blocked = {'status': 'skipped', 'reason': reason, 'attempted': False}
                done = {'status': 'succeeded', 'window': 'appeared', 'attempted': True}
                with patch.object(agy_wake, 'invoke', side_effect=[blocked, done]) as helper:
                    agy_wake.run_slot(root, plan, EARLY)
                    self.assertTrue(agy_wake.pending(root, plan, EARLY))
                    agy_wake.run_slot(root, plan, EARLY)
                    self.assertFalse(agy_wake.pending(root, plan, EARLY))
                    agy_wake.run_slot(root, plan, EARLY)
                    self.assertEqual(helper.call_count, 2)
                    self.assertEqual([entry['status'] for entry in agy_wake.history(root)], ['succeeded'])
                with patch.object(agy_wake, 'invoke', return_value={**blocked, 'attempted': True}) as helper:
                    agy_wake.run_slot(root, plan, LATE)
                    self.assertFalse(agy_wake.pending(root, plan, LATE))
                    agy_wake.run_slot(root, plan, LATE)
                    helper.assert_called_once()

    def test_login_change_only_allows_confirmed_manual_retry_before_dispatch(self):
        class Clock(dt.datetime):
            @classmethod
            def now(cls, tz=None):
                return cls.fromisoformat('2026-11-27T12:00+08:00').astimezone(tz)

        changed = {'status': 'skipped', 'reason': 'login_changed', 'attempted': False}
        plan = agy_wake.settings(CFG)
        with tempfile.TemporaryDirectory() as directory, patch.object(agy_wake, 'datetime', Clock):
            root = Path(directory)
            (root / '.local/state').mkdir(parents=True)
            with patch.object(agy_wake, 'invoke', return_value=changed) as helper:
                agy_wake.run_slot(root, plan, EARLY)
                self.assertFalse(agy_wake.pending(root, plan, EARLY))
                agy_wake.run_slot(root, plan, EARLY)
                helper.assert_called_once()
            with patch.object(agy_wake, 'invoke', return_value={'status': 'ready'}) as helper:
                preview = agy_wake.wake_preview(root, CFG, '06:00')
                self.assertTrue(preview['canRun'] and preview['showAction'])
                self.assertEqual(helper.call_args.args[1], 'preview')
                self.assertEqual(agy_wake.wake_execute(root, CFG, '06:00', token='wrong')['sent'], 0)
                helper.assert_called_once()
            with patch.object(agy_wake, 'invoke', return_value={'status': 'succeeded', 'attempted': True}) as helper:
                self.assertEqual(agy_wake.wake_execute(root, CFG, '06:00', token=preview['token'])['sent'], 1)
                self.assertEqual(agy_wake.wake_execute(root, CFG, '06:00', token=preview['token'])['sent'], 0)
                helper.assert_called_once()
        row = {'status': 'skipped', 'attempts': 0, 'evidence': changed}
        for uncertain in ({'attempted': True}, {'attempted': None}):
            self.assertFalse(agy_wake._is_retryable_row({**row, 'evidence': {**changed, **uncertain}}))
        self.assertFalse(agy_wake._is_retryable_row({**row, 'attempts': 1}))
        self.assertFalse(agy_wake._is_retryable_row({**row, 'status': 'failed'}))

    def test_scheduler_catches_up_codex_and_only_runs_latest_agy_slot(self):
        class Clock(dt.datetime):
            @classmethod
            def now(cls, tz=None):
                return cls.fromisoformat('2026-11-27T12:00+08:00').astimezone(tz)

        with tempfile.TemporaryDirectory() as folder, patch.object(wake, 'ROOT', Path(folder)), patch.object(
            wake, 'config', return_value=CFG
        ), patch.object(wake.dt, 'datetime', Clock), patch('power_schedule.sync', return_value={'synced': True}), patch.object(
            wake.subprocess, 'Popen', return_value=Mock()
        ), patch.object(wake, 'run_locked', return_value=0) as codex, patch.object(
            agy_wake, 'run_slot', return_value=0
        ) as agy:
            self.assertEqual(wake.run(), 0)
            self.assertEqual([call.args[3] for call in codex.call_args_list], [EARLY, LATE])
            self.assertEqual(agy.call_args.args[2], LATE)
            agy.reset_mock()
            self.assertEqual(wake.run('manual'), 0)
            agy.assert_not_called()

    def test_agy_only_holds_sleep_assertion_across_wake_lead(self):
        class Clock(dt.datetime):
            @classmethod
            def now(cls, tz=None):
                return cls.fromisoformat('2026-11-27T05:59:10+08:00').astimezone(tz)

        cfg = {**CFG, 'accounts': [{'name': 'codex-test', 'enabled': False}]}
        keeper = Mock()
        with tempfile.TemporaryDirectory() as folder, patch.object(wake, 'ROOT', Path(folder)), patch.object(
            wake, 'config', return_value=cfg
        ), patch.object(wake.dt, 'datetime', Clock), patch('power_schedule.sync', return_value={'synced': True}), patch.object(
            wake.subprocess, 'Popen', return_value=keeper
        ) as launch, patch.object(wake.time, 'sleep') as sleep, patch.object(
            wake, 'occurrence', return_value=EARLY
        ), patch.object(wake, 'run_locked') as codex, patch.object(agy_wake, 'run_slot', return_value=0) as agy:
            self.assertEqual(wake.run(), 0)
            codex.assert_not_called()
            self.assertEqual(launch.call_args.args[0][:4], ['/usr/bin/caffeinate', '-i', '-s', '-w'])
            sleep.assert_called_once_with(50)
            self.assertEqual(agy.call_args.args[2], EARLY)
            keeper.terminate.assert_called_once()

    def test_verdict_and_deduplication_are_independent_of_codex_ledger(self):
        plan = agy_wake.settings(CFG)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / '.local/state').mkdir(parents=True)
            with patch.object(agy_wake, 'invoke', side_effect=[
                {'status': 'succeeded', 'window': 'advanced', 'attempted': True},
                {'status': 'unknown', 'window': 'unverified', 'attempted': True},
            ]) as helper:
                self.assertEqual(agy_wake.run_slot(root, plan, EARLY), 0)
                self.assertFalse(agy_wake.pending(root, plan, EARLY))
                self.assertEqual(agy_wake.run_slot(root, plan, EARLY), 0)
                self.assertEqual(agy_wake.run_slot(root, plan, LATE), 1)
                self.assertFalse(agy_wake.pending(root, plan, LATE))
                self.assertEqual(helper.call_count, 2)
            records = {row['slot']: row for row in agy_wake.history(root)}
            self.assertEqual(records[EARLY]['verification'], 'passed')
            self.assertEqual(records[LATE]['verification'], 'inconclusive')
            self.assertNotIn(TARGET['account_id'], str(records))
            self.assertFalse((root / '.local/state/runs.sqlite3').exists())

    def test_today_status_and_window_already_active_and_toggles(self):
        now = dt.datetime.fromisoformat('2026-11-27T12:00+08:00')
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / 'config').mkdir()
            (root / 'config/defaults.json').write_text((Path(__file__).resolve().parents[1] / 'config/defaults.json').read_text())
            (root / 'config/local.json').write_text(
                '{"accounts":[{"name":"default","enabled":true}],"target_timezone":"Asia/Shanghai","target_times":["06:00","11:30"],'
                '"agy_wake":{"enabled":true,"only_slot":"2026-11-28T06:00+08:00","targets":[{"account_id":"current","pool":"gemini","model":"gemini-3.8-flash-medium"}]}}\n'
            )
            with patch.object(wake, 'ROOT', root), patch('power_schedule.sync', return_value={'synced': True}):
                pilot_status = agy_wake.today_status(root, wake.config(), now=now)
                self.assertEqual(pilot_status['text'], '今日完成 0/0')
                self.assertIn('06:00', [p['time'] for p in pilot_status['periods']])

                # Toggling claude_gpt pool clears only_slot and enables both pools on current CLI.
                snap = agy_wake.set_wake_toggle(root, 'current', True, pool='claude_gpt')
                self.assertTrue(snap['enabled'])
                self.assertIsNone(snap['onlySlot'])
                self.assertEqual([(t['accountID'], t['pool']) for t in snap['targets']],
                                 [('current', 'gemini'), ('current', 'claude_gpt')])

                # Turning switch OFF then ON restores both pools.
                off_snap = agy_wake.set_wake_toggle(root, 'current', False)
                self.assertFalse(off_snap['enabled'])
                self.assertEqual(off_snap['targets'], [])
                on_snap = agy_wake.set_wake_toggle(root, 'current', True)
                self.assertTrue(on_snap['enabled'])
                self.assertEqual([(t['accountID'], t['pool']) for t in on_snap['targets']],
                                 [('current', 'gemini'), ('current', 'claude_gpt')])

                # Record EARLY as succeeded and LATE as window_already_active; both count as completed!
                plan = agy_wake.settings(wake.config())
                with patch.object(agy_wake, 'invoke', side_effect=[
                    {'status': 'succeeded', 'window': 'appeared', 'attempted': True},
                    {'status': 'succeeded', 'window': 'advanced', 'attempted': True},
                    {'status': 'skipped', 'reason': 'window_already_active', 'attempted': False},
                    {'status': 'skipped', 'reason': 'window_already_active', 'attempted': False},
                ]):
                    self.assertEqual(agy_wake.run_slot(root, plan, EARLY), 0)
                    self.assertEqual(agy_wake.run_slot(root, plan, LATE), 0)

                completed_today = agy_wake.today_status(root, wake.config(), now=now)
                self.assertEqual(completed_today['text'], '今日完成 2/2')
                self.assertEqual(completed_today['periods'][0]['text'], '已执行')
                self.assertEqual(completed_today['periods'][1]['text'], '窗口已开启')
                records_text = agy_wake.wake_records(root, wake.config())
                self.assertIn('当前 CLI · Gemini', records_text)
                self.assertIn('窗口已开启', records_text)

                # Preview and manual execute.
                with patch.object(agy_wake, 'invoke', side_effect=[
                    {'status': 'ready', 'before': {'fiveHourRemaining': 1.0, 'weeklyRemaining': 0.9}},
                    {'status': 'skipped', 'reason': 'window_already_active', 'before': {'fiveHourRemaining': 0.8, 'weeklyRemaining': 0.9}},
                ]):
                    preview = agy_wake.wake_preview(root, wake.config())
                    self.assertTrue(preview['canRun'])
                    self.assertTrue(preview['showAction'])
                with patch.object(agy_wake, 'invoke', return_value={'status': 'succeeded', 'window': 'appeared', 'attempted': True}):
                    executed = agy_wake.wake_execute(root, wake.config(), token=preview['token'])
                    self.assertEqual(executed['sent'], 2)

    def test_preview_checks_both_pools_through_one_active_session(self):
        import threading
        targets = [TARGET, {**TARGET, 'pool': 'claude_gpt', 'model': 'gpt-oss-120b-medium'}]
        cfg = {**CFG, 'agy_wake': {'enabled': True, 'targets': targets}}
        session = threading.Lock()
        contended = threading.Event()

        def preview(root, action, target, timeout):
            self.assertEqual(action, 'preview')
            if not session.acquire(blocking=False):
                contended.set()
                return {'status': 'skipped', 'reason': 'request_in_progress'}
            try:
                if target.pool == 'gemini':
                    contended.wait(0.1)
                    return {'status': 'skipped', 'reason': 'window_already_active'}
                return {'status': 'ready'}
            finally:
                session.release()

        with tempfile.TemporaryDirectory() as directory, patch.object(agy_wake, 'invoke', side_effect=preview):
            result = agy_wake.wake_preview(Path(directory), cfg)
            self.assertTrue(result['canRun'])
            self.assertEqual([row['eligible'] for row in result['accounts']], [False, True])
            self.assertFalse(contended.is_set())

    def test_load_evidence_falls_back_after_project_directory_rename(self):
        import json
        import sqlite3
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            run_id = 'run-moved-123'
            run_dir = root / agy_wake.RUNS / run_id
            run_dir.mkdir(parents=True)
            (run_dir / 'result.json').write_text(json.dumps({
                'status': 'skipped',
                'reason': 'window_already_active',
                'window': 'appeared',
                'before': {'fiveHourRemaining': 0.9, 'weeklyRemaining': 0.8},
            }))
            old_log_path = f'/old/codex-wake/{agy_wake.RUNS}/{run_id}'
            evidence = agy_wake._load_evidence(root, {'log': old_log_path, 'status': 'skipped'})
            self.assertEqual(evidence.get('reason'), 'window_already_active')
            db_path = root / agy_wake.DATABASE
            db_path.parent.mkdir(parents=True, exist_ok=True)
            with sqlite3.connect(db_path) as db:
                db.execute('CREATE TABLE runs (account TEXT, occurrence TEXT, status TEXT, started TEXT, finished TEXT, attempts INTEGER, exit_code INTEGER, log TEXT)')
                db.execute(
                    'INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
                    (f'prefix:gemini', EARLY, 'skipped', EARLY, EARLY, 0, 0, old_log_path),
                )
            cfg = {'target_timezone': 'Asia/Shanghai', 'target_time': '06:00', 'target_times': ['06:00', '11:30'],
                   'agy_wake': {'enabled': False, 'targets': []}}
            records = agy_wake.wake_records(root, cfg)
            self.assertIn('窗口已开启', records)
            self.assertIn(str(run_dir.resolve()), records)

    def test_wake_execute_finishes_ledger_and_writes_evidence_on_helper_error(self):
        import sqlite3
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / 'config').mkdir()
            (root / 'config/defaults.json').write_text((Path(__file__).resolve().parents[1] / 'config/defaults.json').read_text())
            two_targets = [
                {'account_id': 'current', 'pool': 'gemini', 'model': 'gemini-3.8-flash-medium'},
                {'account_id': 'current', 'pool': 'claude_gpt', 'model': 'gpt-oss-120b-medium'},
            ]
            cfg = {**CFG, 'agy_wake': {'enabled': True, 'targets': two_targets}}
            with patch.object(agy_wake, 'invoke', side_effect=[FileNotFoundError('missing'), OSError('io')]):
                result = agy_wake.wake_execute(root, cfg)
            self.assertEqual(result['sent'], 1)
            with sqlite3.connect(root / agy_wake.DATABASE) as db:
                statuses = [row[0] for row in db.execute('SELECT status FROM runs ORDER BY started, rowid').fetchall()]
            self.assertEqual(statuses, ['skipped', 'unknown'])
            self.assertNotIn('running', statuses)
            self.assertEqual(len(list((root / agy_wake.RUNS).glob('*/result.json'))), 2)

    def test_scheduled_run_slot_applies_bounded_jitter_while_default_skips_jitter(self):
        plan = agy_wake.settings({'agy_wake': {
            'enabled': True,
            'targets': [
                {'account_id': 'current', 'pool': 'gemini', 'model': 'gemini-3.8-flash-medium'},
                {'account_id': 'current', 'pool': 'claude_gpt', 'model': 'gpt-oss-120b-medium'},
            ],
        }})
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / '.local/state').mkdir(parents=True)
            with patch.object(agy_wake.random, 'uniform', side_effect=[11.5, 6.25]) as uniform, \
                    patch.object(agy_wake.time, 'sleep') as sleep, \
                    patch.object(agy_wake, 'invoke', return_value={'status': 'succeeded', 'window': 'appeared', 'attempted': True}):
                self.assertEqual(agy_wake.run_slot(root, plan, EARLY, jitter=True), 0)
            self.assertEqual(uniform.call_args_list[0].args, agy_wake.SCHEDULED_INITIAL_JITTER_SECONDS)
            self.assertEqual(uniform.call_args_list[1].args, agy_wake.SCHEDULED_POOL_JITTER_SECONDS)
            self.assertEqual([call.args[0] for call in sleep.call_args_list], [11.5, 6.25])

            with patch.object(agy_wake.time, 'sleep') as sleep, \
                    patch.object(agy_wake, 'invoke', return_value={'status': 'succeeded', 'window': 'appeared', 'attempted': True}):
                self.assertEqual(agy_wake.run_slot(root, plan, LATE), 0)
            sleep.assert_not_called()

    def test_unattempted_preflight_timeout_retries_once_while_attempted_never_retries(self):
        plan = agy_wake.settings(CFG)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / '.local/state').mkdir(parents=True)
            with patch.object(agy_wake.time, 'sleep'), patch.object(agy_wake, 'invoke', side_effect=[
                {'status': 'skipped', 'reason': 'timeout', 'attempted': False},
                {'status': 'succeeded', 'window': 'advanced', 'attempted': True},
            ]) as helper:
                self.assertEqual(agy_wake.run_slot(root, plan, EARLY), 0)
                self.assertEqual(helper.call_count, 2)
            with patch.object(agy_wake.time, 'sleep'), patch.object(agy_wake, 'invoke', return_value={
                'status': 'unknown', 'reason': 'timeout', 'attempted': True,
            }) as attempted_helper:
                self.assertEqual(agy_wake.run_slot(root, plan, LATE), 1)
                self.assertEqual(attempted_helper.call_count, 1)

    def test_models_cache_lightest_selection_and_pool_model_override(self):
        sample_output = (
            'Fetching available models...\n'
            'gemini-4-neon-low\tGemini 4 Neon (Low)\n'
            'gemini-4-pro-high\tGemini 4 Pro (High)\n'
            'gemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)\n'
            'gemini-orchestrator\tOrchestrator\n'
            'claude-opus-5-5-low\tClaude Opus 5.5 (Low)\n'
            'claude-sonnet-5-5-low\tClaude Sonnet 5.5 (Low)\n'
        )
        parsed = agy_wake.parse_models_output(sample_output)
        self.assertEqual(
            [m['slug'] for m in parsed],
            ['gemini-4-neon-low', 'gemini-4-pro-high', 'gemini-4-hydrogen-low', 'claude-opus-5-5-low', 'claude-sonnet-5-5-low'],
        )
        self.assertEqual(agy_wake.lightest_model(parsed, 'gemini'), 'gemini-4-hydrogen-low')
        self.assertEqual(agy_wake.lightest_model(parsed, 'claude_gpt'), 'claude-sonnet-5-5-low')

        import wake
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / 'config').mkdir()
            (root / 'config/defaults.json').write_text((Path(__file__).resolve().parents[1] / 'config/defaults.json').read_text())
            (root / 'config/local.json').write_text('{"target_timezone":"Asia/Shanghai","target_time":"06:00","target_times":["06:00","11:30"]}\n')
            with patch.object(wake, 'ROOT', root), patch('power_schedule.sync', return_value={'synced': True}), \
                    patch.object(agy_wake, '_resolve_agy_binary', return_value='/usr/local/bin/agy'), \
                    patch.object(agy_wake.subprocess, 'run') as mock_run:
                mock_run.return_value = unittest.mock.Mock(returncode=0, stdout=sample_output, stderr='')
                refreshed = agy_wake.refresh_models_cache(root)
                self.assertEqual(refreshed['recommendedModels'], {
                    'gemini': 'gemini-4-hydrogen-low',
                    'claude_gpt': 'claude-sonnet-5-5-low',
                })

                # Enabling pools defaults to recommended lightweight models.
                snap = agy_wake.set_wake_toggle(root, 'current', True, pool='gemini')
                self.assertEqual(snap['targets'], [{'accountID': 'current', 'pool': 'gemini', 'model': 'gemini-4-hydrogen-low'}])
                self.assertEqual(snap['configuredModels'], {})

                # Explicit model override updates active target and configuredModels.
                override_snap = agy_wake.set_pool_model(root, 'gemini', 'gemini-4-pro-high')
                self.assertEqual(override_snap['targets'], [{'accountID': 'current', 'pool': 'gemini', 'model': 'gemini-4-pro-high'}])
                self.assertEqual(override_snap['configuredModels'], {'gemini': 'gemini-4-pro-high'})

                # Cross-pool model is rejected.
                with self.assertRaises(ValueError):
                    agy_wake.set_pool_model(root, 'gemini', 'claude-sonnet-5-5-low')

                # Resetting back to auto restores recommended model and clears configuredModels.
                auto_snap = agy_wake.set_pool_model(root, 'gemini', None)
                self.assertEqual(auto_snap['targets'], [{'accountID': 'current', 'pool': 'gemini', 'model': 'gemini-4-hydrogen-low'}])
                self.assertEqual(auto_snap['configuredModels'], {})

import datetime
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'src'))
import wake
import runtime


class WakeTests(unittest.TestCase):
    def test_config_and_midnight(self):
        cfg = {'target_times': ['06:30'], 'target_time': '06:30', 'target_timezone': 'Asia/Shanghai'}
        self.assertIsNone(wake.occurrence(cfg, datetime.datetime.fromisoformat('2026-11-13T06:29:00+08:00')))
        self.assertEqual(wake.occurrence(cfg, datetime.datetime.fromisoformat('2026-11-13T06:30:00+08:00')), '2026-11-13T06:30+08:00')

    def test_fixed_offset_in_summer_and_winter(self):
        cfg = {'target_times': ['06:30'], 'target_time': '06:30', 'target_timezone': 'Asia/Shanghai'}
        for month in (1, 7, 11):
            before = datetime.datetime(2026, month, 12, 22, 29, tzinfo=datetime.timezone.utc)
            due = before.replace(minute=30)
            self.assertIsNone(wake.occurrence(cfg, before))
            self.assertIsNotNone(wake.occurrence(cfg, due))
            # Same instant represented at UTC+08 must produce the same slot.
            self.assertEqual(wake.occurrence(cfg, due), wake.occurrence(cfg, due.astimezone(datetime.timezone(datetime.timedelta(hours=8)))))
        import plistlib
        data = plistlib.loads(wake.rendered().encode())
        self.assertNotIn('StartCalendarInterval', data)
        self.assertEqual(data['StartInterval'], 60)
        self.assertTrue(data['RunAtLoad'])

    def test_auth_isolation(self):
        with patch.dict(os.environ, {'CODEX_HOME':'/wrong', 'OPENAI_API_KEY':'secret', 'CODEX_ACCESS_TOKEN':'secret'}):
            env, flags = wake.auth_environment({'name':'a', 'codex_home':'/isolated'})
        self.assertEqual(env['CODEX_HOME'], '/isolated')
        self.assertNotIn('OPENAI_API_KEY', env)
        self.assertNotIn('CODEX_ACCESS_TOKEN', env)
        self.assertIn('cli_auth_credentials_store="file"', flags)

    def test_disappearing_ca_bundle_in_inherited_environment(self):
        with tempfile.TemporaryDirectory() as folder:
            ca = Path(folder) / 'launch-ca.pem'
            ca.touch()
            overrides = {key: str(ca) for key in (
                'SSL_CERT_FILE', 'CURL_CA_BUNDLE', 'REQUESTS_CA_BUNDLE', 'NODE_EXTRA_CA_CERTS', 'GIT_SSL_CAINFO')}
            with patch.dict(os.environ, overrides):
                present, _ = wake.auth_environment({})
                self.assertEqual({key: present[key] for key in overrides}, overrides)
                ca.unlink()
                removed, _ = wake.auth_environment({})
                self.assertTrue(overrides.keys().isdisjoint(removed))
                self.assertEqual(os.environ['SSL_CERT_FILE'], str(ca))

    def test_ledger_duplicate_and_crash(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'runs.db'
            ledger = runtime.Ledger(path)
            self.assertTrue(ledger.claim('a', 'today', 'log'))
            self.assertFalse(ledger.claim('a', 'today', 'log'))
            self.assertTrue(ledger.claim('b', 'today', 'log'))
            ledger.finish('b', 'today', 'succeeded', 0, 1)
            ledger.close()
            ledger = runtime.Ledger(path)
            self.assertEqual(ledger.db.execute("select status from runs where account='a'").fetchone()[0], 'unknown')
            self.assertFalse(ledger.claim('a', 'today', 'log'))
            ledger.close()

    def test_lock_contender_cannot_release_owner(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / 'lock'
            with runtime.locked(path):
                with self.assertRaises(BlockingIOError):
                    with runtime.locked(path):
                        pass
                with self.assertRaises(BlockingIOError):
                    with runtime.locked(path):
                        pass
            with runtime.locked(path):
                pass

    def test_timeout_and_cancel_cleanup(self):
        with tempfile.TemporaryDirectory() as d, open(os.devnull, 'wb') as log:
            self.assertEqual(runtime.execute(['/bin/sleep','10'], os.environ.copy(), d, log, 0.05),124)
        process = unittest.mock.Mock()
        process.wait.side_effect = [runtime.Cancelled('test'), 0, 0]
        with patch.object(runtime.subprocess, 'Popen', return_value=process), patch.object(runtime.os, 'killpg') as kill:
            with self.assertRaises(runtime.Cancelled):
                runtime.execute(['fake'], {}, '.', None, 1)
            self.assertTrue(kill.called)

    def test_structured_result_policy(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / 'out'
            for content, code, expected in [
                ('{"type":"turn.completed"}',0,('succeeded',False)),
                ('OK',0,('unknown',False)),
                ('{"error":{"code":"service_unavailable"}}',1,('failed',True)),
                ('{"error":{"code":"rate_limit_exceeded"}}',1,('quota_failed',False)),
                ('timeout',124,('unknown',False))]:
                p.write_text(content)
                self.assertEqual(runtime.event_result(p,code),expected)

    def test_install_rollback(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            target = root / 'job.plist'
            target.write_bytes(b'old')
            calls = []
            def launch(command, **kwargs):
                calls.append(command)
                if command[1] == 'bootstrap' and target.read_bytes() == b'new':
                    raise subprocess.CalledProcessError(5, command)
                return subprocess.CompletedProcess(command, 0)
            with patch.object(wake, 'ROOT',root), patch.object(wake.subprocess,'run',side_effect=launch):
                with self.assertRaises(subprocess.CalledProcessError):
                    wake.install(target,'gui/501','gui/501/test',b'new')
            self.assertEqual(target.read_bytes(),b'old')
            self.assertEqual(sum(c[1]=='bootstrap' for c in calls),2)
            self.assertTrue(list((root / '.local/backups').iterdir()))

    def test_antigravity_only_install_does_not_require_codex(self):
        cfg = {'accounts': [], 'target_times': ['06:00'], 'target_time': '06:00', 'target_timezone': 'Etc/UTC',
               'agy_wake': {'enabled': True, 'targets': [
                   {'account_id': 'current', 'pool': 'gemini', 'model': 'gemini-flash'}]}}
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / 'LaunchAgents' / 'daily.plist'
            with patch.object(wake, 'config', return_value=cfg), patch.object(wake, 'daily_agent_path', return_value=target), \
                    patch.object(wake, 'binary', side_effect=ValueError('Codex executable not found')) as binary, \
                    patch.object(wake, 'install') as install, patch('power_schedule.sync', return_value={'message': ''}) as sync:
                self.assertEqual(wake.manage('install'), 0)
                binary.assert_not_called()
                self.assertEqual(install.call_args.args[0], target)
                sync.assert_called_once_with(cfg)
                cfg['accounts'] = [{'name': 'a', 'enabled': True}]
                with self.assertRaisesRegex(ValueError, 'Codex executable not found'):
                    wake.manage('install')
                self.assertEqual(install.call_count, 1)
                self.assertEqual(sync.call_count, 1)

    def test_network_failure_budget(self):
        with tempfile.TemporaryDirectory() as d, patch.object(runtime.time,'monotonic',side_effect=[0,0,0,0,2]), patch.object(runtime.time,'sleep'), patch.object(runtime,'execute',return_value=6) as execute:
            self.assertFalse(runtime.network_ready('https://example.invalid',{},Path(d),1,100))
            self.assertEqual(execute.call_count,1)

    def test_accounts_independent_and_no_replay(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            state = root / '.local/state'
            state.mkdir(parents=True)
            cfg = {'total_timeout_seconds':10}
            accounts = [{'name':'a'},{'name':'b'}]
            with patch.object(wake,'ROOT',root), patch.object(wake.subprocess,'Popen'), patch.object(wake,'run_account',side_effect=[('auth_failed',1,0),('succeeded',0,1)]) as run:
                self.assertEqual(wake.run_locked(cfg,accounts,state,'slot'),1)
                self.assertEqual(run.call_count,2)
                self.assertEqual(wake.run_locked(cfg,accounts,state,'slot'),1)
                self.assertEqual(run.call_count,2)

    def test_legacy_slot_prevents_replay(self):
        with tempfile.TemporaryDirectory() as d:
            state = Path(d)
            ledger = runtime.Ledger(state / 'runs.sqlite3')
            ledger.claim('a', '2026-11-12T16:30', 'old-log')
            ledger.finish('a', '2026-11-12T16:30', 'succeeded', 0, 1)
            for slot in ('2026-11-13T06:30+08:00', '2026-11-12T15:30-07:00'):
                with self.subTest(slot=slot):
                    self.assertTrue(wake._slot_recorded(state, [{'name': 'a'}], slot))
                    wake.migrate_legacy_slot(ledger, 'a', slot)
                    self.assertFalse(ledger.claim('a', slot, 'new-log'))
            ledger.close()

    def test_disabled_account_skipped(self):
        cfg = {'accounts': [{'name':'a','enabled':False},{'name':'b','enabled':True}]}
        with tempfile.TemporaryDirectory() as d, patch.object(wake, 'ROOT', Path(d)), patch.object(wake, 'config', return_value=cfg), patch('power_schedule.sync', return_value={'synced':True}), patch.object(wake,'run_locked',return_value=0) as run:
            wake.run('manual')
            self.assertEqual(run.call_args.args[1], [cfg['accounts'][1]])

    def test_caffeinate_held_across_both_accounts(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d)
            state=root/'.local/state'
            state.mkdir(parents=True)
            keeper=unittest.mock.Mock()
            def request(*args):
                keeper.terminate.assert_not_called()
                return ('succeeded',0,1)
            with patch.object(wake,'ROOT',root), patch.object(wake.subprocess,'Popen',return_value=keeper) as launch, patch.object(wake,'run_account',side_effect=request) as run:
                wake.run_locked({'total_timeout_seconds':360},[{'name':'a'},{'name':'b'}],state,'manual-test')
                self.assertEqual(run.call_count,2)
                self.assertIn('-i',launch.call_args.args[0])
                self.assertIn('-s',launch.call_args.args[0])
                keeper.terminate.assert_called_once()

    def test_caffeinate_released_on_cancellation(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d)
            state=root/'.local/state'
            state.mkdir(parents=True)
            keeper=unittest.mock.Mock()
            with patch.object(wake,'ROOT',root), patch.object(wake.subprocess,'Popen',return_value=keeper), patch.object(wake,'run_account',side_effect=runtime.Cancelled('test')):
                with self.assertRaises(runtime.Cancelled):
                    wake.run_locked({'total_timeout_seconds':360},[{'name':'a'},{'name':'b'}],state,'manual-test')
                keeper.terminate.assert_called_once()
                keeper.wait.assert_called_once()

    def test_legacy_configuration_time_and_enabled_defaults(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d)
            (root/'config').mkdir()
            (root/'config/defaults.json').write_text((wake.ROOT/'config/defaults.json').read_text())
            (root/'config/local.json').write_text(json.dumps({'schedule':'16:30','accounts':[{'name':'default'}]}))
            with patch.object(wake,'ROOT',root):
                cfg=wake.config()
                self.assertEqual(cfg['target_time'], '16:30')
                self.assertEqual(cfg['target_timezone'], 'Etc/GMT+6')
                self.assertTrue(cfg['accounts'][0]['enabled'])

    def test_invalid_and_duplicate_account_config(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root/'config').mkdir()
            (root/'config/defaults.json').write_text((wake.ROOT/'config/defaults.json').read_text())
            with patch.object(wake,'ROOT',root):
                for extra in [[], {'target_time':'29:00'}, {'target_timezone':'Invalid/Zone'}, {'accounts':[{'name':'a','enabled':'false'}]}, {'accounts':[{'name':'a','codex_home':'x'},{'name':'b','codex_home':'x'}]}]:
                    (root/'config/local.json').write_text(json.dumps(extra))
                    with self.assertRaises(ValueError):
                        wake.config()

    def test_request_success_and_transient_retry(self):
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            cfg = dict(timeout_seconds=120, network_wait_seconds=90, network_url='https://example.invalid')
            attempt = 0
            def fake(command, env, cwd, log, timeout):
                nonlocal attempt
                if 'exec' not in command:
                    return 0
                attempt += 1
                log.write(b'{"error":{"code":"service_unavailable"}}\n' if attempt == 1 else b'{"type":"turn.completed"}\n')
                return 1 if attempt == 1 else 0
            with patch.object(wake,'binary',return_value='/fake'), patch.object(wake,'execute',side_effect=fake), patch.object(wake,'network_ready',return_value=True), patch.object(wake.time,'sleep'):
                self.assertEqual(wake.run_account(cfg,{'name':'a'},folder,wake.time.monotonic()+300),('succeeded',0,2))

    def test_darkwake_lead_gap_holds_caffeinate_until_target_and_skips_recorded_slots(self):
        import datetime as dt
        cfg = {
            'target_timezone': 'Asia/Shanghai',
            'target_time': '06:00',
            'target_times': ['06:00', '11:30'],
            'total_timeout_seconds': 120,
            'accounts': [{'name': 'a', 'enabled': True}],
        }
        start_now = dt.datetime.fromisoformat('2026-11-16T05:59:10+08:00').astimezone(dt.timezone.utc)
        target_now = dt.datetime.fromisoformat('2026-11-16T06:00:00+08:00').astimezone(dt.timezone.utc)
        ticks = [start_now, start_now + dt.timedelta(seconds=1)]

        class Clock(dt.datetime):
            @classmethod
            def now(cls, tz=None):
                value = ticks.pop(0) if ticks else target_now
                return value.astimezone(tz) if tz else value

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            keeper = unittest.mock.Mock()
            with patch.object(wake, 'ROOT', root), patch.object(wake, 'config', return_value=cfg), patch.object(
                wake.dt, 'datetime', Clock
            ), patch('power_schedule.sync', return_value={'synced': True}), patch.object(
                wake.subprocess, 'Popen', return_value=keeper
            ) as popen, patch.object(wake.time, 'sleep') as sleep_mock, patch.object(
                wake, 'run_locked', return_value=0
            ) as run_locked:
                self.assertEqual(wake.run('scheduled'), 0)
                popen.assert_called_once()
                sleep_mock.assert_called_once()
                self.assertAlmostEqual(sleep_mock.call_args.args[0], 49.0, places=1)
                run_locked.assert_called_once()
                self.assertEqual(run_locked.call_args.args[3], '2026-11-16T06:00+08:00')
                self.assertTrue(run_locked.call_args.kwargs.get('refresh_observations'))
                self.assertTrue(run_locked.call_args.kwargs.get('jitter'))
                keeper.terminate.assert_called_once()

            # Once recorded in SQLite, subsequent 60s polls must no-op silently without spawning caffeinate.
            state = root / '.local/state'
            ledger = runtime.Ledger(state / 'runs.sqlite3')
            ledger.claim('a', '2026-11-16T06:00+08:00', root / 'work/runs/r1')
            ledger.finish('a', '2026-11-16T06:00+08:00', 'succeeded', 0, 1)
            ledger.close()

            class AfterClock(dt.datetime):
                @classmethod
                def now(cls, tz=None):
                    val = dt.datetime.fromisoformat('2026-11-16T06:05:00+08:00').astimezone(dt.timezone.utc)
                    return val.astimezone(tz) if tz else val

            with patch.object(wake, 'ROOT', root), patch.object(wake, 'config', return_value=cfg), patch.object(
                wake.dt, 'datetime', AfterClock
            ), patch('power_schedule.sync', return_value={'synced': True}), patch.object(
                wake, 'run_locked'
            ) as skipped_run:
                self.assertEqual(wake.run('scheduled'), 0)
                skipped_run.assert_not_called()

    def test_cancelled_is_not_swallowed_by_exception_and_rotation_pruning(self):
        with self.assertRaises(runtime.Cancelled):
            try:
                raise runtime.Cancelled('sigterm')
            except Exception:
                self.fail('Cancelled must inherit from BaseException, not Exception')

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            log = root / 'launcher.log'
            log.write_bytes(b'x' * 64)
            runtime.rotate_log(log, max_bytes=32)
            self.assertFalse(log.exists())
            self.assertEqual((root / 'launcher.log.1').read_bytes(), b'x' * 64)

            runs = root / 'runs'
            runs.mkdir()
            for idx in range(5):
                sub = runs / f'run-{idx}'
                sub.mkdir()
                os.utime(sub, (1000 + idx, 1000 + idx))
            runtime.prune_run_dirs(runs, keep=2)
            self.assertEqual(sorted(p.name for p in runs.iterdir()), ['run-3', 'run-4'])

    def test_zero_and_multi_account_config_and_batch_timeout(self):
        self.assertEqual(wake.MAX_ACCOUNTS, 8)
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / 'config').mkdir()
            (root / 'config/defaults.json').write_text((wake.ROOT / 'config/defaults.json').read_text())
            with patch.object(wake, 'ROOT', root):
                (root / 'config/local.json').write_text(json.dumps({'accounts': []}))
                self.assertEqual(wake.config()['accounts'], [])

                four = [{'name': f'acct-{i}', 'codex_home': f'.local/accounts/acct-{i}'} for i in range(4)]
                (root / 'config/local.json').write_text(json.dumps({'accounts': four}))
                self.assertEqual(len(wake.config()['accounts']), 4)

                too_many = [{'name': f'acct-{i}', 'codex_home': f'.local/accounts/acct-{i}'} for i in range(wake.MAX_ACCOUNTS + 1)]
                (root / 'config/local.json').write_text(json.dumps({'accounts': too_many}))
                with self.assertRaises(ValueError):
                    wake.config()

        cfg = {'total_timeout_seconds': 360}
        self.assertEqual(wake.batch_timeout(cfg, 2), 360)
        self.assertEqual(wake.batch_timeout(cfg, 4), 720)
        self.assertEqual(wake.batch_timeout(cfg, 20), 1800)

    def test_scheduled_jitter_staggers_accounts_and_skips_replays_or_tight_deadlines(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            state = root / '.local/state'
            state.mkdir(parents=True)
            cfg = {'total_timeout_seconds': 360}
            accounts = [{'name': 'a'}, {'name': 'b'}]
            with patch.object(wake, 'ROOT', root), patch.object(wake.subprocess, 'Popen'), patch.object(
                wake, 'run_account', return_value=('succeeded', 0, 1)
            ), patch.object(wake.random, 'uniform', side_effect=[12.5, 7.25]) as uniform, patch.object(
                wake.time, 'sleep'
            ) as sleep:
                self.assertEqual(wake.run_locked(cfg, accounts, state, 'slot-1', jitter=True), 0)
                self.assertEqual([c.args for c in uniform.call_args_list], [
                    wake.SCHEDULED_INITIAL_JITTER_SECONDS,
                    wake.SCHEDULED_ACCOUNT_JITTER_SECONDS,
                ])
                self.assertEqual([c.args[0] for c in sleep.call_args_list], [12.5, 7.25])

                # Replaying an already-recorded slot must not sleep.
                uniform.reset_mock()
                sleep.reset_mock()
                self.assertEqual(wake.run_locked(cfg, accounts, state, 'slot-1', jitter=True), 0)
                uniform.assert_not_called()
                sleep.assert_not_called()

                # Manual/default jitter=False must never sleep.
                self.assertEqual(wake.run_locked(cfg, accounts, state, 'slot-manual'), 0)
                sleep.assert_not_called()

                # Tight remaining budget (<= JITTER_DEADLINE_RESERVE_SECONDS) skips jitter; slightly above caps it.
                self.assertEqual(wake.run_locked({'total_timeout_seconds': 30}, accounts, state, 'slot-tight', jitter=True), 0)
                sleep.assert_not_called()

                with patch.object(wake.random, 'uniform', return_value=25.0), patch.object(
                    wake.time, 'monotonic', return_value=100.0
                ):
                    delay = wake._sleep_jitter(wake.SCHEDULED_INITIAL_JITTER_SECONDS, 170.0)
                    self.assertAlmostEqual(delay, 10.0)
                    sleep.assert_called_once_with(10.0)

    def test_wake_model_cache_selection_and_config_validation(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / 'config').mkdir()
            (root / 'config/defaults.json').write_text((wake.ROOT / 'config/defaults.json').read_text())
            home = root / 'codex-home'
            home.mkdir()
            (home / 'models_cache.json').write_text(json.dumps({
                'models': [
                    {
                        'slug': 'gpt-6.2-sol',
                        'display_name': 'gpt-6.2-sol',
                        'description': 'Fast, go-to model for coding and everyday work',
                        'visibility': 'list',
                        'priority': 1,
                        'default_reasoning_level': 'medium',
                        'supported_reasoning_levels': [{'effort': 'medium'}, {'effort': 'high'}, {'effort': 'ultra'}],
                    },
                    {
                        'slug': 'gpt-6-luna',
                        'display_name': 'gpt-6-luna',
                        'description': 'Fast and affordable model for easier tasks.',
                        'visibility': 'list',
                        'priority': 8,
                        'default_reasoning_level': 'medium',
                        'supported_reasoning_levels': [{'effort': 'low'}, {'effort': 'medium'}, {'effort': 'high'}],
                    },
                    {
                        'slug': 'gpt-5.6-luna',
                        'display_name': 'gpt-5.6-luna',
                        'description': 'Legacy fast model for simpler tasks.',
                        'visibility': 'list',
                        'priority': 20,
                        'default_reasoning_level': 'medium',
                        'supported_reasoning_levels': [{'effort': 'low'}, {'effort': 'medium'}],
                    },
                ]
            }))
            acct = {'name': 'acct-a', 'codex_home': str(home)}
            with patch.object(wake, 'ROOT', root):
                (root / 'config/local.json').write_text(json.dumps({'accounts': [{'name': 'acct-a', 'codex_home': str(home)}]}))
                cfg = wake.config()
                self.assertEqual(wake.resolve_wake_model(cfg, acct), ('gpt-6-luna', 'low'))

                (root / 'config/local.json').write_text(json.dumps({
                    'accounts': [{'name': 'acct-a', 'codex_home': str(home)}],
                    'codex_wake_model': 'gpt-6.2-sol',
                    'codex_wake_reasoning_effort': 'ultra',
                }))
                cfg = wake.config()
                self.assertEqual(wake.resolve_wake_model(cfg, acct), ('gpt-6.2-sol', 'ultra'))

                # Explicit effort unsupported by selected model falls back to lowest supported effort.
                (root / 'config/local.json').write_text(json.dumps({
                    'accounts': [{'name': 'acct-a', 'codex_home': str(home)}],
                    'codex_wake_model': 'gpt-6.2-sol',
                    'codex_wake_reasoning_effort': 'low',
                }))
                cfg = wake.config()
                self.assertEqual(wake.resolve_wake_model(cfg, acct), ('gpt-6.2-sol', 'medium'))

                (root / 'config/local.json').write_text(json.dumps({'codex_wake_reasoning_effort': 'bogus'}))
                with self.assertRaises(ValueError):
                    wake.config()

    def test_run_account_passes_wake_model_flags_and_writes_result_summary(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            state = root / '.local/state'
            state.mkdir(parents=True)
            home = root / 'codex-home'
            home.mkdir()
            (home / 'models_cache.json').write_text(json.dumps({
                'models': [
                    {
                        'slug': 'gpt-6-luna',
                        'description': 'Fast model',
                        'visibility': 'list',
                        'priority': 8,
                        'supported_reasoning_levels': [{'effort': 'low'}, {'effort': 'medium'}],
                    }
                ]
            }))
            captured = []

            def fake(command, env, cwd, log, timeout):
                captured.append(list(command))
                if 'exec' in command:
                    log.write(b'{"type":"turn.completed"}\n')
                return 0

            cfg = {'total_timeout_seconds': 120, 'timeout_seconds': 60, 'network_wait_seconds': 10, 'network_url': 'https://example.invalid'}
            account = {'name': 'a', 'codex_home': str(home)}
            with patch.object(wake, 'ROOT', root), patch.object(wake.subprocess, 'Popen'), patch.object(
                wake, 'binary', return_value='/fake'
            ), patch.object(wake, 'execute', side_effect=fake), patch.object(wake, 'network_ready', return_value=True):
                self.assertEqual(wake.run_locked(cfg, [account], state, 'slot-model'), 0)

            exec_cmds = [c for c in captured if 'exec' in c]
            self.assertEqual(len(exec_cmds), 1)
            self.assertIn('--model', exec_cmds[0])
            self.assertEqual(exec_cmds[0][exec_cmds[0].index('--model') + 1], 'gpt-6-luna')
            self.assertIn('model_reasoning_effort="low"', exec_cmds[0])

            results = list((root / 'work/runs').glob('**/result.json'))
            self.assertEqual(len(results), 1)
            summary = json.loads(results[0].read_text())
            self.assertEqual(summary['wake_model'], 'gpt-6-luna')
            self.assertEqual(summary['wake_reasoning_effort'], 'low')


if __name__ == '__main__':
    unittest.main()

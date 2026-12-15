import base64
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import quota
from app_version import VERSION


def limits():
    return {'rateLimitsByLimitId': {'codex': {'primary': {
        'usedPercent': 25, 'windowDurationMins': 300, 'resetsAt': 2000000000},
        'secondary': {'usedPercent': 60, 'windowDurationMins': 10080, 'resetsAt': 2000500000}}}}


class QuotaTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.patch = patch.object(quota.wake, 'ROOT', self.root)
        self.patch.start()
        self.addCleanup(self.patch.stop)
        self.accounts = [{'name': n, 'codex_home': str(self.root/n), 'enabled': False} for n in ('a', 'b')]
        for a in self.accounts:
            p = Path(a['codex_home']); p.mkdir(); (p/'auth.json').write_text(a['name'])

    def test_windows_are_identified_by_duration_and_bucket(self):
        data = limits()
        primary = data['rateLimitsByLimitId']['codex']
        primary['primary'], primary['secondary'] = primary['secondary'], primary['primary']
        data['rateLimits'] = {'primary': {'usedPercent': 100, 'windowDurationMins': 300}}
        windows = quota.normalize(data)
        self.assertEqual([r['remainingPercent'] for r in windows], [75, 40])
        self.assertEqual([r['minutes'] for r in windows], [300, 10080])

    def test_missing_unknown_and_malformed_windows(self):
        self.assertEqual(quota.normalize({}), [])
        for row in ({'usedPercent': float('nan'), 'windowDurationMins': 300},
                    {'usedPercent': 20, 'windowDurationMins': 15},
                    {'usedPercent': True, 'windowDurationMins': 300}):
            self.assertEqual(quota.normalize({'rateLimits': {'primary': row}}), [])
        self.assertEqual(quota.normalize({'rateLimits': {'limitId': 'other', 'primary': {
            'usedPercent': 20, 'windowDurationMins': 300}}}), [])
        row = quota.normalize({'rateLimits': {'primary': {'usedPercent': 110, 'windowDurationMins': 300}}})[0]
        self.assertEqual(row['remainingPercent'], 0)
        self.assertIsNone(row['resetsAt'])

    def test_both_disabled_accounts_are_queried_and_cached_independently(self):
        def request(cfg, account, method):
            return {'rateLimits': {'primary': {'windowDurationMins': 300,
                                               'usedPercent': 90 if account['name'] == 'a' else 10}}}
        with patch.object(quota, 'request', side_effect=request) as call:
            quota.refresh_all({}, self.accounts)
            quota.refresh_all({}, self.accounts)
            self.assertEqual(call.call_count, 2)
        self.assertEqual(quota.snapshot(self.accounts[0])['windows'][0]['remainingPercent'], 10)
        self.assertEqual(quota.snapshot(self.accounts[1])['windows'][0]['remainingPercent'], 90)
        self.assertEqual(quota.cache_path(self.accounts[0]).stat().st_mode & 0o777, 0o600)
        self.assertNotIn('fingerprint', quota.snapshot(self.accounts[0]))

    def test_failure_retains_last_success_and_backoff(self):
        a = self.accounts[0]
        with patch.object(quota, 'request', return_value=limits()):
            quota.refresh_account({}, a)
        before = quota.snapshot(a)
        with patch.object(quota, 'request', side_effect=TimeoutError('额度查询超时，请稍后刷新。')) as call:
            quota.refresh_account({}, a, force=True)
            quota.refresh_account({}, a)
            self.assertEqual(call.call_count, 1)
        after = quota.snapshot(a)
        self.assertEqual(after['windows'], before['windows'])
        self.assertEqual(after['updatedAt'], before['updatedAt'])
        self.assertIn('超时', after['error'])

    def test_changed_credentials_never_show_previous_identity(self):
        a = self.accounts[0]
        with patch.object(quota, 'request', return_value=limits()):
            quota.refresh_account({}, a)
        (Path(a['codex_home'])/'auth.json').write_text('another-account')
        self.assertEqual(quota.snapshot(a)['windows'], [])

    def test_empty_response_preserves_last_success_time_and_values(self):
        account = self.accounts[0]
        with patch.object(quota, 'request', return_value=limits()):
            quota.refresh_account({}, account)
        before = quota.snapshot(account)
        with patch.object(quota, 'request', return_value={}):
            quota.refresh_account({}, account, force=True)
        after = quota.snapshot(account)
        self.assertEqual(after['updatedAt'], before['updatedAt'])
        self.assertEqual(after['windows'], before['windows'])
        self.assertTrue(after['error'])

    def test_credentials_changed_during_fetch_discard_response(self):
        a = self.accounts[0]
        def change(cfg, account, method):
            (Path(a['codex_home'])/'auth.json').write_text('another-account')
            return limits()
        with patch.object(quota, 'request', side_effect=change):
            quota.refresh_account({}, a)
        self.assertEqual(quota.snapshot(a)['windows'], [])
        self.assertIn('登录信息已更新', quota.snapshot(a)['error'])

    def test_renewal_only_retries_once_for_same_user_and_workspace(self):
        account = self.accounts[0]
        auth = Path(account['codex_home']) / 'auth.json'

        def login(email, workspace, serial):
            payload = base64.urlsafe_b64encode(json.dumps({'email': email}).encode()).decode()
            auth.write_text(json.dumps({'tokens': {'id_token': f'x.{payload}.x', 'account_id': workspace},
                                        'last_refresh': serial}))

        for email, workspace, rotate_again, expected_calls in (
                ('a@example.invalid', 'one', False, 2), ('a@example.invalid', 'one', True, 2),
                ('b@example.invalid', 'one', False, 1), ('a@example.invalid', 'two', False, 1)):
            with self.subTest(email=email, workspace=workspace, rotate_again=rotate_again):
                login('A@example.invalid', 'one', 1)
                observed = Mock()

                def read(*args):
                    if rpc.call_count == 1 or rotate_again:
                        login(email, workspace, rpc.call_count + 1)
                    return {'accountId': workspace, 'rateLimits': {'primary': {
                        'windowDurationMins': 300, 'usedPercent': 10 * rpc.call_count}}}

                with patch.object(quota, 'request', side_effect=read) as rpc:
                    quota.refresh_account({}, account, force=True, observe=observed)
                self.assertEqual(rpc.call_count, expected_calls)
                result = quota.snapshot(account)
                if expected_calls == 2 and not rotate_again:
                    self.assertEqual(result['windows'][0]['remainingPercent'], 80)
                    observed.assert_called_once()
                    self.assertEqual(observed.call_args.args[-1], quota.fingerprint(account))
                else:
                    self.assertEqual(result['windows'], [])
                    observed.assert_not_called()

    def test_reset_crossing_rechecks_after_success_but_backs_off_after_error(self):
        account = self.accounts[0]
        first = limits()
        first['rateLimitsByLimitId']['codex']['primary']['resetsAt'] = 105
        with patch.object(quota.time, 'time', return_value=100) as clock, patch.object(
                quota, 'request', side_effect=[first, TimeoutError('timeout'), limits()]) as rpc:
            quota.refresh_account({}, account)
            clock.return_value = 104
            quota.refresh_account({}, account)
            self.assertEqual(rpc.call_count, 1)
            clock.return_value = 106
            quota.refresh_account({}, account)
            quota.refresh_account({}, account)
            self.assertEqual(rpc.call_count, 2)
            clock.return_value = 136
            quota.refresh_account({}, account)
            self.assertEqual(rpc.call_count, 3)

    def test_age_clock_rollback_and_new_execution_invalidate_cache(self):
        self.assertTrue(quota.stale({'updatedAt': 100}, 400))
        self.assertTrue(quota.stale({'updatedAt': 100}, 99))
        self.assertFalse(quota.stale({'updatedAt': 100}, 101))
        p = self.root/'.local/state/runs.sqlite3'; p.parent.mkdir(parents=True); p.touch()
        os.utime(p, (102, 102))
        self.assertTrue(quota.stale({'updatedAt': 100}, 101))

    def test_reset_makes_cache_stale_before_expiration_and_new_response_wins(self):
        cached = {'updatedAt': 100, 'windows': [{'resetsAt': 105}]}
        self.assertFalse(quota.stale(cached, 104))
        self.assertTrue(quota.stale(cached, 105))
        self.assertFalse(quota.stale({'updatedAt': 106, 'windows': [{'resetsAt': 105}]}, 107))

    def test_corrupt_cache_is_ignored(self):
        path = quota.cache_path(self.accounts[0]); path.parent.mkdir(parents=True)
        path.write_text('bad json')
        self.assertEqual(quota.snapshot(self.accounts[0])['windows'], [])

    def test_free_response_replaces_paid_windows_and_survives_a_timeout(self):
        account = self.accounts[0]
        paid = limits()
        paid['rateLimitsByLimitId']['codex']['planType'] = 'plus'
        for free_windows in ({}, {'primary': {'windowDurationMins': 43200, 'usedPercent': 12}}):
            free = {'rateLimitsByLimitId': {'codex': {'planType': 'free', **free_windows}},
                    'rateLimits': paid['rateLimitsByLimitId']['codex']}
            with self.subTest(free_windows=free_windows), patch.object(
                    quota, 'request', side_effect=[paid, free, TimeoutError('超时')]):
                quota.refresh_account({}, account, force=True)
                self.assertEqual(quota.snapshot(account)['planType'], 'plus')
                quota.refresh_account({}, account, force=True)
                current = quota.snapshot(account)
                self.assertEqual(current['planType'], 'free')
                self.assertEqual([w['minutes'] for w in current['windows']], [43200] if free_windows else [])
                self.assertEqual(current['error'], '')
                quota.refresh_account({}, account, force=True)
                cached = quota.snapshot(account, info={'subscriptionActiveUntil': time.time() - 1})
                self.assertEqual(cached['planType'], 'free')
                self.assertEqual(cached['windows'], current['windows'])
                self.assertTrue(cached['stale'])

    def test_subscription_end_hides_paid_cache_until_confirmed_again(self):
        account = self.accounts[0]
        info = {'subscriptionActiveUntil': 200}
        paid = limits()
        paid['rateLimitsByLimitId']['codex']['planType'] = 'plus'
        with patch.object(quota.time, 'time', return_value=190), patch.object(quota, 'request', return_value=paid):
            quota.refresh_account({}, account, force=True)
            self.assertEqual(quota.snapshot(account, info=info)['planType'], 'plus')
        with patch.object(quota.time, 'time', return_value=200):
            expired = quota.snapshot(account, info=info)
            self.assertTrue(expired['subscriptionExpired'])
            self.assertIsNone(expired['planType'])
            self.assertEqual(expired['windows'], [])
            with patch.object(quota, 'request', return_value=paid):
                quota.refresh_account({}, account, force=True)
            renewed = quota.snapshot(account, info=info)
            self.assertEqual(renewed['planType'], 'plus')
            self.assertFalse(renewed['subscriptionExpired'])
            self.assertEqual(len(renewed['windows']), 2)

    def test_legacy_cache_hidden_after_expiry_and_foreign_buckets_cannot_confirm_plan(self):
        account = self.accounts[0]
        value = {'windows': quota.normalize(limits()), 'updatedAt': time.time(),
                 'fingerprint': quota.fingerprint(account)}
        path = quota.cache_path(account)
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps(value))
        info = {'subscriptionActiveUntil': time.time() - 10}
        foreign = {'rateLimits': {'limitId': 'other', 'planType': 'plus'}}
        with patch.object(quota, 'request', return_value=foreign):
            quota.refresh_account({}, account, force=True)
        self.assertTrue(quota.snapshot(account, info=info)['subscriptionExpired'])
        self.assertEqual(quota.snapshot(account, info=info)['windows'], [])

    def test_authentication_failure_hides_old_data_across_retry_until_recovery(self):
        account = self.accounts[0]
        paid = limits()
        paid['rateLimitsByLimitId']['codex']['planType'] = 'plus'
        with patch.object(quota, 'request', side_effect=[
                paid, quota.QuotaAuthenticationError('请重新授权'), TimeoutError('超时'), paid]):
            quota.refresh_account({}, account, force=True)
            for _ in range(2):
                quota.refresh_account({}, account, force=True)
                failed = quota.snapshot(account)
                self.assertTrue(failed['authRequired'])
                self.assertIsNone(failed['planType'])
                self.assertEqual(failed['windows'], [])
            quota.refresh_account({}, account, force=True)
            self.assertEqual(quota.snapshot(account)['planType'], 'plus')

    def test_wrong_account_response_cannot_replace_plan(self):
        account = self.accounts[0]
        response = {'accountId': 'wrong-id', 'rateLimits': {'planType': 'plus'}}
        with patch.object(quota.codex_auth, 'read_auth_info', return_value={'accountId': 'expected-id'}), \
                patch.object(quota, 'request', return_value=response):
            quota.refresh_account({}, account, force=True)
        self.assertIn('不匹配', quota.snapshot(account)['error'])
        self.assertIsNone(quota.snapshot(account)['planType'])

    def test_new_tier_replaces_previous_paid_plan_and_windows(self):
        account = self.accounts[0]
        paid = limits()
        paid['rateLimitsByLimitId']['codex']['planType'] = 'plus'
        with patch.object(quota, 'request', side_effect=[paid, {'rateLimits': {'planType': 'new-tier'}}]):
            quota.refresh_account({}, account, force=True)
            quota.refresh_account({}, account, force=True)
        result = quota.snapshot(account)
        self.assertEqual(result['planType'], 'new-tier')
        self.assertEqual(result['windows'], [])

    def test_protocol_handshake_notifications_and_no_model_turn(self):
        script = self.root/'server.py'
        trace = self.root/'trace.json'
        script.write_text('''import json,sys
requests=[]
for line in sys.stdin:
    r=json.loads(line); requests.append(r)
    if r['method']=='initialize':
        print(json.dumps({'id':r['id'],'result':{}}),flush=True)
    elif r['method']=='account/rateLimits/read':
        print(json.dumps({'method':'unrelated/notification'}),flush=True)
        open('trace.json','w').write(json.dumps(requests))
        print(json.dumps({'id':r['id'],'result':{'rateLimits':{'primary':{'windowDurationMins':300,'usedPercent':12,'resetsAt':2000000000}}}}),flush=True)
''')
        with patch.object(quota.wake, 'binary', return_value=sys.executable), patch.object(
                quota.wake, 'auth_environment', return_value=(os.environ.copy(), [str(script)])):
            rows = quota.fetch({}, self.accounts[0], timeout=2)
        self.assertEqual(rows[0]['remainingPercent'], 88)
        requests = json.loads(trace.read_text())
        self.assertEqual([r['method'] for r in requests], ['initialize', 'initialized', 'account/rateLimits/read'])
        self.assertEqual(requests[0]['params']['clientInfo']['version'], VERSION)

    def test_timeout_terminates_server(self):
        script = self.root/'slow.py'; pidfile = self.root/'pid'
        script.write_text("import os,time\nopen('pid','w').write(str(os.getpid()))\ntime.sleep(30)\n")
        with patch.object(quota.wake, 'binary', return_value=sys.executable), patch.object(
                quota.wake, 'auth_environment', return_value=(os.environ.copy(), [str(script)])):
            with self.assertRaises(TimeoutError):
                quota.fetch({}, self.accounts[0], timeout=0.3)
        with self.assertRaises(ProcessLookupError):
            os.kill(int(pidfile.read_text()), 0)

    def test_server_error_is_sanitized(self):
        script = self.root/'error.py'
        script.write_text("import json,sys\nr=json.loads(sys.stdin.readline())\nprint(json.dumps({'id':r['id'],'error':{'message':'SECRET_TOKEN'}}),flush=True)\nsys.stdin.read()\n")
        with patch.object(quota.wake, 'binary', return_value=sys.executable), patch.object(
                quota.wake, 'auth_environment', return_value=(os.environ.copy(), [str(script)])):
            with self.assertRaisesRegex(ValueError, '额度查询失败') as error:
                quota.fetch({}, self.accounts[0], timeout=2)
        self.assertNotIn('SECRET_TOKEN', str(error.exception))


if __name__ == '__main__':
    unittest.main()

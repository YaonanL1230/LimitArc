import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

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
        def fetch(cfg, account):
            return [{'minutes': 300, 'remainingPercent': 10 if account['name'] == 'a' else 90, 'resetsAt': None}]
        with patch.object(quota, 'fetch', side_effect=fetch) as call:
            quota.refresh_all({}, self.accounts)
            quota.refresh_all({}, self.accounts)
            self.assertEqual(call.call_count, 2)
        self.assertEqual(quota.snapshot(self.accounts[0])['windows'][0]['remainingPercent'], 10)
        self.assertEqual(quota.snapshot(self.accounts[1])['windows'][0]['remainingPercent'], 90)
        self.assertEqual(quota.cache_path(self.accounts[0]).stat().st_mode & 0o777, 0o600)
        self.assertNotIn('fingerprint', quota.snapshot(self.accounts[0]))

    def test_failure_retains_last_success_and_backoff(self):
        a = self.accounts[0]
        with patch.object(quota, 'fetch', return_value=quota.normalize(limits())):
            quota.refresh_account({}, a)
        before = quota.snapshot(a)
        with patch.object(quota, 'fetch', side_effect=TimeoutError('额度查询超时，请稍后刷新。')) as call:
            quota.refresh_account({}, a, force=True)
            quota.refresh_account({}, a)
            self.assertEqual(call.call_count, 1)
        after = quota.snapshot(a)
        self.assertEqual(after['windows'], before['windows'])
        self.assertEqual(after['updatedAt'], before['updatedAt'])
        self.assertIn('超时', after['error'])

    def test_changed_credentials_never_show_previous_identity(self):
        a = self.accounts[0]
        with patch.object(quota, 'fetch', return_value=quota.normalize(limits())):
            quota.refresh_account({}, a)
        (Path(a['codex_home'])/'auth.json').write_text('another-account')
        self.assertEqual(quota.snapshot(a)['windows'], [])

    def test_empty_response_preserves_last_success_time_and_values(self):
        account = self.accounts[0]
        with patch.object(quota, 'fetch', return_value=quota.normalize(limits())):
            quota.refresh_account({}, account)
        before = quota.snapshot(account)
        with patch.object(quota, 'fetch', return_value=[]):
            quota.refresh_account({}, account, force=True)
        after = quota.snapshot(account)
        self.assertEqual(after['updatedAt'], before['updatedAt'])
        self.assertEqual(after['windows'], before['windows'])
        self.assertTrue(after['error'])

    def test_credentials_changed_during_fetch_discard_response(self):
        a = self.accounts[0]
        def change(cfg, account):
            (Path(a['codex_home'])/'auth.json').write_text('another-account')
            return quota.normalize(limits())
        with patch.object(quota, 'fetch', side_effect=change):
            quota.refresh_account({}, a)
        self.assertEqual(quota.snapshot(a)['windows'], [])
        self.assertIn('登录信息已更新', quota.snapshot(a)['error'])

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

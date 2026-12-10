from contextlib import nullcontext
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, call, patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
from banked_reset import BankedResetService, CONSUME, READ
import menu_backend
import quota
import wake


def card(identifier, expiry, status='available'):
    return {'id': identifier, 'resetType': 'codexRateLimits', 'status': status, 'expiresAt': expiry}


class BankedResetTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        root = patch.object(wake, 'ROOT', self.root)
        root.start()
        self.addCleanup(root.stop)
        self.accounts = [
            {'name': name, 'codex_home': str(self.root / '.local/accounts' / name)}
            for name in ('outlook', 'gmail')
        ]
        self.identities = {}
        for account in self.accounts:
            name = account['name']
            home = Path(account['codex_home'])
            home.mkdir(parents=True)
            (home / 'auth.json').write_text(name)
            self.identities[name] = {'accountId': name + '-id', 'email': 'user@' + name + '.com', 'plan': 'Plus'}
        self.account = self.accounts[0]
        self.service = BankedResetService(lambda account: self.identities[account['name']])

    def response(self, count, cards=None, account=None):
        return {'accountId': self.identities[(account or self.account)['name']]['accountId'],
                'rateLimits': {'primary': {'windowDurationMins': 300, 'usedPercent': 12,
                                          'resetsAt': 2000000000}},
                'rateLimitResetCredits': {'availableCount': count, 'credits': cards}}

    def capture(self, response=None, error=None):
        self.service.capture(self.account, response, error, quota.fingerprint(self.account))
        return self.service.snapshot(self.account)

    def test_manual_refresh_reuses_one_read_per_account_and_keeps_balances_after_switch(self):
        responses = [
            self.response(1, [card('saved-outlook', 2000000005)]),
            self.response(0, [], account=self.accounts[1]),
        ]
        cfg = {'accounts': self.accounts}
        by_name = dict(zip(('outlook', 'gmail'), responses))
        with patch.object(menu_backend, 'authorized_accounts', return_value=[]), patch.object(
                menu_backend, 'account_info', side_effect=self.service.account_info), patch.object(
                quota, 'request', side_effect=lambda cfg, account, method: by_name[account['name']]) as read:
            menu_backend.refresh_quotas(cfg, force=True)
            self.assertEqual(read.call_count, 2)
            self.assertTrue(all(call.args[2] == 'account/rateLimits/read' for call in read.call_args_list))
            with patch.object(menu_backend, 'current_account', return_value={'currentName': 'gmail'}):
                menu_backend.refresh_quotas(cfg, force=True, current_only=True)
                self.assertEqual(read.call_args.args[1]['name'], 'gmail')
        outlook, gmail = map(self.service.snapshot, self.accounts)
        self.assertEqual((outlook['availableCount'], gmail['availableCount']), (1, 0))
        self.assertEqual(outlook['coveredLimits'], ['Weekly', '5 hr'])
        self.assertEqual(outlook['resetType'], 'Full reset')
        self.assertEqual(outlook['expiresAt'], 2000000005)
        self.assertEqual(gmail['fetchStatus'], 'success')
        self.assertEqual(quota.snapshot(self.account)['windows'][0]['remainingPercent'], 88)
        cache = self.root / '.local/banked-resets' / quota.cache_path(self.account).name
        self.assertEqual(cache.stat().st_mode & 0o777, 0o600)
        self.assertNotIn('saved-outlook', cache.read_text())

    def test_multiple_dated_cards_and_authoritative_count_when_details_are_capped(self):
        data = self.capture(self.response(4, [card('c', 2000000030), card('a', 2000000010),
                                             card('a', 2000000010), card('b', 2000000020, 'redeemed')]))
        self.assertEqual(data['availableCount'], 4)
        self.assertEqual([c['expiresAt'] for c in data['cards']], [2000000010, 2000000030])
        count_only = self.capture(self.response(5))
        self.assertEqual(count_only['availableCount'], 5)
        self.assertEqual(count_only['cards'], [])

    def test_missing_balance_is_unknown_even_with_quota_reset_or_paid_offer(self):
        response = self.response(0)
        response.pop('rateLimitResetCredits')
        response['rateLimitUpsell'] = {'availableCount': 3}
        data = self.capture(response)
        self.assertEqual(data['fetchStatus'], 'unknown')
        self.assertNotIn('availableCount', data)

    def test_timeout_auth_expiry_and_recovery_preserve_last_success(self):
        previous = self.capture(self.response(1, [card('a', 2000000030)]))
        for error, status in [(TimeoutError(), 'failed'), (quota.QuotaAuthenticationError(), 'authRequired')]:
            failed = self.capture(error=error)
            self.assertEqual(failed['fetchStatus'], status)
            self.assertEqual(failed['lastFetchedAt'], previous['lastFetchedAt'])
            self.assertEqual(failed['availableCount'], 1)
        unknown = self.capture({'rateLimitResetCredits': None})
        self.assertEqual(unknown['fetchStatus'], 'unknown')
        self.assertEqual(unknown['availableCount'], 1)
        recovered = self.capture(self.response(0, []))
        self.assertEqual(recovered['fetchStatus'], 'success')
        self.assertEqual(recovered['availableCount'], 0)
        self.assertEqual(recovered['cards'], [])

    def test_wrong_account_or_changed_login_cannot_publish_another_balance(self):
        mismatched = self.capture(self.response(7, account=self.accounts[1]))
        self.assertEqual(mismatched['fetchStatus'], 'failed')
        self.assertNotIn('availableCount', mismatched)
        self.capture(self.response(1))
        before = quota.fingerprint(self.account)
        (Path(self.account['codex_home']) / 'auth.json').write_text('new-login')
        self.identities['outlook']['email'] = 'different@outlook.com'
        self.service.capture(self.account, self.response(8), None, before)
        self.assertEqual(self.service.snapshot(self.account)['fetchStatus'], 'unknown')
        self.assertIsNone(self.service.snapshot({'name': 'default'}))

    def test_malformed_count_reports_failure_instead_of_zero(self):
        for count in (True, -1, '1'):
            with self.subTest(count=count):
                data = self.capture(self.response(count))
                self.assertEqual(data['fetchStatus'], 'failed')
                self.assertNotIn('availableCount', data)

    def prepare(self, response):
        with patch.object(quota, 'request', return_value=response) as read:
            preview = self.service.preview_redemption({}, self.account, 'outlook-id')
            read.assert_called_once_with({}, self.account, READ)
        return preview

    def test_redemption_targets_earliest_confirmed_card_and_stores_actual_readback(self):
        expiry = int(time.time()) + 3600
        before = self.response(2, [card('later', expiry + 3600), card('soon', expiry)])
        after = self.response(1, [card('later', expiry + 3600)])
        after['rateLimits']['primary']['usedPercent'] = 3
        preview = self.prepare(before)
        self.assertEqual(preview['expiresAt'], expiry)
        self.assertEqual(preview['email'], 'user@outlook.com')
        rpc = Mock(side_effect=[before, {'outcome': 'reset'}, after])
        with patch.object(quota, 'app_server', return_value=nullcontext(rpc)) as server:
            result = self.service.redeem({}, self.account, 'outlook-id', preview['token'])
            with self.assertRaises(ValueError):
                self.service.redeem({}, self.account, 'outlook-id', preview['token'])
            server.assert_called_once_with({}, self.account)
        self.assertEqual(rpc.call_args_list, [
            call(READ), call(CONSUME, {'idempotencyKey': preview['token'], 'creditId': 'soon'}, budget=15),
            call(READ),
        ])
        self.assertEqual(result['outcome'], 'reset')
        self.assertEqual(result['quota']['windows'][0]['remainingPercent'], 97)
        self.assertEqual(result['bankedReset']['availableCount'], 1)
        self.assertTrue(result['balanceRead'])
        self.assertEqual(self.service.snapshot(self.accounts[1])['fetchStatus'], 'unknown')

    def test_changed_account_or_card_never_reaches_consume(self):
        expiry = int(time.time()) + 3600
        before = self.response(1, [card('original', expiry)])
        preview = self.prepare(before)
        for response in [self.response(1, [card('original', expiry)], account=self.accounts[1]),
                         self.response(1, [card('different', expiry)]), self.response(0, [])]:
            with self.subTest(response=response):
                rpc = Mock(return_value=response)
                with patch.object(quota, 'app_server', return_value=nullcontext(rpc)):
                    with self.assertRaises(ValueError):
                        self.service.redeem({}, self.account, 'outlook-id', preview['token'])
                self.assertEqual(rpc.call_args_list, [call(READ)])

    def test_timeout_checks_original_request_even_after_balance_goes_to_zero(self):
        before = self.response(1, [card('original', int(time.time()) + 3600)])
        after = self.response(0, [])
        preview = self.prepare(before)
        rpc = Mock(side_effect=[before, TimeoutError(), after])
        with patch.object(quota, 'app_server', return_value=nullcontext(rpc)):
            result = self.service.redeem({}, self.account, 'outlook-id', preview['token'])
            with self.assertRaises(ValueError):
                self.service.redeem({}, self.account, 'outlook-id', preview['token'])
        self.assertEqual(result['outcome'], 'unknown')
        self.assertTrue(result['bankedReset']['pendingRedemption'])
        self.assertEqual(result['bankedReset']['availableCount'], 0)
        self.assertEqual(rpc.call_count, 3)
        with patch.object(quota, 'request') as read:
            retry = self.service.preview_redemption({}, self.account, 'outlook-id')
            read.assert_not_called()
        self.assertTrue(retry['retry'])
        self.assertEqual(retry['token'], preview['token'])
        resumed = Mock(side_effect=[after, {'outcome': 'alreadyRedeemed'}, after])
        with patch.object(quota, 'app_server', return_value=nullcontext(resumed)):
            result = self.service.redeem({}, self.account, 'outlook-id', retry['token'], retry=True)
        self.assertEqual(resumed.call_args_list[1], rpc.call_args_list[1])
        self.assertEqual(result['outcome'], 'alreadyRedeemed')
        self.assertNotIn('pendingRedemption', result['bankedReset'])

    def test_declined_or_unverified_read_never_guesses_quota(self):
        before = self.response(1, [card('original', int(time.time()) + 3600)])
        self.capture(before)
        for outcome in ('nothingToReset', 'noCredit', 'reset'):
            preview = self.prepare(before)
            with patch.object(quota, 'app_server', return_value=nullcontext(
                    Mock(side_effect=[before, {'outcome': outcome}, TimeoutError()]))):
                result = self.service.redeem({}, self.account, 'outlook-id', preview['token'])
            self.assertEqual(result['outcome'], outcome)
            self.assertIsNone(result['quota'])
            self.assertFalse(result['balanceRead'])
            self.assertEqual(result['bankedReset']['availableCount'], 1)

    def test_expired_and_count_only_cards_cannot_be_prepared(self):
        for response in [self.response(1), self.response(1, [card('expired', int(time.time()) - 1)])]:
            with patch.object(quota, 'request', return_value=response):
                with self.assertRaises(ValueError):
                    self.service.preview_redemption({}, self.account, 'outlook-id')

    def test_redemption_uses_one_authenticated_stdio_session_for_check_consume_and_readback(self):
        before = self.response(1, [card('original', int(time.time()) + 3600)])
        after = self.response(0, [])
        preview = self.prepare(before)
        script = self.root / 'mock_server.py'
        trace = self.root / 'trace.jsonl'
        script.write_text(f"""
import json, sys
redeemed = False
for line in sys.stdin:
    request = json.loads(line)
    with open({str(trace)!r}, 'a') as f:
        f.write(line)
    method = request['method']
    if method == 'initialize':
        result = {{}}
    elif method == {READ!r}:
        result = {after!r} if redeemed else {before!r}
    elif method == {CONSUME!r}:
        redeemed = True
        result = {{'outcome': 'reset'}}
    else:
        continue
    print(json.dumps({{'id': request['id'], 'result': result}}), flush=True)
""")
        with patch.object(wake, 'binary', return_value=sys.executable), patch.object(
                wake, 'auth_environment', return_value=(os.environ.copy(), [str(script)])) as auth:
            result = self.service.redeem({}, self.account, 'outlook-id', preview['token'])
            auth.assert_called_once_with({**self.account, 'codex_home': str(quota.home_for(self.account))})
        requests = [json.loads(line) for line in trace.read_text().splitlines()]
        self.assertEqual([row['method'] for row in requests],
                         ['initialize', 'initialized', READ, CONSUME, READ])
        self.assertEqual(requests[3]['params'], {'idempotencyKey': preview['token'], 'creditId': 'original'})
        self.assertEqual(result['outcome'], 'reset')
        self.assertEqual(result['bankedReset']['availableCount'], 0)

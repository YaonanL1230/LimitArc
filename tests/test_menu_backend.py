import base64
import contextlib
import datetime as dt
import io
import json
from pathlib import Path
import sys
import sqlite3
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import menu_backend as menu


class MenuTests(unittest.TestCase):
    def test_imported_account_displays_its_reported_tier_and_waits_for_missing_info(self):
        cases = [
            ('free', 'free', 'Free', 'Free'),
            ('ultra', 'ULTRA', 'Ultra', 'Ultra'),
            ('ultra', 'unknown', 'Ultra', 'Ultra'),
            ('plus', 'prolite', 'Plus', 'Pro Lite'),
            ('plus', 'new-tier', 'Plus', 'New Tier'),
            ('edu_pro', 'edu_pro', 'Edu Pro', 'Edu Pro'),
            (None, None, '套餐待确认', '套餐待确认'),
        ]
        for claimed, reported, on_import, after_refresh in cases:
            with self.subTest(claimed=claimed, reported=reported), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                (root / 'config').mkdir()
                def authorize(*args, **kwargs):
                    home = Path(kwargs['env']['CODEX_HOME'])
                    claims = {'email': 'import@example.invalid', 'https://api.openai.com/auth': {
                        'chatgpt_plan_type': claimed, 'chatgpt_subscription_active_until': '2099-01-01T00:00:00Z'}}
                    payload = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip('=')
                    (home / 'auth.json').write_text(json.dumps({'tokens': {
                        'id_token': f'x.{payload}.x', 'account_id': 'fixture', 'access_token': 'a', 'refresh_token': 'r'}}))
                    return Mock(returncode=0)

                with patch.object(menu.wake, 'ROOT', root), patch.object(menu.wake, 'config', return_value={}), \
                        patch.object(menu.wake, 'binary', return_value='/fixture'), \
                        patch.object(menu.subprocess, 'run', side_effect=authorize):
                    menu.add_account()
                    account, = menu.authorized_accounts()
                    self.assertEqual(menu._account_card(account, '', True, Mock())[0]['plan'], on_import)
                    with patch.object(menu.quota, 'request', return_value={'rateLimits': {'planType': reported}}):
                        menu.quota.refresh_account({}, account, force=True)
                    card, _ = menu._account_card(account, '', True, Mock())
                    self.assertEqual(card['plan'], after_refresh)
                    self.assertEqual(card['quota']['windows'], [])

    def test_subscription_card_and_switch_use_the_same_account_quota(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(menu.wake, 'ROOT', Path(directory)):
            home = Path(directory)
            account = {'name': 'personal', 'codex_home': directory}
            claims = {'exp': 1, 'https://api.openai.com/auth': {
                'chatgpt_plan_type': 'plus', 'chatgpt_subscription_active_until': '2025-01-01T12:00:00+04:00'}}
            payload = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip('=')
            data = {'tokens': {'id_token': f'x.{payload}.x', 'access_token': 'fixture', 'account_id': 'fixture'}}
            (home / 'auth.json').write_text(json.dumps(data))
            info = menu.account_info(account)
            expiry = dt.datetime(2025, 1, 1, 8, tzinfo=dt.timezone.utc).timestamp()
            self.assertEqual(info['subscriptionActiveUntil'], expiry)
            resets = Mock()

            def card():
                return menu._account_card(account, '', False, resets)[0]

            # An expired JWT and a subscription reaching its renewal date are independent.
            with patch.object(menu.quota.time, 'time', return_value=expiry - 1):
                self.assertEqual(card()['plan'], 'Plus')
            with patch.object(menu.quota.time, 'time', return_value=expiry):
                self.assertEqual(card()['plan'], '套餐待确认')
                self.assertEqual(card()['quota']['windows'], [])
                self.assertIsNone(menu.token_login(data, info, account)['chatgptPlanType'])

            response = {'accountId': 'fixture', 'rateLimits': {'planType': 'free', 'primary': {
                'windowDurationMins': 43200, 'usedPercent': 9}}}
            with patch.object(menu.quota, 'request', return_value=response):
                menu.quota.refresh_account({}, account, force=True)
            refreshed = card()
            self.assertEqual(refreshed['plan'], 'Free')
            self.assertEqual([(w['minutes'], w['remainingPercent']) for w in refreshed['quota']['windows']],
                             [(43200, 91)])
            self.assertEqual(menu.token_login(data, info, account)['chatgptPlanType'], 'free')

    def test_identity_displays_only_email(self):
        with tempfile.TemporaryDirectory() as directory:
            payload = base64.urlsafe_b64encode(json.dumps({'email': 'test@example.com'}).encode()).decode().rstrip('=')
            Path(directory, 'auth.json').write_text(json.dumps({'tokens': {'id_token': 'x.' + payload + '.secret'}}))
            self.assertEqual(menu.identity({'codex_home': directory}), 'test@example.com')
            Path(directory, 'auth.json').write_text('{}')
            self.assertIsNone(menu.identity({'codex_home': directory}))

    def test_legacy_setup_is_an_alias_for_generic_sign_in(self):
        with patch.object(menu, 'add_account', return_value='fixture login') as add:
            self.assertEqual(menu.dispatch_action(menu.build_parser().parse_args(['setup'])), 'fixture login')
            add.assert_called_once_with()

    def test_authorization_adds_card_and_enable_preserves_settings(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'config').mkdir()
            local = root / 'config/local.json'
            local.write_text(json.dumps({'timeout_seconds': 99}))
            def authorize(*args, **kwargs):
                home = Path(kwargs['env']['CODEX_HOME'])
                payload = base64.urlsafe_b64encode(json.dumps({'email': 'new@example.com'}).encode()).decode().rstrip('=')
                (home / 'auth.json').write_text(json.dumps({'tokens': {'id_token': 'x.' + payload + '.x',
                                                                       'access_token': 'access', 'refresh_token': 'refresh'}}))
                from subprocess import CompletedProcess
                return CompletedProcess(args, 0, b'', b'')
            with patch.object(menu.wake, 'ROOT', root), patch.object(menu.wake, 'config', return_value={}), patch.object(menu.wake, 'binary', return_value='/codex'), patch.object(menu.subprocess, 'run', side_effect=authorize):
                self.assertIn('new@example.com', menu.add_account())
                self.assertEqual(len(menu.authorized_accounts()), 1)
                self.assertTrue(json.loads(local.read_text())['accounts'][0]['enabled'])
                # Authorizing the same email twice keeps a single account card.
                menu.add_account()
                self.assertEqual(len(menu.authorized_accounts()), 1)
                menu.enable_accounts()
                cfg = json.loads(local.read_text())
                self.assertEqual(cfg['timeout_seconds'], 99)
                self.assertEqual(len(cfg['accounts']), 1)

    def test_failed_authorization_does_not_add_card(self):
        from subprocess import CompletedProcess
        with tempfile.TemporaryDirectory() as directory:
            with patch.object(menu.wake, 'ROOT', Path(directory)), patch.object(menu.wake, 'config', return_value={}), patch.object(menu.wake, 'binary', return_value='/codex'), patch.object(menu.subprocess, 'run', return_value=CompletedProcess([], 1)):
                with self.assertRaises(ValueError):
                    menu.add_account()
                self.assertEqual(menu.authorized_accounts(), [])

    def test_reauthorization_at_capacity_preserves_profile_and_separates_workspaces(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'config').mkdir()
            workspaces = ['personal', 'work'] + [f'workspace-{i}' for i in range(6)]
            logins = iter([(w, w) for w in workspaces] + [('personal', 'renewed'), ('ninth', 'extra')])
            def login(*args, **kwargs):
                workspace, token = next(logins)
                home = Path(kwargs['env']['CODEX_HOME'])
                CurrentAccountTests.authorize(self, home, 'user@example.invalid', workspace)
                credentials = json.loads((home / 'auth.json').read_text())
                credentials['tokens']['refresh_token'] = token
                (home / 'auth.json').write_text(json.dumps(credentials))
                return Mock(returncode=0)

            with patch.object(menu.wake, 'ROOT', root), \
                    patch.object(menu.wake, 'config', return_value={}), patch.object(menu.wake, 'binary', return_value='/codex'), \
                    patch.object(menu.subprocess, 'run', side_effect=login):
                menu.add_account()
                personal = menu.authorized_accounts()[0]
                for _ in workspaces[1:]:
                    menu.add_account()
                menu.add_account()
                with self.assertRaisesRegex(ValueError, '上限'):
                    menu.add_account()
                by_workspace = {menu.account_info(a)['accountId']: a for a in menu.authorized_accounts()}
                self.assertEqual(set(by_workspace), set(workspaces))
                self.assertEqual(by_workspace['personal'], personal)
                for workspace, token in [('personal', 'renewed'), ('work', 'work')]:
                    home = menu.quota.home_for(by_workspace[workspace])
                    self.assertEqual(json.loads((home / 'auth.json').read_text())['tokens']['refresh_token'], token)
                    self.assertEqual(menu.current_account(by_workspace.values(), home)['currentName'], by_workspace[workspace]['name'])
                self.assertEqual(len(list((root / '.local').rglob('auth.json'))), 8)

    def test_reauthorization_syncs_matching_default_login_and_waits_for_quota_lock(self):
        import threading
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / 'repo'
            home_dir = Path(directory) / 'home'
            (root / 'config').mkdir(parents=True)
            default_codex = home_dir / '.codex'
            default_codex.mkdir(parents=True)
            CurrentAccountTests.authorize(self, default_codex, 'user@example.invalid', 'personal')
            initial_default = json.loads((default_codex / 'auth.json').read_text())
            initial_default['tokens']['refresh_token'] = 'stale-default'
            (default_codex / 'auth.json').write_text(json.dumps(initial_default))

            logins = iter([('personal', 'old-saved'), ('personal', 'fresh-token'), ('work', 'work-token')])
            def login(*args, **kwargs):
                workspace, token = next(logins)
                home = Path(kwargs['env']['CODEX_HOME'])
                CurrentAccountTests.authorize(self, home, 'user@example.invalid', workspace)
                credentials = json.loads((home / 'auth.json').read_text())
                credentials['tokens']['refresh_token'] = token
                (home / 'auth.json').write_text(json.dumps(credentials))
                return Mock(returncode=0)

            with patch.object(menu.wake, 'ROOT', root), \
                    patch.object(Path, 'home', return_value=home_dir), \
                    patch.object(menu.wake, 'config', return_value={}), \
                    patch.object(menu.wake, 'binary', return_value='/codex'), \
                    patch.object(menu.subprocess, 'run', side_effect=login):
                menu.add_account()
                personal = menu.authorized_accounts()[0]
                lock_path = menu.quota.cache_path(personal).with_suffix('.lock')
                acquired = threading.Event()
                def hold_lock_briefly():
                    with menu.locked(lock_path):
                        acquired.set()
                        menu.clock.sleep(0.15)
                holder = threading.Thread(target=hold_lock_briefly)
                holder.start()
                self.assertTrue(acquired.wait(timeout=2))
                try:
                    menu.add_account()
                finally:
                    holder.join(timeout=2)
                self.assertEqual(
                    json.loads((default_codex / 'auth.json').read_text())['tokens']['refresh_token'],
                    'fresh-token',
                )
                # Authorizing a different workspace must leave ~/.codex/auth.json untouched.
                menu.add_account()
                self.assertEqual(
                    json.loads((default_codex / 'auth.json').read_text())['tokens']['refresh_token'],
                    'fresh-token',
                )

    def test_api_add_creates_no_scheduled_account_and_returns_no_key(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(menu.wake, 'ROOT', Path(directory)):
            payload = io.BytesIO(b'{"url":"https://gateway.example/v1","key":"fixture-secret"}')
            public = menu.add_api_connection(payload)
            self.assertEqual(public['host'], 'gateway.example')
            self.assertNotIn('fixture-secret', json.dumps(public))
            self.assertEqual(menu.authorized_accounts(), [])
            self.assertFalse((Path(directory) / 'config/local.json').exists())

    def test_account_toggle_preserves_other_accounts_and_preferences(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d)
            (root/'config').mkdir()
            path=root/'config/local.json'
            original={'target_timezone':'Asia/Shanghai','target_time':'06:30','accounts':[{'name':'a','codex_home':'.local/a'},{'name':'b','codex_home':'.local/b','enabled':True}]}
            path.write_text(json.dumps(original))
            with patch.object(menu.wake,'ROOT',root):
                menu.set_account_enabled('a',False)
                changed=json.loads(path.read_text())
                self.assertFalse(changed['accounts'][0]['enabled'])
                self.assertEqual(changed['accounts'][1],original['accounts'][1])
                self.assertEqual(changed['target_time'],'06:30')
                menu.set_account_enabled('a',True)
                self.assertTrue(json.loads(path.read_text())['accounts'][0]['enabled'])
                before=path.read_text()
                with self.assertRaises(ValueError): menu.set_account_enabled('missing',True)
                self.assertEqual(before,path.read_text())


class DisplayNameTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / 'config').mkdir()
        defaults = Path(__file__).resolve().parents[1] / 'config/defaults.json'
        (self.root / 'config/defaults.json').write_bytes(defaults.read_bytes())
        self.local = self.root / 'config/local.json'
        self.local.write_text(json.dumps({'target_times': ['06:00', '11:30'], 'accounts': [
            {'name': 'a', 'codex_home': '.local/accounts/a', 'enabled': False},
            {'name': 'b', 'codex_home': '.local/accounts/b', 'enabled': True}]}))
        self.original = self.local.read_bytes()
        self.patch = patch.object(menu.wake, 'ROOT', self.root)
        self.patch.start()
        self.addCleanup(self.patch.stop)
        self.path = self.root / '.local/state/account-display-names.json'

    def status(self):
        with patch.object(menu.subprocess, 'run', return_value=Mock(returncode=0)), patch.object(
                menu.power_schedule, 'sync', return_value={'synced': True}), patch.object(
                menu.login_startup, 'configured', return_value=False), patch.object(
                menu, 'current_account', return_value={'currentName': 'a'}), patch.object(
                menu, 'account_info', side_effect=lambda a: {'email': 'same@' + ('outlook.com' if a['name'] == 'a' else 'gmail.com'), 'plan': 'Plus'}), patch.object(
                menu.quota, 'snapshot', return_value={}):
            return menu.status()

    def test_rename_persists_per_account_without_changing_config_or_identity(self):
        self.assertEqual(menu.set_account_display_name('a', ' 工作账号 '), {'name': 'a', 'displayName': '工作账号'})
        menu.set_account_display_name('b', '个人账号 🌿')
        self.assertEqual(menu.read_display_names(), {'a': '工作账号', 'b': '个人账号 🌿'})
        cards = self.status()['cards']
        self.assertEqual([(c['name'], c['email'], c['displayName'], c['active']) for c in cards], [
            ('a', 'same@outlook.com', '工作账号', False), ('b', 'same@gmail.com', '个人账号 🌿', True)])
        self.assertEqual(self.local.read_bytes(), self.original)
        menu.set_account_enabled('a', True)
        self.assertEqual(menu.read_display_names()['a'], '工作账号')
        menu.set_account_display_name('a', '')
        self.assertEqual(menu.read_display_names(), {'b': '个人账号 🌿'})
        self.assertIsNone(self.status()['cards'][0]['displayName'])

    def test_invalid_names_and_unknown_account_do_not_overwrite_names(self):
        menu.set_account_display_name('a', '工作')
        before = self.path.read_bytes()
        for value in [None, 1, '字' * 41, 'a\nb', 'a\tb', 'a\u2028b', 'a\x00b']:
            with self.subTest(value=value), self.assertRaises(ValueError):
                menu.set_account_display_name('a', value)
            self.assertEqual(self.path.read_bytes(), before)
        with self.assertRaises(ValueError):
            menu.set_account_display_name('missing', '新名称')
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(self.local.read_bytes(), self.original)
        menu.set_account_display_name('a', '字' * 40)
        self.assertEqual(menu.read_display_names()['a'], '字' * 40)

    def test_optional_metadata_failure_keeps_account_controls_available(self):
        self.assertTrue(all(c['displayName'] is None for c in self.status()['cards']))
        self.path.parent.mkdir(parents=True, exist_ok=True)
        for invalid in ['not-json', '[]', '{"a": null}']:
            self.path.write_text(invalid)
            self.assertTrue(all(c['displayName'] is None for c in self.status()['cards']))
            with self.assertRaises(ValueError):
                menu.set_account_display_name('a', '工作')
            self.assertEqual(self.path.read_text(), invalid)


class ScheduleSettingsTests(unittest.TestCase):
    def test_time_change_preserves_accounts_and_syncs_power(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'config').mkdir()
            path = root / 'config/local.json'
            original = {'accounts': [{'name': 'a', 'enabled': False}], 'timeout_seconds': 99,
                        'target_timezone': 'Asia/Shanghai'}
            path.write_text(json.dumps(original))
            cfg = {'target_timezone': 'Asia/Shanghai', 'target_time': '06:30'}
            with patch.object(menu.wake, 'ROOT', root), patch.object(menu.wake, 'config', return_value=cfg), patch.object(
                    menu.power_schedule, 'sync', return_value={'synced': False, 'message': 'Power authorization required'}) as sync:
                for invalid in ['24:00', '6:30', '12:60', None]:
                    with self.assertRaises(ValueError):
                        menu.set_wake_time(invalid)
                    self.assertEqual(json.loads(path.read_text()), original)
                with self.assertRaisesRegex(ValueError, '不能相同'):
                    menu.set_wake_time('07:45,07:45')
                result = menu.set_wake_time('07:45')
                self.assertIn('已保存', result)
                self.assertIn('Power authorization required', result)
                saved = json.loads(path.read_text())
                self.assertEqual(saved['target_time'], '07:45')
                self.assertEqual(saved['target_timezone'], 'Asia/Shanghai')
                self.assertEqual(saved['accounts'], original['accounts'])
                self.assertEqual(saved['timeout_seconds'], 99)
                sync.assert_called_once()

    def test_first_schedule_keeps_following_system_time_zone(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'config').mkdir()
            (root / 'config/defaults.json').write_bytes((menu.wake.ROOT / 'config/defaults.json').read_bytes())
            with patch.object(menu.wake, 'ROOT', root), patch.object(menu.power_schedule, 'sync', return_value={'synced': True}):
                menu.set_wake_time('09:15', disabled='09:15')
                local = json.loads((root / 'config/local.json').read_text())
                self.assertEqual(local['target_timezone'], 'system')
                self.assertEqual(menu.scheduling.times(menu.wake.config()), [])


class CurrentAccountTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.default = self.root / 'default'
        self.accounts = [
            {'name': 'a', 'codex_home': str(self.root / 'a'), 'enabled': False},
            {'name': 'b', 'codex_home': str(self.root / 'b'), 'enabled': True},
        ]
        self.authorize(self.root / 'a', 'a@example.com', 'id-a')
        self.authorize(self.root / 'b', 'b@example.com', 'id-b')

    def authorize(self, home, email, account_id):
        home.mkdir(exist_ok=True)
        payload = base64.urlsafe_b64encode(json.dumps({'email': email}).encode()).decode().rstrip('=')
        data = {'auth_mode': 'chatgpt', 'tokens': {'id_token': 'x.' + payload + '.x',
                                               'access_token': 'x.' + base64.urlsafe_b64encode(
                                                   b'{"exp":4102444800}').decode().rstrip('=') + '.x',
                                               'refresh_token': 'test-refresh'}}
        if account_id:
            data['tokens']['account_id'] = account_id
        (home / 'auth.json').write_text(json.dumps(data))

    def test_switch_follows_default_identity_including_disabled_account(self):
        for name in ('a', 'b', 'a'):
            self.authorize(self.default, name + '@example.com', 'id-' + name)
            result = menu.current_account(self.accounts, self.default)
            self.assertEqual(result['currentName'], name)
            self.assertEqual(result['currentEmail'], name + '@example.com')

    def test_logout_or_unconfigured_account_clears_selection(self):
        self.authorize(self.default, 'unknown@example.com', 'id-unknown')
        self.assertIsNone(menu.current_account(self.accounts, self.default)['currentName'])
        (self.default / 'auth.json').unlink()
        self.assertIsNone(menu.current_account(self.accounts, self.default)['currentName'])

    def test_workspace_id_mismatch_does_not_match_same_email(self):
        self.authorize(self.default, 'a@example.com', 'other-workspace')
        self.assertIsNone(menu.current_account(self.accounts, self.default)['currentName'])

    def test_legacy_email_match_requires_unique_candidate(self):
        self.authorize(self.default, 'A@EXAMPLE.COM', None)
        self.assertEqual(menu.current_account(self.accounts, self.default)['currentName'], 'a')
        self.authorize(self.root / 'b', 'a@example.com', 'id-b')
        self.assertIsNone(menu.current_account(self.accounts, self.default)['currentName'])

    def test_api_key_mode_ignores_stored_chatgpt_identity(self):
        self.authorize(self.default, 'a@example.com', 'id-a')
        path = self.default / 'auth.json'
        value = json.loads(path.read_text())
        value['auth_mode'] = 'apikey'
        path.write_text(json.dumps(value))
        self.assertIsNone(menu.current_account(self.accounts, self.default)['currentName'])

    def test_external_provider_hides_chatgpt_badge_even_when_chatgpt_tokens_remain(self):
        chatgpt = menu.account_info(self.accounts[0])
        running = {**chatgpt, 'provider': 'custom', 'officialProvider': False}
        with patch.object(menu.live_session, 'identity', return_value=running):
            result = menu.current_account(self.accounts)
        self.assertTrue(result['currentIsAPI'])
        self.assertIsNone(result['currentName'])
        self.assertIsNone(result['currentEmail'])

    def test_background_refresh_only_queries_selected_account(self):
        cfg = {'accounts': self.accounts}
        with patch.object(menu, 'authorized_accounts', return_value=[]), patch.object(
                menu, 'current_account', return_value={'currentName': 'a'}), patch.object(menu.quota, 'refresh_all') as refresh:
            menu.refresh_quotas(cfg, current_only=True)
            self.assertEqual(refresh.call_args.args, (cfg, [self.accounts[0]], False))
            self.assertTrue(callable(refresh.call_args.kwargs['observe']))
        with patch.object(menu, 'authorized_accounts', return_value=[]), patch.object(
                menu, 'current_account', return_value={'currentName': None}), patch.object(menu.quota, 'refresh_all') as refresh:
            menu.refresh_quotas(cfg, current_only=True)
            self.assertEqual(refresh.call_args.args, (cfg, [], False))
            self.assertTrue(callable(refresh.call_args.kwargs['observe']))

    def test_background_refresh_includes_only_active_and_visible_accounts(self):
        cfg = {'accounts': self.accounts + [{'name': 'offscreen', 'codex_home': str(self.root / 'offscreen')}]}
        with patch.object(menu, 'authorized_accounts', return_value=[]), patch.object(
                menu, 'current_account', return_value={'currentName': 'a'}), patch.object(
                menu.quota, 'refresh_all') as refresh, patch.object(menu.wake, 'config', return_value=cfg), patch.object(
                menu, 'status', return_value={'cards': []}):
            args = menu.build_parser().parse_args(
                ['quota-current', '--visible-account', 'b', '--visible-account', 'removed', '--visible-account', 'b'])
            self.assertEqual(json.loads(menu.dispatch_action(args)), {'cards': []})
            self.assertEqual(refresh.call_args.args, (cfg, self.accounts, False))


class SwitchTests(unittest.TestCase):
    setUp = CurrentAccountTests.setUp
    authorize = CurrentAccountTests.authorize

    def switch(self, name, client=None, reapply=False):
        with patch.object(menu.wake, 'ROOT', self.root), patch.object(menu.wake, 'config',
                return_value={'accounts': self.accounts}), patch.object(menu, 'authorized_accounts', return_value=[]):
            return menu.switch_account(name, self.default, client, reapply=reapply)

    def test_malformed_identity_never_falls_back_to_a_partial_match(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        original = (self.default / 'auth.json').read_bytes()
        for email, account_id in ((['a'], 'id-a'), (False, 'id-a'), ('a@example.com', {'id': 'a'}),
                                  ('a@example.com', 12), (' ', 'id-a')):
            with self.subTest(email=email, account_id=account_id):
                self.authorize(self.root / 'a', email, account_id)
                self.assertIsNone(menu.account_info(self.accounts[0])['accountId'])
                self.assertEqual(menu.current_account(self.accounts, self.default)['currentName'], 'b')
                with self.assertRaisesRegex(menu.SwitchError, '重新授权'):
                    self.switch('a')
                self.assertEqual((self.default / 'auth.json').read_bytes(), original)

    def test_live_switch_verifies_server_before_updating_default(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        client = Mock()
        client.identity.return_value = menu.account_info(self.accounts[0])
        result = self.switch('a', client)
        self.assertEqual(result['currentName'], 'a')
        self.assertIn('运行中的', result['currentMessage'])
        method, params = client.call.call_args.args
        self.assertEqual(method, 'account/login/start')
        self.assertEqual(params['type'], 'chatgptAuthTokens')
        self.assertEqual(params['chatgptAccountId'], 'id-a')
        self.assertNotIn('accessToken', result)

    def test_switch_replaces_cc_switch_routing_before_live_login(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        (self.default / 'config.toml').write_text('model_provider = "custom"\n')
        original = {'provider': 'custom', 'official': False}
        active = {'provider': 'openai', 'official': True}
        client = Mock()
        client.identity.return_value = menu.account_info(self.accounts[0])
        def on_rpc(method, params):
            self.assertEqual(method, 'account/login/start')
            select.assert_called_once_with(client.call, original, preferred=None, model_settings={}, shared_table=None)
        client.call.side_effect = on_rpc
        with patch.object(menu.codex_routing, 'read', return_value=original), patch.object(
                menu.codex_routing, 'select_chatgpt', return_value=active) as select:
            result = self.switch('a', client)
        self.assertEqual(result['currentName'], 'a')
        self.assertFalse(result['currentIsAPI'])

    def test_failed_login_restores_api_routing_and_saved_auth(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        (self.default / 'config.toml').write_text('model_provider = "custom"\n')
        original = {'provider': 'custom', 'official': False, 'config': {'model_providers': {
            'custom': {'experimental_bearer_token': 'fixture-provider-token'}}}}
        active = {'provider': 'openai', 'official': True}
        client = Mock()
        client.call.side_effect = ValueError('rejected')
        with patch.object(menu.codex_routing, 'read', return_value=original), patch.object(
                menu.codex_routing, 'select_chatgpt', return_value=active), patch.object(menu.codex_routing, 'restore') as restore:
            with self.assertRaisesRegex(ValueError, 'rejected'):
                self.switch('a', client)
        restore.assert_called_once_with(client.call, original, active)
        self.assertEqual((self.default / 'auth.json').read_bytes(), old)

    def test_unverified_chatgpt_credentials_never_return_to_external_primary_auth(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        config = self.default / 'config.toml'
        config.write_text('model_provider = "custom"\n')
        original = {'provider': 'custom', 'official': False, 'config': {'model_providers': {
            'custom': {'requires_openai_auth': True}}}}
        client = Mock()
        client.identity.side_effect = TimeoutError()
        with patch.object(menu.codex_routing, 'read', return_value=original), patch.object(
                menu.codex_routing, 'select_chatgpt', return_value={'provider': 'openai', 'official': True}), patch.object(
                menu.codex_routing, 'restore') as restore:
            with self.assertRaisesRegex(ValueError, '已保留官方连接'):
                self.switch('a', client)
        restore.assert_not_called()
        self.assertEqual((self.default / 'auth.json').read_bytes(), old)
        self.assertEqual((self.root / '.local/backups/config-before-chatgpt-switch.toml').read_bytes(), config.read_bytes())

    def test_live_openai_url_override_preserves_auth_until_daemon_exits(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        (self.default / 'config.toml').write_text('openai_base_url = "https://gateway.example/v1"\n')
        routing = {'provider': 'openai', 'official': False}
        client = Mock()
        with patch.object(menu.codex_routing, 'read', return_value=routing), patch.object(
                menu.codex_routing, 'select_chatgpt') as select:
            with self.assertRaisesRegex(ValueError, '请退出共享 Codex 服务'):
                self.switch('a', client)
        select.assert_not_called()
        client.call.assert_not_called()
        self.assertEqual((self.default / 'auth.json').read_bytes(), old)

    def test_api_selection_leaves_saved_chatgpt_auth_intact(self):
        public = menu.api_connections.add(self.root, 'https://gateway.example/v1', 'fixture-secret')
        client = Mock()
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        original = {'provider': 'custom', 'official': True}
        with patch.object(menu.codex_routing, 'read', return_value=original), patch.object(
                menu.codex_routing, 'select_api', return_value={'provider': public['name']}) as select:
            result = self.switch(public['name'], client)
        self.assertEqual(select.call_args.args[0], client.call)
        self.assertNotIn('key', select.call_args.args[1])
        self.assertEqual(result['currentName'], public['name'])
        self.assertTrue(result['currentIsAPI'])
        self.assertEqual((self.default / 'auth.json').read_bytes(), old)
        client.call.assert_not_called()

    def test_api_reapply_checks_the_current_selection_before_writing(self):
        profile = menu.api_connections.add(self.root, 'https://gateway.example/v1', 'fixture-secret')
        current = {'provider': 'openai', 'official': True}
        client = Mock()
        with patch.object(menu.codex_routing, 'read', return_value=current), patch.object(
                menu.codex_routing, 'select_api') as select:
            with self.assertRaisesRegex(menu.SwitchError, '当前 API 选择已更改'):
                self.switch(profile['name'], client, reapply=True)
            select.assert_not_called()
            current.update(provider=profile['name'], official=False)
            result = self.switch(profile['name'], client, reapply=True)
            self.assertTrue(select.call_args.kwargs['force'])
            self.assertEqual(result['currentName'], profile['name'])
            self.assertEqual(result['currentMessage'], '已选择自定义 API')

    def test_malformed_saved_api_key_does_not_switch_the_provider(self):
        public = menu.api_connections.add(self.root, 'https://gateway.example/v1', 'fixture-secret')
        path = Path(menu.api_connections.find(self.root, public['name'])['key_path'])
        path.write_bytes(b'fixture-secret-\xff')
        with patch.object(menu, 'config_call') as call:
            with self.assertRaisesRegex(menu.SwitchError, 'ASCII') as error:
                self.switch(public['name'], Mock())
        self.assertNotIn('fixture-secret', str(error.exception))
        call.assert_not_called()

    def test_api_round_trip_retains_original_id_across_api_profile_changes(self):
        first = menu.api_connections.add(self.root, 'https://first.example/v1', 'fixture1')
        second = menu.api_connections.add(self.root, 'https://second.example/v1', 'fixture2')
        official = {'provider': 'custom', 'official': True}
        first_active = {'provider': first['name'], 'official': False}
        second_active = {'provider': second['name'], 'official': False}
        self.default.mkdir()
        (self.default / 'config.toml').write_text('model_provider = "custom"\n')
        client = Mock()
        client.identity.return_value = menu.account_info(self.accounts[0])
        with patch.object(menu.codex_routing, 'read', side_effect=[official, first_active, second_active]), patch.object(
                menu.codex_routing, 'select_api', side_effect=[first_active, second_active]), patch.object(
                menu.codex_routing, 'select_chatgpt', return_value=official) as restore:
            self.assertEqual(self.switch(first['name'], client)['currentName'], first['name'])
            self.assertEqual(self.switch(second['name'], client)['currentName'], second['name'])
            self.assertEqual(self.switch('a', client)['currentName'], 'a')
        restore.assert_called_once_with(client.call, second_active, preferred='custom', model_settings={}, shared_table=None)

    def test_api_model_catalog_restores_previous_settings_across_connections(self):
        official = {'provider': 'custom', 'user': {'model': 'original', 'model_reasoning_effort': 'low'}}
        first = menu.api_connections.add(self.root, 'https://first.example/v1', 'fixture1')
        second = menu.api_connections.add(self.root, 'https://second.example/v1', 'fixture2')
        first['url'] = 'https://first.example/v1'
        second['url'] = 'https://second.example/v1'
        profile = {'model': 'first-model', 'catalog': {'models': [{'slug': 'first-model'}]}}
        with patch.object(menu.wake, 'ROOT', self.root), patch.object(
                menu.cc_switch_models, 'find', side_effect=[profile, profile, None, {**profile, 'model': 'second-model'}]), patch.object(
                menu, 'valid_api_model_catalog', return_value=True):
            first_settings = menu.api_model_settings({}, first, self.default, official)
            self.assertEqual(json.loads(Path(first_settings['model_catalog_json']).read_text()), profile['catalog'])
            active = {'provider': first['name'], 'user': first_settings}
            self.assertEqual(menu.api_model_settings({}, first, self.default, active), first_settings)
            previous = {**official['user'], 'model_catalog_json': None}
            self.assertEqual(menu.api_model_settings({}, second, self.default, active), previous)
            second_settings = menu.api_model_settings({}, second, self.default, active)
            active = {'provider': second['name'], 'user': second_settings}
            self.assertEqual(menu.api_model_restore(active), previous)
            active['user']['model'] = 'manual-edit'
            self.assertNotIn('model', menu.api_model_restore(active))

    def test_official_model_settings_clears_cc_switch_catalog_and_incompatible_api_models(self):
        self.default.mkdir(exist_ok=True)
        (self.default / 'models_cache.json').write_text(json.dumps({
            'models': [
                {'slug': 'gpt-6.2-sol', 'visibility': 'list', 'supported_reasoning_levels': [{'effort': 'low'}, {'effort': 'xhigh'}]},
                {'slug': 'gpt-6-luna', 'visibility': 'list', 'supported_reasoning_levels': [{'effort': 'low'}]},
            ]
        }))
        cc_catalog = str(self.default / 'cc-switch-model-catalog.json')
        conn = menu.api_connections.add(self.root, 'https://api.example/v1', 'fixture-key')
        conn['url'] = 'https://api.example/v1'
        official_with_cc = {
            'provider': 'custom',
            'official': True,
            'config': {'model': 'gpt-6.2-sol', 'model_reasoning_effort': 'xhigh', 'model_catalog_json': cc_catalog},
            'user': {'model': 'gpt-6.2-sol', 'model_reasoning_effort': 'xhigh', 'model_catalog_json': cc_catalog},
        }
        profile = {'model': 'deepseek-v4-pro', 'catalog': {'models': [{'slug': 'deepseek-v4-pro'}]}}
        with patch.object(menu.wake, 'ROOT', self.root), \
                patch.object(menu.cc_switch_models, 'find', return_value=profile), \
                patch.object(menu, 'valid_api_model_catalog', return_value=True):
            # Poisoned CC Switch catalog in before must be sanitized to None when saving .restore.
            applied = menu.api_model_settings({}, conn, self.default, official_with_cc)
            restore_payload = json.loads(Path(applied['model_catalog_json']).with_suffix('.restore').read_text())
            self.assertIsNone(restore_payload['before']['model_catalog_json'])

            # Switching back after user manually picked API-only model/unsupported effort resets both and clears catalog.
            api_routing_dirty = {
                'provider': conn['name'],
                'official': False,
                'config': {**applied, 'model': 'glm-5.3-flash', 'model_reasoning_effort': 'high'},
                'user': {**applied, 'model': 'glm-5.3-flash', 'model_reasoning_effort': 'high'},
            }
            restored = menu.official_model_settings(api_routing_dirty, codex_home=self.default)
            self.assertEqual(restored, {'model_catalog_json': None, 'model': 'gpt-6.2-sol', 'model_reasoning_effort': 'xhigh'})

            # Even a legacy poisoned .restore on disk never restores cc-switch-model-catalog.json.
            restore_file = Path(applied['model_catalog_json']).with_suffix('.restore')
            restore_payload['before']['model_catalog_json'] = cc_catalog
            restore_file.write_text(json.dumps(restore_payload))
            clean_api_routing = {'provider': conn['name'], 'official': False, 'config': applied, 'user': applied}
            self.assertIsNone(menu.api_model_restore(clean_api_routing, codex_home=self.default)['model_catalog_json'])

            # Switching directly from unmanaged CC Switch custom or official-with-leaked-catalog cleans both.
            self.assertEqual(
                menu.official_model_settings(official_with_cc, codex_home=self.default),
                {'model_catalog_json': None},
            )
            unmanaged = {
                'provider': 'custom',
                'official': False,
                'config': {'model': 'deepseek-v4-pro', 'model_catalog_json': cc_catalog},
                'user': {'model': 'deepseek-v4-pro', 'model_catalog_json': cc_catalog},
            }
            self.assertEqual(
                menu.official_model_settings(unmanaged, codex_home=self.default),
                {'model_catalog_json': None, 'model': None},
            )

            # Live ChatGPT switch heals a leaked cc-switch-model-catalog.json via codex_routing.select_chatgpt.
            (self.default / 'config.toml').write_text('model_provider = "openai"\nmodel_catalog_json = "' + cc_catalog + '"\n')
            client = Mock()
            client.identity.return_value = menu.account_info(self.accounts[0])
            client.call.side_effect = [
                {'config': {'model_provider': 'openai', 'model_catalog_json': cc_catalog},
                 'layers': [{'name': {'type': 'user'}, 'version': '1',
                             'config': {'model_provider': 'openai', 'model_catalog_json': cc_catalog}}]},
                {'status': 'ok'},
                {'config': {'model_provider': 'openai'},
                 'layers': [{'name': {'type': 'user'}, 'version': '2', 'config': {'model_provider': 'openai'}}]},
                {},  # account/login/start
            ]
            self.assertEqual(self.switch('a', client)['currentName'], 'a')
            batch_write = next(c.args[1] for c in client.call.call_args_list if c.args[0] == 'config/batchWrite')
            self.assertEqual(batch_write['edits'], [
                {'keyPath': 'model_catalog_json', 'value': None, 'mergeStrategy': 'replace'},
            ])

            # Cached API catalog fallback works when cc_switch_models.find returns None.
            with patch.object(menu.cc_switch_models, 'find', return_value=None):
                fallback = menu.api_model_settings({}, conn, self.default, official_with_cc)
                self.assertEqual(fallback['model_catalog_json'], applied['model_catalog_json'])
                other = menu.api_connections.add(self.root, 'https://other.example/v1', 'other-key')
                self.assertEqual(menu.api_model_settings({}, other, self.default, clean_api_routing),
                                 {'model': 'gpt-6.2-sol', 'model_catalog_json': None, 'model_reasoning_effort': 'xhigh'})

    def test_reapply_preserves_active_catalog_on_failure_and_restores_custom_official_catalog(self):
        connection = menu.api_connections.add(self.root, 'https://team.example.invalid/v1', 'fixture')
        official_catalog = self.root / 'team-catalog.json'
        official_catalog.write_text('{"models": []}')
        official = {'provider': 'openai', 'official': True, 'user': {'model_catalog_json': str(official_catalog)}}
        def profile(model):
            return {'model': model, 'catalog': {'models': [{'slug': model}]}}

        with patch.object(menu.wake, 'ROOT', self.root), patch.object(menu, 'valid_api_model_catalog', return_value=True), \
                patch.object(menu.cc_switch_models, 'find', side_effect=[profile('first'), profile('second'), profile('second')]):
            first = menu.api_model_settings({}, connection, self.default, official)
            old_path = Path(first['model_catalog_json'])
            active = {'provider': connection['name'], 'official': False, 'config': first, 'user': first}
            self.assertEqual(menu.official_model_settings(active, codex_home=self.default)['model_catalog_json'], str(official_catalog))
            with patch.object(menu.codex_routing, 'read', return_value=active), patch.object(menu.codex_routing, 'select_api') as select:
                select.side_effect = ValueError('version conflict')
                with self.assertRaises(menu.SwitchError):
                    self.switch(connection['name'], Mock(), reapply=True)
                self.assertTrue(old_path.is_file())
                self.assertTrue(old_path.with_suffix('.restore').is_file())
                new = select.call_args.kwargs['model_settings']
                select.side_effect = None
                select.return_value = {'config': new}
                self.switch(connection['name'], Mock(), reapply=True)
                self.assertFalse(old_path.exists())
                self.assertFalse(old_path.with_suffix('.restore').exists())
                self.assertTrue(Path(new['model_catalog_json']).exists())

    def test_server_rejecting_switch_preserves_default_and_reports_failure(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        client = Mock()
        client.call.side_effect = ValueError('rejected')
        with self.assertRaises(ValueError):
            self.switch('a', client)
        self.assertEqual((self.default / 'auth.json').read_bytes(), old)

    def test_server_returning_previous_identity_never_reports_switch_success(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        client = Mock()
        client.identity.return_value = menu.account_info(self.accounts[1])
        with self.assertRaisesRegex(ValueError, '尚未确认'):
            self.switch('a', client)
        self.assertEqual((self.default / 'auth.json').read_bytes(), old)

    def test_live_identity_takes_precedence_over_default_file(self):
        live = menu.account_info(self.accounts[0])
        with patch.object(menu.live_session, 'identity', return_value=live), patch.object(
                menu, 'account_info', side_effect=lambda account: live if account == self.accounts[0]
                else {'email': 'b@example.com', 'accountId': 'id-b', 'plan': ''}):
            result = menu.current_account(self.accounts)
        self.assertEqual(result['currentName'], 'a')

    def test_unreachable_live_server_never_marks_file_identity_in_use(self):
        with patch.object(menu.live_session, 'identity', side_effect=TimeoutError()):
            result = menu.current_account(self.accounts)
        self.assertIsNone(result['currentName'])
        self.assertIn('无法确认', result['currentMessage'])

    def test_expired_access_token_refreshes_saved_account_before_live_login(self):
        path = self.root / 'a/auth.json'
        data = json.loads(path.read_text())
        fresh = data['tokens']['access_token']
        data['tokens']['access_token'] = 'x.' + base64.urlsafe_b64encode(b'{"exp":1}').decode().rstrip('=') + '.x'
        path.write_text(json.dumps(data))
        client = Mock()
        client.identity.return_value = menu.account_info(self.accounts[0])
        def renew(*args, **kwargs):
            data['tokens']['access_token'] = fresh
            path.write_text(json.dumps(data))
        with patch.object(menu.quota, 'request', side_effect=renew) as refresh:
            self.switch('a', client)
        self.assertEqual(refresh.call_args.args[2], 'account/read')
        self.assertEqual(client.call.call_args.args[1]['accessToken'], fresh)

    def test_switch_disabled_account_updates_identity_and_returns_its_cached_quota(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        with patch.object(menu.quota, 'snapshot', return_value={'windows': [{'minutes': 300, 'remainingPercent': 15}]}):
            result = self.switch('a')
        self.assertEqual(result['currentName'], 'a')
        self.assertEqual(result['quota']['windows'][0]['remainingPercent'], 15)
        self.assertFalse(self.accounts[0]['enabled'])
        self.assertEqual((self.default / 'auth.json').read_bytes(), (self.root / 'a/auth.json').read_bytes())
        backup = self.root / '.local/backups/default-auth-before-switch.json'
        self.assertEqual(backup.read_bytes(), old)
        self.assertEqual(backup.stat().st_mode & 0o777, 0o600)
        self.assertEqual((self.default / 'auth.json').stat().st_mode & 0o777, 0o600)
        self.assertFalse((self.root / 'config/local.json').exists())

    def test_switch_rejects_renewed_credentials_for_another_email_in_workspace(self):
        path = self.root / 'a/auth.json'
        data = json.loads(path.read_text())
        data['tokens']['access_token'] = 'x.' + base64.urlsafe_b64encode(b'{"exp":1}').decode().rstrip('=') + '.x'
        path.write_text(json.dumps(data))
        def change_user(*args, **kwargs):
            self.authorize(self.root / 'a', 'other@example.invalid', 'id-a')
        client = Mock()
        with patch.object(menu.quota, 'request', side_effect=change_user), self.assertRaisesRegex(menu.SwitchError, '已改变'):
            self.switch('a', client)
        client.call.assert_not_called()
        self.assertFalse((self.default / 'auth.json').exists())

    def test_first_switch_without_existing_default_and_repeated_switch(self):
        self.assertEqual(self.switch('a')['currentName'], 'a')
        self.assertEqual(self.switch('a')['currentName'], 'a')
        self.assertFalse((self.root / '.local/backups/default-auth-before-switch.json').exists())

    def test_offline_switch_rejects_invalid_expired_and_rejected_logins_before_writing(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        path = self.root / 'a/auth.json'
        original = path.read_bytes()
        data = json.loads(original)
        with patch.object(menu.quota, 'request') as renew:
            for token in ('malformed', 'x.e30.x', 'x.eyJleHAiOjF9.x'):
                with self.subTest(token=token):
                    data['tokens']['access_token'] = token
                    path.write_text(json.dumps(data))
                    with self.assertRaisesRegex(menu.SwitchError, '重新授权'):
                        self.switch('a')
                    self.assertEqual((self.default / 'auth.json').read_bytes(), old)
            renew.assert_called_once()
            path.write_bytes(original)
            with patch.object(menu.quota, 'read_cache', return_value={'authRequired': True}), \
                    self.assertRaisesRegex(menu.SwitchError, '重新授权'):
                self.switch('a')
            self.assertEqual((self.default / 'auth.json').read_bytes(), old)
            self.assertFalse((self.root / '.local/backups/default-auth-before-switch.json').exists())

    def test_switch_waits_for_quota_and_rereads_rotated_token_before_taking_switch_lock(self):
        path = self.root / 'a/auth.json'
        fresh = path.read_bytes()
        data = json.loads(fresh)
        data['tokens']['access_token'] = 'x.eyJleHAiOjF9.x'
        path.write_text(json.dumps(data))
        client = Mock()
        client.identity.return_value = menu.account_info(self.accounts[0])
        with patch.object(menu.wake, 'ROOT', self.root), contextlib.ExitStack() as holder:
            holder.enter_context(menu.locked(menu.quota.cache_path(self.accounts[0]).with_suffix('.lock')))
            def release(_):
                # A renewal also needs this lock, so the queue must not hold it.
                with menu.locked(self.root / '.local/state/switch.lock'):
                    path.write_bytes(fresh)
                holder.close()
            with patch.object(menu.clock, 'sleep', side_effect=release) as wait, patch.object(menu.quota, 'request') as renew:
                self.assertEqual(self.switch('a', client)['currentName'], 'a')
            wait.assert_called_once()
            renew.assert_not_called()
            self.assertEqual((self.default / 'auth.json').read_bytes(), fresh)

    def test_timed_out_login_checks_server_identity_without_repeating_login(self):
        client = Mock()
        client.call.side_effect = TimeoutError()
        client.identity.return_value = menu.account_info(self.accounts[0])
        self.assertEqual(self.switch('a', client)['currentName'], 'a')
        client.call.assert_called_once()
        self.assertEqual((self.default / 'auth.json').read_bytes(), (self.root / 'a/auth.json').read_bytes())

    def test_unknown_or_invalid_login_leaves_default_unchanged(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        with self.assertRaises(ValueError):
            self.switch('missing')
        for value in ({}, [], {'tokens': {'id_token': 'secret-invalid'}},
                      {'auth_mode': 'apikey', 'tokens': {}}):
            (self.root / 'a/auth.json').write_text(json.dumps(value))
            with self.assertRaisesRegex(ValueError, '登录信息不完整'):
                self.switch('a')
            self.assertEqual((self.default / 'auth.json').read_bytes(), old)

    def test_failed_atomic_replace_keeps_previous_login(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        replace = menu.wake.os.replace
        def fail_default(source, destination):
            if destination == self.default / 'auth.json':
                raise OSError('write failed')
            return replace(source, destination)
        with patch.object(menu.wake.os, 'replace', side_effect=fail_default):
            with self.assertRaises(OSError):
                self.switch('a')
        self.assertEqual((self.default / 'auth.json').read_bytes(), old)
        self.assertEqual((self.root / '.local/backups/default-auth-before-switch.json').read_bytes(), old)

    def test_backup_failure_does_not_replace_default(self):
        self.authorize(self.default, 'b@example.com', 'id-b')
        old = (self.default / 'auth.json').read_bytes()
        with patch.object(menu.wake.os, 'replace', side_effect=OSError('backup failed')):
            with self.assertRaises(OSError):
                self.switch('a')
        self.assertEqual((self.default / 'auth.json').read_bytes(), old)

    def test_duplicate_identity_is_rejected_before_write(self):
        self.authorize(self.root / 'b', 'a@example.com', 'id-a')
        with self.assertRaisesRegex(ValueError, '相同登录'):
            self.switch('a')
        self.assertFalse((self.default / 'auth.json').exists())


class TodayStatusTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.patch = patch.object(menu.wake, 'ROOT', self.root)
        self.patch.start()
        self.addCleanup(self.patch.stop)
        self.cfg = {'target_timezone': 'Asia/Shanghai', 'target_time': '06:30',
                    'accounts': [{'name': 'a'}, {'name': 'b', 'enabled': True}]}
        self.now = dt.datetime.fromisoformat('2026-11-16T06:31:00+08:00')
        self.slot = '2026-11-16T06:30+08:00'
        path = self.root / '.local/state/runs.sqlite3'
        path.parent.mkdir(parents=True)
        self.db = sqlite3.connect(path)
        self.addCleanup(self.db.close)
        self.db.execute('CREATE TABLE runs(account TEXT, occurrence TEXT, status TEXT)')

    def record(self, name, status, occurrence=None):
        self.db.execute('INSERT INTO runs VALUES(?,?,?)', (name, occurrence or self.slot, status))
        self.db.commit()

    def status(self, now=None):
        return menu.today_status(self.cfg, now or self.now)['periods'][0]

    def test_before_target_and_due_without_records(self):
        self.assertEqual(self.status(self.now - dt.timedelta(minutes=2))['text'], '未到点')
        self.assertEqual(self.status()['text'], '待执行')
        self.assertEqual(self.status(menu.scheduling.target_today(self.cfg, self.now))['text'], '待执行')

    def test_only_shanghai_today_scheduled_records_count(self):
        self.record('a', 'succeeded', 'manual-test')
        self.record('b', 'succeeded', '2026-11-15T06:30+08:00')
        self.assertEqual(self.status()['text'], '待执行')
        self.record('a', 'succeeded')
        self.assertEqual(self.status()['state'], 'partial')
        self.record('b', 'succeeded')
        result = self.status()
        self.assertEqual(result['text'], '已执行')
        self.assertIn('2026-11-16', result['details'])

    def test_failed_unknown_and_running_do_not_report_success(self):
        self.record('a', 'succeeded')
        for status, expected in [('auth_failed', 'failed'), ('quota_failed', 'failed'),
                                 ('network_failed', 'failed'), ('unknown', 'unknown'), ('running', 'running')]:
            self.db.execute("DELETE FROM runs WHERE account='b'")
            self.record('b', status)
            self.assertEqual(self.status()['state'], expected)

    def test_legacy_slot_supported_but_current_slot_takes_precedence(self):
        legacy = '2026-11-15T16:30'
        self.record('a', 'succeeded', legacy)
        self.record('b', 'succeeded', legacy)
        self.assertEqual(self.status()['state'], 'succeeded')
        self.record('a', 'unknown')
        self.assertEqual(self.status()['state'], 'unknown')

    def test_disabled_accounts_are_excluded(self):
        self.cfg['accounts'][1]['enabled'] = False
        self.record('a', 'succeeded')
        self.assertEqual(self.status()['state'], 'succeeded')
        self.cfg['accounts'][0]['enabled'] = False
        self.assertEqual(self.status()['state'], 'disabled')

    def test_unreadable_schema_reports_unavailable(self):
        self.db.execute('DROP TABLE runs')
        self.db.commit()
        self.assertEqual(self.status()['text'], '状态不可用')


class AccountRemovalAndMultiAccountTests(unittest.TestCase):
    def test_unverified_live_account_or_damaged_default_blocks_removal(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home = root / '.local/accounts/a'
            home.mkdir(parents=True)
            CurrentAccountTests.authorize(self, home, 'a@example.invalid', 'a')
            accounts = [{'name': 'a', 'codex_home': str(home)}, {'name': 'b', 'codex_home': str(root / 'b')}]
            (root / 'config').mkdir()
            config = root / 'config/local.json'
            config.write_text(json.dumps({'accounts': accounts}))
            (root / '.codex').mkdir()
            (root / '.codex/auth.json').write_text('invalid')
            with patch.object(menu.wake, 'ROOT', root), patch.object(Path, 'home', return_value=root), \
                    patch.object(menu.wake, 'config', return_value={'accounts': accounts}), \
                    patch.object(menu.live_session, 'identity', side_effect=[TimeoutError(), None]):
                for _ in range(2):
                    with self.assertRaisesRegex(ValueError, '无法确认 Codex 当前账户'):
                        menu.remove_account('a')
                    self.assertTrue((home / 'auth.json').exists())
                    self.assertEqual(json.loads(config.read_text())['accounts'], accounts)

    def test_three_plus_chatgpt_accounts_and_removal(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'config').mkdir()
            defaults = Path(__file__).resolve().parents[1] / 'config/defaults.json'
            (root / 'config/defaults.json').write_bytes(defaults.read_bytes())
            local = root / 'config/local.json'
            local.write_text(json.dumps({'accounts': []}))

            emails = iter(['first@example.com', 'second@example.com', 'third@example.com'])

            def authorize(*args, **kwargs):
                from subprocess import CompletedProcess
                if 'env' not in kwargs:
                    return CompletedProcess(args, 1, b'', b'')
                home = Path(kwargs['env']['CODEX_HOME'])
                email = next(emails)
                payload = base64.urlsafe_b64encode(json.dumps({'email': email}).encode()).decode().rstrip('=')
                (home / 'auth.json').write_text(json.dumps({'tokens': {'id_token': 'x.' + payload + '.x',
                                                                       'access_token': 'access', 'refresh_token': 'refresh'}}))
                return CompletedProcess(args, 0, b'', b'')

            with patch.object(menu.wake, 'ROOT', root), patch.object(menu.wake, 'binary', return_value='/codex'), \
                    patch.object(menu.subprocess, 'run', side_effect=authorize), \
                    patch.object(menu.power_schedule, 'sync', return_value={'synced': True}), \
                    patch.object(menu.login_startup, 'configured', return_value=False):
                for _ in range(3):
                    menu.add_account()
                accounts = menu.authorized_accounts()
                self.assertEqual(len(accounts), 3)
                menu.enable_accounts()

                target_name = accounts[1]['name']
                menu.set_account_display_name(target_name, '二号账号')
                qcache = menu.quota.cache_path(accounts[1])
                qcache.parent.mkdir(parents=True, exist_ok=True)
                qcache.write_text('{}')

                # Active account with alternatives cannot be removed directly.
                with patch.object(menu, 'current_account', return_value={'currentName': accounts[0]['name'], 'currentIsAPI': False}):
                    with self.assertRaisesRegex(ValueError, '先切换'):
                        menu.remove_account(accounts[0]['name'])

                # Inactive account removal cleans isolated home, quota cache, display name, and config/local.json.
                with patch.object(menu, 'current_account', return_value={'currentName': accounts[0]['name'], 'currentIsAPI': False}):
                    snap = menu.remove_account(target_name)
                self.assertEqual(len(snap['cards']), 2)
                self.assertFalse((root / '.local/accounts' / target_name).exists())
                self.assertFalse(qcache.exists())
                self.assertNotIn(target_name, menu.read_display_names())

                # Removing remaining accounts down to zero leaves clean empty state.
                remaining = menu.authorized_accounts()
                with patch.object(menu, 'current_account', return_value={'currentName': None, 'currentIsAPI': False}):
                    menu.remove_account(remaining[0]['name'])
                    snap_empty = menu.remove_account(remaining[1]['name'])
                self.assertEqual(snap_empty['cards'], [])
                self.assertEqual(menu.wake.config()['accounts'], [])

    def test_remove_api_connection_cleans_artifacts_and_guards_active(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'config').mkdir()
            defaults = Path(__file__).resolve().parents[1] / 'config/defaults.json'
            (root / 'config/defaults.json').write_bytes(defaults.read_bytes())
            (root / 'config/local.json').write_text(json.dumps({'accounts': []}))
            with patch.object(menu.wake, 'ROOT', root), \
                    patch.object(menu.subprocess, 'run', return_value=Mock(returncode=1)), \
                    patch.object(menu.power_schedule, 'sync', return_value={'synced': True}), \
                    patch.object(menu.login_startup, 'configured', return_value=False):
                c1 = menu.api_connections.add(root, 'https://api1.example/v1', 'sk-one', 'API 1')
                c2 = menu.api_connections.add(root, 'https://api2.example/v1', 'sk-two', 'API 2')
                models_dir = root / '.local/state/api-models'
                models_dir.mkdir(parents=True, exist_ok=True)
                artifact = models_dir / f'{c1["name"]}-{"0" * 64}.json'
                artifact.write_text('{}')

                with patch.object(menu, 'current_account', return_value={'currentName': c1['name'], 'currentIsAPI': True}):
                    with self.assertRaisesRegex(ValueError, '先切换'):
                        menu.remove_api_connection(c1['name'])

                with patch.object(menu, 'current_account', return_value={'currentName': c2['name'], 'currentIsAPI': True}):
                    snap = menu.remove_api_connection(c1['name'])
                self.assertEqual([c['name'] for c in snap['apiConnections']], [c2['name']])
                self.assertFalse(artifact.exists())
                self.assertIsNone(menu.api_connections.find(root, c1['name']))

    def test_api_probe_config_dispatch_saves_and_clears(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'config').mkdir()
            defaults = Path(__file__).resolve().parents[1] / 'config/defaults.json'
            (root / 'config/defaults.json').write_bytes(defaults.read_bytes())
            (root / 'config/local.json').write_text(json.dumps({'accounts': []}))
            with patch.object(menu.wake, 'ROOT', root):
                conn = menu.api_connections.add(root, 'https://api1.example/v1', 'sk-one', 'API 1')
                parser = menu.build_parser()
                args = parser.parse_args([
                    'api-probe-config', '--account', conn['name'],
                    '--probe-model=gpt-6.1-terra', '--probe-effort=low',
                ])
                saved = json.loads(menu.dispatch_action(args))
                self.assertEqual(saved['probeModel'], 'gpt-6.1-terra')
                self.assertEqual(saved['probeReasoningEffort'], 'low')

                clear_args = parser.parse_args([
                    'api-probe-config', '--account', conn['name'],
                    '--probe-model=', '--probe-effort=',
                ])
                cleared = json.loads(menu.dispatch_action(clear_args))
                self.assertNotIn('probeModel', cleared)
                self.assertNotIn('probeReasoningEffort', cleared)

    def test_wake_model_dispatch_and_status_fields(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'config').mkdir()
            defaults = Path(__file__).resolve().parents[1] / 'config/defaults.json'
            (root / 'config/defaults.json').write_bytes(defaults.read_bytes())
            home = root / '.local/accounts/acct-a'
            home.mkdir(parents=True)
            (home / 'models_cache.json').write_text(json.dumps({
                'models': [
                    {
                        'slug': 'gpt-6.2-sol',
                        'display_name': 'gpt-6.2-sol',
                        'description': 'Primary model',
                        'visibility': 'list',
                        'priority': 1,
                        'supported_reasoning_levels': [{'effort': 'low'}, {'effort': 'medium'}, {'effort': 'high'}],
                    },
                    {
                        'slug': 'gpt-6-luna',
                        'display_name': 'gpt-6-luna',
                        'description': 'Fast and affordable model for easier tasks.',
                        'visibility': 'list',
                        'priority': 8,
                        'supported_reasoning_levels': [{'effort': 'low'}, {'effort': 'medium'}],
                    },
                ]
            }))
            (root / 'config/local.json').write_text(json.dumps({
                'target_timezone': 'Asia/Shanghai',
                'target_time': '06:00',
                'target_times': ['06:00', '11:30'],
                'accounts': [{'name': 'acct-a', 'codex_home': str(home), 'enabled': True}],
            }))
            agy_sample = (
                'Fetching available models...\n'
                'gemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)\n'
                'claude-sonnet-5-5-low\tClaude Sonnet 5.5 (Low)\n'
            )
            with patch.object(menu.wake, 'ROOT', root), \
                    patch.object(menu.subprocess, 'run', return_value=Mock(returncode=1)), \
                    patch.object(menu.power_schedule, 'sync', return_value={'synced': True}), \
                    patch.object(menu.login_startup, 'configured', return_value=False), \
                    patch.object(menu.quota, 'snapshot', return_value={}), \
                    patch.object(menu, 'identity', return_value='user@example.com'), \
                    patch.object(menu, 'account_info', return_value={'plan': 'plus'}), \
                    patch.object(menu, 'current_account', return_value={}), \
                    patch.object(menu, 'authorized_accounts', return_value=[]):
                snap = menu.status()
                self.assertEqual(snap['effectiveCodexWakeModel'], 'gpt-6-luna')
                self.assertEqual(snap['effectiveCodexWakeReasoningEffort'], 'low')
                self.assertIsNone(snap['codexWakeModel'])
                self.assertEqual([m['slug'] for m in snap['codexWakeModels']], ['gpt-6.2-sol', 'gpt-6-luna'])

                parser = menu.build_parser()
                updated = json.loads(menu.dispatch_action(parser.parse_args([
                    'codex-wake-model', '--model=gpt-6.2-sol', '--effort=high',
                ])))
                self.assertEqual(updated['codexWakeModel'], 'gpt-6.2-sol')
                self.assertEqual(updated['effectiveCodexWakeReasoningEffort'], 'high')

                preview = menu.wake_action_preview()
                self.assertIn('gpt-6.2-sol', preview['details'])
                self.assertIn('high', preview['details'])

                cleared = json.loads(menu.dispatch_action(parser.parse_args([
                    'codex-wake-model', '--model=', '--effort=',
                ])))
                self.assertIsNone(cleared['codexWakeModel'])
                self.assertEqual(cleared['effectiveCodexWakeModel'], 'gpt-6-luna')
                self.assertEqual(cleared['effectiveCodexWakeReasoningEffort'], 'low')

                with patch.object(menu.agy_wake, '_resolve_agy_binary', return_value='/usr/local/bin/agy'), \
                        patch.object(menu.agy_wake.subprocess, 'run', return_value=Mock(returncode=0, stdout=agy_sample, stderr='')):
                    models_snap = json.loads(menu.dispatch_action(parser.parse_args(['agy-wake-models'])))
                    self.assertEqual(models_snap['recommendedModels']['gemini'], 'gemini-4-hydrogen-low')
                    self.assertEqual(models_snap['recommendedModels']['claude_gpt'], 'claude-sonnet-5-5-low')

                agy_wake_snap = json.loads(menu.dispatch_action(parser.parse_args([
                    'agy-wake-model', '--pool=gemini', '--model=gemini-4-hydrogen-low',
                ])))
                self.assertEqual(agy_wake_snap['configuredModels'], {'gemini': 'gemini-4-hydrogen-low'})

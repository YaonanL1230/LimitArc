import contextlib
import json
from pathlib import Path
import socket
import struct
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import live_session
import session_bridge
import test_menu_backend
from app_version import VERSION


class TransportTests(unittest.TestCase):
    def setUp(self):
        self.client_socket, self.server_socket = socket.socketpair()
        self.addCleanup(self.client_socket.close)
        self.addCleanup(self.server_socket.close)
        self.client = live_session.Client.__new__(live_session.Client)
        self.client.socket = self.client_socket
        self.client.timeout = 0.1
        self.client.counter = 0
        self.client.on_request = None

    def frame(self, payload, opcode=1, final=True):
        data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        flag = opcode | (128 if final else 0)
        if len(data) < 126:
            header = bytes([flag, len(data)])
        else:
            header = bytes([flag, 126]) + struct.pack('!H', len(data))
        self.server_socket.sendall(header + data)

    def test_initialize_reports_app_version(self):
        # The nonce and acceptance value are the handshake example in RFC 6455.
        response = (b'HTTP/1.1 101 Switching Protocols\r\n'
                    b'Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n')
        with patch.object(socket, 'socket') as transport, \
                patch.object(live_session.os, 'urandom', side_effect=[b'the sample nonce', b'mask']), \
                patch.object(live_session.Client, 'call') as call:
            transport.return_value.recv.side_effect = (bytes([b]) for b in response)
            with live_session.Client():
                pass
        method, params = call.call_args.args
        self.assertEqual(method, 'initialize')
        self.assertEqual(params['clientInfo']['version'], VERSION)

    def test_reads_loaded_thread_metadata_until_an_active_task_is_found(self):
        self.client.call = Mock(side_effect=[
            {'data': ['idle'], 'nextCursor': 'next'},
            {'thread': {'status': {'type': 'idle'}}},
            {'data': ['closed', 'active'], 'nextCursor': None},
            ValueError('thread closed'),
            {'thread': {'status': {'type': 'active'}}},
        ])
        self.assertTrue(self.client.has_active_thread())
        self.assertEqual(self.client.call.call_args_list[2].args,
                         ('thread/loaded/list', {'cursor': 'next', 'limit': 20}))
        self.assertEqual(self.client.call.call_args.args,
                         ('thread/read', {'threadId': 'active', 'includeTurns': False}))

    def test_identity_distinguishes_sign_out_from_incomplete_account_data(self):
        for response in (None, {}, {'account': {}}, {'account': {'email': ['a']}},
                         {'account': {'email': 'a@example.invalid'}, 'workspaceRouting': {'chatgptAccountId': 3}}):
            with self.subTest(response=response), self.assertRaises(ValueError):
                self.client.call = Mock(return_value=response)
                self.client.identity()
        self.client.call = Mock(return_value={'account': None, 'workspaceRouting': {'chatgptAccountId': 'old'}})
        signed_out = self.client.identity()
        self.assertIsNone(signed_out['accountId'])
        self.assertIsNone(signed_out['email'])

    def test_pooled_connection_notices_live_switch_even_when_default_is_unchanged(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            sock = live_session.socket_path(home)
            sock.parent.mkdir()
            sock.touch()
            live_session.enable_client_reuse()
            self.addCleanup(live_session.close_cached_clients)
            live_session._CLIENT_POOL[str(home)] = (self.client, live_session.file_stamp(sock))
            self.client.call = Mock(side_effect=[
                {'account': {'type': 'chatgpt', 'email': name + '@example.invalid'}}
                for name in ('first', 'second')
            ])
            self.assertEqual(live_session.identity(home)['email'], 'first@example.invalid')
            self.assertEqual(live_session.identity(home)['email'], 'second@example.invalid')

    def test_fragmented_response_with_interleaved_ping(self):
        self.frame(b'{"result":', final=False)
        self.frame(b'ping', opcode=9)
        self.frame(b'{"email":"a@example.com"}}', opcode=0)
        self.assertEqual(self.client.receive()['result']['email'], 'a@example.com')
        pong = self.server_socket.recv(100)
        self.assertEqual(pong[0], 138)
        self.assertTrue(pong[1] & 128)
        self.assertEqual(bytes(value ^ pong[2 + i % 4] for i, value in enumerate(pong[6:])), b'ping')

    def test_request_masks_payload_and_skips_notifications(self):
        self.frame({'method': 'account/updated', 'params': {}})
        self.frame({'id': 1, 'result': {'account': 'selected'}})
        self.assertEqual(self.client.call('account/read', {})['account'], 'selected')
        request = self.server_socket.recv(4096)
        self.assertTrue(request[1] & 128)
        payload = bytes(value ^ request[2 + i % 4] for i, value in enumerate(request[6:]))
        self.assertEqual(json.loads(payload)['method'], 'account/read')

    def test_raw_authentication_error_is_sanitized(self):
        self.frame({'id': 1, 'error': {'message': 'secret-token'}})
        with self.assertRaises(ValueError) as error:
            self.client.call('account/login/start', {})
        self.assertNotIn('secret-token', str(error.exception))

    def test_timeout_close_and_oversized_frames(self):
        with self.assertRaises(TimeoutError):
            self.client.receive()
        self.server_socket.sendall(bytes([129, 127]) + struct.pack('!Q', 5 * 1024 * 1024))
        with self.assertRaises(ValueError):
            self.client.receive()
        self.frame(b'', opcode=8)
        with self.assertRaises(ConnectionError):
            self.client.receive()


class RenewalTests(unittest.TestCase):
    setUp = test_menu_backend.CurrentAccountTests.setUp
    authorize = test_menu_backend.CurrentAccountTests.authorize

    def set_up_bridge(self):
        bridge = session_bridge.Bridge()
        bridge.client = Mock()
        bridge.selected = 'a'
        bridge.selected_identity = session_bridge.menu.account_info(self.accounts[0])
        return bridge

    @contextlib.contextmanager
    def login_fixture(self):
        marker = self.root / '.local/state/live-login.json'
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.write_text('{"name":"a"}')
        with patch.object(session_bridge.wake, 'ROOT', self.root), patch.object(
                session_bridge.wake, 'config', return_value={'accounts': self.accounts}), patch.object(
                session_bridge.menu, 'authorized_accounts', return_value=[]), patch.object(
                session_bridge.live_session, 'socket_path', return_value=marker), patch.object(
                session_bridge.Path, 'home', return_value=self.root):
            yield marker

    def refresh(self, bridge, previous='id-a', renewal_error=None):
        with patch.object(session_bridge.wake, 'ROOT', self.root), patch.object(
                session_bridge.wake, 'config', return_value={'accounts': self.accounts}), patch.object(
                session_bridge.menu, 'authorized_accounts', return_value=[]), patch.object(
                session_bridge.quota, 'request', side_effect=renewal_error) as renew, patch.object(
                session_bridge.Path, 'home', return_value=self.root):
            bridge.refresh_tokens({'id': 'refresh-1', 'method': 'account/chatgptAuthTokens/refresh',
                                   'params': {'previousAccountId': previous}})
        return bridge.client.send.call_args.args[0], renew.call_count

    def test_refresh_uses_selected_isolated_login_and_returns_new_tokens(self):
        bridge = self.set_up_bridge()
        response, count = self.refresh(bridge)
        self.assertEqual(count, 1)
        self.assertEqual(response['id'], 'refresh-1')
        self.assertEqual(response['result']['chatgptAccountId'], 'id-a')
        self.assertIn('accessToken', response['result'])
        self.assertNotIn('refresh_token', response['result'])

    def test_refresh_rejects_previous_account_mismatch(self):
        response, count = self.refresh(self.set_up_bridge(), previous='id-b')
        self.assertEqual(count, 0)
        self.assertIn('error', response)
        self.assertNotIn('result', response)

    def test_refresh_checks_email_and_workspace_before_saving_default(self):
        bridge = self.set_up_bridge()
        default = self.root / '.codex'
        self.authorize(default, 'other@example.invalid', 'id-a')
        prior = (default / 'auth.json').read_bytes()
        response, _ = self.refresh(bridge)
        self.assertIn('result', response)
        self.assertEqual((default / 'auth.json').read_bytes(), prior)
        self.authorize(default, 'A@EXAMPLE.COM', 'id-a')
        response, _ = self.refresh(bridge)
        self.assertIn('result', response)
        self.assertEqual((default / 'auth.json').read_bytes(), (self.root / 'a/auth.json').read_bytes())

    def test_refreshed_credentials_for_other_user_in_same_workspace_are_rejected(self):
        bridge = self.set_up_bridge()
        def change_user(*args, **kwargs):
            self.authorize(self.root / 'a', 'other@example.invalid', 'id-a')
        response, _ = self.refresh(bridge, renewal_error=change_user)
        self.assertIn('error', response)
        response, count = self.refresh(bridge)
        self.assertIn('error', response)
        self.assertEqual(count, 0)

    def test_refresh_failure_returns_sanitized_error(self):
        response, count = self.refresh(self.set_up_bridge(), renewal_error=ValueError('secret-token'))
        self.assertEqual(count, 1)
        self.assertIn('error', response)
        self.assertNotIn('secret-token', json.dumps(response))

    def test_concurrent_same_identity_default_rotation_is_preserved(self):
        default = self.root / '.codex'
        self.authorize(default, 'a@example.com', 'id-a')
        path = default / 'auth.json'
        newer = json.loads(path.read_text())
        newer['tokens']['refresh_token'] = 'rotated-externally'
        response, _ = self.refresh(self.set_up_bridge(), renewal_error=lambda *a, **kw: path.write_text(json.dumps(newer)))
        self.assertIn('result', response)
        self.assertEqual(json.loads(path.read_text()), newer)

    def test_renewal_preserves_a_separate_default_session_for_the_same_user(self):
        default = self.root / '.codex'
        self.authorize(default, 'a@example.com', 'id-a')
        path = default / 'auth.json'
        external = json.loads(path.read_text())
        external['tokens']['refresh_token'] = 'separate-session'
        path.write_text(json.dumps(external))
        response, _ = self.refresh(self.set_up_bridge())
        self.assertIn('result', response)
        self.assertEqual(json.loads(path.read_text()), external)

    def test_matching_default_follows_a_rotation_of_the_isolated_login(self):
        default = self.root / '.codex'
        self.authorize(default, 'a@example.com', 'id-a')
        selected = self.root / 'a/auth.json'
        rotated = json.loads(selected.read_text())
        rotated['tokens']['refresh_token'] = 'rotated-by-cli'
        response, _ = self.refresh(self.set_up_bridge(), renewal_error=lambda *a, **kw: selected.write_text(json.dumps(rotated)))
        self.assertIn('result', response)
        self.assertEqual(json.loads((default / 'auth.json').read_text()), rotated)

    def test_renewal_waits_for_quota_lock_and_reports_temporary_contention(self):
        bridge = self.set_up_bridge()
        with self.login_fixture(), contextlib.ExitStack() as holder:
            path = session_bridge.quota.cache_path(self.accounts[0]).with_suffix('.lock')
            holder.enter_context(session_bridge.menu.locked(path))
            with patch.object(session_bridge.time, 'sleep', side_effect=lambda _: holder.close()) as wait:
                response, calls = self.refresh(bridge)
            wait.assert_called_once()
            self.assertIn('result', response)
            self.assertEqual(calls, 1)
            with patch.object(session_bridge.menu, '_locked_wait', side_effect=BlockingIOError()):
                response, calls = self.refresh(bridge)
            self.assertEqual(calls, 0)
            self.assertIn('retry', response['error']['message'])
            self.assertNotIn('reauthorization', response['error']['message'])

    def test_partial_switch_rebinds_renewal_without_overwriting_the_default(self):
        default = self.root / '.codex'
        self.authorize(default, 'a@example.com', 'id-a')
        prior = (default / 'auth.json').read_bytes()
        original_write = session_bridge.wake.atomic_write
        def fail_default(path, data):
            if path == default / 'auth.json':
                raise OSError('fixture write error')
            original_write(path, data)
        bridge = self.set_up_bridge()
        bridge.client.identity.return_value = session_bridge.menu.account_info(self.accounts[1])
        with self.login_fixture() as marker, patch.object(session_bridge.wake, 'atomic_write', side_effect=fail_default):
            with self.assertRaisesRegex(session_bridge.menu.SwitchError, '已切换.*默认登录未保存'):
                bridge.switch('b')
            self.assertEqual(bridge.selected, 'b')
            self.assertEqual(json.loads(marker.read_text())['name'], 'b')
            response, calls = self.refresh(bridge, previous='id-b')
        self.assertEqual(calls, 1)
        self.assertEqual(response['result']['chatgptAccountId'], 'id-b')
        self.assertEqual((default / 'auth.json').read_bytes(), prior)

    def test_switch_does_not_replace_external_login_updated_during_the_rpc(self):
        default = self.root / '.codex'
        self.authorize(default, 'a@example.com', 'id-a')
        path = default / 'auth.json'
        newer = json.loads(path.read_text())
        newer['tokens']['refresh_token'] = 'rotated-by-another-client'
        bridge = self.set_up_bridge()
        bridge.client.call.side_effect = lambda *args: path.write_text(json.dumps(newer))
        bridge.client.identity.return_value = session_bridge.menu.account_info(self.accounts[1])
        with self.login_fixture(), self.assertRaisesRegex(session_bridge.menu.LiveLoginNotSaved, '其他程序'):
            bridge.switch('b')
        self.assertEqual(bridge.selected, 'b')
        self.assertEqual(json.loads(path.read_text()), newer)

    def test_renewal_inside_login_rpc_is_deferred_without_using_previous_account(self):
        bridge = self.set_up_bridge()
        bridge.changing_login = True
        response, calls = self.refresh(bridge)
        self.assertEqual(calls, 0)
        self.assertIn('retry', response['error']['message'])
        self.assertNotIn('result', response)

    def test_unconfirmed_switch_never_keeps_serving_previous_identity(self):
        bridge = self.set_up_bridge()
        bridge.client.identity.side_effect = TimeoutError()
        with self.login_fixture(), self.assertRaises(session_bridge.menu.UnconfirmedLogin):
            bridge.switch('b')
        self.assertIsNone(bridge.selected)
        self.assertIsNone(bridge.client)
        self.assertFalse((self.root / '.codex/auth.json').exists())

    def test_attach_restores_renewal_without_replacing_a_different_default(self):
        default = self.root / '.codex'
        self.authorize(default, 'b@example.com', 'id-b')
        prior = (default / 'auth.json').read_bytes()
        bridge = session_bridge.Bridge()
        bridge.client = Mock()
        bridge.client.identity.return_value = session_bridge.menu.account_info(self.accounts[0])
        bridge.client.call.return_value = {'authMethod': 'chatgptAuthTokens'}
        with self.login_fixture() as marker:
            bridge.attach()
            self.assertEqual(bridge.selected, 'a')
            self.assertEqual(bridge.client.call.call_args.args[0], 'account/login/start')
            self.assertTrue(marker.exists())
            self.assertEqual((default / 'auth.json').read_bytes(), prior)
            self.assertFalse((self.root / '.local/backups').exists())

    def test_switch_waits_for_confirmation_only_when_a_shared_task_is_active(self):
        bridge = self.set_up_bridge()
        with patch.object(session_bridge.live_session, 'socket_path', return_value=self.root), patch.object(
                session_bridge.live_session, 'Client') as reader, patch.object(
                bridge, 'switch', return_value={'currentName': 'b'}) as switch:
            status_client = reader.return_value.__enter__.return_value
            status_client.has_active_thread.return_value = True
            self.assertEqual(bridge.select('b'), {'requiresConfirmation': True})
            switch.assert_not_called()
            self.assertEqual(bridge.select('b', confirmed=True), {'currentName': 'b'})
            status_client.has_active_thread.assert_called_once()
            switch.assert_called_once_with('b', reapply=False)
            status_client.has_active_thread.return_value = False
            self.assertEqual(bridge.select('b'), {'currentName': 'b'})
            self.assertEqual(switch.call_count, 2)

    def test_attach_does_not_overwrite_another_live_account(self):
        marker = self.root / '.local/state/live-login.json'
        marker.parent.mkdir(parents=True)
        marker.write_text(json.dumps({'name': 'a'}))
        bridge = self.set_up_bridge()
        bridge.client.identity.return_value = session_bridge.menu.account_info(self.accounts[1])
        bridge.client.call.return_value = {'authMethod': 'chatgptAuthTokens'}
        with patch.object(session_bridge.wake, 'ROOT', self.root), patch.object(
                session_bridge.wake, 'config', return_value={'accounts': self.accounts}), patch.object(
                session_bridge.menu, 'authorized_accounts', return_value=[]), patch.object(
                session_bridge.live_session, 'socket_path', return_value=marker), patch.object(
                session_bridge.Path, 'home', return_value=self.root), patch.object(bridge, 'switch') as switch:
            bridge.attach()
        switch.assert_not_called()
        self.assertIsNone(bridge.client)

    def test_missing_socket_backs_off_and_still_listens_for_parent_exit(self):
        marker = self.root / '.local/state/live-login.json'
        marker.parent.mkdir(parents=True)
        marker.write_text('{"name":"a"}')
        now = 0
        waits = []
        def wait(readers, writers, errors, timeout):
            nonlocal now
            now += timeout
            waits.append(timeout)
            return (readers if len(waits) == 3 else [], [], [])
        with patch.object(session_bridge.wake, 'ROOT', self.root), \
                patch.object(session_bridge.live_session, 'socket_path', return_value=self.root / 'missing.sock'), \
                patch.object(session_bridge.time, 'monotonic', side_effect=lambda: now), \
                patch.object(session_bridge.select, 'select', side_effect=wait), \
                patch.object(session_bridge.os, 'read', return_value=b''), patch.object(session_bridge.sys, 'stdin'):
            session_bridge.serve()
        self.assertEqual(waits, [5, 10, 20])

    def test_attach_leaves_external_api_route_active(self):
        marker = self.root / '.local/state/live-login.json'
        marker.parent.mkdir(parents=True)
        marker.write_text(json.dumps({'name': 'a'}))
        home = self.root / '.codex'
        home.mkdir()
        (home / 'config.toml').write_text('model_provider = "custom"\n')
        bridge = self.set_up_bridge()
        client = bridge.client
        with patch.object(session_bridge.wake, 'ROOT', self.root), patch.object(
                session_bridge.live_session, 'socket_path', return_value=marker), patch.object(
                session_bridge.Path, 'home', return_value=self.root), patch.object(
                session_bridge.codex_routing, 'read', return_value={'official': False}), patch.object(bridge, 'switch') as switch:
            bridge.attach()
        switch.assert_not_called()
        client.identity.assert_not_called()
        self.assertIsNone(bridge.client)
        self.assertFalse(marker.exists())

    def test_switching_to_api_clears_live_login_marker_and_closes_bridge_client(self):
        marker = self.root / '.local/state/live-login.json'
        marker.parent.mkdir(parents=True)
        marker.write_text(json.dumps({'name': 'a'}))
        bridge = self.set_up_bridge()
        with patch.object(session_bridge.wake, 'ROOT', self.root), patch.object(
                session_bridge.live_session, 'socket_path', return_value=marker), patch.object(
                session_bridge.menu, 'switch_account', return_value={'currentName': 'api-1', 'currentIsAPI': True}):
            result = bridge.switch('api-1')
        self.assertTrue(result['currentIsAPI'])
        self.assertIsNone(bridge.selected)
        self.assertIsNone(bridge.client)
        self.assertFalse(marker.exists())

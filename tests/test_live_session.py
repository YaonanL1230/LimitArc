import json
from pathlib import Path
import socket
import struct
import sys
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

"""Menu-owned connection for live account selection and Codex token renewal."""
import json
import os
from pathlib import Path
import select
import sys
import time

import codex_routing
import live_session
import menu_backend as menu
import quota
import wake
from runtime import file_stamp


def _sync_renewed_default(path, revision, previous_token, credentials, refreshed):
    """Update only the session we renewed, preserving independent logins for the same user."""
    if revision is None or file_stamp(path) != revision:
        return
    try:
        data, current = menu.parse_login_credentials(path.read_bytes())
    except (OSError, ValueError):
        return
    if (menu.same_workspace_login(refreshed, current)
            and data['tokens']['refresh_token'] == previous_token and file_stamp(path) == revision):
        wake.atomic_write(path, credentials)


class Bridge:
    def __init__(self):
        self.client = None
        self.selected = None
        self.selected_identity = None
        self.changing_login = False

    def close(self):
        if self.client:
            self.client.close()
        self.client = None
        self.selected = None
        self.selected_identity = None

    def connect(self):
        if self.client is None:
            self.client = live_session.Client(timeout=8)
            self.client.on_request = self.refresh_tokens

    def switch(self, name, reapply=False):
        if live_session.socket_path().exists():
            self.connect()
        marker = wake.ROOT / '.local/state/live-login.json'
        self.changing_login = True
        try:
            result = menu.switch_account(name, client=self.client, reapply=reapply)
        except menu.LiveLoginNotSaved as error:
            self.bind(error.name, error.identity, marker)
            raise
        except menu.UnconfirmedLogin:
            # On reconnect attach() must verify the marker before serving any tokens.
            self.close()
            raise
        finally:
            self.changing_login = False
        if result.get('currentIsAPI'):
            marker.unlink(missing_ok=True)
            self.close()
        elif self.client:
            self.bind(result['currentName'], {'accountId': result['currentAccountId'], 'email': result['currentEmail']}, marker)
        return result

    def bind(self, name, identity, marker):
        self.selected = name
        self.selected_identity = identity
        try:
            wake.atomic_write(marker, json.dumps({'name': name}).encode())
        except OSError:
            raise menu.SwitchError('运行中的 Codex 已切换，但未能保存续期信息。请检查磁盘和默认登录后重试。') from None

    def select(self, name, reapply=False, confirmed=False):
        if not confirmed and not reapply and live_session.socket_path().exists():
            active = False
            try:
                with live_session.Client(timeout=1) as reader:
                    active = reader.has_active_thread()
            except (OSError, ValueError, KeyError):
                pass  # The shared server may be unavailable or use an older protocol.
            if active:
                return {'requiresConfirmation': True}
        return self.switch(name, reapply=reapply)

    def attach(self):
        """Reclaim renewal after a menu restart only for our previously selected login."""
        marker = wake.ROOT / '.local/state/live-login.json'
        if not marker.exists() or not live_session.socket_path().exists():
            return
        self.connect()
        config = Path.home() / '.codex/config.toml'
        if config.exists() and not codex_routing.read(self.client.call)['official']:
            marker.unlink(missing_ok=True)
            self.close()
            return
        name = json.loads(marker.read_text()).get('name')
        if name and any(a['name'] == name for a in menu.display_accounts(wake.config())):
            self.changing_login = True
            try:
                with menu.locked_subscription(name) as (accounts, selected):
                    current = menu.match_account(accounts, self.client.identity())
                    mode = self.client.call('getAuthStatus', {'includeToken': False, 'refreshToken': False})
                    if name == current['currentName'] and mode.get('authMethod') == 'chatgptAuthTokens':
                        # Only rebind renewal. An external client may have changed the
                        # default login or edited its config while LimitArc was closed.
                        _, data, info = menu.switch_credentials(wake.config(), accounts, selected)
                        login = menu.token_login(data, info, selected)
                        menu.verify_live_login(self.client, login, accounts, name)
                        self.selected = name
                        self.selected_identity = info
                        return
            finally:
                self.changing_login = False
        marker.unlink(missing_ok=True)
        self.close()

    def refresh_tokens(self, request):
        if request['method'] != 'account/chatgptAuthTokens/refresh':
            self.client.send({'id': request['id'], 'error': {'code': -32601, 'message': 'Unsupported request'}})
            return
        try:
            if self.changing_login:
                # This request was dispatched from inside client.call(). Never wait
                # on a lock we already hold, or answer with the previous identity.
                raise menu.LoginBusy()
            previous = request.get('params', {}).get('previousAccountId')
            default_home = Path.home() / '.codex'
            default_auth = default_home / 'auth.json'
            revision = file_stamp(default_auth)
            with menu.locked_subscription(self.selected) as (_, selected):
                home = quota.home_for(selected)
                original, info = menu.parse_login_credentials((home / 'auth.json').read_bytes())
                if (not menu.same_workspace_login(self.selected_identity or {}, info)
                        or previous and previous != info['accountId']):
                    raise ValueError('Account changed')
                credentials, data, refreshed = menu.renew_login(wake.config(), selected, info)
                if home != default_home:
                    _sync_renewed_default(default_auth, revision, original['tokens']['refresh_token'],
                                          credentials, refreshed)
                params = menu.token_login(data, refreshed, selected)
                params.pop('type')
                self.client.send({'id': request['id'], 'result': params})
        except (menu.LoginBusy, BlockingIOError):
            self.client.send({'id': request['id'], 'error': {
                'code': -32000, 'message': 'Account refresh in progress. Please retry shortly.'}})
        except OSError:
            self.client.send({'id': request['id'], 'error': {
                'code': -32000, 'message': 'Could not refresh the saved account. Please retry shortly.'}})
        except (ValueError, KeyError):
            self.client.send({'id': request['id'], 'error': {
                'code': -32000, 'message': 'Saved account needs reauthorization'}})


def serve():
    bridge = Bridge()
    buffer = b''
    backoff = 5.0
    next_attach = 0.0
    marker = wake.ROOT / '.local/state/live-login.json'
    try:
        while True:
            now = time.monotonic()
            if bridge.client is None and marker.exists() and now >= next_attach:
                try:
                    bridge.attach()
                except (OSError, ValueError, KeyError):
                    bridge.close()
                if bridge.client is None:
                    next_attach = time.monotonic() + backoff
                    backoff = min(60.0, backoff * 2)
                else:
                    backoff = 5.0
            readers = [sys.stdin]
            if bridge.client:
                readers.append(bridge.client.socket)
                wait_timeout = 5.0
            elif marker.exists():
                wait_timeout = max(0.1, next_attach - time.monotonic())
            else:
                wait_timeout = None
            ready, _, _ = select.select(readers, [], [], wait_timeout)
            if bridge.client and bridge.client.socket in ready:
                try:
                    bridge.client.dispatch(bridge.client.receive())
                except (OSError, ValueError, KeyError):
                    bridge.close()
                    next_attach = time.monotonic() + backoff
            if sys.stdin not in ready:
                continue
            data = os.read(sys.stdin.fileno(), 65536)
            if not data:
                return  # Parent menu closed its pipe or exited.
            buffer += data
            if len(buffer) > 65536:
                raise ValueError('Invalid menu request')
            while b'\n' in buffer:
                line, buffer = buffer.split(b'\n', 1)
                request_id = None
                try:
                    request = json.loads(line)
                    request_id = request['id']
                    backoff = 5.0
                    next_attach = 0.0
                    result = bridge.select(request['account'], reapply=request.get('reapply') is True,
                                           confirmed=request.get('confirmed') is True)
                    response = {'id': request_id, 'result': result}
                except menu.SwitchError as error:
                    response = {'id': request_id, 'error': str(error)}
                except (OSError, ValueError, KeyError):
                    response = {'id': request_id, 'error': '切换未完成，请刷新账户或重新授权后重试。'}
                print(json.dumps(response, ensure_ascii=False), flush=True)
    finally:
        bridge.close()


if __name__ == '__main__':
    os.umask(0o077)
    serve()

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
from runtime import locked


class Bridge:
    def __init__(self):
        self.client = None
        self.selected = None
        self.selected_identity = None

    def close(self):
        if self.client:
            self.client.close()
        self.client = None

    def connect(self):
        if self.client is None:
            self.client = live_session.Client(timeout=8)
            self.client.on_request = self.refresh_tokens

    def switch(self, name, reapply=False):
        if live_session.socket_path().exists():
            self.connect()
        result = menu.switch_account(name, client=self.client, reapply=reapply)
        marker = wake.ROOT / '.local/state/live-login.json'
        if result.get('currentIsAPI'):
            self.selected = None
            self.selected_identity = None
            marker.unlink(missing_ok=True)
            self.close()
        elif self.client:
            self.selected = result['currentName']
            self.selected_identity = {'accountId': result['currentAccountId'], 'email': result['currentEmail']}
            marker.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            wake.atomic_write(marker, json.dumps({'name': self.selected}).encode())
        return result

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
        current = menu.match_account(menu.display_accounts(wake.config()), self.client.identity())
        name = json.loads(marker.read_text()).get('name')
        mode = self.client.call('getAuthStatus', {'includeToken': False, 'refreshToken': False})
        if name and name == current['currentName'] and mode.get('authMethod') == 'chatgptAuthTokens':
            self.switch(name)
        else:
            marker.unlink(missing_ok=True)
            self.close()

    def refresh_tokens(self, request):
        if request['method'] != 'account/chatgptAuthTokens/refresh':
            self.client.send({'id': request['id'], 'error': {'code': -32601, 'message': 'Unsupported request'}})
            return
        try:
            cfg = wake.config()
            selected = next(a for a in menu.display_accounts(cfg) if a['name'] == self.selected)
            previous = request.get('params', {}).get('previousAccountId')
            info = menu.account_info(selected)
            if (not menu.same_workspace_login(self.selected_identity or {}, info)
                    or previous and previous != info['accountId']):
                raise ValueError('Account changed')
            with locked(quota.cache_path(selected).with_suffix('.lock')):
                quota.request(cfg, selected, 'account/read', {'refreshToken': True}, timeout=7)
                credentials = (quota.home_for(selected) / 'auth.json').read_bytes()
                data, refreshed = menu.parse_login_credentials(credentials)
                if not menu.same_workspace_login(refreshed, info):
                    raise ValueError('Account changed')
                with locked(wake.ROOT / '.local/state/switch.lock'):
                    default_home = Path.home() / '.codex'
                    current = menu.account_info({'codex_home': str(default_home)})
                    if menu.same_workspace_login(refreshed, current):
                        wake.atomic_write(default_home / 'auth.json', credentials)
                params = menu.token_login(data, refreshed)
                params.pop('type')
                self.client.send({'id': request['id'], 'result': params})
        except (OSError, ValueError, KeyError, StopIteration):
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

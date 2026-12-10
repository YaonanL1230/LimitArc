"""Normalize and cache saved resets from the documented app-server usage read."""
import hashlib
import json
import os
import subprocess
import threading
import time
import uuid

import quota
import wake
from runtime import file_stamp, locked

_JSON_CACHE_LOCK = threading.Lock()
_JSON_CACHE = {}
_ACCOUNTS_ROOT_CACHE = {}
_BANKED_PATH_CACHE = {}


def _accounts_root():
    root_str = str(wake.ROOT)
    with _JSON_CACHE_LOCK:
        cached = _ACCOUNTS_ROOT_CACHE.get(root_str)
    if cached is not None:
        return cached
    resolved = (wake.ROOT / '.local/accounts').resolve()
    resolved_prefix = str(resolved) + os.sep
    entry = (resolved, resolved_prefix)
    with _JSON_CACHE_LOCK:
        if len(_ACCOUNTS_ROOT_CACHE) >= 16:
            _ACCOUNTS_ROOT_CACHE.clear()
        _ACCOUNTS_ROOT_CACHE[root_str] = entry
    return entry


def _read_json_cached(path):
    path_str = os.fspath(path)
    stamp = file_stamp(path_str)
    if stamp is None:
        return None
    key = (path_str, stamp)
    with _JSON_CACHE_LOCK:
        cached = _JSON_CACHE.get(key)
    if cached is not None:
        return cached
    with open(path_str, 'r', encoding='utf-8') as source:
        data = json.load(source)
    with _JSON_CACHE_LOCK:
        if len(_JSON_CACHE) >= 32:
            _JSON_CACHE.clear()
        _JSON_CACHE[key] = data
    return data


READ = 'account/rateLimits/read'
CONSUME = 'account/rateLimitResetCredit/consume'
OUTCOMES = {'reset', 'alreadyRedeemed', 'nothingToReset', 'noCredit'}
RPC_ERRORS = (OSError, ValueError, KeyError, AttributeError, TypeError, subprocess.SubprocessError)


class BankedResetService:
    def __init__(self, account_info):
        self.account_info = account_info

    def _account(self, account):
        if not account.get('codex_home'):
            return None
        home = quota.home_for(account)
        home_str = str(home)
        _, prefix = _accounts_root()
        if not home_str.startswith(prefix):
            return None
        info = self.account_info(account)
        root_str = str(wake.ROOT)
        bkey = (root_str, home_str)
        with _JSON_CACHE_LOCK:
            path = _BANKED_PATH_CACHE.get(bkey)
        if path is None:
            path = wake.ROOT / '.local/banked-resets' / quota.cache_path(account).name
            with _JSON_CACHE_LOCK:
                if len(_BANKED_PATH_CACHE) >= 64:
                    _BANKED_PATH_CACHE.clear()
                _BANKED_PATH_CACHE[bkey] = path
        return path, info

    @staticmethod
    def _cached(path, info):
        try:
            data = _read_json_cached(path)
            if not isinstance(data, dict):
                return {}
            binding = hashlib.sha256(info['email'].casefold().encode()).hexdigest()
            if data['accountID'] == info['accountId'] and data['identity'] == binding:
                return dict(data)
        except (OSError, ValueError, TypeError, KeyError):
            pass
        return {}

    def snapshot(self, account):
        entry = self._account(account)
        if entry is None:
            return None
        path, info = entry
        account_id = info.get('accountId')
        if not account_id or not info.get('email'):
            return {'accountID': None, 'fetchStatus': 'authRequired'}
        data = self._cached(path, info) or {'accountID': account_id, 'fetchStatus': 'unknown'}
        try:
            intent = self._intent(str(path)[:-5] + '.redemption.json' if str(path).endswith('.json') else path.with_suffix('.redemption.json'))
            if (intent.get('state') == 'pending' and intent.get('accountID') == account_id
                    and intent.get('email') == info['email']):
                data['pendingRedemption'] = True
        except (OSError, ValueError, AttributeError):
            pass
        return {key: value for key, value in data.items() if key != 'identity'}

    def capture(self, account, response, error, expected_fingerprint):
        """Called under the same per-login lock as the quota read."""
        try:
            entry = self._account(account)
            if entry is None or quota.fingerprint(account) != expected_fingerprint:
                return False
            path, info = entry
            if not info.get('accountId') or not info.get('email'):
                return False
            data = self._cached(path, info)
            data.update(accountID=info['accountId'],
                        identity=hashlib.sha256(info['email'].casefold().encode()).hexdigest())
            if isinstance(error, quota.QuotaAuthenticationError):
                data['fetchStatus'] = 'authRequired'
            elif error is not None:
                data['fetchStatus'] = 'failed'
            else:
                try:
                    reported_id = response.get('accountId')
                    if reported_id is not None and reported_id != info['accountId']:
                        raise ValueError('Usage account mismatch')
                    reading = self._normalize(response, info, time.time())
                    if reading is None:
                        data['fetchStatus'] = 'unknown'
                    else:
                        data.update(reading, fetchStatus='success')
                except (ValueError, TypeError, KeyError, AttributeError):
                    data['fetchStatus'] = 'failed'
            path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            wake.atomic_write(path, json.dumps(data, ensure_ascii=False).encode())
            return data['fetchStatus'] == 'success'
        except OSError:
            # The optional saved-reset cache must not interrupt quota refresh.
            pass
        return False

    def _redemption_account(self, account, account_id):
        entry = self._account(account)
        if entry is None or not account_id:
            raise ValueError('请使用已授权的独立账户。')
        path, info = entry
        identity = quota.fingerprint(account)
        if (not identity or not info.get('email') or info.get('accountId') != account_id
                or info != self.account_info(account) or identity != quota.fingerprint(account)):
            raise ValueError('登录账户已变更，请重新打开重置卡。')
        return path.with_suffix('.redemption.json'), info, identity

    @staticmethod
    def _intent(path):
        try:
            intent = _read_json_cached(path)
        except FileNotFoundError:
            return {}
        if intent is None:
            return {}
        if not isinstance(intent, dict):
            raise ValueError('重置请求记录无效，请在官方页面核对。')
        return dict(intent)

    @staticmethod
    def _write_intent(path, intent):
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        wake.atomic_write(path, json.dumps(intent).encode())

    def _check_read(self, account, response, info, identity):
        if (not isinstance(response, dict) or response.get('accountId') != info['accountId']
                or quota.fingerprint(account) != identity):
            raise ValueError('无法确认服务端账户，请刷新账户后重试。')
        return response

    @staticmethod
    def _available_cards(response, now):
        summary = response.get('rateLimitResetCredits') or {}
        if type(summary.get('availableCount')) is not int or summary['availableCount'] <= 0:
            return []
        return sorted(
            (card for card in (summary.get('credits') or [])
             if card.get('status') == 'available' and card.get('resetType') == 'codexRateLimits'
             and isinstance(card.get('id'), str) and card['id']
             and 'expiresAt' in card and (card['expiresAt'] is None
                 or type(card['expiresAt']) is int and now < card['expiresAt'] <= 253402300799)),
            key=lambda card: (card['expiresAt'] is None, card['expiresAt'] or 0),
        )

    def preview_redemption(self, cfg, account, account_id):
        with locked(quota.cache_path(account).with_suffix('.lock')):
            path, info, identity = self._redemption_account(account, account_id)
            intent = self._intent(path)
            if intent.get('state') == 'pending' and intent.get('accountID') == account_id:
                if intent.get('email') != info['email']:
                    raise ValueError('上次请求属于其他登录身份。请在官方页面核对。')
            else:
                response = self._check_read(account, quota.request(cfg, account, READ), info, identity)
                cards = self._available_cards(response, time.time())
                if not cards:
                    raise ValueError('未找到可确认的重置卡，请刷新额度或在官方页面查看。')
                card = cards[0]
                reading = self._normalize({**response, 'rateLimitResetCredits': {
                    'availableCount': 1, 'credits': [card],
                }}, info, time.time())
                intent = {
                    'state': 'prepared', 'token': str(uuid.uuid4()), 'accountID': account_id,
                    'email': info['email'], 'creditId': card['id'], 'expiresAt': card['expiresAt'],
                    'coveredLimits': reading['coveredLimits'], 'confirmBy': time.time() + 300,
                }
                self._write_intent(path, intent)
            return {key: intent[key] for key in ('token', 'email', 'expiresAt', 'coveredLimits')} | {
                'retry': intent['state'] == 'pending',
            }

    def redeem(self, cfg, account, account_id, token, retry=False):
        with locked(quota.cache_path(account).with_suffix('.lock')):
            path, info, identity = self._redemption_account(account, account_id)
            intent = self._intent(path)
            expected_state = 'pending' if retry else 'prepared'
            if (not token or intent.get('token') != token or intent.get('state') != expected_state
                    or intent.get('accountID') != account_id or intent.get('email') != info['email']):
                raise ValueError('此确认已失效，请重新打开重置卡。')
            if not retry and time.time() >= intent['confirmBy']:
                raise ValueError('确认已过期，请重新查看重置卡。')
            with quota.app_server(cfg, account) as call:
                response = self._check_read(account, call(READ), info, identity)
                if not retry and not any(
                    card['id'] == intent['creditId'] and card['expiresAt'] == intent['expiresAt']
                    for card in self._available_cards(response, time.time())
                ):
                    raise ValueError('该卡已到期或不再可用，请刷新额度。')
                # Journal the exact request before sending it, including across app restarts.
                intent['state'] = 'pending'
                self._write_intent(path, intent)
                outcome = 'unknown'
                try:
                    candidate = call(CONSUME, {'idempotencyKey': token, 'creditId': intent['creditId']},
                                     budget=15).get('outcome')
                    if candidate in OUTCOMES:
                        outcome = candidate
                except RPC_ERRORS:
                    pass
                if outcome != 'unknown':
                    intent['state'] = 'resolved'
                    self._write_intent(path, intent)

                quota_read = False
                balance_read = False
                try:
                    response = self._check_read(account, call(READ), info, identity)
                    quota_read = quota.save_confirmed_read(account, response, identity)
                    balance_read = self.capture(account, response, None, identity)
                except RPC_ERRORS:
                    pass
                return {'outcome': outcome,
                        'quota': quota.snapshot(account) if quota_read else None,
                        'bankedReset': self.snapshot(account),
                        'balanceRead': balance_read}

    @staticmethod
    def _normalize(response, info, now):
        summary = response.get('rateLimitResetCredits')
        if summary is None:
            return None
        count = summary['availableCount']
        if type(count) is not int or not 0 <= count <= (1 << 63) - 1:
            raise ValueError('Invalid saved-reset count')
        rows = summary.get('credits')
        if rows is not None and not isinstance(rows, list):
            raise ValueError('Invalid saved-reset details')
        bucket = (response.get('rateLimitsByLimitId') or {}).get('codex') or response.get('rateLimits') or {}
        plan = (bucket.get('planType') or info.get('plan') or '').lower()
        coverage = {'plus': ['Weekly', '5 hr'], 'go': ['Monthly'],
                    'pro': ['Weekly'], 'prolite': ['Weekly'], 'promax': ['Weekly']}
        cards = []
        seen = set()
        for row in rows or []:
            if not isinstance(row, dict) or row.get('status') != 'available':
                continue
            card_id = row.get('id')
            if not isinstance(card_id, str) or not card_id or card_id in seen:
                continue
            seen.add(card_id)
            full = row.get('resetType') == 'codexRateLimits'
            expiry = row.get('expiresAt')
            if expiry is not None and (type(expiry) is not int or not 0 < expiry <= 253402300799):
                raise ValueError('Invalid saved-reset expiry')
            cards.append({'resetType': 'Full reset' if full else None,
                          'coveredLimits': coverage.get(plan, []) if full else [],
                          'expiresAt': expiry, 'expiryKnown': 'expiresAt' in row})
        cards = cards if count else []
        cards.sort(key=lambda card: (card['expiresAt'] is None, card['expiresAt'] or 0))
        first = cards[0] if cards else {}
        return {'availableCount': count, 'resetType': first.get('resetType'),
                'coveredLimits': first.get('coveredLimits', []), 'expiresAt': first.get('expiresAt'),
                'lastFetchedAt': now, 'cards': cards}

"""Read account identity and the last known subscription term from a saved Codex login."""
import base64
import datetime as dt
import json
import math
import os
import re

from runtime import BoundedCache, file_stamp

_INFO_CACHE = BoundedCache(32, copy_fn=dict)
_PLAN_LABELS = {
    'free': 'Free', 'go': 'Go', 'plus': 'Plus', 'pro': 'Pro', 'ultra': 'Ultra',
    'prolite': 'Pro Lite', 'promax': 'Pro Max', 'team': 'Team',
    'business': 'Business', 'enterprise': 'Enterprise', 'ent26': 'Ent26',
    'edu': 'Edu', 'edu_plus': 'Edu Plus', 'edu_pro': 'Edu Pro',
    'sci': 'Sci', 'sci_plus': 'Sci Plus',
    'enterprise_cbp_automation': 'Enterprise CBP Automation',
    'enterprise_cbp_usage_based': 'Enterprise CBP Usage Based',
    'self_serve_business_prolite': 'Self-Serve Business Pro Lite',
    'self_serve_business_usage_based': 'Self-Serve Business Usage Based',
}


def plan_code(value):
    if not isinstance(value, str) or not value.strip():
        return None
    code = value.strip().lower()
    if code in _PLAN_LABELS:
        return code
    if (code in ('none', 'null', 'unspecified', 'other') or len(code) > 48
            or not re.fullmatch(r'[a-z]{1,16}[0-9]{0,2}(?:[_-][a-z]{1,16}[0-9]{0,2}){0,3}', code)):
        return 'unknown'
    return code


def plan_label(value):
    code = plan_code(value)
    if code is None or code == 'unknown':
        return ''
    return _PLAN_LABELS.get(code) or code.replace('_', ' ').replace('-', ' ').title()


def jwt_claims(token):
    part = token.split('.')[1]
    return json.loads(base64.urlsafe_b64decode(part + '=' * (-len(part) % 4)))


def _subscription_end(value):
    if type(value) in (int, float):
        return value if math.isfinite(value) and value > 0 else None
    if isinstance(value, str):
        try:
            instant = dt.datetime.fromisoformat(value.replace('Z', '+00:00'))
            if instant.tzinfo is not None:
                return instant.timestamp()
        except (ValueError, OverflowError, OSError):
            pass
    return None


def identity_field(value):
    """Keep missing legacy fields distinct from corrupt identity data."""
    if value is None:
        return None
    if not isinstance(value, str) or not value.strip() or not value.isprintable():
        raise ValueError('无法确认 Codex 账户身份。')
    return value.strip()


def auth_info(data):
    unknown = {'email': None, 'plan': '', 'accountId': None}
    try:
        if data.get('auth_mode') == 'apikey' or (data.get('OPENAI_API_KEY') and not data.get('tokens')):
            return {**unknown, 'authType': 'apiKey'}
        if data.get('auth_mode') not in (None, 'chatgpt'):
            return unknown
        tokens = data['tokens']
        claims = jwt_claims(tokens['id_token'])
        auth = claims.get('https://api.openai.com/auth') or {}
        plan = plan_code(auth.get('chatgpt_plan_type'))
        return {'email': identity_field(claims.get('email')), 'plan': plan_label(plan), 'planType': plan,
                'accountId': identity_field(tokens.get('account_id')) or identity_field(auth.get('chatgpt_account_id')),
                'subscriptionActiveUntil': _subscription_end(auth.get('chatgpt_subscription_active_until'))}
    except (AttributeError, ValueError, KeyError, IndexError, TypeError, OverflowError):
        return unknown


def same_workspace_login(first, second, *, allow_missing_email=False):
    """A workspace can contain several users, and one user can have several workspaces."""
    if not first.get('accountId') or first['accountId'] != second.get('accountId'):
        return False
    if not first.get('email') or not second.get('email'):
        return allow_missing_email
    return first['email'].casefold() == second['email'].casefold()


def read_auth_info(home):
    auth_path = os.path.join(str(home), 'auth.json')
    stamp = file_stamp(auth_path)
    if stamp is not None:
        key = (auth_path, stamp)
        cached = _INFO_CACHE.get(key)
        if cached is not None:
            return cached
        try:
            with open(auth_path, 'r', encoding='utf-8') as source:
                return _INFO_CACHE.set(key, auth_info(json.load(source)))
        except (OSError, ValueError):
            pass
    return {'email': None, 'plan': '', 'accountId': None}

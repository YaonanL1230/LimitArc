"""Local menu status and commands for saved accounts and API connections."""
import argparse
import base64
import datetime as dt
import contextlib
from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import json
import os
import re
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import sys
import threading
import time as clock
import uuid

import agy_wake
import api_connections
import api_response_health
import cc_switch_models
import codex_routing
import emerald_health
import usage_stats
import wake
import login_startup
import scheduling
import power_schedule
import quota
from banked_reset import BankedResetService
import live_session
from runtime import (
    Cancelled, FIXED_ZONE, file_stamp, locked, make_action_token, resolve_run_folder,
    signals, sqlite_stamp, valid_action_token,
)

_CACHE_LOCK = threading.Lock()
_AUTH_INFO_CACHE = {}
_DISPLAY_NAMES_CACHE = {}
_LAUNCHCTL_CACHE = {}
_LATEST_RUNS_CACHE = {}
_TODAY_STATUS_CACHE = {}
_WAKE_MODEL_SUMMARY_CACHE = {}
_ORIG_SUBPROCESS_RUN = subprocess.run
_ORIG_ACCOUNT_INFO = None
_ORIG_QUOTA_READ_CACHE = quota.read_cache


class SwitchError(ValueError):
    """An account-switch failure safe to display in the menu."""


def account_info(account):
    auth_path = os.path.join(str(quota.home_for(account)), 'auth.json')
    stamp = file_stamp(auth_path)
    if stamp is None:
        return {'email': None, 'plan': '', 'accountId': None}
    key = (auth_path, stamp)
    with _CACHE_LOCK:
        cached = _AUTH_INFO_CACHE.get(key)
    if cached is not None:
        return dict(cached)
    try:
        with open(auth_path, 'r', encoding='utf-8') as source:
            info = auth_info(json.load(source))
    except (OSError, ValueError):
        return {'email': None, 'plan': '', 'accountId': None}
    with _CACHE_LOCK:
        if len(_AUTH_INFO_CACHE) >= 32:
            _AUTH_INFO_CACHE.clear()
        _AUTH_INFO_CACHE[key] = dict(info)
    return info


_ORIG_ACCOUNT_INFO = account_info


def auth_info(data):
    try:
        if data.get('auth_mode') == 'apikey' or (data.get('OPENAI_API_KEY') and not data.get('tokens')):
            return {'email': None, 'plan': '', 'accountId': None, 'authType': 'apiKey'}
        if data.get('auth_mode') not in (None, 'chatgpt'):
            return {'email': None, 'plan': '', 'accountId': None}
        part = data['tokens']['id_token'].split('.')[1]
        claims = json.loads(base64.urlsafe_b64decode(part + '=' * (-len(part) % 4)))
        plan = claims.get('https://api.openai.com/auth', {}).get('chatgpt_plan_type')
        labels = {'plus': 'Plus', 'pro': 'Pro', 'free': 'Free', 'team': 'Team', 'business': 'Business', 'enterprise': 'Enterprise'}
        return {'email': claims.get('email'), 'plan': labels.get(plan, ''),
                'accountId': data['tokens'].get('account_id') or claims.get('https://api.openai.com/auth', {}).get('chatgpt_account_id')}
    except (AttributeError, ValueError, KeyError, IndexError, TypeError):
        return {'email': None, 'plan': '', 'accountId': None}


def parse_login_credentials(credentials):
    data = json.loads(credentials)
    info = auth_info(data)
    tokens = data.get('tokens') if isinstance(data, dict) else None
    if (not (info['email'] or info['accountId']) or not isinstance(tokens, dict)
            or not all(isinstance(tokens.get(key), str) and tokens[key].strip()
                       for key in ('id_token', 'access_token', 'refresh_token'))):
        raise ValueError('账户登录信息不完整，请重新授权。')
    return data, info


def identity(account):
    return account_info(account)['email']


_ORIG_IDENTITY = identity
_AUTH_ACCOUNTS_CACHE = {}


def display_accounts(cfg):
    accounts = list(cfg['accounts'])
    homes = {quota.home_for(account) for account in accounts}
    accounts.extend(account for account in authorized_accounts() if quota.home_for(account) not in homes)
    return accounts


def read_display_names():
    path = wake.ROOT / '.local/state/account-display-names.json'
    stamp = file_stamp(path)
    if stamp is None:
        return {}
    key = (str(path), stamp)
    with _CACHE_LOCK:
        cached = _DISPLAY_NAMES_CACHE.get(key)
    if cached is not None:
        return dict(cached)
    value = json.loads(path.read_text())
    if not isinstance(value, dict) or any(not isinstance(k, str) or not isinstance(v, str) for k, v in value.items()):
        raise ValueError('用户名记录格式无效。')
    with _CACHE_LOCK:
        if len(_DISPLAY_NAMES_CACHE) >= 8:
            _DISPLAY_NAMES_CACHE.clear()
        _DISPLAY_NAMES_CACHE[key] = dict(value)
    return value


def set_account_display_name(name, value):
    if not isinstance(value, str):
        raise ValueError('请输入用户名，留空恢复默认。')
    value = value.strip()
    if len(value) > 40 or any(ord(c) < 32 or c in '\x7f\u2028\u2029' for c in value):
        raise ValueError('用户名最多 40 个字符，且不能包含换行或控制字符。')
    with locked(wake.ROOT / '.local/state/account-display-names.lock'):
        if not any(a['name'] == name for a in display_accounts(wake.config())):
            raise ValueError('账户已不存在，请重新打开面板。')
        names = read_display_names()
        if value:
            names[name] = value
        else:
            names.pop(name, None)
        wake.atomic_write(wake.ROOT / '.local/state/account-display-names.json',
                          (json.dumps(names, ensure_ascii=False, indent=2) + '\n').encode())
    return {'name': name, 'displayName': value or None}


def current_account(accounts, default_home=None, *, require_route=False):
    home = default_home or Path.home() / '.codex'
    current = account_info({'codex_home': str(home)})
    source = '默认 Codex 登录'
    if default_home is None:
        try:
            running = live_session.identity()
            if running is not None:
                current = running
                source = '运行中的 Codex'
            elif (home / 'config.toml').exists():
                with config_call(wake.config(), home) as call:
                    routing = codex_routing.read(call)
                current.update(officialProvider=routing['official'], provider=routing['provider'],
                               connectionName=codex_routing.connection_name(routing))
        except (OSError, ValueError, KeyError):
            if require_route:
                raise ValueError('无法确认 Codex 当前路由，已保留 API 连接和密钥。') from None
            return {'currentName': None, 'currentEmail': None,
                    'currentMessage': '无法确认运行中的 Codex 账户，请稍后重试。'}
    if current.get('officialProvider') is False or current.get('authType') == 'apiKey':
        return api_selection(current.get('connectionName') or current.get('provider'))
    return match_account(accounts, current, source)


def api_selection(name):
    try:
        saved = next((p for p in api_connections.list_connections(wake.ROOT) if p['name'] == name), None)
    except (OSError, ValueError):
        saved = None
    return {'currentName': saved['name'] if saved else None, 'currentEmail': None,
            'currentIsAPI': True, 'currentMessage': '已选择自定义 API' if saved else '已选择外部 API'}


def same_workspace_login(first, second, *, allow_missing_email=False):
    if not first.get('accountId') or first['accountId'] != second.get('accountId'):
        return False
    if not first.get('email') or not second.get('email'):
        return allow_missing_email
    return first['email'].casefold() == second['email'].casefold()


def matching_accounts(accounts, current):
    candidates = [(account, account_info(account)) for account in accounts]
    email = (current['email'] or '').casefold()
    if current['accountId']:
        exact = [account for account, info in candidates if same_workspace_login(current, info, allow_missing_email=True)]
        if exact:
            return exact
    return [account for account, info in candidates if email and info['email']
            and info['email'].casefold() == email and not (current['accountId'] and info['accountId'])]


def match_account(accounts, current, source='运行中的 Codex'):
    result = {'currentName': None, 'currentEmail': current['email'],
              'currentMessage': '无法识别默认 Codex 登录账户'}
    if not current['email'] and not current['accountId']:
        return result
    matches = matching_accounts(accounts, current)
    if len(matches) == 1:
        result['currentName'] = matches[0]['name']
        result['currentMessage'] = '跟随' + source + '账户'
    elif matches:
        result['currentMessage'] = '当前登录对应多个账户，无法确定额度来源'
    else:
        result['currentMessage'] = '当前登录账户尚未添加到 LimitArc'
    return result


def refresh_quotas(cfg, force=False, current_only=False, visible_accounts=()):
    accounts = display_accounts(cfg)
    if current_only:
        names = set(visible_accounts)
        names.add(current_account(accounts)['currentName'])
        accounts = [account for account in accounts if account['name'] in names]
    quota.refresh_all(cfg, accounts, force, observe=BankedResetService(account_info).capture)


def reset_card_action(name, account_id, token=None, retry=False):
    cfg = wake.config()
    matches = [account for account in display_accounts(cfg) if account['name'] == name]
    if len(matches) != 1:
        raise ValueError('找不到独立账户，请重新打开重置卡。')
    service = BankedResetService(account_info)
    try:
        if token is None:
            return service.preview_redemption(cfg, matches[0], account_id)
        return service.redeem(cfg, matches[0], account_id, token, retry=retry)
    except BlockingIOError as error:
        raise ValueError('此账户正在刷新或处理重置卡，请稍后再试。') from error


def set_wake_time(value, disabled=None):
    values = value.split(',') if isinstance(value, str) else []
    if not 1 <= len(values) <= 2 or any(not re.fullmatch(r'(?:[01]\d|2[0-3]):[0-5]\d', t) for t in values):
        raise ValueError('时间必须为 24 小时制 HH:MM。')
    if len(set(values)) != len(values):
        raise ValueError('两个每日唤醒时段不能相同。')
    with locked(wake.ROOT / '.local/state/config.lock'):
        path = wake.ROOT / 'config/local.json'
        cfg = wake.config()
        disabled = cfg.get('disabled_target_times', []) if disabled is None else disabled.split(',') if disabled else []
        if any(t not in values for t in disabled):
            raise ValueError('停用时段必须属于每日时段。')
        local = json.loads(path.read_text()) if path.exists() else {}
        local['target_time'] = sorted(values)[0]
        local['target_times'] = sorted(values)
        local['disabled_target_times'] = disabled
        local.setdefault('target_timezone', cfg['target_timezone'] if 'schedule' in local else 'system')
        wake.atomic_write(path, (json.dumps(local, indent=2) + '\n').encode())
    report = power_schedule.sync(wake.config())
    return '定时已保存。' + ('' if report['synced'] else '\n' + report['message'])


def config_call(cfg, home, client=None):
    if client is not None:
        return contextlib.nullcontext(client.call)
    return quota.app_server(cfg, {'codex_home': str(home)}, timeout=8)


def saved_chatgpt_provider(path):
    try:
        data = json.loads(path.read_text())
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def remember_chatgpt_provider(path, routing):
    saved = saved_chatgpt_provider(path)
    provider = routing['provider'] if routing['official'] else saved.get('provider')
    if not provider:
        return saved
    record = {'provider': provider}
    if provider == codex_routing.SHARED_PROVIDER:
        table = codex_routing.shared_official_table(routing) or saved.get('sharedTable')
        if codex_routing.official_alias(table):
            record['sharedTable'] = table
    if saved != record:
        wake.atomic_write(path, json.dumps(record).encode())
    return record


def _is_api_model_catalog(path_value, codex_home=None):
    if not isinstance(path_value, str) or not path_value.strip():
        return False
    path = Path(path_value)
    if path.name == 'cc-switch-model-catalog.json':
        return True
    if codex_home and path == Path(codex_home) / 'cc-switch-model-catalog.json':
        return True
    api_dir = wake.ROOT / '.local/state/api-models'
    if path.parent == api_dir:
        return True
    with contextlib.suppress(OSError):
        if path.resolve().parent == api_dir.resolve():
            return True
    return False


def _official_models_for_switch(codex_home=None, account=None):
    candidates = []
    if account is not None:
        with contextlib.suppress(OSError, ValueError):
            candidates.append(quota.home_for(account))
    if codex_home is not None:
        candidates.append(Path(codex_home))
    seen = set()
    for home in candidates:
        resolved = str(home)
        if resolved in seen:
            continue
        seen.add(resolved)
        models = wake._read_codex_models_cache(home / 'models_cache.json')
        if models:
            return {entry['slug']: entry for entry in models}
    return {}


def _read_api_model_restore_record(routing):
    user = routing.get('user') or {}
    name = codex_routing.connection_name(routing)
    if not name:
        return None, user
    directory = wake.ROOT / '.local/state/api-models'
    catalog = Path(user.get('model_catalog_json') or '')
    if catalog.parent != directory or not re.fullmatch(re.escape(name) + r'-[0-9a-f]{64}\.json', catalog.name):
        return None, user
    try:
        saved = json.loads(catalog.with_suffix('.restore').read_text())
        if isinstance(saved, dict) and isinstance(saved.get('before'), dict) and isinstance(saved.get('applied'), dict):
            return saved, user
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None, user


def api_model_restore(routing, *, codex_home=None):
    saved, user = _read_api_model_restore_record(routing)
    if not saved:
        return {}
    restored = {}
    for key in ('model', 'model_catalog_json', 'model_reasoning_effort'):
        if key in saved['applied'] and user.get(key) == saved['applied'][key]:
            value = saved['before'].get(key)
            if key == 'model_catalog_json' and _is_api_model_catalog(value, codex_home):
                value = None
            restored[key] = value
    return restored


def official_model_settings(routing, *, codex_home=None, account=None):
    restored = api_model_restore(routing, codex_home=codex_home)
    saved, user = _read_api_model_restore_record(routing)
    before = saved['before'] if saved else {}
    effective_cfg = routing.get('config') or {}
    current_catalog = user.get('model_catalog_json') or effective_cfg.get('model_catalog_json')
    if ('model_catalog_json' not in restored and current_catalog
            and (_is_api_model_catalog(current_catalog, codex_home) or not routing.get('official'))):
        restored['model_catalog_json'] = None

    official_by_slug = _official_models_for_switch(codex_home=codex_home, account=account)
    if official_by_slug:
        resulting_model = restored['model'] if 'model' in restored else user.get('model')
        if isinstance(resulting_model, str) and resulting_model and resulting_model not in official_by_slug:
            before_model = before.get('model')
            restored['model'] = before_model if (isinstance(before_model, str) and before_model in official_by_slug) else None
            resulting_model = restored['model']
        resulting_effort = restored['model_reasoning_effort'] if 'model_reasoning_effort' in restored else user.get('model_reasoning_effort')
        if isinstance(resulting_effort, str) and resulting_effort:
            if isinstance(resulting_model, str) and resulting_model in official_by_slug:
                supported = official_by_slug[resulting_model].get('efforts') or []
                if supported and resulting_effort.lower() not in supported:
                    before_effort = before.get('model_reasoning_effort')
                    restored['model_reasoning_effort'] = (
                        before_effort if (isinstance(before_effort, str) and before_effort.lower() in supported) else None
                    )
            elif restored.get('model') is None and 'model' in restored:
                before_effort = before.get('model_reasoning_effort')
                restored['model_reasoning_effort'] = before_effort if isinstance(before_effort, str) and before_effort else None
    return restored


def _cached_api_model_settings(cfg, connection):
    directory = wake.ROOT / '.local/state/api-models'
    if not directory.is_dir():
        return None
    pattern = re.compile(re.escape(connection['name']) + r'-[0-9a-f]{64}\.json')
    candidates = sorted(
        (p for p in directory.iterdir() if p.is_file() and pattern.fullmatch(p.name)),
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    for catalog_path in candidates:
        if not valid_api_model_catalog(cfg, catalog_path):
            continue
        try:
            applied = dict(json.loads(catalog_path.with_suffix('.restore').read_text())['applied'])
        except (OSError, ValueError, KeyError, TypeError):
            try:
                models = json.loads(catalog_path.read_text(encoding='utf-8')).get('models') or []
                first_slug = next((m.get('slug') for m in models if isinstance(m, dict) and m.get('slug')), None)
            except (OSError, ValueError):
                first_slug = None
            if not first_slug:
                continue
            applied = {'model': first_slug, 'model_reasoning_effort': None}
        try:
            catalog = json.loads(catalog_path.read_text(encoding='utf-8'))
            profile = {'catalog': catalog, 'model': applied['model']}
            if applied.get('model_reasoning_effort'):
                profile['model_reasoning_effort'] = applied['model_reasoning_effort']
            return profile
        except (OSError, ValueError, KeyError):
            continue
    return None


def valid_api_model_catalog(cfg, path):
    try:
        with tempfile.TemporaryDirectory() as empty_home:
            env, flags = wake.auth_environment({'codex_home': empty_home})
            result = subprocess.run([wake.binary(cfg), *flags,
                                     '-c', 'model_catalog_json=' + json.dumps(str(path), ensure_ascii=False),
                                     'app-server', '--print-startup-config'],
                                    cwd=empty_home, env=env, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3)
            return result.returncode == 0
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return False


def api_model_settings(cfg, connection, home, routing):
    restore = api_model_restore(routing, codex_home=home)
    reapplying = codex_routing.connection_name(routing) == connection['name']
    user = routing.get('user') or {}
    before = {key: restore.get(key, user.get(key))
              for key in ('model', 'model_reasoning_effort', 'model_catalog_json')}
    if _is_api_model_catalog(before.get('model_catalog_json'), home):
        before['model_catalog_json'] = None
    matched = cc_switch_models.find(connection['url'], codex_home=home)
    if matched is None:
        matched = _cached_api_model_settings(cfg, connection)
        if matched is None:
            return {} if reapplying else restore
    directory = wake.ROOT / '.local/state/api-models'
    directory.mkdir(mode=0o700, exist_ok=True)
    applied = {'model': matched['model'], 'model_reasoning_effort': matched.get('model_reasoning_effort')}
    digest = hashlib.sha256(json.dumps([matched, before], sort_keys=True).encode()).hexdigest()
    catalog_path = directory / f"{connection['name']}-{digest}.json"
    if not catalog_path.exists():
        wake.atomic_write(catalog_path, json.dumps(matched['catalog'], ensure_ascii=False).encode())
    if not valid_api_model_catalog(cfg, catalog_path):
        return {} if reapplying else restore
    applied['model_catalog_json'] = str(catalog_path)
    wake.atomic_write(catalog_path.with_suffix('.restore'), json.dumps({'before': before, 'applied': applied}).encode())
    return applied


def prune_api_model_catalogs(connection, active_path):
    directory = wake.ROOT / '.local/state/api-models'
    active = Path(active_path or '')
    stem = re.escape(connection['name']) + r'-[0-9a-f]{64}'
    if active.parent != directory or not re.fullmatch(stem + r'\.json', active.name):
        return
    with contextlib.suppress(OSError):
        for path in directory.glob(connection['name'] + '-*'):
            if path.stem != active.stem and re.fullmatch(stem + r'\.(json|restore)', path.name):
                with contextlib.suppress(OSError):
                    path.unlink()


def switch_account(name, default_home=None, client=None, reapply=False):
    """Select a saved provider or ChatGPT login while preserving scheduled accounts."""
    home = default_home or Path.home() / '.codex'
    with locked(wake.ROOT / '.local/state/switch.lock'):
        cfg = wake.config()
        return_provider_path = wake.ROOT / '.local/state/chatgpt-provider.json'
        if client is None and default_home is None and live_session.socket_path().exists():
            raise SwitchError('请在 LimitArc 面板中切换运行中的 Codex。')
        if name and name.startswith(api_connections.NAME_PREFIX):
            try:
                connection = api_connections.find(wake.ROOT, name)
                if connection is None:
                    raise ValueError('找不到该 API 连接，请重新添加。')
                api_connections.read_key(connection['key_path'])
            except ValueError as error:
                raise SwitchError(str(error)) from None
            except OSError:
                raise SwitchError('无法读取该 API 连接，请重新添加。') from None
            try:
                with config_call(cfg, home, client) as call:
                    original = codex_routing.read(call)
                    if reapply and codex_routing.connection_name(original) != name:
                        raise SwitchError('当前 API 选择已更改，请重新打开管理菜单。')
                    saved = remember_chatgpt_provider(return_provider_path, original)
                    shared = (saved.get('provider') == codex_routing.SHARED_PROVIDER
                              and codex_routing.official_alias(saved.get('sharedTable'))
                              and (codex_routing.shared_official_table(original)
                                   or (original['provider'] == codex_routing.SHARED_PROVIDER
                                       and codex_routing.connection_name(original))))
                    models = api_model_settings(cfg, connection, home, original)
                    updated = codex_routing.select_api(call, connection, original, model_settings=models,
                                                       shared=bool(shared), force=reapply)
                    prune_api_model_catalogs(connection, updated.get('config', {}).get('model_catalog_json'))
            except SwitchError:
                raise
            except (OSError, ValueError, KeyError):
                raise SwitchError('无法在 Codex 中启用已保存的 API 连接，请检查 Codex 配置。') from None
            return api_selection(name)
        if reapply:
            raise SwitchError('只能重新应用当前已选择的 API 配置。')
        accounts = display_accounts(cfg)
        matches = [account for account in accounts if account['name'] == name]
        if len(matches) != 1:
            raise SwitchError('无法确定要切换的账户，请重新打开面板。')
        selected = matches[0]
        try:
            credentials = (quota.home_for(selected) / 'auth.json').read_bytes()
            data, info = parse_login_credentials(credentials)
        except (OSError, ValueError, AttributeError, TypeError):
            raise SwitchError('账户登录信息不完整，请重新授权后切换。') from None
        # Reject ambiguous identities before touching the shared login.
        if current_account(accounts, quota.home_for(selected))['currentName'] != name:
            raise SwitchError('多个账户使用相同登录，无法确定切换目标。')
        target = home / 'auth.json'
        home.mkdir(parents=True, exist_ok=True, mode=0o700)
        previous = target.read_bytes() if target.exists() else None
        if previous != credentials:
            if previous is not None:
                backup = wake.ROOT / '.local/backups/default-auth-before-switch.json'
                backup.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                wake.atomic_write(backup, previous)
        config_path = home / 'config.toml'
        with (config_call(cfg, home, client) if config_path.exists() else contextlib.nullcontext()) as call:
            original = codex_routing.read(call) if call else None
            saved = {}
            if original and original['official']:
                # A regular account switch also observes the current official route.
                with contextlib.suppress(OSError):
                    remember_chatgpt_provider(return_provider_path, original)
            elif original:
                if client is not None and original['provider'] == 'openai':
                    # Loaded threads with the same provider ID can retain the older endpoint.
                    raise SwitchError('正在运行的 Codex 使用自定义 OpenAI 地址。请退出共享 Codex 服务后再切换。')
                backup = wake.ROOT / '.local/backups/config-before-chatgpt-switch.toml'
                backup.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                wake.atomic_write(backup, config_path.read_bytes())
                saved = saved_chatgpt_provider(return_provider_path)
            route = None
            if original:
                models = official_model_settings(original, codex_home=home, account=selected)
                route = codex_routing.select_chatgpt(call, original, preferred=saved.get('provider'),
                                                     model_settings=models, shared_table=saved.get('sharedTable'))
            selection = None
            submitted_login = False
            try:
                if client is not None:
                    credentials, data = refresh_switch_credentials(cfg, selected, credentials, data, info)
                    login = token_login(data, info)
                    submitted_login = True
                    client.call('account/login/start', login)
                    selection = match_account(accounts, client.identity())
                    if selection['currentName'] != name:
                        raise SwitchError('Codex 尚未确认目标账户，请刷新后重试。')
                if previous != credentials:
                    wake.atomic_write(target, credentials)
            except (OSError, ValueError, KeyError):
                if route is not None and route != original:
                    if submitted_login and not codex_routing.has_provider_credentials(original):
                        # The server may already hold ChatGPT tokens. Never route them to the old endpoint.
                        raise SwitchError('未能验证 ChatGPT 登录，已保留官方连接。原 API 配置已备份，可在 CC Switch 中重新启用。') from None
                    try:
                        codex_routing.restore(call, original, route)
                    except (OSError, ValueError, KeyError):
                        raise SwitchError('登录未完成，且无法恢复原 API 配置。请在 CC Switch 或 Codex 中检查连接。') from None
                raise
        return {**(selection or current_account(accounts, home)), 'currentIsAPI': False,
                'currentEmail': info['email'], 'currentAccountId': info['accountId'],
                'quota': quota.snapshot(selected)}


def refresh_switch_credentials(cfg, account, credentials, data, info):
    # A saved login may have been idle beyond its access-token lifetime.
    try:
        part = data['tokens']['access_token'].split('.')[1]
        claims = json.loads(base64.urlsafe_b64decode(part + '=' * (-len(part) % 4)))
        expired = claims.get('exp', 0) <= dt.datetime.now(dt.timezone.utc).timestamp() + 60
    except (IndexError, AttributeError, TypeError, ValueError):
        raise SwitchError('账户登录信息无效，请重新授权。') from None
    if not expired:
        return credentials, data
    with locked(quota.cache_path(account).with_suffix('.lock')):
        quota.request(cfg, account, 'account/read', {'refreshToken': True}, timeout=7)
        fresh = (quota.home_for(account) / 'auth.json').read_bytes()
        updated, renewed_info = parse_login_credentials(fresh)
    if not same_workspace_login(renewed_info, info):
        raise SwitchError('账户登录已改变，请重新打开面板。')
    return fresh, updated


def token_login(data, info):
    if not info['accountId']:
        raise SwitchError('登录缺少账户 ID，请重新授权。')
    return {'type': 'chatgptAuthTokens', 'accessToken': data['tokens']['access_token'],
            'chatgptAccountId': info['accountId'], 'chatgptPlanType': info['plan'].lower() or None}


def period_rows(cfg, time, now=None):
    target = scheduling.target_today({**cfg, 'target_time': time, 'target_times': [time], 'disabled_target_times': []}, now)
    slot = target.isoformat(timespec='minutes')
    legacy = target.astimezone(FIXED_ZONE).strftime('%Y-%m-%dT%H:%M')
    path = wake.ROOT / '.local/state/runs.sqlite3'
    rows = {}
    if path.exists():
        with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True) as db:
            db.row_factory = sqlite3.Row
            for occurrence in (legacy, slot):
                rows.update((row['account'], dict(row)) for row in db.execute('SELECT * FROM runs WHERE occurrence=?', (occurrence,)))
            if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='wake_retries'").fetchone():
                for row in db.execute('''SELECT r.*, t.source_occurrence FROM runs r JOIN wake_retries t
                        ON r.account=t.account AND r.occurrence=t.occurrence
                        WHERE t.parent_occurrence=? ORDER BY r.started,r.rowid''', (slot,)):
                    rows[row['account']] = {**dict(row), 'retried': True}
    return target, rows


def run_folder(row):
    return resolve_run_folder(wake.ROOT / 'work/runs', row.get('log'))


def quota_outcome(account, row):
    folder = run_folder(row)
    if not folder or row.get('status') != 'succeeded':
        return '重置未验证'
    try:
        result = json.loads((folder / 'result.json').read_text())
        before = result.get('quota_before') or {}
        after = result.get('quota_after') or quota.read_cache(account)
        finished = result.get('quota_finished_at') or dt.datetime.fromisoformat(row['finished']).timestamp()
        started = result.get('quota_started_at') or dt.datetime.fromisoformat(row['started']).timestamp()
        if (not before.get('fingerprint') or before['fingerprint'] != after.get('fingerprint')
                or not 0 <= started - before['updatedAt'] <= quota.TTL
                or after.get('error') or not 0 <= after.get('updatedAt', 0) - finished <= 90):
            return '重置未验证'
        old = next(w for w in before['windows'] if w['minutes'] == 300)
        new = next(w for w in after['windows'] if w['minutes'] == 300)
        if old.get('resetsAt') == new.get('resetsAt') and new.get('resetsAt', 0) > finished:
            return '额度窗口未重置'
        if new.get('resetsAt', 0) > old.get('resetsAt', 0):
            return '额度窗口已更新'
    except (OSError, ValueError, KeyError, TypeError, StopIteration):
        pass
    return '重置未验证'


RUN_LABELS = {'succeeded': '已执行', 'failed': '执行失败', 'auth_failed': '登录失败',
              'network_failed': '网络失败', 'quota_failed': '额度不足', 'running': '执行中',
              'unknown': '结果待确认', 'deadline_exceeded': '执行超时', 'skipped': '已跳过'}


def today_status(cfg, now=None):
    now = now or dt.datetime.now(dt.timezone.utc)
    periods = cfg.get('target_times', [cfg['target_time']])
    disabled_times = cfg.get('disabled_target_times', [])
    day_targets = [scheduling.target_today({**cfg, 'target_time': t}, now) for t in periods]
    day_key = day_targets[0].date().isoformat() if day_targets else ''
    due_mask = tuple(now >= t for t in day_targets)
    enabled_accounts = [a for a in cfg['accounts'] if a.get('enabled', True)]
    can_cache = quota.read_cache is _ORIG_QUOTA_READ_CACHE
    cache_key = None
    if can_cache:
        runs_stamp = sqlite_stamp(wake.ROOT / '.local/state/runs.sqlite3')
        quota_stamps = tuple((a['name'], file_stamp(quota.cache_path(a))) for a in enabled_accounts)
        cache_key = (
            str(wake.ROOT), runs_stamp, tuple(periods), tuple(disabled_times),
            cfg['target_timezone'], day_key, due_mask, quota_stamps,
        )
        with _CACHE_LOCK:
            cached = _TODAY_STATUS_CACHE.get(cache_key)
        if cached is not None:
            return {**cached, 'periods': [dict(p) for p in cached['periods']]}
    results = []
    for time, target_dt in zip(periods, day_targets):
        if not scheduling.exists(target_dt):
            result = {'state': 'skipped', 'text': '已跳过', 'details': time + ' · 当地时钟跳过此时段'}
        elif time in disabled_times:
            result = {'state': 'skipped', 'text': '已跳过', 'details': time + ' · 时段已停用'}
        else:
            result = period_status({**cfg, 'target_time': time, 'target_times': [time]}, now)
        results.append({**result, 'time': time})
    enabled = [r for r in results if r['state'] != 'skipped']
    if not enabled_accounts:
        enabled = []
    done = sum(r['state'] == 'succeeded' for r in enabled)
    if not enabled:
        state = 'disabled'
    else:
        state = next((s for s in ['failed', 'unknown', 'running'] if any(r['state'] == s for r in enabled)),
                     'succeeded' if done == len(enabled) else 'partial' if done else 'pending')
    summary = {'state': state, 'text': f'今日完成 {done}/{len(enabled)}', 'completed': done, 'total': len(enabled),
               'details': '按目标时区的今日统计；一个时段的所有启用账户请求成功才计为完成。\n' +
                          '\n\n'.join(r['details'] for r in results), 'periods': results}
    if cache_key is not None:
        with _CACHE_LOCK:
            if len(_TODAY_STATUS_CACHE) >= 16:
                _TODAY_STATUS_CACHE.clear()
            _TODAY_STATUS_CACHE[cache_key] = {**summary, 'periods': [dict(p) for p in summary['periods']]}
    return summary


def period_status(cfg, now=None):
    now = now or dt.datetime.now(dt.timezone.utc)
    names = [a['name'] for a in cfg['accounts'] if a.get('enabled', True)]
    target = scheduling.target_today(cfg, now)
    details = f'{target:%Y-%m-%d} · {cfg["target_timezone"]} · {cfg["target_time"]}'
    def result(state, text, extra=''):
        return {'state': state, 'text': text, 'details': details + ('\n' + extra if extra else '')}
    if not names:
        return result('disabled', '已跳过', '没有启用定时的账户。')
    try:
        target, rows = period_rows(cfg, cfg['target_time'], now)
    except sqlite3.Error:
        return result('unknown', '状态不可用', '暂时无法读取今日执行记录。')
    values = [rows.get(name, {}).get('status') for name in names]
    extra = '\n'.join(f'{name}: {RUN_LABELS.get(rows.get(name, {}).get("status"), "未执行")}' for name in names)
    completed = values.count('succeeded')
    if completed == len(names):
        outcomes = [quota_outcome(a, rows[a['name']]) for a in cfg['accounts'] if a['name'] in names]
        text = '已执行 · 未重置' if '额度窗口未重置' in outcomes else '已执行 · 重试成功' if any(rows[n].get('retried') for n in names) else '已执行'
        return result('succeeded', text, extra + '\n' + '\n'.join(outcomes))
    if 'running' in values:
        return result('running', '执行中', extra)
    failed = next((v for v in values if v not in (None, 'succeeded', 'unknown', 'skipped')), None)
    if failed:
        return result('failed', RUN_LABELS.get(failed, '执行失败'), extra)
    if 'unknown' in values:
        return result('unknown', '结果待确认', extra)
    if 'skipped' in values:
        return result('skipped', '已跳过', extra)
    if completed:
        return result('partial', f'部分完成 {completed}/{len(names)}', extra)
    return result('pending', '未到点' if now < target else '待执行', extra)


def execution_details(time):
    cfg = wake.config()
    if time is not None and time not in cfg.get('target_times', [cfg['target_time']]):
        raise ValueError('未知时段。')
    if time is None:
        rows = {}
        path = wake.ROOT / '.local/state/runs.sqlite3'
        if path.exists():
            with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True) as db:
                db.row_factory = sqlite3.Row
                for account in cfg['accounts']:
                    row = db.execute('SELECT * FROM runs WHERE account=? ORDER BY started DESC LIMIT 1', (account['name'],)).fetchone()
                    if row:
                        rows[account['name']] = dict(row)
        parts = ['各账户最近执行（含手动请求）']
    else:
        target, rows = period_rows(cfg, time)
        parts = [f'{target:%Y-%m-%d %H:%M} · {cfg["target_timezone"]}']
    for account in cfg['accounts']:
        row = rows.get(account['name'])
        parts.append('\n' + (identity(account) or account['name']))
        if not row:
            parts.append('已跳过（当前定时已停用）' if not account.get('enabled', True) or time in cfg.get('disabled_target_times', []) else '尚无执行记录')
            continue
        parts.append('\n'.join(f'{key}: {row.get(key)}' for key in ('occurrence', 'status', 'started', 'finished', 'attempts', 'exit_code')))
        if row.get('retried'):
            parts.append('重试来源：' + row['source_occurrence'] + '（原始记录保留在唤醒记录中）')
        parts.append(quota_outcome(account, row))
        folder = run_folder(row)
        if folder:
            parts.append('日志目录：' + str(folder))
            for name in ('result.json', 'error.txt', 'auth.log', 'network.log', 'attempt-1.jsonl', 'attempt-2.jsonl'):
                path = folder / name
                if path.is_file() and not path.is_symlink():
                    with path.open('rb') as stream:
                        stream.seek(0, 2)
                        size = stream.tell()
                        stream.seek(max(0, size - 32768))
                        content = stream.read(32768).decode('utf-8', errors='replace')
                    parts.append('\n--- ' + name + ('（末尾 32KB）' if size > 32768 else '') + ' ---\n' + content)
    return '\n'.join(parts)


RETRYABLE = {'failed', 'auth_failed', 'network_failed', 'quota_failed', 'deadline_exceeded'}


def wake_action_context(cfg, time=None, now=None):
    now = now or dt.datetime.now(dt.timezone.utc)
    rows, slot = {}, None
    if time is not None:
        if time not in cfg.get('target_times', [cfg['target_time']]):
            raise ValueError('未知时段。')
        target, rows = period_rows(cfg, time, now)
        slot = target.isoformat(timespec='minutes')
    candidates = []
    for account in cfg['accounts']:
        row = rows.get(account['name'], {})
        reason = ''
        if not account.get('enabled', True):
            reason = '账户自动唤醒已关闭'
        elif time in cfg.get('disabled_target_times', []):
            reason = '此时段已停用'
        elif time is not None and target > now:
            reason = '此时段尚未到点'
        elif time is not None and row.get('status') not in RETRYABLE:
            reason = {'succeeded': '已成功，无需重试', 'running': '正在执行，不重复发送请求',
                      'unknown': '结果不确定，不能安全重试', 'skipped': '此任务已跳过'}.get(row.get('status'), '没有可重试的失败记录')
        candidates.append({'account': account, 'source': row, 'reason': reason})
    budget = wake.batch_timeout(cfg, sum(not c['reason'] for c in candidates))
    identity = {'slot': slot, 'budget': budget, 'accounts': [(c['account']['name'], c['account'].get('codex_home'),
                 c['account'].get('enabled', True), c['reason'],
                 {k: c['source'].get(k) for k in ('occurrence', 'status', 'started', 'log')}) for c in candidates]}
    digest = hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()
    return slot, candidates, digest, budget


def fresh_wake_quota(cfg, account):
    """Only a fresh server response can authorize a menu-triggered model request."""
    started = clock.time()
    try:
        quota.refresh_account(cfg, account, force=True)
        sample = quota.read_cache(account)
        if not sample.get('fingerprint') or sample.get('error') or sample.get('updatedAt', 0) < started:
            return False, sample.get('error') or '无法取得本次额度查询结果，未发送请求'
        windows = {w['minutes']: w for w in sample.get('windows', [])}
        if not all(m in windows for m in (300, 10080)):
            return False, '5 小时或每周额度缺失，无法确认可执行条件'
        description = '5 小时剩余 {:.0f}% · 每周剩余 {:.0f}%'.format(
            windows[300]['remainingPercent'], windows[10080]['remainingPercent'])
        if any(windows[m]['remainingPercent'] <= 0 for m in (300, 10080)):
            return False, description + '；服务端额度不足，暂不执行'
        if windows[300].get('resetsAt', 0) and windows[300]['resetsAt'] > clock.time() and windows[300]['remainingPercent'] < 100:
            description += '；当前 5 小时窗口仍在运行，不能仅凭此次请求认定窗口重新开启'
        return True, description
    except (OSError, ValueError, KeyError, TypeError) as error:
        return False, '额度核验未完成，未发送请求：' + str(error)


def wake_action_preview(time=None):
    cfg = wake.config()
    title = time + (' 早间唤醒' if time < '10:00' else ' 午间唤醒' if time < '15:00' else ' 定时唤醒') if time else '手动运行唤醒'
    effective_model, effective_effort = wake.resolve_wake_model(cfg)
    model_note = f'模型 {effective_model or "CLI 默认"} · 推理 {effective_effort}'
    details = [f'只对满足条件的账户发送最小 Codex 请求（{model_note}）；请求成功与额度窗口变化分别核验。']
    checks = []
    show_action = time is None
    token = ''
    budget = None
    try:
        with locked(wake.ROOT / '.local/state/run.lock'):
            slot, candidates, digest, budget = wake_action_context(cfg, time)
            show_action = show_action or any(c['source'].get('status') in RETRYABLE for c in candidates)
            token = make_action_token(digest, bool(time))
            with ThreadPoolExecutor(max_workers=min(4, max(1, len(candidates)))) as pool:
                quota_checks = list(pool.map(lambda c: fresh_wake_quota(cfg, c['account']) if not c['reason'] else (False, ''), candidates)) if candidates else []
            for candidate, (allowed, quota_note) in zip(candidates, quota_checks):
                account, reason = candidate['account'], candidate['reason']
                checks.append({'name': account['name'], 'eligible': allowed, 'reason': reason or quota_note})
                details.append((identity(account) or account['name']) + '\n' + (reason or quota_note))
    except BlockingIOError:
        details.append('已有唤醒任务正在执行，请等待结束后再查看条件。')
    if time:
        state_text = '此时段已停用' if time in cfg.get('disabled_target_times', []) else period_status({**cfg, 'target_time': time, 'target_times': [time]})['text']
        details.insert(0, state_text)
        details.append('\n执行详情与失败原因\n' + execution_details(time))
    else:
        details.append('\n手动运行用于测试或按需发送请求，不计入今日定时时段。不会保证重开额度窗口。')
    return {'title': title, 'time': time, 'token': token, 'canRun': any(c['eligible'] for c in checks),
            'showAction': show_action, 'details': '\n\n'.join(details), 'accounts': checks,
            'executionBudgetSeconds': budget}


def execute_wake_action(time=None, token=None):
    cfg = wake.config()
    state = wake.ROOT / '.local/state'
    results = []
    try:
        with locked(state / 'run.lock'), signals():
            slot, candidates, digest, budget = wake_action_context(cfg, time)
            if not valid_action_token(digest, token, bool(time)):
                return {'title': '未执行唤醒', 'details': '账户或时段记录已变化，请重新打开详情检查条件。', 'sent': 0}
            token = token or make_action_token(digest, False)
            occurrence = 'retry-' + token[:24] if time else 'manual-' + token
            deadline = clock.monotonic() + budget
            for candidate in candidates:
                account, reason = candidate['account'], candidate['reason']
                previous = None
                path = state / 'runs.sqlite3'
                if path.exists():
                    with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True) as db:
                        previous = db.execute('SELECT status FROM runs WHERE account=? AND occurrence=?', (account['name'], occurrence)).fetchone()
                if previous:
                    reason = '此操作已有执行记录，不重复发送请求'
                if clock.monotonic() >= deadline:
                    reason = '本次操作已达到总时限，未发送请求'
                allowed, note = fresh_wake_quota(cfg, account) if not reason else (False, '')
                if allowed and clock.monotonic() >= deadline:
                    allowed, note = False, '额度查询后已达到总时限，未发送请求'
                if not allowed:
                    results.append({'name': account['name'], 'status': 'skipped', 'reason': reason or note})
                    continue
                if time:
                    with sqlite3.connect(path) as db:
                        db.execute('''CREATE TABLE IF NOT EXISTS wake_retries(account TEXT,occurrence TEXT,
                                      parent_occurrence TEXT,source_occurrence TEXT,PRIMARY KEY(account,occurrence))''')
                        db.execute('INSERT OR IGNORE INTO wake_retries VALUES(?,?,?,?)',
                                   (account['name'], occurrence, slot, candidate['source']['occurrence']))
                # Reuse the existing claim, authentication, timeout, logging and sleep-protection path.
                with contextlib.redirect_stdout(io.StringIO()):
                    wake.run_locked({**cfg, 'total_timeout_seconds': max(1, int(deadline - clock.monotonic()))}, [account], state, occurrence)
                with sqlite3.connect(path) as db:
                    db.row_factory = sqlite3.Row
                    row = dict(db.execute('SELECT * FROM runs WHERE account=? AND occurrence=?', (account['name'], occurrence)).fetchone())
                if row['status'] == 'succeeded':
                    # Retained evidence compares the fresh preflight sample against the server after completion.
                    fresh_wake_quota(cfg, account)
                results.append({'name': account['name'], 'status': row['status'], 'attempts': row['attempts'],
                                'quotaOutcome': quota_outcome(account, row), 'reason': note})
    except BlockingIOError:
        return {'title': '未执行唤醒', 'details': '已有唤醒任务正在执行，未发送重复请求。', 'sent': 0}
    sent = sum(r.get('attempts', 0) for r in results)
    lines = ['请求结果与服务端额度观察分别记录；已发送请求不代表窗口重新开启。']
    labels = {a['name']: identity(a) or a['name'] for a in cfg['accounts']}
    for result in results:
        lines.append(labels[result['name']] + '：' + RUN_LABELS.get(result['status'], result['status']) + '\n' +
                     result.get('reason', '') + '\n' + result.get('quotaOutcome', '未发送请求'))
    return {'title': '重试唤醒结果' if time else '手动唤醒结果', 'details': '\n\n'.join(lines), 'sent': sent, 'accounts': results}


def wake_records():
    path = wake.ROOT / '.local/state/runs.sqlite3'
    parts = ['最近 30 条唤醒记录（含定时、重试及手动执行）']
    account_labels = {}
    with contextlib.suppress(OSError, ValueError):
        names = {}
        with contextlib.suppress(OSError, ValueError):
            names = read_display_names()
        for account in display_accounts(wake.config()):
            label = names.get(account['name']) or identity(account) or account['name']
            account_labels[account['name']] = label
    if path.exists():
        with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True) as db:
            db.row_factory = sqlite3.Row
            for row in db.execute('SELECT * FROM runs ORDER BY started DESC,rowid DESC LIMIT 30'):
                kind = '手动' if row['occurrence'].startswith('manual-') else '重试' if row['occurrence'].startswith('retry-') else '定时'
                account_id = row['account']
                label = account_labels.get(account_id)
                display = f'{label} ({account_id})' if label and label != account_id else account_id
                parts.append(f'{row["started"]} · {display} · {kind} · {RUN_LABELS.get(row["status"], row["status"])}\n{row["occurrence"]}')
    if len(parts) == 1:
        parts.append('暂无执行记录。')
    parts.append('\n各账户最近执行详情\n' + execution_details(None))
    return '\n\n'.join(parts)


def connection_probe_models(connection):
    models = cc_switch_models.available_models(connection['url'])
    if not models:
        models = emerald_health._saved_api_catalog_models(wake.ROOT, connection['name'])
    if not models:
        fallback = emerald_health._codex_config_model(connection['url'])
        if fallback:
            models = [{'id': fallback[0], 'reasoningLevels': list(fallback[1])}]
    return models


def codex_wake_model_summary(cfg):
    models = wake.available_codex_models(cfg=cfg)
    summary_key = (
        cfg.get('codex_wake_model'),
        cfg.get('codex_wake_reasoning_effort'),
        tuple((item['slug'], item['displayName'], tuple(item['efforts']), item.get('priority')) for item in models),
    )
    with _CACHE_LOCK:
        cached = _WAKE_MODEL_SUMMARY_CACHE.get(summary_key)
    if cached is not None:
        return dict(cached)
    effective_model, effective_effort = wake.resolve_wake_model(cfg, models=models)
    recommended_entry = wake.lightest_codex_model(models)
    recommended_model = recommended_entry['slug'] if recommended_entry else None
    recommended_effort = wake.lowest_reasoning_effort(recommended_entry)
    result = {
        'codexWakeModel': cfg.get('codex_wake_model'),
        'codexWakeReasoningEffort': cfg.get('codex_wake_reasoning_effort'),
        'effectiveCodexWakeModel': effective_model,
        'effectiveCodexWakeReasoningEffort': effective_effort,
        'recommendedCodexWakeModel': recommended_model,
        'recommendedCodexWakeReasoningEffort': recommended_effort,
        'codexWakeModels': [
            {
                'slug': item['slug'],
                'displayName': item['displayName'],
                'description': item['description'],
                'efforts': item['efforts'],
                'recommendedEffort': wake.lowest_reasoning_effort(item),
                'isRecommended': item['slug'] == recommended_model,
            }
            for item in models
        ],
    }
    with _CACHE_LOCK:
        if len(_WAKE_MODEL_SUMMARY_CACHE) >= 8:
            _WAKE_MODEL_SUMMARY_CACHE.clear()
        _WAKE_MODEL_SUMMARY_CACHE[summary_key] = result
    return dict(result)


def set_codex_wake_model(model='', effort=''):
    cleaned_model = str(model or '').strip()
    cleaned_effort = str(effort or '').strip().lower()
    if cleaned_effort and cleaned_effort not in wake.VALID_WAKE_REASONING_EFFORTS:
        raise ValueError(f'不支持的 Codex 推理强度：{cleaned_effort}')
    with locked(wake.ROOT / '.local/state/config.lock'):
        local_path = wake.ROOT / 'config/local.json'
        extra = json.loads(local_path.read_text()) if local_path.exists() else {}
        if cleaned_model:
            extra['codex_wake_model'] = cleaned_model
        else:
            extra.pop('codex_wake_model', None)
        if cleaned_effort:
            extra['codex_wake_reasoning_effort'] = cleaned_effort
        else:
            extra.pop('codex_wake_reasoning_effort', None)
        wake.atomic_write(local_path, (json.dumps(extra, indent=2) + '\n').encode())
    fresh_cfg = wake.config()
    return codex_wake_model_summary(fresh_cfg)


def _daily_agent_loaded():
    if subprocess.run is not _ORIG_SUBPROCESS_RUN:
        agent = subprocess.run(['/bin/launchctl', 'print', f'gui/{os.getuid()}/{wake.LABEL}'],
                               capture_output=True, timeout=5)
        return agent.returncode == 0
    plist_path = wake.daily_agent_path()
    key = (wake.LABEL, file_stamp(plist_path))
    now_mono = clock.monotonic()
    with _CACHE_LOCK:
        cached = _LAUNCHCTL_CACHE.get(key)
    if cached is not None and now_mono < cached[0]:
        return cached[1]
    agent = subprocess.run(['/bin/launchctl', 'print', f'gui/{os.getuid()}/{wake.LABEL}'],
                           capture_output=True, timeout=5)
    loaded = agent.returncode == 0
    with _CACHE_LOCK:
        if len(_LAUNCHCTL_CACHE) >= 8:
            _LAUNCHCTL_CACHE.clear()
        _LAUNCHCTL_CACHE[key] = (now_mono + 10.0, loaded)
    return loaded


def _latest_runs_map(account_names):
    if not account_names:
        return {}
    path = wake.ROOT / '.local/state/runs.sqlite3'
    stamp = sqlite_stamp(path)
    if stamp[0] is None:
        return {}
    key = (str(path), stamp, tuple(account_names))
    with _CACHE_LOCK:
        cached = _LATEST_RUNS_CACHE.get(key)
    if cached is not None:
        return dict(cached)
    latest_runs = {}
    try:
        with sqlite3.connect(f'{path.as_uri()}?mode=ro', uri=True) as db:
            for name in account_names:
                latest_runs[name] = db.execute(
                    'SELECT status,finished,started FROM runs WHERE account=? '
                    'ORDER BY started DESC,rowid DESC LIMIT 1', (name,),
                ).fetchone()
    except sqlite3.Error:
        return {}
    with _CACHE_LOCK:
        if len(_LATEST_RUNS_CACHE) >= 8:
            _LATEST_RUNS_CACHE.clear()
        _LATEST_RUNS_CACHE[key] = dict(latest_runs)
    return latest_runs


def status():
    cfg = wake.config()
    banked_resets = BankedResetService(account_info)
    target_display = scheduling.display(cfg)
    lines = [f'已配置 {len(cfg["accounts"])} 个定时请求账户',
             target_display]
    lines.append('自动任务已加载' if _daily_agent_loaded() else '自动任务未加载')
    latest_runs = _latest_runs_map([account['name'] for account in cfg['accounts']])
    cards = []
    configured_homes = set()
    all_accounts = list(cfg['accounts'])
    all_homes = {quota.home_for(account) for account in all_accounts}
    run_labels = {'succeeded': '成功', 'network_failed': '网络失败',
                  'auth_failed': '登录失败', 'running': '执行中', 'unknown': '结果待确认'}
    for account in cfg['accounts']:
        name = account['name']
        info = account_info(account)
        email = info.get('email') if identity is _ORIG_IDENTITY else identity(account)
        configured_homes.add(account.get('codex_home'))
        cards.append({'email': email or '登录身份待确认', 'state': '已启用每日请求' if account['enabled'] else '已停用', 'plan': info.get('plan', ''), 'active': account['enabled'], 'name': name, 'quota': quota.snapshot(account)})
        cards[-1]['bankedReset'] = banked_resets.snapshot(account)
        cards[-1]['accountID'] = info.get('accountId')
        lines.append(f'已配置账户：{email or "登录身份待确认"}')
        if not account.get('codex_home'):
            lines.append('  跟随 CLI 当前登录账户（default）')
        else:
            lines.append(f'  独立登录账户（{name}）')
        row = latest_runs.get(name)
        lines.append(f'  最近执行：{run_labels.get(row[0], row[0])} · {row[1] or row[2]}' if row else '  尚无执行记录')
    auth_accounts = authorized_accounts()
    for account in auth_accounts:
        resolved_home = quota.home_for(account)
        if resolved_home not in all_homes:
            all_accounts.append(account)
            all_homes.add(resolved_home)
        if str(resolved_home) in configured_homes:
            continue
        info = account_info(account)
        email = info.get('email') if identity is _ORIG_IDENTITY else identity(account)
        cards.append({'email': email, 'state': '已授权 · 待启用每日请求', 'plan': info.get('plan', ''), 'active': False, 'name': account['name'], 'quota': quota.snapshot(account)})
        cards[-1]['bankedReset'] = banked_resets.snapshot(account)
        cards[-1]['accountID'] = info.get('accountId')
    try:
        display_names = read_display_names()
    except (OSError, ValueError):
        display_names = {}  # Optional UI metadata must not disable account controls.
    for card in cards:
        card['displayName'] = display_names.get(card['name']) or None
    try:
        connections = api_connections.list_connections(wake.ROOT)
        for connection in connections:
            with contextlib.suppress(OSError, ValueError, sqlite3.Error):
                models = connection_probe_models(connection)
                if models:
                    connection['availableProbeModels'] = models
    except (OSError, ValueError):
        # A read failure is not an authoritative empty list for monitor preferences.
        connections = None
    power = power_schedule.sync(cfg, backoff_seconds=3600)
    try:
        agy_status = agy_wake.ui_snapshot(wake.ROOT, cfg)
    except (OSError, ValueError, sqlite3.Error):
        agy_status = {'enabled': False, 'onlySlot': None, 'targets': [], 'today': None}
    return {'target': target_display, 'powerMessage': '' if power['synced'] else power['message'], 'lines': lines, 'accounts': [a['name'] for a in cfg['accounts']],
            'cards': cards, 'apiConnections': connections, 'canAddChatGPT': len(auth_accounts) < wake.MAX_ACCOUNTS,
            'launchAtLogin': login_startup.configured(), 'today': today_status(cfg),
            'agyWake': agy_status,
            'targetTime': cfg['target_time'], 'targetTimezone': cfg['target_timezone'],
            'targetTimes': cfg.get('target_times', [cfg['target_time']]),
            'disabledTargetTimes': cfg.get('disabled_target_times', []),
            **codex_wake_model_summary(cfg),
            **current_account(all_accounts)}


def authorized_accounts():
    folder = wake.ROOT / '.local/accounts'
    folder_stamp = file_stamp(folder)
    if folder_stamp is None:
        return []
    use_cache = identity is _ORIG_IDENTITY and account_info is _ORIG_ACCOUNT_INFO
    if use_cache:
        cache_key = (str(folder), folder_stamp)
        with _CACHE_LOCK:
            cached = _AUTH_ACCOUNTS_CACHE.get(cache_key)
        if cached is not None:
            entries, result = cached
            if all(file_stamp(authz) == st_authz and file_stamp(auth) == st_auth
                   for authz, st_authz, auth, st_auth in entries):
                return [dict(a) for a in result]
    accounts = []
    entries = []
    if folder.exists():
        for home in sorted(folder.iterdir()):
            if home.is_dir():
                authz_path = home / 'authorized.json'
                st_authz = file_stamp(authz_path)
                auth_path = home / 'auth.json'
                st_auth = file_stamp(auth_path)
                entries.append((str(authz_path), st_authz, str(auth_path), st_auth))
                if st_authz is not None:
                    account = {'name': home.name, 'codex_home': str(home.relative_to(wake.ROOT))}
                    if identity(account):
                        accounts.append(account)
    if use_cache:
        with _CACHE_LOCK:
            if len(_AUTH_ACCOUNTS_CACHE) >= 8:
                _AUTH_ACCOUNTS_CACHE.clear()
            _AUTH_ACCOUNTS_CACHE[(str(folder), folder_stamp)] = (tuple(entries), tuple(dict(a) for a in accounts))
    return accounts


@contextlib.contextmanager
def _locked_wait(path, timeout=10.0, interval=0.05):
    deadline = clock.monotonic() + timeout
    while True:
        try:
            with locked(path):
                yield
                return
        except BlockingIOError:
            if clock.monotonic() >= deadline:
                raise
            clock.sleep(min(interval, max(0.0, deadline - clock.monotonic())))


def _update_existing_account_credentials(existing, credentials, info):
    try:
        # Match session_bridge.refresh_tokens lock order: per-account quota lock -> switch.lock.
        with _locked_wait(quota.cache_path(existing).with_suffix('.lock')), \
                _locked_wait(wake.ROOT / '.local/state/switch.lock'):
            wake.atomic_write(quota.home_for(existing) / 'auth.json', credentials)
            default_home = Path.home() / '.codex'
            default_auth = default_home / 'auth.json'
            if default_auth.exists():
                current = account_info({'codex_home': str(default_home)})
                if same_workspace_login(info, current):
                    wake.atomic_write(default_auth, credentials)
    except BlockingIOError:
        raise ValueError('该账户正在刷新额度或切换登录，请稍后重试。') from None


def add_account():
    with locked(wake.ROOT / '.local/state/setup.lock'), tempfile.TemporaryDirectory(dir=wake.ROOT / '.local') as staging:
        accounts = authorized_accounts()
        cfg = wake.config()
        home = Path(staging) / ('account-' + uuid.uuid4().hex[:12])
        home.mkdir(mode=0o700)
        account = {'name': home.name, 'codex_home': str(home)}
        env, flags = wake.auth_environment(account)
        # Codex owns the OAuth browser flow and its localhost callback.
        try:
            result = subprocess.run([wake.binary(cfg), *flags, 'login'], env=env,
                                    stdin=subprocess.DEVNULL, capture_output=True, timeout=600)
        except subprocess.TimeoutExpired:
            raise ValueError('授权等待超时，请点击添加账户重试。') from None
        if result.returncode != 0:
            raise ValueError('账户授权未完成，请检查网络后重试。')
        try:
            credentials = (home / 'auth.json').read_bytes()
            _, info = parse_login_credentials(credentials)
        except (OSError, ValueError, AttributeError, TypeError):
            raise ValueError('授权完成，但未能读取有效的账户登录信息。') from None
        email = info['email']
        if not email:
            raise ValueError('授权完成，但未能读取账户邮箱。')
        matches = matching_accounts(accounts, info)
        if len(matches) > 1:
            raise ValueError('多个已保存账户匹配此登录，无法确定要更新的账户。')
        if matches:
            existing = matches[0]
            _update_existing_account_credentials(existing, credentials, info)
            set_account_enabled(existing['name'], True)
            return f'{email} 已启用。'
        if len(accounts) >= wake.MAX_ACCOUNTS:
            raise ValueError(f'已达到独立账户数量上限（{wake.MAX_ACCOUNTS} 个）。')
        wake.atomic_write(home / 'authorized.json', json.dumps({'email': email}).encode())
        accounts_dir = wake.ROOT / '.local/accounts'
        accounts_dir.mkdir(mode=0o700, exist_ok=True)
        home.rename(accounts_dir / home.name)
        set_account_enabled(account['name'], True)
        return f'已授权并启用 {email}。'


def add_api_connection(stream):
    try:
        payload = stream.read(16385)
        if len(payload) > 16384:
            raise ValueError()
        data = json.loads(payload)
        if not isinstance(data, dict) or not {'url', 'key'} <= data.keys() <= {'url', 'key', 'displayName'}:
            raise ValueError()
    except (TypeError, ValueError):
        raise ValueError('无法读取 API 地址和密钥，请重新输入。') from None
    return api_connections.add(wake.ROOT, data['url'], data['key'], data.get('displayName', ''))


def set_account_enabled(name, enabled):
    with locked(wake.ROOT / '.local/state/config.lock'):
        local = wake.ROOT / 'config/local.json'
        extra = json.loads(local.read_text()) if local.exists() else {}
        accounts = extra.get('accounts', [])
        selected = next((a for a in accounts if a['name'] == name), None)
        if selected is None:
            selected = next((a for a in authorized_accounts() if a['name'] == name), None)
            if selected is None:
                raise ValueError('Unknown authorized account')
            # The default CLI profile is replaced when moving to isolated logins.
            accounts = [a for a in accounts if a.get('codex_home')]
            if len(accounts) >= wake.MAX_ACCOUNTS:
                raise ValueError(f'At most {wake.MAX_ACCOUNTS} configured accounts are supported')
            accounts.append(selected)
        selected['enabled'] = enabled
        for account in accounts:
            account.setdefault('enabled', True)
        extra['accounts'] = accounts
        wake.atomic_write(local, (json.dumps(extra, indent=2) + '\n').encode())
    return '账户已启用。' if enabled else '账户已停用。'


def enable_accounts():
    with locked(wake.ROOT / '.local/state/setup.lock'), locked(wake.ROOT / '.local/state/config.lock'):
        accounts = authorized_accounts()
        if not 1 <= len(accounts) <= wake.MAX_ACCOUNTS:
            raise ValueError('请先添加至少一个账户。')
        local = wake.ROOT / 'config/local.json'
        extra = json.loads(local.read_text()) if local.exists() else {}
        if local.exists():
            backup = wake.ROOT / '.local/backups' / f'accounts-{uuid.uuid4().hex}.json'
            backup.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            backup.write_bytes(local.read_bytes())
            wake._prune_backups(backup.parent)
        for account in accounts:
            account.setdefault('enabled', True)
        extra['accounts'] = accounts
        wake.atomic_write(local, (json.dumps(extra, indent=2) + '\n').encode())
        return '已授权账户已启用每日请求。'


def remove_account(name):
    if not isinstance(name, str) or not re.fullmatch(r'[a-zA-Z0-9_-]{1,40}', name):
        raise ValueError('无效的账户标识。')
    try:
        with locked(wake.ROOT / '.local/state/setup.lock'), locked(wake.ROOT / '.local/state/switch.lock'), locked(wake.ROOT / '.local/state/config.lock'):
            cfg = wake.config()
            all_accounts = display_accounts(cfg)
            target = next((a for a in all_accounts if a['name'] == name), None)
            if target is None:
                raise ValueError('找不到要移除的账户。')
            curr = current_account(all_accounts)
            other_total = len([a for a in all_accounts if a['name'] != name]) + len(api_connections.list_connections(wake.ROOT))
            if not curr.get('currentIsAPI') and curr.get('currentName') == name and other_total > 0:
                raise ValueError('该账号当前正在 Codex 中使用，请先切换到其他账号或 API 后再移除。')

            local = wake.ROOT / 'config/local.json'
            extra = json.loads(local.read_text()) if local.exists() else {}
            if local.exists():
                backup = wake.ROOT / '.local/backups' / f'accounts-{uuid.uuid4().hex}.json'
                backup.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                backup.write_bytes(local.read_bytes())
                wake._prune_backups(backup.parent)
            configured = extra.get('accounts', [])
            extra['accounts'] = [a for a in configured if a.get('name') != name]
            wake.atomic_write(local, (json.dumps(extra, indent=2) + '\n').encode())

            qpath = quota.cache_path(target)
            with contextlib.suppress(OSError):
                qpath.unlink(missing_ok=True)
            with contextlib.suppress(OSError):
                qpath.with_suffix('.lock').unlink(missing_ok=True)
            bpath = wake.ROOT / '.local/banked-resets' / qpath.name
            with contextlib.suppress(OSError):
                bpath.unlink(missing_ok=True)
            with contextlib.suppress(OSError):
                bpath.with_suffix('.redemption.json').unlink(missing_ok=True)

            with locked(wake.ROOT / '.local/state/account-display-names.lock'):
                names_path = wake.ROOT / '.local/state/account-display-names.json'
                if names_path.exists():
                    with contextlib.suppress(OSError, ValueError):
                        names = read_display_names()
                        if name in names:
                            names.pop(name, None)
                            wake.atomic_write(names_path, (json.dumps(names, ensure_ascii=False, indent=2) + '\n').encode())

            marker = wake.ROOT / '.local/state/live-login.json'
            if marker.exists():
                with contextlib.suppress(OSError, ValueError):
                    if json.loads(marker.read_text()).get('name') == name:
                        marker.unlink(missing_ok=True)

            if target.get('codex_home'):
                home = quota.home_for(target)
                accounts_root = (wake.ROOT / '.local/accounts').resolve()
                if home.parent == accounts_root and home.is_dir() and not home.is_symlink():
                    shutil.rmtree(home, ignore_errors=True)
    except BlockingIOError:
        raise ValueError('当前正在执行授权或切换操作，请稍后再试。') from None

    with contextlib.suppress(OSError, ValueError, subprocess.SubprocessError):
        power_schedule.sync(wake.config(), backoff_seconds=3600)
    return status()


def remove_api_connection(name):
    if not isinstance(name, str) or not api_connections.VALID_NAME.fullmatch(name):
        raise ValueError('找不到已保存的 API 连接。')
    try:
        with locked(wake.ROOT / '.local/state/switch.lock'):
            cfg = wake.config()
            all_accounts = display_accounts(cfg)
            apis = api_connections.list_connections(wake.ROOT)
            if not any(c['name'] == name for c in apis):
                raise ValueError('找不到已保存的 API 连接。')
            curr = current_account(all_accounts, require_route=True)
            if curr.get('currentIsAPI') and curr.get('currentName') == name:
                if all_accounts or len(apis) > 1 or live_session.socket_path().exists():
                    raise ValueError('该 API 当前正在 Codex 中使用，请先切换到其他账号或关闭运行中的 Codex 后再移除。')
                home = Path.home() / '.codex'
                saved = saved_chatgpt_provider(wake.ROOT / '.local/state/chatgpt-provider.json')
                try:
                    with config_call(cfg, home) as call:
                        original = codex_routing.read(call)
                        if codex_routing.connection_name(original) != name:
                            raise ValueError('路由已变化')
                        restored = codex_routing.select_chatgpt(
                            call, original, preferred=saved.get('provider'),
                            model_settings=official_model_settings(original, codex_home=home),
                            shared_table=saved.get('sharedTable'),
                        )
                        if not restored['official']:
                            raise ValueError('未确认官方路由')
                except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
                    raise ValueError('无法确认 Codex 已恢复官方路由，已保留 API 连接和密钥。') from error
            api_connections.remove(wake.ROOT, name)
    except BlockingIOError:
        raise ValueError('当前正在切换连接，请稍后再试。') from None
    return status()


DAEMON_ALLOWED_ACTIONS = frozenset({
    'status', 'quota-refresh', 'quota-current', 'api-response-health',
    'wake-records', 'execution-details',
    'agy-wake-records', 'agy-execution-details',
    'usage-stats',
})


class _DaemonParseError(Exception):
    pass


class _SilentArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        raise _DaemonParseError(message)

    def exit(self, status=0, message=None):
        raise _DaemonParseError(message or '')


def build_parser(parser_cls=argparse.ArgumentParser):
    parser = parser_cls()
    parser.add_argument('action', choices=[
        'daemon', 'status', 'api-response-health', 'emerald-check', 'setup', 'add', 'api-add', 'api-rename', 'api-probe-config', 'api-remove',
        'enable', 'login-on', 'login-off', 'account-on', 'account-off', 'account-rename', 'account-remove', 'banked-reset',
        'quota-refresh', 'quota-current', 'account-switch', 'wake-now', 'wake-preview', 'wake-execute',
        'wake-records', 'schedule-set', 'codex-wake-model', 'execution-details', 'usage-stats',
        'agy-wake-toggle', 'agy-wake-model', 'agy-wake-models', 'agy-wake-preview', 'agy-wake-execute', 'agy-wake-records', 'agy-execution-details',
    ])
    parser.add_argument('--account')
    parser.add_argument('--visible-account', action='append', default=[])
    parser.add_argument('--display-name')
    parser.add_argument('--model')
    parser.add_argument('--effort')
    parser.add_argument('--probe-model')
    parser.add_argument('--probe-effort')
    parser.add_argument('--force', action='store_true')
    parser.add_argument('--time')
    parser.add_argument('--disabled')
    parser.add_argument('--token')
    parser.add_argument('--account-id')
    parser.add_argument('--pool')
    parser.add_argument('--enable', action='store_true')
    parser.add_argument('--disable', action='store_true')
    parser.add_argument('--retry', action='store_true')
    parser.add_argument('--incremental', action='store_true')
    parser.add_argument('--cached-cursor', action='store_true')
    parser.add_argument('--days', type=int, default=7)
    parser.add_argument('--json', action='store_true')
    parser.add_argument('--reset-card', choices=['preview', 'confirm'])
    return parser


_DAEMON_PARSER = build_parser(_SilentArgumentParser)


def dispatch_action(args):
    if args.action == 'status':
        return json.dumps(status(), ensure_ascii=False)
    if args.action == 'agy-wake-toggle':
        if args.enable == args.disable:
            raise ValueError('请指定要更新的 Antigravity 自动唤醒启用状态。')
        return json.dumps(
            agy_wake.set_wake_toggle(wake.ROOT, args.account_id or agy_wake.CURRENT_ACCOUNT_ID, args.enable, args.pool),
            ensure_ascii=False,
        )
    if args.action == 'agy-wake-model':
        if not args.pool:
            raise ValueError('请指定要更新的 Antigravity 模型池。')
        return json.dumps(
            agy_wake.set_pool_model(
                wake.ROOT, args.pool, args.model, args.account_id or agy_wake.CURRENT_ACCOUNT_ID,
            ),
            ensure_ascii=False,
        )
    if args.action == 'agy-wake-models':
        agy_wake.refresh_models_cache(wake.ROOT)
        return json.dumps(agy_wake.ui_snapshot(wake.ROOT, wake.config()), ensure_ascii=False)
    if args.action == 'agy-wake-preview':
        return json.dumps(agy_wake.wake_preview(wake.ROOT, wake.config(), args.time), ensure_ascii=False)
    if args.action == 'agy-wake-execute':
        return json.dumps(agy_wake.wake_execute(wake.ROOT, wake.config(), args.time, args.token), ensure_ascii=False)
    if args.action == 'agy-wake-records':
        return agy_wake.wake_records(wake.ROOT, wake.config())
    if args.action == 'agy-execution-details':
        return agy_wake.execution_details(wake.ROOT, wake.config(), args.time)
    if args.action == 'api-response-health':
        connections = api_connections.list_connections(wake.ROOT)
        if args.cached_cursor:
            return json.dumps(api_response_health.read_cached_incremental(wake.ROOT, connections))
        if args.incremental:
            return json.dumps(api_response_health.read_incremental(connections, json.load(sys.stdin)))
        return json.dumps(api_response_health.read_observations(connections))
    if args.action == 'emerald-check':
        return json.dumps(emerald_health.check(wake.ROOT, args.account))
    if args.action == 'banked-reset':
        if args.reset_card == 'preview':
            result = reset_card_action(args.account, args.account_id)
        elif args.reset_card == 'confirm' and args.token:
            result = reset_card_action(args.account, args.account_id, args.token, args.retry)
        else:
            raise ValueError('请先检查卡片并确认使用。')
        return json.dumps(result, ensure_ascii=False)
    if args.action == 'execution-details':
        return execution_details(args.time)
    if args.action == 'usage-stats':
        summary = usage_stats.summarize(days=args.days)
        if args.json:
            return json.dumps(summary, ensure_ascii=False)
        return usage_stats.format_report(summary)
    if args.action == 'wake-records':
        return wake_records()
    if args.action == 'wake-preview':
        return json.dumps(wake_action_preview(args.time), ensure_ascii=False)
    if args.action == 'wake-execute':
        return json.dumps(execute_wake_action(args.time, args.token), ensure_ascii=False)
    if args.action == 'schedule-set':
        return set_wake_time(args.time, args.disabled)
    if args.action == 'codex-wake-model':
        return json.dumps(set_codex_wake_model(args.model or '', args.effort or ''), ensure_ascii=False)
    if args.action == 'wake-now':
        return json.dumps(execute_wake_action(None, args.token), ensure_ascii=False)
    if args.action == 'account-switch':
        return json.dumps(switch_account(args.account), ensure_ascii=False)
    if args.action == 'account-rename':
        return json.dumps(set_account_display_name(args.account, args.display_name), ensure_ascii=False)
    if args.action == 'account-remove':
        return json.dumps(remove_account(args.account), ensure_ascii=False)
    if args.action in ('quota-refresh', 'quota-current'):
        cfg = wake.config()
        refresh_quotas(cfg, force=args.force, current_only=args.action == 'quota-current',
                       visible_accounts=args.visible_account)
        return json.dumps(status(), ensure_ascii=False)
    if args.action in ('account-on', 'account-off'):
        msg = set_account_enabled(args.account, args.action == 'account-on')
        with contextlib.suppress(OSError, ValueError, subprocess.SubprocessError):
            power_schedule.sync(wake.config(), backoff_seconds=3600)
        return msg
    if args.action == 'add':
        return add_account()
    if args.action == 'api-add':
        return json.dumps(add_api_connection(sys.stdin.buffer), ensure_ascii=False)
    if args.action == 'api-rename':
        return json.dumps(api_connections.rename(wake.ROOT, args.account, args.display_name), ensure_ascii=False)
    if args.action == 'api-probe-config':
        return json.dumps(
            api_connections.set_probe_config(wake.ROOT, args.account, args.probe_model or '', args.probe_effort or ''),
            ensure_ascii=False,
        )
    if args.action == 'api-remove':
        return json.dumps(remove_api_connection(args.account), ensure_ascii=False)
    if args.action in ('login-on', 'login-off'):
        return login_startup.set_enabled(args.action == 'login-on')
    if args.action == 'enable':
        return enable_accounts()
    return add_account()  # Keep the old setup command as an alias for portable sign-in.
    return None


def handle_daemon_request(request):
    req_id = request.get('id')
    action = request.get('action')
    arguments = request.get('arguments') or []
    if not isinstance(action, str) or action not in DAEMON_ALLOWED_ACTIONS or not isinstance(arguments, list):
        return {'id': req_id, 'code': 2, 'output': 'Error: 不支持的后台常驻操作。'}
    if action == 'api-response-health' and '--incremental' in arguments:
        return {'id': req_id, 'code': 2, 'output': 'Error: incremental 模式不支持常驻通道。'}
    try:
        if not arguments and action == 'status':
            output = json.dumps(status(), ensure_ascii=False)
            return {'id': req_id, 'code': 0, 'output': output}
        if arguments == ['--cached-cursor'] and action == 'api-response-health':
            connections = api_connections.list_connections(wake.ROOT)
            output = json.dumps(api_response_health.read_cached_incremental(wake.ROOT, connections))
            return {'id': req_id, 'code': 0, 'output': output}
        try:
            args = _DAEMON_PARSER.parse_args([action] + [str(item) for item in arguments])
        except (_DaemonParseError, SystemExit):
            return {'id': req_id, 'code': 2, 'output': 'Error: 无效的后台请求参数。'}
        output = dispatch_action(args)
        return {'id': req_id, 'code': 0, 'output': '' if output is None else str(output)}
    except Cancelled as error:
        return {'id': req_id, 'code': 130, 'output': str(error)}
    except (KeyError, TypeError):
        return {'id': req_id, 'code': 1, 'output': 'Error: 本地状态记录格式无效，请刷新或检查配置。'}
    except (OSError, ValueError, sqlite3.Error, subprocess.SubprocessError) as error:
        return {'id': req_id, 'code': 1, 'output': f'Error: {error}'}


def serve_daemon(stream=None, out=None):
    stream = sys.stdin if stream is None else stream
    out = sys.stdout if out is None else out
    write_lock = threading.Lock()
    live_session.enable_identity_cache(True)
    def _process(request):
        reply = handle_daemon_request(request)
        encoded = json.dumps(reply, ensure_ascii=False) + '\n'
        with write_lock:
            out.write(encoded)
            out.flush()
    try:
        with ThreadPoolExecutor(max_workers=4) as pool:
            futures = []
            for raw in stream:
                line = raw.strip()
                if not line:
                    continue
                try:
                    request = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if not isinstance(request, dict) or 'id' not in request:
                    continue
                futures.append(pool.submit(_process, request))
                if len(futures) >= 32:
                    futures = [f for f in futures if not f.done()]
            for fut in futures:
                fut.result()
    finally:
        live_session.close_cached_clients()


if __name__ == '__main__':
    os.umask(0o077)
    parser = build_parser()
    try:
        args = parser.parse_args()
        with signals():
            if args.action == 'daemon':
                serve_daemon()
            else:
                output = dispatch_action(args)
                if output is not None:
                    print(output)
    except Cancelled as error:
        print(error, file=sys.stderr)
        sys.exit(130)
    except (KeyError, TypeError):
        print('Error: 本地状态记录格式无效，请刷新或检查配置。', file=sys.stderr)
        sys.exit(1)
    except (OSError, ValueError, sqlite3.Error, subprocess.SubprocessError) as error:
        print(f'Error: {error}', file=sys.stderr)
        sys.exit(1)

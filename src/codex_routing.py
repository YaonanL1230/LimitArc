"""Read and change the Codex model provider without replacing user config."""
from pathlib import Path

from api_connections import KEYS_PATH, NAME_PREFIX, VALID_NAME as CONNECTION_NAME, name_for_url


ROUTING_ERROR = '无法确认 Codex 模型提供方，请检查 Codex 配置。'
SHARED_PROVIDER = 'custom'


def read(call):
    result = call('config/read', {'includeLayers': True})
    config = result['config']
    user = next((layer for layer in result.get('layers') or []
                 if layer['name']['type'] == 'user' and not layer['name'].get('profile')), {})
    provider = config.get('model_provider') or 'openai'
    routing = {'provider': provider, 'config': config, 'user': user.get('config', {}),
               'version': user.get('version')}
    routing['official'] = not config.get('openai_base_url') and official_provider(routing, provider)
    return routing


def official_provider(routing, provider):
    if provider == 'openai':
        return True
    if not isinstance(provider, str) or not provider:
        return False
    return official_alias(_provider_table(routing, provider))


def official_alias(table):
    # CC Switch can give OpenAI a custom ID to keep one thread history across providers.
    return (isinstance(table, dict)
            and str(table.get('name', '')).strip().casefold() in ('openai', 'openai official', 'openai 官方')
            and table.get('requires_openai_auth') is True
            and not any(table.get(key) for key in (
                'base_url', 'env_key', 'experimental_bearer_token', 'auth',
                'gateway_oauth', 'aws', 'http_headers', 'env_http_headers', 'query_params')))


def _provider_table(routing, provider):
    return (routing.get('config', {}).get('model_providers') or {}).get(provider) or {}


def shared_official_table(routing):
    table = _provider_table(routing, SHARED_PROVIDER)
    user_table = _user_value(routing, 'model_providers.' + SHARED_PROVIDER)
    if (official_alias(table) and official_alias(user_table)
            and not routing.get('config', {}).get('openai_base_url')
            and all(table.get(key) == value for key, value in user_table.items())
            and all(key in user_table or value is None or value is False for key, value in table.items())):
        return user_table
    return None


def connection_name(routing):
    """Return the logical provider for config edits, including a route needing repair."""
    provider = routing['provider']
    if CONNECTION_NAME.fullmatch(provider):
        return provider
    if provider != SHARED_PROVIDER:
        return None
    table = _provider_table(routing, provider)
    try:
        name = name_for_url(table.get('base_url'))
    except ValueError:
        return None
    auth = table.get('auth')
    if not isinstance(auth, dict):
        return None
    args = auth.get('args')
    if (auth.get('command') == '/bin/cat' and isinstance(args, list)
            and len(args) == 1 and isinstance(args[0], str)
            and args[0].endswith(f'/{KEYS_PATH}/{name}.key')
            and not table.get('requires_openai_auth')):
        return name
    return None


def _matches_api(table, path):
    auth = table.get('auth')
    return (table.get('wire_api') == 'responses' and isinstance(auth, dict)
            and auth.get('command') == '/bin/cat' and auth.get('args') == [str(path)]
            and not any(table.get(key) for key in (
                'requires_openai_auth', 'env_key', 'experimental_bearer_token', 'gateway_oauth',
                'aws', 'http_headers', 'env_http_headers', 'query_params')))


def api_identity(routing, root):
    """Verify the effective endpoint and credential source before marking a route active."""
    provider = routing['provider']
    table = _provider_table(routing, provider)
    name = connection_name(routing)
    key_dir = (Path(root) / KEYS_PATH).absolute()
    auth = table.get('auth')
    args = auth.get('args') if isinstance(auth, dict) else None
    referenced = None
    if isinstance(args, list) and len(args) == 1 and isinstance(args[0], str):
        path = Path(args[0])
        if path.parent == key_dir and path.suffix == '.key' and CONNECTION_NAME.fullmatch(path.stem):
            referenced = path.stem
    if name:
        try:
            if name_for_url(table.get('base_url')) != name or not _matches_api(table, key_dir / (name + '.key')):
                name = None
        except ValueError:
            name = None
    return {'officialProvider': False, 'provider': provider, 'connectionName': name, 'referencedKey': referenced}


def select_chatgpt(call, routing, preferred=None, model_settings=None, shared_table=None):
    provider = routing['provider'] if routing['official'] else 'openai'
    if official_provider(routing, preferred):
        provider = preferred
    desired = {}
    if (routing['provider'] == SHARED_PROVIDER and connection_name(routing) and official_alias(shared_table)):
        provider = SHARED_PROVIDER
        desired['model_providers.' + provider] = shared_table
    if model_settings:
        desired.update(model_settings)
    if (routing.get('config') or {}).get('openai_base_url'):
        desired['openai_base_url'] = None
    if not (routing['official'] and routing['provider'] == provider):
        desired['model_provider'] = provider
    if not desired:
        return routing
    return _change(call, routing, desired,
                   lambda updated: updated['official'] and updated['provider'] == provider)


def has_provider_credentials(routing):
    provider = _provider_table(routing, routing['provider'])
    return not provider.get('requires_openai_auth') and any(provider.get(key) for key in (
        'auth', 'env_key', 'experimental_bearer_token', 'gateway_oauth'))


def select_api(call, connection, routing=None, model_settings=None, shared=False, force=False):
    if CONNECTION_NAME.fullmatch(connection['name']) is None:
        raise ValueError(ROUTING_ERROR)
    provider = SHARED_PROVIDER if shared else connection['name']
    routing = routing if routing is not None else read(call)
    if shared and not (shared_official_table(routing)
                       or (routing['provider'] == SHARED_PROVIDER and connection_name(routing))):
        raise ValueError(ROUTING_ERROR)
    table = {'name': connection['host'], 'base_url': connection['url'], 'wire_api': 'responses',
             'auth': {'command': '/bin/cat', 'args': [str(connection['key_path'])]}}

    def verify(updated):
        current = (updated['config'].get('model_providers') or {}).get(provider) or {}
        return (updated['provider'] == provider and not updated['official']
                and current.get('base_url') == table['base_url']
                and _matches_api(current, connection['key_path']))

    desired = {'model_provider': provider, f'model_providers.{provider}': table, **(model_settings or {})}
    return _change(call, routing, desired, verify, force=force)


def restore(call, previous, applied):
    changes = applied.get('changed') or {}
    if not changes:
        return
    current = read(call)
    before = {path: _user_value(previous, path) for path in changes}
    if all(_user_value(current, path) == value for path, value in before.items()):
        return
    if any(_user_value(current, path) != value for path, value in changes.items()):
        raise ValueError('Codex 配置已被其他程序更改，无法安全恢复。')
    _write(call, current, before)


def _user_value(routing, path):
    value = routing.get('user', {})
    for component in path.split('.'):
        if not isinstance(value, dict):
            return None
        value = value.get(component)
    return value


def _write(call, routing, changes):
    if not routing['version']:
        raise ValueError(ROUTING_ERROR)
    result = call('config/batchWrite', {'edits': [
        {'keyPath': path, 'value': value, 'mergeStrategy': 'replace'} for path, value in changes.items()],
        'expectedVersion': routing['version'], 'reloadUserConfig': True})
    if result.get('status') not in ('ok', 'okOverridden'):
        raise ValueError(ROUTING_ERROR)


def _model_setting_matches(updated, key, value):
    config_value = (updated.get('config') or {}).get(key)
    if value is not None:
        return config_value == value
    if key == 'model_catalog_json':
        return config_value is None and _user_value(updated, key) is None
    return _user_value(updated, key) is None


def _change(call, routing, desired, verify, force=False):
    model_settings = {key: value for key, value in desired.items()
                      if key in ('model', 'model_catalog_json', 'model_reasoning_effort')}
    changes = {path: value for path, value in desired.items() if _user_value(routing, path) != value}
    if not changes and not force:
        if not verify(routing):
            raise ValueError(ROUTING_ERROR)
        return routing
    applied = {'changed': changes}
    try:
        _write(call, routing, desired if force else changes)
        updated = read(call)
        if not verify(updated) or any(
                not _model_setting_matches(updated, key, value)
                for key, value in model_settings.items()):
            raise ValueError(ROUTING_ERROR)
    except (OSError, ValueError, KeyError):
        restore(call, routing, applied)
        raise
    return {**updated, **applied}

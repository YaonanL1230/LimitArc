"""One standalone generation probe. Does not start Codex or alter its state."""
import json
import os
from pathlib import Path
import re
import signal
import threading

try:
    import tomllib
except ImportError:
    tomllib = None

import api_connections
import cc_switch_models
from runtime import file_stamp


TIMEOUT = 30
MAX_RESPONSE_BYTES = 256 * 1024
MAX_OUTPUT_TOKENS = 256
_HTTP_MODULES = None
_CACHE_LOCK = threading.Lock()
_CODEX_CONFIG_CACHE = {}
_CATALOG_MODELS_CACHE = {}


def _http_modules():
    global _HTTP_MODULES
    if _HTTP_MODULES is None:
        import http.client
        import socket
        import ssl
        from urllib.error import HTTPError, URLError
        from urllib.request import HTTPRedirectHandler, Request, build_opener

        class NoRedirect(HTTPRedirectHandler):
            def redirect_request(self, req, fp, code, msg, headers, newurl):
                return None

        _HTTP_MODULES = (http.client, socket, ssl, HTTPError, URLError, NoRedirect, Request, build_opener)
    return _HTTP_MODULES


class ProbeDeadline(Exception):
    pass


def _completed(response):
    return isinstance(response, dict) and response.get('status') == 'completed'


def _event_outcome(fields):
    data = b'\n'.join(fields)
    if data == b'[DONE]':
        return False
    event = json.loads(data)
    if not isinstance(event, dict):
        return False
    kind = event.get('type')
    if kind == 'response.completed':
        return _completed(event.get('response'))
    if kind == 'response.incomplete':
        resp = event.get('response')
        if isinstance(resp, dict):
            details = resp.get('incomplete_details')
            if isinstance(details, dict) and details.get('reason') == 'max_output_tokens' and bool(resp.get('output')):
                return True
        return False
    if kind in ('response.failed', 'error'):
        return False
    return None


def _read_completion(response):
    http_client = _http_modules()[0]
    if response.headers.get_content_type() != 'text/event-stream':
        data = response.read(MAX_RESPONSE_BYTES + 1)
        return len(data) <= MAX_RESPONSE_BYTES and _completed(json.loads(data))
    used = 0
    fields = []
    while used < MAX_RESPONSE_BYTES:
        line = response.readline(MAX_RESPONSE_BYTES - used + 1)
        if not line:
            if fields:
                decision = _event_outcome(fields)
                if decision is not None:
                    return decision
            if getattr(response, 'length', None) not in (None, 0):
                raise http_client.IncompleteRead(b'', response.length)
            break
        if used + len(line) > MAX_RESPONSE_BYTES:
            break
        used += len(line)
        line = line.rstrip(b'\r\n')
        if line.startswith(b'data:'):
            fields.append(line[5:].lstrip(b' '))
        elif not line and fields:
            decision = _event_outcome(fields)
            if decision is not None:
                return decision
            fields.clear()
    return False


def _result(outcome, status=None):
    return {'outcome': outcome, 'httpStatus': status}


def _http_outcome(status):
    if status in (401, 403, 407):
        return 'access'
    if status == 429:
        return 'limited'
    if status == 400:
        return 'incompatible'
    if status == 408:
        return 'timeout'
    if status == 504:
        return 'gatewayTimeout'
    if 500 <= status < 600:
        return 'upstreamError'
    return 'requestError'


def _transport_error(error):
    _, socket, ssl, *_ = _http_modules()
    if isinstance(error, (TimeoutError, socket.timeout)):
        return 'timeout'
    if isinstance(error, socket.gaierror):
        return 'dns'
    if isinstance(error, ssl.SSLError):
        return 'timeout' if 'timed out' in str(error).lower() else 'tls'
    return 'connection'


_ROOT_SETTING = re.compile(
    r"""^\s*(model|model_provider|model_catalog_json|base_url)\s*=\s*(?:"([^"\\]+)"|'([^']+)')\s*(?:#.*)?$"""
)
_PROVIDER_HEADER = re.compile(r"""^\s*\[model_providers\.(?:"([^"]+)"|'([^']+)'|([\w-]+))\]\s*(?:#.*)?$""")


def _parse_codex_toml(text):
    fields = {}
    providers = {}
    table = fields
    for line in text.splitlines():
        stripped = line.lstrip()
        if not stripped or stripped.startswith('#'):
            continue
        if stripped.startswith('['):
            header = _PROVIDER_HEADER.fullmatch(line)
            if header:
                name = header[1] or header[2] or header[3]
                table = providers.setdefault(name, {})
            else:
                table = None
        elif table is not None:
            match = _ROOT_SETTING.fullmatch(line)
            if match:
                table[match[1]] = match[2] or match[3]
    provider = fields.get('model_provider')
    raw_url = providers.get(provider, {}).get('base_url') if provider else None
    return fields.get('model'), raw_url, fields.get('model_catalog_json')


def _codex_config_model(base, *, home=None):
    codex_home = (Path(home) / '.codex') if home is not None else Path(
        os.environ.get('CODEX_HOME') or Path.home() / '.codex'
    ).expanduser()
    config_path = codex_home / 'config.toml'
    config_stamp = file_stamp(config_path)
    if config_stamp is None:
        return None
    cache_key = (str(config_path), base, config_stamp)
    with _CACHE_LOCK:
        cached = _CODEX_CONFIG_CACHE.get(cache_key)
    if cached is not None:
        cat_path, cat_stamp, value = cached
        if cat_path is None or file_stamp(cat_path) == cat_stamp:
            return (value[0], list(value[1])) if value is not None else None
    try:
        if not config_path.is_file():
            return None
        text = config_path.read_text(encoding='utf-8')
    except OSError:
        return None

    model = None
    raw_url = None
    catalog_ref = None
    if tomllib is not None:
        try:
            data = tomllib.loads(text)
        except ValueError:
            return None
        provider = data.get('model_provider')
        providers = data.get('model_providers')
        table = providers.get(provider) if isinstance(providers, dict) and isinstance(provider, str) else None
        raw_url = table.get('base_url') if isinstance(table, dict) else None
        model = data.get('model')
        catalog_ref = data.get('model_catalog_json')
    else:
        model, raw_url, catalog_ref = _parse_codex_toml(text)

    if not isinstance(raw_url, str) or not raw_url:
        return None
    try:
        norm_url = api_connections._normalize_url(raw_url)[0]
    except ValueError:
        return None

    if norm_url != base or not isinstance(model, str) or not model.strip():
        with _CACHE_LOCK:
            if len(_CODEX_CONFIG_CACHE) >= 16:
                _CODEX_CONFIG_CACHE.clear()
            _CODEX_CONFIG_CACHE[cache_key] = (None, None, None)
        return None
    model = model.strip()
    levels = []
    catalog_path = None
    catalog_stamp = None
    if isinstance(catalog_ref, str) and catalog_ref:
        catalog_path = Path(catalog_ref).expanduser()
        if not catalog_path.is_absolute():
            catalog_path = codex_home / catalog_path
        catalog_stamp = file_stamp(catalog_path)
        try:
            catalog = json.loads(catalog_path.read_text(encoding='utf-8'))
            models = catalog.get('models') if isinstance(catalog, dict) else None
            if isinstance(models, list):
                entry = next((m for m in models if isinstance(m, dict) and m.get('slug') == model), None)
                raw_levels = entry.get('supported_reasoning_levels') if isinstance(entry, dict) else None
                if isinstance(raw_levels, list):
                    levels = [lv.get('effort') for lv in raw_levels
                              if isinstance(lv, dict) and isinstance(lv.get('effort'), str)]
        except (OSError, ValueError, TypeError):
            pass
    result = (model, list(levels))
    with _CACHE_LOCK:
        if len(_CODEX_CONFIG_CACHE) >= 16:
            _CODEX_CONFIG_CACHE.clear()
        _CODEX_CONFIG_CACHE[cache_key] = (str(catalog_path) if catalog_path is not None else None, catalog_stamp, result)
    return result


def _saved_api_catalog_models(root, name):
    models_dir = Path(root) / '.local/state/api-models'
    dir_stamp = file_stamp(models_dir)
    if dir_stamp is None or not models_dir.is_dir():
        return []
    cache_key = (str(models_dir), name, dir_stamp)
    with _CACHE_LOCK:
        cached = _CATALOG_MODELS_CACHE.get(cache_key)
    if cached is not None:
        return [{'id': o['id'], 'reasoningLevels': list(o['reasoningLevels'])} for o in cached]
    candidates = sorted(
        (p for p in models_dir.glob(f'{name}-*.json') if p.is_file()),
        key=lambda p: p.stat().st_mtime_ns,
        reverse=True,
    )
    found = []
    for path in candidates:
        try:
            data = json.loads(path.read_text(encoding='utf-8'))
        except (OSError, ValueError):
            continue
        raw_models = data.get('models') if isinstance(data, dict) else None
        if not isinstance(raw_models, list):
            continue
        options = []
        seen = set()
        for entry in raw_models:
            if not isinstance(entry, dict):
                continue
            slug = entry.get('slug')
            if not isinstance(slug, str) or not slug or slug in seen:
                continue
            raw_levels = entry.get('supported_reasoning_levels')
            levels = [
                lv.get('effort') for lv in raw_levels
                if isinstance(lv, dict) and isinstance(lv.get('effort'), str) and lv.get('effort')
            ] if isinstance(raw_levels, list) else []
            options.append({'id': slug, 'reasoningLevels': levels})
            seen.add(slug)
        if options:
            found = options
            break
    with _CACHE_LOCK:
        if len(_CATALOG_MODELS_CACHE) >= 16:
            _CATALOG_MODELS_CACHE.clear()
        _CATALOG_MODELS_CACHE[cache_key] = found
    return [{'id': o['id'], 'reasoningLevels': list(o['reasoningLevels'])} for o in found]


def _levels_for_model(root, name, base, model, *, home=None):
    for source in (cc_switch_models.available_models(base, home=home), _saved_api_catalog_models(root, name)):
        for option in source:
            if option['id'] == model:
                return option['reasoningLevels']
    return []


def _deadline(*_):
    raise ProbeDeadline


def check(root, name, *, home=None):
    try:
        connection = api_connections.find(root, name)
        if connection is None:
            return _result('configuration')
        base = connection['url']
        override_model = connection.get('probeModel')
        override_effort = connection.get('probeReasoningEffort')
        if override_model:
            model = override_model
            levels = _levels_for_model(root, name, base, model, home=home)
        else:
            profile = cc_switch_models.saved_model(base, home=home) or _codex_config_model(base, home=home)
            if not profile:
                return _result('configuration')
            model, levels = profile
        key = api_connections.read_key(connection['key_path'])
    except (OSError, ValueError, TypeError, KeyError):
        return _result('configuration')

    http_client, socket, _, HTTPError, URLError, NoRedirect, Request, build_opener = _http_modules()
    payload = {
        'model': model, 'stream': True, 'store': False, 'max_output_tokens': MAX_OUTPUT_TOKENS,
        'input': [{'type': 'message', 'role': 'user',
                   'content': [{'type': 'input_text', 'text': 'Reply only with OK.'}]}],
    }
    effort = override_effort or next((value for value in ('none', 'minimal', 'low') if value in levels), None)
    if effort:
        payload['reasoning'] = {'effort': effort}
    request = Request(base + '/responses', data=json.dumps(payload).encode(), method='POST',
                      headers={'Authorization': f'Bearer {key}', 'Content-Type': 'application/json',
                               'Accept': 'text/event-stream, application/json'})
    # urllib's default ProxyHandler uses proxy environment variables or the
    # macOS HTTP(S) proxy and bypass settings. Redirects and retries are disabled.
    use_alarm = threading.current_thread() is threading.main_thread()
    previous = None
    if use_alarm:
        previous = signal.signal(signal.SIGALRM, _deadline)
        signal.setitimer(signal.ITIMER_REAL, TIMEOUT)
    try:
        with build_opener(NoRedirect()).open(request, timeout=TIMEOUT) as response:
            http_status = response.status
            try:
                completed = _read_completion(response)
            except (ProbeDeadline, TimeoutError, socket.timeout):
                return _result('timeout')
            except (http_client.HTTPException, OSError):
                return _result('stream', http_status)
            except (ValueError, TypeError):
                return _result('requestError', http_status)
            return _result('completed' if completed else 'requestError', http_status)
    except HTTPError as error:
        status = error.code
        error.close()
        return _result(_http_outcome(status), status)
    except (ProbeDeadline, TimeoutError, socket.timeout):
        return _result('timeout')
    except URLError as error:
        return _result(_transport_error(error.reason))
    except (http_client.HTTPException, OSError) as error:
        return _result(_transport_error(error))
    except (ValueError, TypeError):
        return _result('requestError')
    finally:
        if use_alarm:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, previous)

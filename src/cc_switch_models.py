"""Read the catalog CC Switch rendered for a matching Codex API connection."""
from contextlib import closing
import json
from pathlib import Path
import re
import sqlite3
import threading

from api_connections import _normalize_url
from runtime import sqlite_stamp

_DB_CACHE_LOCK = threading.Lock()
_DB_CACHE = {}
_AVAILABLE_CACHE = {}


SETTING = re.compile(
    r"""^\s*(model|model_provider|model_reasoning_effort|base_url)\s*=\s*(?:"([^"\\]+)"|'([^']+)')\s*(?:#.*)?$"""
)
PROVIDER = re.compile(r'^\s*\[model_providers\.([\w-]+)\]\s*(?:#.*)?$')


def _route(config):
    if not isinstance(config, str) or any(delimiter in config for delimiter in ('"""', "'''")):
        return None
    # CC Switch writes these settings as single-line strings in the root and provider table.
    fields = {}
    providers = {}
    table = fields
    for line in config.splitlines():
        if line.lstrip().startswith('['):
            provider = PROVIDER.fullmatch(line)
            table = providers.setdefault(provider[1], {}) if provider else None
        elif table is not None:
            match = SETTING.fullmatch(line)
            if match:
                if match[1] in table:
                    return None
                table[match[1]] = match[2] or match[3]
    url = providers.get(fields.get('model_provider'), {}).get('base_url')
    if not url or not fields.get('model'):
        return None
    return fields, _normalize_url(url)[0]


def _load_all_profiles(db_path):
    stamp = sqlite_stamp(db_path)
    if stamp[0] is None:
        return {}
    key = (str(db_path), stamp)
    with _DB_CACHE_LOCK:
        cached = _DB_CACHE.get(key)
    if cached is not None:
        return cached
    by_url = {}
    with closing(sqlite3.connect(db_path.as_uri() + '?mode=ro', uri=True, timeout=0.2)) as db:
        rows = db.execute("""
            SELECT json_extract(settings_config, '$.config'),
                   json_extract(settings_config, '$.modelCatalog.models')
            FROM providers
            WHERE app_type = 'codex' AND json_valid(settings_config)
        """)
        for config, models in rows:
            try:
                route = _route(config)
                if route:
                    by_url.setdefault(route[1], []).append(
                        (route[0], json.loads(models) if isinstance(models, str) else None)
                    )
            except ValueError:
                continue
    with _DB_CACHE_LOCK:
        if len(_DB_CACHE) >= 8:
            _DB_CACHE.clear()
        _DB_CACHE[key] = by_url
    return by_url


def _saved_profile(db_path, url):
    candidates = _load_all_profiles(db_path).get(url) or []
    if len(candidates) == 1 or (candidates and all(item == candidates[0] for item in candidates[1:])):
        return candidates[0]
    return None


def _matches(source, rendered, model):
    if not isinstance(source, list) or not isinstance(rendered, list):
        return False
    if not all(isinstance(item, dict) for item in source + rendered):
        return False
    ids = [item.get('model') for item in source]
    if not all(isinstance(slug, str) and slug for slug in ids) or len(set(ids)) != len(ids):
        return False
    if model not in ids or ids != [item.get('slug') for item in rendered]:
        return False
    return all(
        isinstance(entry.get('display_name'), str)
        and isinstance(entry.get('supported_reasoning_levels'), list)
        and type(entry.get('context_window')) is int
        and entry['context_window'] > 0
        and ('contextWindow' not in saved or saved['contextWindow'] == entry['context_window'])
        for saved, entry in zip(source, rendered)
    )


def saved_model(url, *, home=None):
    """Read the model for this exact endpoint without using the active Codex catalog."""
    home = (home or Path.home()).absolute()
    try:
        profile = _saved_profile(home / '.cc-switch/cc-switch.db', _normalize_url(url)[0])
        if not profile:
            return None
        fields, models = profile
        model = fields['model']
        entry = next((row for row in models if isinstance(row, dict) and row.get('model') == model), {}) \
            if isinstance(models, list) else {}
        levels = entry.get('reasoningLevels', [])
        return model, levels if isinstance(levels, list) else []
    except (OSError, ValueError, sqlite3.Error):
        return None


def available_models(url, *, home=None):
    """List saved models and supported reasoning efforts for this exact endpoint."""
    home = (home or Path.home()).absolute()
    db_path = home / '.cc-switch/cc-switch.db'
    stamp = sqlite_stamp(db_path)
    if stamp[0] is None:
        return []
    avail_key = (str(db_path), stamp, url)
    with _DB_CACHE_LOCK:
        cached = _AVAILABLE_CACHE.get(avail_key)
    if cached is not None:
        return [{'id': item['id'], 'reasoningLevels': list(item['reasoningLevels'])} for item in cached]
    try:
        profile = _saved_profile(db_path, _normalize_url(url)[0])
        if not profile:
            with _DB_CACHE_LOCK:
                if len(_AVAILABLE_CACHE) >= 32:
                    _AVAILABLE_CACHE.clear()
                _AVAILABLE_CACHE[avail_key] = ()
            return []
        fields, models = profile
        options = []
        seen = set()
        if isinstance(models, list):
            for row in models:
                if not isinstance(row, dict):
                    continue
                slug = row.get('model')
                if not isinstance(slug, str) or not slug or slug in seen:
                    continue
                raw_levels = row.get('reasoningLevels')
                levels = [lv for lv in raw_levels if isinstance(lv, str) and lv] if isinstance(raw_levels, list) else []
                options.append({'id': slug, 'reasoningLevels': levels})
                seen.add(slug)
        default_model = fields.get('model')
        if isinstance(default_model, str) and default_model and default_model not in seen:
            options.insert(0, {'id': default_model, 'reasoningLevels': []})
        with _DB_CACHE_LOCK:
            if len(_AVAILABLE_CACHE) >= 32:
                _AVAILABLE_CACHE.clear()
            _AVAILABLE_CACHE[avail_key] = tuple(
                {'id': item['id'], 'reasoningLevels': tuple(item['reasoningLevels'])} for item in options
            )
        return options
    except (OSError, ValueError, sqlite3.Error):
        return []


def find(url, *, home=None, codex_home=None):
    """Return the matching default model and native catalog, if both are available."""
    home = (home or Path.home()).absolute()
    codex_home = codex_home or home / '.codex'
    try:
        profile = _saved_profile(home / '.cc-switch/cc-switch.db', _normalize_url(url)[0])
        if profile:
            fields, source = profile
            path = codex_home / 'cc-switch-model-catalog.json'
            catalog = json.loads(path.read_text(encoding='utf-8'))
            model = fields['model']
            if isinstance(catalog, dict) and _matches(source, catalog.get('models'), model):
                result = {'model': model, 'catalog': catalog}
                effort = fields.get('model_reasoning_effort')
                levels = next(entry['supported_reasoning_levels'] for entry in catalog['models']
                              if entry['slug'] == model)
                if effort and any(isinstance(level, dict) and level.get('effort') == effort for level in levels):
                    result['model_reasoning_effort'] = effort
                return result
    except (OSError, ValueError, sqlite3.Error):
        return None
    return None

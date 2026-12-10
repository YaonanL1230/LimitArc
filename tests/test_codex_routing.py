import sys
import unittest
from pathlib import Path
from unittest.mock import Mock

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import codex_routing
from api_connections import name_for_url


def config_response(config, version, user=None):
    return {'config': config, 'layers': [
        {'name': {'type': 'user'}, 'version': version, 'config': config if user is None else user}]}


class RoutingTests(unittest.TestCase):
    def test_cc_switch_official_alias_keeps_unified_history(self):
        alias = {'name': 'OpenAI', 'requires_openai_auth': True, 'supports_websockets': True}
        config = {'model_provider': 'custom', 'model_providers': {'custom': alias}}
        call = Mock(return_value=config_response(config, '1'))
        routing = codex_routing.read(call)
        self.assertTrue(routing['official'])
        self.assertIs(codex_routing.select_chatgpt(call, routing), routing)
        call.assert_called_once_with('config/read', {'includeLayers': True})

    def test_restores_saved_official_alias_after_api_selection_or_legacy_switch_back(self):
        alias = {'name': 'OpenAI', 'requires_openai_auth': True, 'supports_websockets': True}
        api = codex_routing.NAME_PREFIX + 'a' * 24
        settings = {'model': 'gpt-test', 'model_providers': {'custom': alias, api: {'name': 'API'}}}
        restored = {**settings, 'model_provider': 'custom'}
        for active in (api, 'openai'):
            with self.subTest(active=active):
                original = {**settings, 'model_provider': active}
                call = Mock(side_effect=[config_response(original, '1'), {'status': 'ok'},
                                         config_response(restored, '2')])
                routing = codex_routing.read(call)
                selected = codex_routing.select_chatgpt(call, routing, preferred='custom')
                self.assertTrue(selected['official'])
                self.assertEqual(selected['provider'], 'custom')
                self.assertEqual(selected['config']['model'], 'gpt-test')
                self.assertEqual(call.call_args_list[1].args[1]['edits'], [
                    {'keyPath': 'model_provider', 'mergeStrategy': 'replace', 'value': 'custom'}])

    def test_rejects_saved_alias_that_now_routes_to_an_external_url(self):
        gateway = {'name': 'OpenAI', 'requires_openai_auth': True, 'base_url': 'https://api.example.test'}
        original = {'model_provider': 'custom', 'model_providers': {'custom': gateway}}
        restored = {**original, 'model_provider': 'openai'}
        call = Mock(side_effect=[config_response(original, '1'), {'status': 'ok'},
                                 config_response(restored, '2')])
        routing = codex_routing.read(call)
        self.assertFalse(codex_routing.official_provider(routing, 'custom'))
        self.assertEqual(codex_routing.select_chatgpt(call, routing, preferred='custom')['provider'], 'openai')

    def test_rolls_back_if_requested_alias_is_overridden_by_another_official_provider(self):
        alias = {'name': 'OpenAI', 'requires_openai_auth': True}
        original = {'model_provider': 'other-api', 'model_providers': {'custom': alias}}
        requested = {**original, 'model_provider': 'custom'}
        overridden = config_response({**original, 'model_provider': 'openai'}, '2', user=requested)
        call = Mock(side_effect=[config_response(original, '1'), {'status': 'okOverridden'}, overridden,
                                 overridden, {'status': 'ok'}])
        with self.assertRaises(ValueError):
            codex_routing.select_chatgpt(call, codex_routing.read(call), preferred='custom')
        self.assertEqual(call.call_args.args[1]['edits'], [
            {'keyPath': 'model_provider', 'mergeStrategy': 'replace', 'value': 'other-api'}])

    def test_restore_changes_only_routing_keys_with_latest_version(self):
        api = {'model_provider': 'custom', 'openai_base_url': 'http://localhost:9000'}
        openai = {'model_provider': 'openai'}
        after_external_edit = {**openai, 'tui': {'notifications': False}}
        call = Mock(side_effect=[config_response(api, '1'), {'status': 'ok'}, config_response(openai, '2'),
                                 config_response(after_external_edit, '3'), {'status': 'ok'}])
        original = codex_routing.read(call)
        self.assertFalse(original['official'])
        selected = codex_routing.select_chatgpt(call, original)
        self.assertTrue(selected['official'])
        write = call.call_args_list[1].args[1]
        self.assertEqual(write['expectedVersion'], '1')
        self.assertEqual({edit['keyPath']: edit['value'] for edit in write['edits']},
                         {'model_provider': 'openai', 'openai_base_url': None})

        codex_routing.restore(call, original, selected)
        method, write = call.call_args.args
        self.assertEqual(method, 'config/batchWrite')
        self.assertEqual(write['expectedVersion'], '3')
        self.assertEqual({edit['keyPath']: edit['value'] for edit in write['edits']}, api)

    def test_rollback_after_effective_config_rejects_provider_change(self):
        before = {'model_provider': 'custom'}
        after = {'model_provider': 'openai'}
        overridden = config_response(before, '2', user=after)
        call = Mock(side_effect=[config_response(before, '1'), {'status': 'okOverridden'}, overridden,
                                 overridden, {'status': 'ok'}])
        with self.assertRaises(ValueError):
            codex_routing.select_chatgpt(call, codex_routing.read(call))
        self.assertEqual(call.call_args.args[1]['edits'], [
            {'keyPath': 'model_provider', 'mergeStrategy': 'replace', 'value': 'custom'}])

    def test_api_profile_writes_key_path_and_uses_responses(self):
        name = codex_routing.NAME_PREFIX + 'a' * 24
        connection = {'name': name, 'host': 'example.test', 'url': 'https://example.test/v1',
                      'key_path': '/private/fixture/key'}
        table = {'name': 'example.test', 'base_url': 'https://example.test/v1', 'wire_api': 'responses',
                 'auth': {'command': '/bin/cat', 'args': ['/private/fixture/key']}}
        after = {'model_provider': name, 'model_providers': {name: table}}
        call = Mock(side_effect=[config_response({}, '1'), {'status': 'ok'}, config_response(after, '2')])
        routing = codex_routing.select_api(call, connection)
        self.assertFalse(routing['official'])
        self.assertEqual(routing['provider'], name)
        self.assertEqual(call.call_args_list[1].args[1]['edits'][1]['value'], table)
        self.assertIs(codex_routing.select_api(call, connection, routing), routing)
        self.assertEqual(call.call_count, 3)
        call.side_effect = [{'status': 'ok'}, config_response(after, '3')]
        reapplied = codex_routing.select_api(call, connection, routing, force=True)
        self.assertEqual(reapplied['changed'], {})
        self.assertEqual(call.call_args_list[3].args[1], {
            'edits': call.call_args_list[1].args[1]['edits'],
            'expectedVersion': '2', 'reloadUserConfig': True,
        })

    def test_shared_provider_migrates_a_saved_api_and_restores_the_openai_table(self):
        url = 'https://example.test/v1'
        name = name_for_url(url)
        path = f'/project/.local/state/api-keys/{name}.key'
        connection = {'name': name, 'host': 'example.test', 'url': url, 'key_path': path}
        alias = {'name': 'OpenAI', 'requires_openai_auth': True, 'supports_websockets': True}
        api = {'name': 'example.test', 'base_url': url, 'wire_api': 'responses',
               'auth': {'command': '/bin/cat', 'args': [path]}}
        legacy = {'model_provider': name, 'model_providers': {'custom': alias, name: api}}
        active = {'model_provider': 'custom', 'model_providers': {'custom': api, name: api}}
        official = {**legacy, 'model_provider': 'custom'}
        call = Mock(side_effect=[config_response(legacy, '1'), {'status': 'ok'}, config_response(active, '2'),
                                 {'status': 'ok'}, config_response(official, '3')])

        routing = codex_routing.select_api(call, connection, shared=True)
        self.assertEqual(routing['provider'], 'custom')
        self.assertEqual(codex_routing.connection_name(routing), name)
        restored = codex_routing.select_chatgpt(call, routing, preferred='custom', shared_table=alias)
        self.assertTrue(restored['official'])
        self.assertEqual(restored['provider'], 'custom')
        self.assertIsNone(codex_routing.connection_name(restored))
        self.assertEqual(call.call_args_list[3].args[1]['edits'], [
            {'keyPath': 'model_providers.custom', 'mergeStrategy': 'replace', 'value': alias}])

    def test_shared_provider_does_not_overwrite_an_unmanaged_gateway(self):
        config = {'model_provider': 'custom', 'model_providers': {'custom': {
            'name': 'Other API', 'base_url': 'https://other.example/v1', 'requires_openai_auth': True}}}
        call = Mock(return_value=config_response(config, '1'))
        with self.assertRaises(ValueError):
            codex_routing.select_api(call, {'name': 'limitarc-api-' + 'a' * 24}, shared=True)
        call.assert_called_once_with('config/read', {'includeLayers': True})

    def test_select_chatgpt_applies_model_settings_even_when_already_official(self):
        config = {'model_provider': 'openai', 'model_catalog_json': '/tmp/cc-switch-model-catalog.json'}
        cleared = {'model_provider': 'openai'}
        call = Mock(side_effect=[config_response(config, '1'), {'status': 'ok'}, config_response(cleared, '2')])
        routing = codex_routing.read(call)
        updated = codex_routing.select_chatgpt(call, routing, model_settings={'model_catalog_json': None})
        self.assertTrue(updated['official'])
        self.assertIsNone(updated['config'].get('model_catalog_json'))
        self.assertEqual(call.call_args_list[1].args[1]['edits'], [
            {'keyPath': 'model_catalog_json', 'mergeStrategy': 'replace', 'value': None}])

    def test_change_rejects_and_rolls_back_when_clearing_model_catalog_fails(self):
        before = {'model_provider': 'openai', 'model_catalog_json': '/tmp/cc-switch-model-catalog.json'}
        after_bad = {'model_provider': 'openai', 'model_catalog_json': '/tmp/cc-switch-model-catalog.json'}
        call = Mock(side_effect=[config_response(before, '1'), {'status': 'ok'},
                                 config_response(after_bad, '2'), config_response(after_bad, '2')])
        with self.assertRaises(ValueError):
            codex_routing.select_chatgpt(call, codex_routing.read(call), model_settings={'model_catalog_json': None})

import io
import json
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import api_connections
import menu_backend
from runtime import locked


class APIConnectionTests(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)
        self.path = self.root / api_connections.STATE_PATH

    def test_preview_checks_for_tasks_before_replacement_and_protects_concurrent_edits(self):
        url = 'https://gateway.example/v1'
        old = api_connections.add(self.root, url, 'first')
        path = Path(api_connections.find(self.root, old['name'])['key_path'])

        def submit(**options):
            form = {'url': 'HTTPS://Gateway.Example/v1/', 'key': 'replacement-key'}
            return menu_backend.add_api_connection(io.BytesIO(json.dumps(form).encode()), **options)

        with patch.object(api_connections.wake, 'ROOT', self.root), patch.object(
                menu_backend.live_session, 'socket_path', return_value=self.root), patch.object(
                menu_backend.live_session, 'Client') as client:
            client.return_value.__enter__.return_value.has_active_thread.return_value = True
            preview = submit(preview=True)
            self.assertTrue(preview['replacing'])
            self.assertEqual(preview['taskStatus'], 'active')
            self.assertNotIn('replacement-key', json.dumps(preview))
            self.assertEqual(path.read_text(), 'first')
            with self.assertRaisesRegex(ValueError, '确认替换'):
                submit()
            client.return_value.__enter__.return_value.has_active_thread.return_value = False
            idle = submit(preview=True)
            self.assertEqual(idle['taskStatus'], 'idle')
            client.return_value.__enter__.return_value.has_active_thread.return_value = True
            with self.assertRaisesRegex(ValueError, '任务状态已变化'):
                submit(revision=idle['revision'])
            self.assertEqual(path.read_text(), 'first')
            api_connections.add(self.root, url, 'updated-elsewhere')
            with self.assertRaisesRegex(ValueError, '已变化'):
                submit(revision=preview['revision'], tasks_confirmed=True)
            self.assertEqual(path.read_text(), 'updated-elsewhere')
            client.side_effect = TimeoutError()
            updated = submit(preview=True)
            self.assertEqual(updated['taskStatus'], 'unknown')
            with self.assertRaisesRegex(ValueError, '任务状态已变化'):
                submit(revision=updated['revision'])
            self.assertEqual(path.read_text(), 'updated-elsewhere')
            submit(revision=updated['revision'], tasks_confirmed=True)
            self.assertEqual(path.read_text(), 'replacement-key')

    def test_drifted_route_is_not_selected_and_its_referenced_key_is_preserved(self):
        saved = api_connections.add(self.root, 'https://one.example/v1', 'first')
        name = saved['name']
        path = api_connections.find(self.root, name)['key_path']
        table = {'base_url': saved['url'], 'wire_api': 'responses',
                 'auth': {'command': '/bin/cat', 'args': [path]}}
        for provider in ('custom', name):
            route = {'provider': provider, 'config': {'model_providers': {provider: table}}}
            def active():
                return menu_backend.codex_routing.api_identity(route, self.root)
            with self.subTest(provider=provider), patch.object(api_connections.wake, 'ROOT', self.root), patch.object(
                    api_connections.wake, 'config', return_value={'accounts': []}), patch.object(
                    menu_backend.live_session, 'identity', side_effect=active), patch.object(Path, 'home', return_value=self.root):
                self.assertEqual(menu_backend.current_account([])['currentName'], name)
                table['base_url'] = 'https://two.example/v1'
                self.assertIsNone(menu_backend.current_account([])['currentName'])
                with self.assertRaisesRegex(ValueError, '仍引用'):
                    menu_backend.remove_api_connection(name)
                self.assertTrue(Path(path).exists())
                table['base_url'] = saved['url']
                table['auth']['args'] = ['/other' + path]
                self.assertIsNone(menu_backend.current_account([])['currentName'])
                table['auth']['args'] = [path]

    def test_api_keys_are_private_and_same_url_updates_the_connection(self):
        self.assertEqual(api_connections.list_connections(self.root), [])
        public = api_connections.add(self.root, ' HTTPS://API.Example.test:8443/private/v1/// ', 'old-key')
        self.assertTrue(public['name'].startswith(api_connections.NAME_PREFIX))
        self.assertEqual(public, {'name': public['name'], 'host': 'api.example.test:8443',
                                  'url': 'https://api.example.test:8443/private/v1',
                                  'healthRevision': public['healthRevision']})
        updated = api_connections.add(self.root, 'https://api.example.test:8443/private/v1', 'new-key')
        self.assertNotEqual(updated['healthRevision'], public['healthRevision'])
        self.assertEqual(updated, {**public, 'healthRevision': updated['healthRevision']})
        self.assertEqual(api_connections.list_connections(self.root), [updated])
        key_path = self.root / api_connections.KEYS_PATH / (public['name'] + '.key')
        self.assertEqual(api_connections.find(self.root, public['name']), {
            **{field: value for field, value in public.items() if field != 'healthRevision'},
            'key_path': str(key_path),
        })
        self.assertIsNone(api_connections.find(self.root, 'unknown'))
        self.assertEqual(key_path.read_bytes(), b'new-key')
        self.assertEqual(stat.S_IMODE(key_path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(key_path.parent.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        self.assertNotIn('new-key', self.path.read_text())

    def test_display_name_can_rename_legacy_profile_and_survives_key_updates(self):
        url = 'https://gateway.example:8443/v1'
        unnamed = api_connections.add(self.root, url, 'old-key')
        name = unnamed['name']
        self.assertEqual(json.loads(self.path.read_text()), {name: url})
        renamed = api_connections.rename(self.root, name, ' Emerald API ')
        self.assertEqual(renamed, {**unnamed, 'displayName': 'Emerald API'})
        updated = api_connections.add(self.root, url, 'new-key')
        self.assertEqual(updated, {**renamed, 'healthRevision': updated['healthRevision']})
        self.assertNotEqual(renamed['healthRevision'], updated['healthRevision'])
        with self.assertRaises(ValueError):
            api_connections.rename(self.root, name, 'new\nline')
        self.assertEqual(api_connections.list_connections(self.root), [updated])
        self.assertEqual(api_connections.rename(self.root, name, ''),
                         {**unnamed, 'healthRevision': updated['healthRevision']})
        self.assertEqual(Path(api_connections.find(self.root, name)['key_path']).read_text(), 'new-key')

    def test_http_loopback_and_distinct_base_paths(self):
        first = api_connections.add(self.root, 'http://[0:0:0:0:0:0:0:1]:8080/v1/', 'fixture')
        second = api_connections.add(self.root, 'http://[::1]:8080/alternate/v1', 'fixture')
        third = api_connections.add(self.root, 'http://localhost:8080/v1', 'fixture')
        self.assertEqual(first['host'], '[::1]:8080')
        self.assertNotEqual(first['name'], second['name'])
        self.assertEqual(api_connections.list_connections(self.root), [first, second, third])

    def test_invalid_inputs_are_rejected_without_writing_or_exposing_keys(self):
        for url in (
            None, '', 'api.example.test', 'ftp://api.example.test', 'https:///v1',
            'https://user:password@api.example.test/v1', 'https://api.example.test/v1?',
            'https://api.example.test/v1#', 'https://api.example.test/v 1',
            'https://api.example.test/\t/v1', 'https://api.example.test:65536',
            'https://api.example.test:', 'https://api.example.test:0',
            'https://api.example.test\\b', 'https://[::1]outside/v1',
            'https://-api.example.test', 'https://example..test',
        ):
            with self.subTest(url=url):
                with self.assertRaises(ValueError) as error:
                    api_connections.add(self.root, url, 'hidden-key')
                self.assertNotIn('hidden-key', str(error.exception))
                self.assertNotIn('user:password', str(error.exception))

        for key in ('', 'embedded space', 'trailing-newline\n', 'invisible-\u200b-key',
                    'accent-\u00e9-key', 'emoji-\U0001f511-key', 'x' * 4097):
            with self.assertRaises(ValueError):
                api_connections.add(self.root, 'https://api.example.test/v1', key)
        self.assertFalse(self.path.exists())

    def test_remote_http_cannot_be_saved_or_selected_but_legacy_metadata_is_readable(self):
        url = 'http://api.example.test/v1'
        with self.assertRaisesRegex(ValueError, 'HTTPS'):
            api_connections.add(self.root, url, 'fixture-key')
        self.assertFalse(self.path.exists())
        name = api_connections.name_for_url(url)
        self.path.parent.mkdir(parents=True)
        self.path.write_text(json.dumps({name: url}))
        self.assertEqual(api_connections.list_connections(self.root)[0]['name'], name)
        with self.assertRaisesRegex(ValueError, 'HTTPS'):
            api_connections.find(self.root, name)

    def test_invalid_replacement_keeps_saved_credential_and_revision(self):
        url = 'https://api.example.test/v1'
        key = 'opaque.token_1/2+=~'
        original = api_connections.add(self.root, url, key)
        with self.assertRaises(ValueError):
            api_connections.add(self.root, url, 'new-key-\u00e9')
        self.assertEqual(api_connections.list_connections(self.root), [original])
        path = Path(api_connections.find(self.root, original['name'])['key_path'])
        self.assertEqual(api_connections.read_key(path), key)
        path.write_bytes(key.encode() + b'\r\n')
        self.assertEqual(api_connections.read_key(path), key)

    def test_busy_or_invalid_state_is_preserved(self):
        profile = api_connections.add(self.root, 'https://api.example.test/v1', 'fixture-key')
        with locked(self.path.with_suffix('.lock')):
            with self.assertRaises(ValueError):
                api_connections.add(self.root, 'https://api.example.test/v1', 'other-key')
        stored = api_connections.find(self.root, profile['name'])
        self.assertEqual(Path(stored['key_path']).read_text(), 'fixture-key')

        invalid = json.dumps({'invalid-name': 'https://api.example.test/credential-like-path'})
        self.path.write_text(invalid)
        with self.assertRaises(ValueError) as error:
            api_connections.add(self.root, 'https://api.example.test/v1', 'other-key')
        self.assertEqual(self.path.read_text(), invalid)
        self.assertNotIn('credential-like-path', str(error.exception))

    def test_new_key_is_rolled_back_if_profile_cannot_be_saved(self):
        atomic_write = api_connections.wake.atomic_write

        def fail_registry_write(path, data):
            if path == self.path:
                raise OSError
            atomic_write(path, data)

        with patch.object(api_connections.wake, 'atomic_write', side_effect=fail_registry_write):
            with self.assertRaises(OSError):
                api_connections.add(self.root, 'https://api.example.test/v1', 'fixture-key')
        self.assertEqual(list((self.root / api_connections.KEYS_PATH).iterdir()), [])
        self.assertFalse(self.path.exists())

    def test_probe_config_updates_revision_survives_edits_and_clears_cleanly(self):
        url = 'https://gateway.example:8443/v1'
        base = api_connections.add(self.root, url, 'old-key')
        name = base['name']

        configured = api_connections.set_probe_config(self.root, name, ' gpt-6.1-terra ', ' LOW ')
        self.assertEqual(configured['probeModel'], 'gpt-6.1-terra')
        self.assertEqual(configured['probeReasoningEffort'], 'low')
        self.assertNotEqual(configured['healthRevision'], base['healthRevision'])
        self.assertEqual(api_connections.find(self.root, name)['probeModel'], 'gpt-6.1-terra')
        self.assertEqual(api_connections.find(self.root, name)['probeReasoningEffort'], 'low')

        renamed = api_connections.rename(self.root, name, 'Emerald API')
        self.assertEqual(renamed['probeModel'], 'gpt-6.1-terra')
        self.assertEqual(renamed['probeReasoningEffort'], 'low')

        rekeyed = api_connections.add(self.root, url, 'new-key')
        self.assertEqual(rekeyed['probeModel'], 'gpt-6.1-terra')
        self.assertEqual(rekeyed['probeReasoningEffort'], 'low')

        with self.assertRaises(ValueError):
            api_connections.set_probe_config(self.root, name, 'bad model', 'low')
        with self.assertRaises(ValueError):
            api_connections.set_probe_config(self.root, name, 'gpt-6.1-terra', 'invalid')

        api_connections.rename(self.root, name, '')
        cleared = api_connections.set_probe_config(self.root, name, '', '')
        self.assertNotIn('probeModel', cleared)
        self.assertNotIn('probeReasoningEffort', cleared)
        self.assertEqual(json.loads(self.path.read_text()), {name: url})

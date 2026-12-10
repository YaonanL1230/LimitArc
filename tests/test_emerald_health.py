import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import threading
import time
import unittest
from unittest.mock import patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import api_connections
import emerald_health


class EmeraldProbeTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.attempts = []
        self.status = 200
        self.headers = {'Content-Type': 'text/event-stream'}
        self.body = b'data: {"type":"response.completed","response":{"status":"completed"}}\r\n\r\n'
        self.delay = 0
        fixture = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                fixture.attempts.append((self.path, self.headers['Authorization'], payload))
                time.sleep(fixture.delay)
                try:
                    self.send_response(fixture.status)
                    for name, value in fixture.headers.items():
                        self.send_header(name, value)
                    self.end_headers()
                    self.wfile.write(fixture.body)
                except OSError:
                    pass

            def log_message(self, *_):
                pass

        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, kwargs={'poll_interval': 0.01}, daemon=True).start()
        self.addCleanup(server.shutdown)
        self.base = f'http://127.0.0.1:{server.server_port}/v1'
        self.name = api_connections.add(self.root, self.base, 'fixture-key', 'Emerald API')['name']
        self.profile = 'fixture-model', ['low']

    def check(self, name=None):
        with patch.dict(os.environ, {'no_proxy': '127.0.0.1'}, clear=True), patch.object(
                emerald_health.cc_switch_models, 'saved_model', return_value=self.profile) as find:
            result = emerald_health.check(self.root, name or self.name)
            if result['outcome'] != 'configuration':
                find.assert_called_once_with(self.base, home=None)
            return result

    def test_completed_sends_one_bounded_post_with_saved_model_and_key(self):
        self.assertEqual(self.check()['outcome'], 'completed')
        self.assertEqual(len(self.attempts), 1)
        path, key, payload = self.attempts[0]
        self.assertEqual((path, key), ('/v1/responses', 'Bearer fixture-key'))
        self.assertEqual(payload['model'], 'fixture-model')
        self.assertEqual(payload['max_output_tokens'], 256)
        self.assertEqual(payload['reasoning'], {'effort': 'low'})
        self.assertFalse(payload['store'])

    def test_route_remains_probeable_after_display_name_changes(self):
        api_connections.rename(self.root, self.name, 'Renamed gateway')
        self.assertEqual(api_connections.find(self.root, self.name)['displayName'], 'Renamed gateway')
        self.assertEqual(self.check()['outcome'], 'completed')
        self.assertEqual(len(self.attempts), 1)

    def test_http_200_without_completion_fails_and_next_probe_recovers(self):
        complete = self.body
        self.body = b'data: {"type":"response.incomplete","response":{"status":"incomplete"}}\n\n'
        self.assertEqual(self.check()['outcome'], 'requestError')
        self.body = b'data: [DONE]\n\n'
        self.assertEqual(self.check()['outcome'], 'requestError')
        self.body = complete
        self.assertEqual(self.check()['outcome'], 'completed')
        self.assertEqual(len(self.attempts), 3)

    def test_no_automatic_retry_or_redirect_and_bounded_timeout(self):
        self.status = 307
        self.headers['Location'] = self.base + '/redirect'
        self.assertEqual(self.check()['httpStatus'], 307)
        self.assertEqual(len(self.attempts), 1)
        self.status = 429
        self.assertEqual(self.check(), {'outcome': 'limited', 'httpStatus': 429})
        self.assertEqual(len(self.attempts), 2)
        self.status = 200
        self.delay = 0.3
        with patch.object(emerald_health, 'TIMEOUT', 0.1):
            self.assertEqual(self.check()['outcome'], 'timeout')
        self.assertEqual(len(self.attempts), 3)

    def test_missing_model_or_unrelated_connection_sends_nothing(self):
        self.profile = None
        self.assertEqual(self.check()['outcome'], 'configuration')
        self.assertEqual(self.check('some-other-api')['outcome'], 'configuration')
        self.assertEqual(self.attempts, [])

    def test_local_key_format_failure_is_distinct_from_http_rejection(self):
        path = Path(api_connections.find(self.root, self.name)['key_path'])
        path.write_text('bad-\U0001f511', encoding='utf-8')
        self.assertEqual(self.check(), {'outcome': 'configuration', 'httpStatus': None})
        self.assertEqual(self.attempts, [])
        api_connections.add(self.root, self.base, 'replacement-key')
        for status in (401, 403, 407):
            self.status = status
            self.assertEqual(self.check(), {'outcome': 'access', 'httpStatus': status})
        self.status = 200
        self.assertEqual(self.check()['outcome'], 'completed')
        self.assertEqual([request[1] for request in self.attempts], ['Bearer replacement-key'] * 4)

    def test_sse_stream_without_trailing_blank_line_still_completes(self):
        self.body = b'data: {"type":"response.completed","response":{"status":"completed"}}\r\n'
        self.assertEqual(self.check()['outcome'], 'completed')
        self.body = b'data: {"type":"response.completed","response":{"status":"completed"}}'
        self.assertEqual(self.check()['outcome'], 'completed')

    def test_http_200_non_json_preserves_http_status(self):
        self.headers = {'Content-Type': 'text/html'}
        self.body = b'<html>gateway error</html>'
        self.assertEqual(self.check(), {'outcome': 'requestError', 'httpStatus': 200})

    def test_http_error_categories_distinguish_upstream_gateway_timeout_and_client(self):
        for status, expected in (
            (500, 'upstreamError'),
            (502, 'upstreamError'),
            (503, 'upstreamError'),
            (504, 'gatewayTimeout'),
            (408, 'timeout'),
            (400, 'incompatible'),
        ):
            self.status = status
            self.assertEqual(self.check(), {'outcome': expected, 'httpStatus': status})

    def test_midstream_truncation_reports_stream_without_crashing(self):
        self.headers = {'Content-Type': 'text/event-stream', 'Content-Length': '1024'}
        self.body = b'data: {"type":"response.created"}\n\n'
        self.assertEqual(self.check(), {'outcome': 'stream', 'httpStatus': 200})

    def test_incomplete_only_passes_when_output_hit_max_output_tokens(self):
        self.body = (
            b'data: {"type":"response.incomplete","response":{"status":"incomplete",'
            b'"incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message"}]}}\n\n'
        )
        self.assertEqual(self.check(), {'outcome': 'completed', 'httpStatus': 200})
        self.body = (
            b'data: {"type":"response.incomplete","response":{"status":"incomplete",'
            b'"incomplete_details":{"reason":"max_output_tokens"},"output":[]}}\n\n'
        )
        self.assertEqual(self.check(), {'outcome': 'requestError', 'httpStatus': 200})

    def test_codex_config_fallback_matches_exact_url_and_catalog_levels(self):
        with TemporaryDirectory() as home_dir:
            home = Path(home_dir)
            codex_dir = home / '.codex'
            codex_dir.mkdir()
            catalog = codex_dir / 'catalog.json'
            catalog.write_text(json.dumps({
                'models': [{'slug': 'fallback-model', 'supported_reasoning_levels': [{'effort': 'low'}, {'effort': 'high'}]}]
            }), encoding='utf-8')
            (codex_dir / 'config.toml').write_text(
                f'model = "fallback-model"\n'
                f'model_provider = "emerald"\n'
                f'model_catalog_json = "{catalog}"\n\n'
                f'[model_providers.emerald]\n'
                f'base_url = "{self.base}/"\n',
                encoding='utf-8',
            )
            with patch.dict(os.environ, {'no_proxy': '127.0.0.1'}, clear=True), patch.object(
                    emerald_health.cc_switch_models, 'saved_model', return_value=None):
                result = emerald_health.check(self.root, self.name, home=home)
                self.assertEqual(result, {'outcome': 'completed', 'httpStatus': 200})
                self.assertEqual(self.attempts[-1][2]['model'], 'fallback-model')
                self.assertEqual(self.attempts[-1][2]['reasoning'], {'effort': 'low'})

                # Mismatched URL must still return configuration without sending a request.
                (codex_dir / 'config.toml').write_text(
                    'model = "fallback-model"\nmodel_provider = "emerald"\n\n'
                    '[model_providers.emerald]\nbase_url = "https://other.invalid/v1"\n',
                    encoding='utf-8',
                )
                count_before = len(self.attempts)
                self.assertEqual(emerald_health.check(self.root, self.name, home=home),
                                 {'outcome': 'configuration', 'httpStatus': None})
                self.assertEqual(len(self.attempts), count_before)

    def test_probe_model_and_reasoning_effort_override(self):
        # 1. Explicit probeModel + probeReasoningEffort works even without CC Switch / config default.
        api_connections.set_probe_config(self.root, self.name, 'gpt-6.1-terra', 'low')
        with patch.dict(os.environ, {'no_proxy': '127.0.0.1'}, clear=True), patch.object(
                emerald_health.cc_switch_models, 'saved_model', return_value=None):
            self.assertEqual(emerald_health.check(self.root, self.name), {'outcome': 'completed', 'httpStatus': 200})
        self.assertEqual(self.attempts[-1][2]['model'], 'gpt-6.1-terra')
        self.assertEqual(self.attempts[-1][2]['reasoning'], {'effort': 'low'})

        # 2. Explicit probeModel without effort picks lowest effort from saved api-models catalog.
        models_dir = self.root / '.local/state/api-models'
        models_dir.mkdir(parents=True, exist_ok=True)
        (models_dir / f'{self.name}-{"0" * 64}.json').write_text(json.dumps({
            'models': [{'slug': 'gpt-6.1-terra',
                        'supported_reasoning_levels': [{'effort': 'none'}, {'effort': 'low'}]}]
        }), encoding='utf-8')
        api_connections.set_probe_config(self.root, self.name, 'gpt-6.1-terra', '')
        with patch.dict(os.environ, {'no_proxy': '127.0.0.1'}, clear=True), patch.object(
                emerald_health.cc_switch_models, 'saved_model', return_value=None), patch.object(
                emerald_health.cc_switch_models, 'available_models', return_value=[]):
            self.assertEqual(emerald_health.check(self.root, self.name), {'outcome': 'completed', 'httpStatus': 200})
        self.assertEqual(self.attempts[-1][2]['reasoning'], {'effort': 'none'})

        # 3. Effort override alone applies to default model.
        api_connections.set_probe_config(self.root, self.name, '', 'none')
        self.assertEqual(self.check(), {'outcome': 'completed', 'httpStatus': 200})
        self.assertEqual(self.attempts[-1][2]['model'], 'fixture-model')
        self.assertEqual(self.attempts[-1][2]['reasoning'], {'effort': 'none'})

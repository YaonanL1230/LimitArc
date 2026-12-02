import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import cc_switch_models


class CCSwitchModelTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.catalog = self.home / '.codex/cc-switch-model-catalog.json'
        self.database = self.home / '.cc-switch/cc-switch.db'
        self.catalog.parent.mkdir()
        self.database.parent.mkdir()
        self.db = sqlite3.connect(self.database)
        self.addCleanup(self.db.close)
        self.db.execute('CREATE TABLE providers (app_type TEXT, settings_config TEXT)')
        self.db.commit()

    def save_provider(self, *, url='https://api.example.test/private/v1', model='test-model', app='codex'):
        settings = {
            'config': f'''
model = "{model}"
model_provider = "custom"
model_reasoning_effort = "high"

[model_providers.other]
base_url = "https://another.example.test/v1"

[model_providers.custom]
base_url = "{url}"
''',
            'modelCatalog': {'models': [{'model': 'test-model', 'contextWindow': 1000}]},
            'auth': {'OPENAI_API_KEY': 'cc-switch-key'},
        }
        self.db.execute('INSERT INTO providers VALUES (?, ?)', (app, json.dumps(settings)))
        self.db.commit()

    def write_catalog(self, *, slug='test-model', context_window=1000):
        data = {'models': [{'slug': slug, 'display_name': 'Test model', 'context_window': context_window,
                            'supported_reasoning_levels': [{'effort': 'high', 'description': 'High'}]}]}
        self.catalog.write_text(json.dumps(data))
        return data

    def test_reads_matching_catalog_and_default_from_codex_provider(self):
        self.save_provider(url='https://API.Example.test/private/v1/')
        catalog = self.write_catalog()
        self.db.execute('INSERT INTO providers VALUES (?, ?)', ('codex', 'invalid JSON'))
        self.db.commit()
        result = cc_switch_models.find('https://api.example.test/private/v1', home=self.home)
        self.assertEqual(result, {'model': 'test-model', 'catalog': catalog, 'model_reasoning_effort': 'high'})
        self.assertIsNone(cc_switch_models.find('https://api.example.test/v1', home=self.home))
        self.assertIsNone(cc_switch_models.find('https://another.example.test/v1', home=self.home))

    def test_does_not_use_catalog_from_another_app_or_ambiguous_profile(self):
        self.save_provider(app='claude')
        self.write_catalog()
        url = 'https://api.example.test/private/v1'
        self.assertIsNone(cc_switch_models.find(url, home=self.home))
        self.save_provider()
        self.save_provider(model='ambiguous-model')
        self.assertIsNone(cc_switch_models.find(url, home=self.home))

    def test_ignores_missing_malformed_and_stale_rendered_catalog(self):
        self.save_provider()
        url = 'https://api.example.test/private/v1'
        self.assertIsNone(cc_switch_models.find(url, home=self.home))
        self.catalog.write_text('{bad JSON}')
        self.assertIsNone(cc_switch_models.find(url, home=self.home))
        self.write_catalog(slug='other-model')
        self.assertIsNone(cc_switch_models.find(url, home=self.home))
        self.write_catalog(context_window=2000)
        self.assertIsNone(cc_switch_models.find(url, home=self.home))

    def test_saved_model_does_not_depend_on_current_catalog_or_other_route(self):
        self.save_provider()
        self.save_provider(url='https://api.example.test/other/v1', model='other-model')
        url = 'https://api.example.test/private/v1'
        self.assertEqual(cc_switch_models.saved_model(url, home=self.home), ('test-model', []))
        self.write_catalog(slug='unrelated')
        self.assertEqual(cc_switch_models.saved_model(url, home=self.home), ('test-model', []))
        # Duplicate rows with identical model configuration still resolve cleanly.
        self.save_provider()
        self.assertEqual(cc_switch_models.saved_model(url, home=self.home), ('test-model', []))

    def test_available_models_lists_catalog_and_reasoning_levels(self):
        self.save_provider()
        url = 'https://api.example.test/private/v1'
        self.assertEqual(cc_switch_models.available_models(url, home=self.home), [
            {'id': 'test-model', 'reasoningLevels': []},
        ])
        self.assertEqual(cc_switch_models.available_models('https://missing.example/v1', home=self.home), [])

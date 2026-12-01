from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import install_migration as migration


class MigrationChecks(unittest.TestCase):
    def test_preferences_are_copied_once_and_keep_explicit_clear(self):
        legacy = {'desktopOrbPosition': '{12, 34}', 'cardOpacity': 0.55, 'desktopCardSize': 'small',
                  'monitored_route_id': '', 'emeraldAutomaticHealthEnabled': False, 'unrelated': 8}
        copied = migration.merged_preferences(legacy, {})
        self.assertEqual(copied['desktopOrbPosition'], legacy['desktopOrbPosition'])
        self.assertEqual(copied['cardOpacity'], 0.55)
        self.assertEqual(copied['orbTriggerMode'], 'hover')
        self.assertEqual(copied['monitored_route_id'], '')
        self.assertFalse(copied['emeraldAutomaticHealthEnabled'])
        self.assertNotIn('unrelated', copied)
        self.assertEqual(migration.merged_preferences({'cardOpacity': 1}, copied), copied)
        initialized = migration.merged_preferences(legacy, {'orbTriggerMode': 'click'})
        self.assertEqual(initialized['orbTriggerMode'], 'click')
        self.assertNotIn('desktopOrbPosition', initialized)
        self.assertNotIn('orbTriggerMode', migration.merged_preferences({}, {}))

    def test_migration_identifier_validation(self):
        self.assertEqual(migration.legacy_prefix('org.example.old.menu'), 'org.example.old')
        with self.assertRaises(ValueError):
            migration.legacy_prefix('../../outside')

    def test_agent_replacement_unloads_first_and_recovers_on_bootstrap_failure(self):
        for fail in (False, True):
            with self.subTest(bootstrap_failure=fail), tempfile.TemporaryDirectory() as tmp:
                agents = Path(tmp)
                old, new = 'org.example.old', 'org.example.new'
                old_path = agents / f'{old}.plist'
                new_path = agents / f'{new}.plist'
                program = ['/usr/bin/true']
                old_path.write_bytes(plistlib.dumps({'Label': old, 'ProgramArguments': program}))
                loaded = {old}
                events = []

                def simulate(action, domain, target=None, check=False):
                    if action == 'print':
                        return subprocess.CompletedProcess([], int(domain.rsplit('/', 1)[-1] not in loaded))
                    if action == 'bootout':
                        label = domain.rsplit('/', 1)[-1]
                        loaded.remove(label)
                    else:
                        label = plistlib.loads(Path(target).read_bytes())['Label']
                        if fail and label == new:
                            raise subprocess.CalledProcessError(1, action)
                        self.assertFalse(loaded, 'The old and new job must never coexist')
                        loaded.add(label)
                    events.append((action, label))
                    return subprocess.CompletedProcess([], 0)

                with patch.object(migration, 'launchctl', side_effect=simulate):
                    def replace():
                        return migration.replace_job(agents, 'gui/1000', old, new,
                                                     {'Label': new, 'ProgramArguments': program},
                                                     lambda args: args == program)
                    if fail:
                        with self.assertRaises(subprocess.CalledProcessError):
                            replace()
                    else:
                        self.assertTrue(replace())
                        self.assertFalse(replace())
                self.assertEqual(events, [('bootout', old), ('bootstrap', old if fail else new)])
                self.assertEqual(loaded, {old if fail else new})
                self.assertEqual((old_path.exists(), new_path.exists()), (fail, not fail))

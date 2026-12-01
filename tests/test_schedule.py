import datetime
import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'src'))
spec = importlib.util.spec_from_file_location('calendar_test', Path(__file__).resolve().parents[1] / 'src/test_schedule.py')
schedule = importlib.util.module_from_spec(spec)
spec.loader.exec_module(schedule)


class CalendarTests(unittest.TestCase):
    def test_state_detection(self):
        self.assertIsNone(schedule.completion('runs = 0\nlast exit code = (never exited)'))
        self.assertIsNone(schedule.completion('state = running\nruns = 1\nlast exit code = 0'))
        self.assertEqual(schedule.completion('state = not running\nruns = 1\nlast exit code = 0'), 0)
        self.assertEqual(schedule.completion('state = not running\nruns = 1\nlast exit code = 124'), 124)

    def test_lead_time_and_midnight(self):
        now = datetime.datetime(2026, 11, 12, 23, 59, 59)
        target = schedule.calendar_time(now)
        self.assertEqual(target, datetime.datetime(2026, 11, 13, 0, 2))
        self.assertGreaterEqual((target - now).total_seconds(), 120)

    def scenario(self, state, clock):
        with tempfile.TemporaryDirectory() as directory:
            def capture(folder, name, command):
                (folder / name).write_text(state)
                return 0, state
            with patch.object(schedule, 'ROOT', Path(directory)), patch.object(schedule, 'capture', side_effect=capture), patch.object(schedule.subprocess, 'Popen'), patch.object(schedule.time, 'monotonic', side_effect=clock), patch.object(schedule.time, 'sleep'):
                result = schedule.main()
            folder = next((Path(directory) / 'work').iterdir())
            self.assertTrue((folder / 'final-state.txt').exists())
            self.assertTrue((folder / 'cleanup.txt').exists())
            self.assertTrue((folder / 'test.plist').exists())
            return result

    def test_success_and_cleanup(self):
        self.assertEqual(self.scenario('state = not running\nruns = 1\nlast exit code = 0', [0, 1]), 0)

    def test_timeout_is_failure_with_evidence(self):
        self.assertEqual(self.scenario('runs = 0', [0, 1000]), 1)

    def test_job_failure_is_not_success(self):
        self.assertEqual(self.scenario('runs = 1\nlast exit code = 7', [0, 1]), 1)

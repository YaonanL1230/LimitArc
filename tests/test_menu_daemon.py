import io
import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import menu_backend as menu


class MenuDaemonTests(unittest.TestCase):
    def test_daemon_handles_multiple_requests_and_isolates_errors(self):
        requests = '\n'.join([
            json.dumps({'id': 1, 'action': 'status', 'arguments': []}),
            json.dumps({'id': 2, 'action': 'add', 'arguments': []}),
            json.dumps({'id': 3, 'action': 'status', 'arguments': ['--unknown-flag']}),
            json.dumps({'id': 4, 'action': 'wake-records', 'arguments': []}),
            json.dumps({'id': 5, 'action': 'execution-details', 'arguments': []}),
            'not-json-line',
            '',
            json.dumps({'id': 6, 'action': 'status', 'arguments': []}),
        ]) + '\n'
        output = io.StringIO()
        with patch.object(menu, 'status', return_value={'ok': True}), \
             patch.object(menu, 'wake_records', return_value='record-list'), \
             patch.object(menu, 'execution_details', side_effect=ValueError('missing ledger')):
            menu.serve_daemon(io.StringIO(requests), output)

        replies = [json.loads(line) for line in output.getvalue().splitlines() if line.strip()]
        by_id = {r['id']: r for r in replies}
        self.assertEqual(set(by_id.keys()), {1, 2, 3, 4, 5, 6})
        self.assertEqual(by_id[1]['code'], 0)
        self.assertEqual(json.loads(by_id[1]['output']), {'ok': True})
        self.assertEqual(by_id[2]['code'], 2)  # 'add' disallowed in daemon mode
        self.assertEqual(by_id[3]['code'], 2)  # invalid CLI arg caught without exiting
        self.assertEqual(by_id[4]['code'], 0)
        self.assertEqual(by_id[4]['output'], 'record-list')
        self.assertEqual(by_id[5]['code'], 1)
        self.assertIn('missing ledger', by_id[5]['output'])
        self.assertEqual(by_id[6]['code'], 0)  # daemon survived previous errors

    def test_daemon_rejects_incremental_stdin_mode(self):
        reply = menu.handle_daemon_request({
            'id': 9,
            'action': 'api-response-health',
            'arguments': ['--incremental'],
        })
        self.assertEqual(reply['id'], 9)
        self.assertEqual(reply['code'], 2)

    def test_daemon_subprocess_exits_cleanly_on_eof(self):
        script = Path(__file__).resolve().parents[1] / 'src' / 'menu_backend.py'
        proc = subprocess.run(
            [sys.executable, '-B', str(script), 'daemon'],
            input=json.dumps({'id': 1, 'action': 'add', 'arguments': []}) + '\n',
            text=True,
            capture_output=True,
            timeout=10,
            check=False,
        )
        self.assertEqual(proc.returncode, 0)
        reply = json.loads(proc.stdout.strip())
        self.assertEqual(reply['id'], 1)
        self.assertEqual(reply['code'], 2)


if __name__ == '__main__':
    unittest.main()

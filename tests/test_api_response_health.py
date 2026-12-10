import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import api_response_health as health


class ResponsesHealthTests(unittest.TestCase):
    THREAD = 'thread'
    TURN = '10a00000-0000-0000-0000-000000000000'
    OTHER_TURN = '20a00000-0000-0000-0000-000000000000'
    PROCESS = 'codex'

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.db = Path(folder.name) / 'logs_2.sqlite'
        self.history = self.db.with_name('thread_history_1.sqlite')
        self.endpoint = {'name': 'saved', 'url': 'https://gateway.invalid:1234/v1'}
        self.route = self.endpoint['url'] + '/responses'
        with sqlite3.connect(self.db) as db:
            db.execute('CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, ts_nanos INTEGER,'
                       'target TEXT, thread_id TEXT, process_uuid TEXT, feedback_log_body TEXT)')
        with sqlite3.connect(self.history) as db:
            db.execute('CREATE TABLE thread_turns (thread_id TEXT, turn_id TEXT, status TEXT,'
                       'completed_at INTEGER, error_json TEXT, PRIMARY KEY(thread_id, turn_id))')

    def log(self, fields, seconds, *, nanos=0, turn=TURN, target=health.TARGET, process=PROCESS):
        with sqlite3.connect(self.db) as db:
            db.execute('INSERT INTO logs(ts,ts_nanos,target,thread_id,process_uuid,feedback_log_body) VALUES (?,?,?,?,?,?)',
                       (seconds, nanos, target, self.THREAD, process, f'turn{{turn.id="{turn}"}}:' + fields))

    def request(self, status, seconds, *, url=None, method='POST', **kwargs):
        url = self.route if url is None else url
        self.log(f'span{{api.path="/responses"}}: Request completed method={method} url={url} '
                 f'status={status} raw_body=fixture-private', seconds, **kwargs)

    def transport_error(self, seconds, failure, **kwargs):
        self.log(f'span{{api.path="/responses"}}: Request failed method=POST url={self.route} '
                 f'is_timeout={failure}', seconds, **kwargs)

    def retry(self, seconds, error, **kwargs):
        self.log(f'span{{}}: stream disconnected - retrying sampling request sampling_error={error}',
                 seconds, target=health.RETRY_TARGET, **kwargs)

    def terminal(self, status, seconds, *, turn=TURN, error=None):
        with sqlite3.connect(self.history) as db:
            db.execute('INSERT OR REPLACE INTO thread_turns VALUES (?,?,?,?,?)',
                       (self.THREAD, turn, status, seconds, json.dumps(error) if error else None))

    def read(self, now=2000):
        return health.read_observations([self.endpoint], self.db, now=now).get('saved')

    def test_uses_exact_endpoint_and_distinct_http_attempts(self):
        self.request(504, 1900, nanos=5)
        one = self.read()
        self.assertEqual(self.read(now=2020), one)  # Scanning again never increments a failure.
        self.retry(1900, 'unexpected status 504', nanos=6)
        self.assertEqual(self.read(), one)
        self.request(504, 1900, nanos=7)
        self.request(200, 1910, url=self.endpoint['url'] + '/models')
        self.request(200, 1920, url='https://other.invalid:1234/v1/responses')
        self.request(200, 1925, url=self.route + '?different')
        self.request(200, 1930, method='GET')
        self.request(200, 1940, target='other')
        self.request(200, 2100)
        result = self.read()
        self.assertEqual(result['latest'], {
            'observedAt': 1900.000000007, 'expiresAt': 2500.000000007,
            'httpStatus': 504, 'outcome': 'gatewayTimeout',
        })
        self.assertNotIn('fixture-private', repr(result))

    def test_completed_turn_clears_warning_while_headers_alone_do_not(self):
        self.request(504, 1800)
        self.request(503, 1810)
        self.request(200, 1901)
        after_headers = self.read()
        self.assertEqual(after_headers['latest']['outcome'], 'responded')
        self.assertEqual(after_headers['lastFailure']['httpStatus'], 503)
        self.terminal('completed', 1904, turn=self.OTHER_TURN)
        self.assertEqual(self.read(), after_headers)
        self.terminal('completed', 1910)
        recovered = self.read()
        self.assertEqual(recovered['latest']['outcome'], 'completed')
        self.assertEqual(recovered['latest']['observedAt'], 1910)
        self.assertIsNone(recovered['lastFailure'])

    def test_detecting_requires_live_turn_and_evidence_from_this_endpoint(self):
        self.terminal('inProgress', None)
        self.assertIsNone(self.read())
        self.request(504, 1900)
        self.assertIsNone(self.read()['activity'])
        self.retry(1910, 'unexpected status 504')
        state = self.read()
        self.assertEqual(state['activity']['outcome'], 'retrying')
        self.assertEqual(state['lastFailure']['httpStatus'], 504)
        self.request(200, 1915)
        self.assertEqual(self.read()['activity']['outcome'], 'streaming')
        self.request(200, 1920, url='https://other.invalid/v1/responses')
        self.assertIsNone(self.read()['activity'])

    def test_failure_and_recovery_while_retrying(self):
        self.request(504, 1900)
        self.retry(1910, 'unexpected status 504')
        self.terminal('inProgress', None)
        self.assertEqual(self.read()['activity']['outcome'], 'retrying')
        self.request(200, 1915)
        self.terminal('completed', 1920)
        recovered = self.read()
        self.assertEqual(recovered['latest']['outcome'], 'completed')
        self.assertIsNone(recovered['lastFailure'])
        self.assertIsNone(recovered['activity'])

    def test_success_on_a_different_endpoint_does_not_verify_the_previous_attempt(self):
        self.request(200, 1900)
        self.request(200, 1910, url='https://other.invalid/v1/responses')
        self.terminal('completed', 1920)
        self.assertEqual(self.read()['latest']['outcome'], 'responded')

    def test_request_error_reasons_remain_distinct(self):
        for i, (code, outcome) in enumerate([(400, 'incompatible'), (401, 'access'),
                                             (403, 'access'), (429, 'limited')]):
            when = 1800 + i * 20
            self.request(504, when)
            self.request(code, when + 1)
            self.request(code, when + 2)
            result = self.read()
            self.assertEqual(result['latest']['outcome'], outcome)
            self.assertEqual(result['lastFailure']['outcome'], outcome)

    def test_expiration_keeps_last_unresolved_failure_time(self):
        self.request(502, 1800)
        self.request(504, 1810)
        expired = self.read(now=2500)
        self.assertEqual(expired['lastFailure']['observedAt'], 1810)
        self.assertEqual(expired['lastFailure']['expiresAt'], 2410)

    def test_connection_errors_are_classified_and_cancelled_requests_are_ignored(self):
        for i, (error, outcome) in enumerate([
            ('true', 'timeout'), ('false is_connect=true dns error', 'dns'),
            ('false is_connect=true TLS certificate error', 'tls'),
            ('false is_connect=true', 'connection'),
        ]):
            self.transport_error(1900 + i, error)
            event = self.read()['latest']
            self.assertEqual(event['outcome'], outcome)
            self.assertIsNone(event['httpStatus'])
        self.transport_error(1905, 'false is_connect=true canceled')
        self.request(200, 1906, turn=self.OTHER_TURN)
        self.terminal('interrupted', 1910, turn=self.OTHER_TURN)
        self.assertEqual(self.read()['latest']['observedAt'], 1903)

    def test_stream_failure_preserves_initial_http_status(self):
        self.request(200, 1900)
        self.retry(1910, 'stream disconnected before completion')
        self.retry(1911, 'stream disconnected before completion')
        first = self.read()
        self.assertEqual(first['latest']['outcome'], 'stream')
        self.assertEqual(first['latest']['httpStatus'], 200)
        self.request(200, 1920)
        self.terminal('failed', 1930, error={'message': 'stream disconnected before completion'})
        result = self.read()
        self.assertEqual(result['latest']['outcome'], 'stream')
        self.assertEqual(result['latest']['observedAt'], 1930)

    def test_unrelated_retry_and_unclassified_terminal_error_do_not_verify_or_blame_gateway(self):
        self.request(200, 1900)
        self.retry(1910, 'stream disconnected before completion', process='other')
        self.terminal('failed', 1920, error={'message': 'unclassified'})
        self.assertEqual(self.read()['latest']['outcome'], 'responded')
        self.assertIsNone(self.read()['lastFailure'])

    def test_missing_history_still_reports_transport_without_claiming_completion(self):
        self.history.unlink()
        self.request(200, 1900)
        self.assertEqual(self.read()['latest']['outcome'], 'responded')
        self.assertEqual(health.read_observations([self.endpoint], self.db.with_suffix('.missing'), now=2000), {})

    def incremental(self, previous=None, endpoints=None, now=2000):
        state = previous['state'] if previous else None
        # Match serialization through the actual subprocess boundary.
        return json.loads(json.dumps(health.read_incremental(
            endpoints or [self.endpoint], state, self.db, now=now)))

    def test_incremental_log_only_parses_appended_records_and_tracks_latest_result(self):
        self.request(200, 1610, turn=self.OTHER_TURN)
        self.terminal('completed', 1620, turn=self.OTHER_TURN)
        first = self.incremental()
        self.assertEqual(first['observations']['saved']['lastResult']['outcome'], 'completed')
        self.request(200, 1680)
        with patch.object(health, '_parse_event', wraps=health._parse_event) as parser:
            headers = self.incremental(first)
            self.assertEqual(parser.call_count, 1)
            self.assertEqual(headers['observations']['saved']['latest']['outcome'], 'responded')
            self.assertEqual(headers['observations']['saved']['lastResult']['observedAt'], 1620)
            self.assertEqual(self.incremental(headers), headers)
            self.assertEqual(parser.call_count, 1)
            self.request(503, 1750)
            failed = self.incremental(headers)
            self.assertEqual(parser.call_count, 2)
            self.assertEqual(failed['observations']['saved']['lastResult']['outcome'], 'upstreamError')
            self.request(200, 1800)
            pending = self.incremental(failed)
            self.assertEqual(pending['observations']['saved']['lastResult']['outcome'], 'upstreamError')
            self.terminal('completed', 1900)
            recovered = self.incremental(pending)
            self.assertEqual(parser.call_count, 3)  # History-only commit never reparses a log row.
            self.assertEqual(recovered['observations']['saved']['lastResult']['outcome'], 'completed')
            self.assertEqual(recovered['observations']['saved']['lastResult']['expiresAt'], 2500)
            self.assertIsNone(recovered['observations']['saved']['lastFailure'])

    def test_incremental_partial_transaction_and_malformed_records(self):
        with sqlite3.connect(self.db) as writer:
            writer.execute('PRAGMA journal_mode=WAL')
            writer.execute('INSERT INTO logs VALUES (null,1890,0,"other",null,null,"seed WAL")')
            writer.commit()
            initial = self.incremental()
            writer.execute('INSERT INTO logs VALUES (null,1900,0,?, ?, ?, ?)',
                           (health.TARGET, self.THREAD, self.PROCESS,
                            f'span{{api.path="/responses"}}: Request completed method=POST url={self.route} status=504'))
            self.assertEqual(self.incremental(initial), initial)
        failed = self.incremental(initial)
        self.assertEqual(failed['observations']['saved']['latest']['outcome'], 'gatewayTimeout')
        self.log(f'span{{api.path="/responses"}}: Request completed method=POST url={self.route} status=20', 1910)
        self.log(f'span{{api.path="/responses"}}: Request failed method=POST url={self.route} is_timeout=', 1920)
        self.log(f'other{{}}: embedded span{{api.path="/responses"}}: Request completed method=POST '
                 f'url={self.route} status=503', 1930)
        self.assertEqual(self.incremental(failed)['observations'], failed['observations'])

    def test_incremental_endpoints_and_ambiguous_turns(self):
        other = {'name': 'other', 'url': 'https://gateway.invalid:1234/other'}
        rows = [self.endpoint, other]
        other_route = other['url'] + '/responses'
        self.request(504, 1780)
        self.request(200, 1800)
        first = self.incremental(endpoints=rows)
        self.request(200, 1810, url=other_route)
        self.request(503, 1820, url=self.route + '?other')
        self.request(503, 1830, method='GET')
        self.terminal('completed', 1815)
        second = self.incremental(first, rows)
        self.assertEqual(second['observations']['other']['lastResult']['outcome'], 'completed')
        self.assertEqual(second['observations']['saved']['lastResult']['outcome'], 'gatewayTimeout')
        self.assertEqual(second['observations']['saved']['latest']['outcome'], 'responded')
        self.assertIsNone(second['observations']['saved']['activity'])
        replaced = self.incremental(second, [dict(name='saved', url=other['url'])])
        self.assertNotIn('other', replaced['observations'])
        self.assertEqual(replaced['observations']['saved']['lastResult']['outcome'], 'completed')

    def test_incremental_keeps_historical_result_and_restarts_after_replacement(self):
        self.request(504, 1250)
        original = self.incremental()
        result = original['observations']['saved']['lastResult']
        self.assertEqual(result['observedAt'], 1250)
        self.assertEqual(result['expiresAt'], 1850)
        old_db = self.db.with_suffix('.old')
        self.db.rename(old_db)
        with sqlite3.connect(self.db) as db:
            db.execute('CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, ts_nanos INTEGER,'
                       'target TEXT, thread_id TEXT, process_uuid TEXT, feedback_log_body TEXT)')
        self.request(200, 1900)
        replacement = self.incremental(original)
        self.assertIsNone(replacement['observations']['saved']['lastResult'])
        self.assertEqual(replacement['observations']['saved']['latest']['outcome'], 'responded')

    def test_cached_incremental_persists_cursor_on_disk(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            self.request(200, 1700)
            self.terminal('completed', 1710)
            first = health.read_cached_incremental(root, [self.endpoint], database=self.db, now=2000)
            self.assertEqual(first['saved']['lastResult']['outcome'], 'completed')
            self.assertTrue((root / '.local/state/api-health-cursor.json').is_file())
            with patch.object(health, '_parse_event', wraps=health._parse_event) as parser:
                second = health.read_cached_incremental(root, [self.endpoint], database=self.db, now=2001)
                self.assertEqual(parser.call_count, 0)
                self.assertEqual(second['saved']['lastResult']['outcome'], 'completed')

    def test_database_commit_during_cursor_write_is_seen_on_next_scan(self):
        import wake
        self.request(200, 1900)
        self.terminal('completed', 1910)
        write_cursor = wake.atomic_write

        def append_after_scan(path, data):
            self.request(504, 1999, turn=self.OTHER_TURN)
            write_cursor(path, data)

        with patch.object(wake, 'atomic_write', side_effect=append_after_scan):
            first = health.read_cached_incremental(self.db.parent, [self.endpoint], self.db, now=2000)
        self.assertEqual(first['saved']['latest']['outcome'], 'completed')
        second = health.read_cached_incremental(self.db.parent, [self.endpoint], self.db, now=2002)
        self.assertEqual(second['saved']['latest']['outcome'], 'gatewayTimeout')

    def test_transport_unknown_surfaces_immediately_while_in_progress_and_recovers_or_ignores_interrupt(self):
        self.request(200, 1800, turn=self.OTHER_TURN)
        self.terminal('completed', 1810, turn=self.OTHER_TURN)
        baseline = self.incremental()
        self.assertEqual(baseline['observations']['saved']['lastResult']['outcome'], 'completed')

        # Request failed with is_timeout=false is_connect=false while turn is inProgress
        self.transport_error(1900, 'false is_connect=false')
        self.terminal('inProgress', None)
        obs = self.read()
        self.assertEqual(obs['latest']['outcome'], 'stream')
        self.assertEqual(obs['lastFailure']['outcome'], 'stream')
        inc = self.incremental(baseline)
        self.assertEqual(inc['observations']['saved']['latest']['outcome'], 'stream')
        self.assertEqual(inc['observations']['saved']['lastResult']['outcome'], 'stream')
        self.assertEqual(inc['observations']['saved']['lastFailure']['outcome'], 'stream')

        # If a subsequent retry succeeds and completes, failure clears
        self.request(200, 1910)
        self.terminal('completed', 1920)
        recovered = self.incremental(inc)
        self.assertEqual(recovered['observations']['saved']['latest']['outcome'], 'completed')
        self.assertEqual(recovered['observations']['saved']['lastResult']['outcome'], 'completed')
        self.assertIsNone(recovered['observations']['saved']['lastFailure'])

        # If the turn is interrupted, transportUnknown does not blame the gateway
        interrupted_turn = '30a00000-0000-0000-0000-000000000000'
        self.transport_error(1930, 'false is_connect=false', turn=interrupted_turn)
        self.terminal('interrupted', 1935, turn=interrupted_turn)
        after_interrupt = self.incremental(recovered)
        self.assertEqual(after_interrupt['observations']['saved']['latest']['outcome'], 'completed')
        self.assertIsNone(after_interrupt['observations']['saved']['lastFailure'])

    def test_turn_status_recognizes_connection_5xx_504_and_bad_request_errors(self):
        cases = [
            (1800, '11a00000-0000-0000-0000-000000000000',
             {'message': 'Connection failed', 'codexErrorInfo': {'httpConnectionFailed': {'httpStatusCode': None}}},
             'connection'),
            (1820, '22a00000-0000-0000-0000-000000000000',
             {'message': 'unexpected status 503 Service Unavailable'},
             'upstreamError'),
            (1840, '33a00000-0000-0000-0000-000000000000',
             {'message': 'unexpected status 504 Gateway Timeout'},
             'gatewayTimeout'),
            (1860, '44a00000-0000-0000-0000-000000000000',
             {'message': 'litellm.BadRequestError: Invalid JSON data'},
             'incompatible'),
        ]
        for ts, turn, err, expected in cases:
            self.transport_error(ts, 'false is_connect=false', turn=turn)
            self.terminal('failed', ts + 5, turn=turn, error=err)
            obs = self.read()
            self.assertEqual(obs['latest']['outcome'], expected)
            self.assertEqual(self.incremental()['observations']['saved']['lastResult']['outcome'], expected)

    def test_cached_incremental_skips_unchanged_disk_write_and_invalidates_on_db_updates(self):
        with tempfile.TemporaryDirectory() as root_dir:
            root = Path(root_dir)
            self.request(200, 1900)
            first = health.read_cached_incremental(root, [self.endpoint], self.db, now=2000)
            self.assertEqual(first['saved']['latest']['outcome'], 'responded')

            # Unchanged DBs and non-expired observations must serve from memory with zero disk writes.
            import wake
            with patch.object(wake, 'atomic_write', side_effect=AssertionError('unexpected write')) as mock_write:
                cached = health.read_cached_incremental(root, [self.endpoint], self.db, now=2005)
                self.assertEqual(cached, first)
                mock_write.assert_not_called()

            # Appending a new turn completion to thread_history must invalidate the cache immediately.
            self.terminal('completed', 1910)
            completed = health.read_cached_incremental(root, [self.endpoint], self.db, now=2015)
            self.assertEqual(completed['saved']['latest']['outcome'], 'completed')

            # Appending a new log event to logs_2.sqlite must also invalidate immediately.
            self.request(504, 2020, turn=self.OTHER_TURN)
            failed = health.read_cached_incremental(root, [self.endpoint], self.db, now=2025)
            self.assertEqual(failed['saved']['latest']['outcome'], 'gatewayTimeout')
            self.assertEqual(failed['saved']['latest']['httpStatus'], 504)

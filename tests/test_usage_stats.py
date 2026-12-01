import datetime as dt
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import usage_stats


class UsageStatsTests(unittest.TestCase):
    def test_missing_database_returns_clean_empty_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            summary = usage_stats.summarize(days=7, database=Path(tmp) / 'missing.sqlite', now=1_760_000_000)
            self.assertFalse(summary['databaseAvailable'])
            self.assertEqual(summary['totals']['requests'], 0)
            self.assertEqual(len(summary['daily']), 7)
            report = usage_stats.format_report(summary)
            self.assertIn('未检测到本地 Codex 日志数据库', report)

    def test_aggregates_requests_threads_and_tokens(self):
        tz = dt.timezone.utc
        now = dt.datetime(2026, 11, 29, 12, 0, 0, tzinfo=tz).timestamp()
        day1 = dt.datetime(2026, 11, 28, 10, 0, 0, tzinfo=tz).timestamp()
        day2 = dt.datetime(2026, 11, 29, 9, 0, 0, tzinfo=tz).timestamp()

        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / 'logs_2.sqlite'
            conn = sqlite3.connect(db_path)
            conn.execute('CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT)')
            rows = [
                (int(day1), 't1', usage_stats.TARGET,
                 'span{turn.id="11111111-1111-1111-1111-111111111111" api.path="/responses"}: Request completed method=POST url=https://api.openai.com/v1/responses status=200'),
                (int(day1) + 5, 't1', usage_stats.TARGET,
                 'span{turn.id="22222222-2222-2222-2222-222222222222" api.path="/responses"}: Request failed method=POST url=https://api.openai.com/v1/responses is_timeout=true'),
                (int(day1) + 10, 't1', usage_stats.TARGET,
                 'span{turn.id="33333333-3333-3333-3333-333333333333" api.path="/responses"}: Request failed method=POST url=https://api.openai.com/v1/responses is_timeout=false cancelled'),
                (int(day2), 't2', usage_stats.TARGET,
                 'span{turn.id="44444444-4444-4444-4444-444444444444" api.path="/responses"}: Request completed method=POST url=https://api.openai.com/v1/responses status=200'),
                (int(day2) + 1, 't2', 'codex_core::usage',
                 'usage input_tokens=1200 output_tokens=300 total_tokens=1500'),
            ]
            conn.executemany('INSERT INTO logs (ts, thread_id, target, feedback_log_body) VALUES (?, ?, ?, ?)', rows)
            conn.commit()
            conn.close()

            summary = usage_stats.summarize(days=3, database=db_path, now=now, tz=tz)
            self.assertTrue(summary['databaseAvailable'])
            self.assertTrue(summary['tokensAvailable'])
            self.assertEqual(summary['totals']['requests'], 3)  # cancelled excluded
            self.assertEqual(summary['totals']['succeeded'], 2)
            self.assertEqual(summary['totals']['failed'], 1)
            self.assertEqual(summary['totals']['threads'], 2)
            self.assertEqual(summary['totals']['turns'], 3)
            self.assertEqual(summary['totals']['totalTokens'], 1500)
            report = usage_stats.format_report(summary)
            self.assertIn('2026-11-29', report)
            self.assertIn('1,500', report)


if __name__ == '__main__':
    unittest.main()

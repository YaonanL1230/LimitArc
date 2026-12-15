import datetime as dt
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.append(str(Path(__file__).resolve().parents[1] / 'src'))
import usage_stats


class UsageStatsTests(unittest.TestCase):
    def test_deleted_rows_are_removed_even_with_an_unchanged_high_water_mark(self):
        now = 1_800_000_000
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / 'logs.sqlite'
            with sqlite3.connect(db) as writer:
                writer.execute('PRAGMA journal_mode=WAL')
                writer.execute('CREATE TABLE logs (ts INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT)')
                insert = "INSERT INTO logs VALUES (?, NULL, 'usage', ?)"
                writer.executemany(insert, [(now - 1, 'input_tokens=1200'), (now, 'output_tokens=300')])
                writer.commit()

                def total():
                    return usage_stats.summarize(database=db, now=now)['totals']['totalTokens']

                self.assertEqual(total(), 1500)
                writer.execute('DELETE FROM logs WHERE rowid = 1')
                writer.commit()
                self.assertEqual(total(), 300)
                writer.execute(insert, (now, 'input_tokens=10'))
                writer.commit()
                self.assertEqual(total(), 310)
                writer.execute('DELETE FROM logs WHERE rowid = 2')
                writer.execute(insert, (now, 'output_tokens=99'))
                writer.commit()
                self.assertEqual(total(), 109)
                writer.execute("UPDATE logs SET feedback_log_body='output_tokens=42' WHERE rowid=4")
                writer.commit()
                self.assertEqual(total(), 52)

    def test_late_arrivals_merge_without_reparsing_old_rows(self):
        now = 1_800_000_000
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / 'logs.sqlite'
            with sqlite3.connect(db) as writer:
                writer.execute('CREATE TABLE logs (ts INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT)')
                insert = "INSERT INTO logs VALUES (?, NULL, 'usage', ?)"
                writer.execute(insert, (now, 'total_tokens=4'))
                writer.commit()
                usage_stats.summarize(database=db, now=now)
                writer.executemany(insert, [(now - 86400, 'total_tokens=3'), (now - 2 * 86400, 'total_tokens=2')])
                writer.commit()
                with patch.object(usage_stats, '_parse_row', wraps=usage_stats._parse_row) as parse:
                    summary = usage_stats.summarize(days=3, database=db, now=now, tz=dt.timezone.utc)
                    self.assertEqual(parse.call_count, 2)
                self.assertEqual([row['totalTokens'] for row in summary['daily']], [2, 3, 4])

    def test_disk_index_retains_ninety_days_and_prunes_without_new_writes(self):
        now = 1_800_000_000
        day = 86400
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / 'logs.sqlite'
            cache = Path(tmp) / 'usage.json'
            with sqlite3.connect(db) as writer:
                writer.execute('CREATE TABLE logs (ts INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT)')
                writer.executemany("INSERT INTO logs VALUES (?, NULL, 'usage', ?)", [
                    (now - 92 * day, 'total_tokens=100'), (now - 89 * day, 'total_tokens=50'), (now, 'total_tokens=2'),
                ])
            with patch.object(usage_stats, 'default_database', return_value=db), \
                    patch.object(usage_stats, '_disk_cache_path', return_value=cache):
                self.assertEqual(usage_stats.summarize(days=7, now=now)['totals']['totalTokens'], 2)
                self.assertEqual(len(json.loads(cache.read_text())['events']), 2)
                usage_stats._INDEX_CACHE.clear()
                with patch.object(usage_stats, '_parse_row', side_effect=AssertionError('Unexpected full rescan')):
                    self.assertEqual(usage_stats.summarize(days=90, now=now)['totals']['totalTokens'], 52)
                    self.assertEqual(usage_stats.summarize(days=90, now=now + 2 * day)['totals']['totalTokens'], 2)
                self.assertEqual(len(json.loads(cache.read_text())['events']), 1)
                self.assertEqual(usage_stats.summarize(days=90, now=now - day)['totals']['totalTokens'], 50)

    def test_token_breakdown_without_total_in_initial_and_incremental_scan(self):
        now = 1_800_000_000
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / 'logs.sqlite'
            with sqlite3.connect(db) as writer:
                writer.execute('CREATE TABLE logs (ts INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT)')
                insert = 'INSERT INTO logs VALUES (?, ?, ?, ?)'
                writer.execute(insert, (now, 't', 'usage', 'input_tokens=1200 output_tokens=300'))
                writer.commit()
                first = usage_stats.summarize(database=db, now=now)
                self.assertTrue(first['tokensAvailable'])
                self.assertEqual(first['totals']['totalTokens'], 1500)
                writer.execute(insert, (now, 't', 'usage', 'output_tokens: 20'))
                writer.commit()
                second = usage_stats.summarize(database=db, now=now)
                self.assertEqual(second['totals']['outputTokens'], 320)
                self.assertEqual(second['totals']['totalTokens'], 1520)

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

    def test_incremental_index_picks_up_appends_and_resets_on_replacement(self):
        tz = dt.timezone.utc
        day1 = int(dt.datetime(2026, 11, 28, 10, 0, 0, tzinfo=tz).timestamp())
        day2 = int(dt.datetime(2026, 11, 29, 9, 0, 0, tzinfo=tz).timestamp())
        now = int(dt.datetime(2026, 11, 29, 12, 0, 0, tzinfo=tz).timestamp())

        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / 'logs_2.sqlite'
            conn = sqlite3.connect(db_path)
            conn.execute('CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT)')
            conn.execute(
                'INSERT INTO logs (ts, thread_id, target, feedback_log_body) VALUES (?, ?, ?, ?)',
                (day1, 't1', usage_stats.TARGET,
                 'span{turn.id="11111111-1111-1111-1111-111111111111" api.path="/responses"}: Request completed method=POST url=https://api.openai.com/v1/responses status=200'),
            )
            conn.commit()
            conn.close()

            first = usage_stats.summarize(days=3, database=db_path, now=now, tz=tz)
            self.assertEqual(first['totals']['requests'], 1)
            self.assertEqual(first['totals']['totalTokens'], 0)
            # Warm cache hit must return equal data without mutating cached dict.
            warm = usage_stats.summarize(days=3, database=db_path, now=now, tz=tz)
            self.assertEqual(warm, first)

            # Append new rows incrementally and ensure both request and token counts update.
            conn = sqlite3.connect(db_path)
            conn.executemany(
                'INSERT INTO logs (ts, thread_id, target, feedback_log_body) VALUES (?, ?, ?, ?)',
                [
                    (day2, 't2', usage_stats.TARGET,
                     'span{turn.id="22222222-2222-2222-2222-222222222222" api.path="/responses"}: Request failed method=POST url=https://api.openai.com/v1/responses is_timeout=true'),
                    (day2 + 1, 't2', 'codex_core::usage',
                     'usage input_tokens=400 output_tokens=100 total_tokens=500'),
                ],
            )
            conn.commit()
            conn.close()

            second = usage_stats.summarize(days=3, database=db_path, now=now, tz=tz)
            self.assertEqual(second['totals']['requests'], 2)
            self.assertEqual(second['totals']['succeeded'], 1)
            self.assertEqual(second['totals']['failed'], 1)
            self.assertEqual(second['totals']['threads'], 2)
            self.assertEqual(second['totals']['totalTokens'], 500)

            # Replace the DB file entirely with fewer rows; index must reset cleanly.
            replacement = Path(tmp) / 'logs_new.sqlite'
            conn = sqlite3.connect(replacement)
            conn.execute('CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT)')
            conn.execute(
                'INSERT INTO logs (ts, thread_id, target, feedback_log_body) VALUES (?, ?, ?, ?)',
                (day2, 't9', usage_stats.TARGET,
                 'span{turn.id="99999999-9999-9999-9999-999999999999" api.path="/responses"}: Request completed method=POST url=https://api.openai.com/v1/responses status=200'),
            )
            conn.commit()
            conn.close()
            replacement.replace(db_path)

            third = usage_stats.summarize(days=3, database=db_path, now=now, tz=tz)
            self.assertEqual(third['totals']['requests'], 1)
            self.assertEqual(third['totals']['succeeded'], 1)
            self.assertEqual(third['totals']['failed'], 0)
            self.assertEqual(third['totals']['threads'], 1)
            self.assertEqual(third['totals']['totalTokens'], 0)


if __name__ == '__main__':
    unittest.main()

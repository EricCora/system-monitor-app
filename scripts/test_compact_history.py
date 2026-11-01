from __future__ import annotations

import importlib.util
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock


SCRIPT = Path(__file__).with_name("compact_history.py")
SPEC = importlib.util.spec_from_file_location("compact_history", SCRIPT)
compact_history = importlib.util.module_from_spec(SPEC)
assert SPEC is not None and SPEC.loader is not None
sys.modules[SPEC.name] = compact_history
SPEC.loader.exec_module(compact_history)


NOW = 2_000_000_000
RAW_CUTOFF = compact_history.bucket_for(NOW - compact_history.RAW_SECONDS)
RETENTION_CUTOFF = compact_history.ceil_bucket(NOW - compact_history.RETENTION_SECONDS)


def create_metric_db(path: Path) -> None:
    db = sqlite3.connect(path)
    db.executescript("""
        CREATE TABLE metric_samples(
            metric_id TEXT NOT NULL, unit TEXT NOT NULL, value REAL NOT NULL, ts INTEGER NOT NULL,
            PRIMARY KEY(metric_id, ts)
        );
        CREATE INDEX idx_metric_samples_expiry ON metric_samples(ts);
        CREATE TABLE latest_metric_samples(
            metric_id TEXT PRIMARY KEY, unit TEXT NOT NULL, value REAL NOT NULL, ts INTEGER NOT NULL
        );
        CREATE TABLE store_metadata(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE metric_rollups(
            metric_id TEXT NOT NULL, unit TEXT NOT NULL, bucket_ts INTEGER NOT NULL,
            sample_count INTEGER NOT NULL, value_sum REAL NOT NULL, first_ts INTEGER NOT NULL,
            last_ts INTEGER NOT NULL, min_value REAL NOT NULL, min_ts INTEGER NOT NULL,
            max_value REAL NOT NULL, max_ts INTEGER NOT NULL,
            PRIMARY KEY(metric_id, unit, bucket_ts)
        );
        CREATE INDEX idx_metric_rollups_expiry ON metric_rollups(bucket_ts);
    """)
    existing_bucket = compact_history.bucket_for(NOW - 24 * 60 * 60)
    expired = RETENTION_CUTOFF - 1
    db.executemany(
        "INSERT INTO metric_samples(metric_id,unit,value,ts) VALUES (?,?,?,?)",
        [
            ("cpuTotalPercent", "percent", 99.0, RAW_CUTOFF - 1),
            ("cpuTotalPercent", "percent", 5.0, RAW_CUTOFF),
            ("cpuTotalPercent", "percent", 6.0, NOW - 30),
            ("cpuTotalPercent", "percent", 1000.0, expired),
            ("cpuTotalPercent", "percent", 50.0, NOW - 12 * 60 * 60),
            ("diskReadBytes", "bytes", 2.0, NOW - 8 * 60 * 60),
            ("expiredOnlyMetric", "percent", 1.0, expired),
        ],
    )
    db.execute(
        "INSERT INTO metric_rollups VALUES (?,?,?,?,?,?,?,?,?,?,?)",
        ("cpuTotalPercent", "percent", existing_bucket, 2, 30.0,
         existing_bucket + 1, existing_bucket + 10, 10.0, existing_bucket + 1,
         20.0, existing_bucket + 10),
    )
    db.executemany(
        "INSERT INTO latest_metric_samples VALUES (?,?,?,?)",
        [
            ("cpuTotalPercent", "percent", 6.0, NOW - 30),
            ("expiredMetric", "percent", 8.0, expired),
        ],
    )
    db.execute("INSERT INTO store_metadata VALUES (?,?)", ("migration.marker", "preserve-me"))
    db.commit()
    db.close()


def create_sensor_db(path: Path) -> None:
    db = sqlite3.connect(path)
    db.executescript("""
        CREATE TABLE sensor_samples(
            sensor_id TEXT NOT NULL, channel_type TEXT NOT NULL, value REAL NOT NULL,
            ts INTEGER NOT NULL, PRIMARY KEY(sensor_id, channel_type, ts)
        );
        CREATE INDEX idx_sensor_samples_expiry ON sensor_samples(ts);
        CREATE TABLE sensor_rollups(
            sensor_id TEXT NOT NULL, channel_type TEXT NOT NULL, bucket_ts INTEGER NOT NULL,
            sample_count INTEGER NOT NULL, value_sum REAL NOT NULL, first_ts INTEGER NOT NULL,
            last_ts INTEGER NOT NULL, min_value REAL NOT NULL, min_ts INTEGER NOT NULL,
            max_value REAL NOT NULL, max_ts INTEGER NOT NULL,
            PRIMARY KEY(sensor_id, channel_type, bucket_ts)
        );
        CREATE INDEX idx_sensor_rollups_expiry ON sensor_rollups(bucket_ts);
    """)
    db.executemany(
        "INSERT INTO sensor_samples VALUES (?,?,?,?)",
        [
            ("CPU0", "temperatureCelsius", 99.0, RAW_CUTOFF - 1),
            ("CPU0", "temperatureCelsius", 40.0, RAW_CUTOFF),
            ("CPU0", "temperatureCelsius", 45.0, NOW - 10),
            ("CPU0", "temperatureCelsius", -200.0, RETENTION_CUTOFF - 1),
            ("CPU0", "temperatureCelsius", 50.0, NOW - 9 * 60 * 60),
            ("GPU0", "fanRPM", 1200.0, NOW - 8 * 60 * 60),
        ],
    )
    db.commit()
    db.close()


def create_memory_db(path: Path) -> None:
    db = sqlite3.connect(path)
    db.executescript("""
        CREATE TABLE memory_samples(
            ts INTEGER PRIMARY KEY, app_bytes REAL NOT NULL, wired_bytes REAL NOT NULL,
            active_bytes REAL NOT NULL, compressed_bytes REAL NOT NULL, cache_bytes REAL NOT NULL,
            free_bytes REAL NOT NULL, total_bytes REAL NOT NULL, pressure_percent REAL NOT NULL
        );
        CREATE TABLE memory_rollups(
            bucket_ts INTEGER PRIMARY KEY, sample_count INTEGER NOT NULL, first_ts INTEGER NOT NULL,
            last_ts INTEGER NOT NULL, app_sum REAL NOT NULL, wired_sum REAL NOT NULL,
            active_sum REAL NOT NULL, compressed_sum REAL NOT NULL, cache_sum REAL NOT NULL,
            free_sum REAL NOT NULL, total_sum REAL NOT NULL, pressure_sum REAL NOT NULL
        );
    """)
    db.executemany(
        "INSERT INTO memory_samples VALUES (?,?,?,?,?,?,?,?,?)",
        [
            (RAW_CUTOFF - 1, 100, 20, 30, 5, 8, 40, 200, 10),
            (RAW_CUTOFF, 110, 21, 31, 6, 9, 39, 200, 11),
            (NOW - 20, 120, 22, 32, 7, 10, 38, 200, 12),
            (RETENTION_CUTOFF - 1, 999, 999, 999, 999, 999, 999, 999, 99),
        ],
    )
    old_bucket = compact_history.bucket_for(NOW - 24 * 60 * 60)
    db.execute(
        "INSERT INTO memory_rollups VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
        (old_bucket, 4, old_bucket + 1, old_bucket + 40, 400, 80, 120, 20, 32, 160, 800, 40),
    )
    db.commit()
    db.close()


class CompactHistoryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name).resolve()
        self.sources = (
            self.root / "MetricHistory.sqlite",
            self.root / "temperature-history.sqlite3",
            self.root / "memory-history.sqlite3",
        )
        create_metric_db(self.sources[0])
        create_sensor_db(self.sources[1])
        create_memory_db(self.sources[2])

    def tearDown(self) -> None:
        self.temp.cleanup()

    def run_compaction(self, output: Path):
        return compact_history.compact(
            *self.sources, output, now=NOW, check_process=False,
        )

    def test_builds_filtered_weighted_rollups_and_preserves_scalar_extrema(self) -> None:
        output = self.root / "compacted"
        summary = self.run_compaction(output)
        self.assertEqual(summary["retention_cutoff"], RETENTION_CUTOFF)
        self.assertTrue(all(item["data_digest"] == "matched" for item in summary["databases"]))
        self.assertTrue(all(item["integrity_check"] == "ok" for item in summary["databases"]))

        metric = sqlite3.connect(output / self.sources[0].name)
        raw = metric.execute("SELECT MIN(ts),COUNT(*) FROM metric_samples").fetchone()
        self.assertEqual(raw, (RAW_CUTOFF, 2))
        shared_bucket = compact_history.bucket_for(RAW_CUTOFF - 1)
        scalar = metric.execute(
            "SELECT sample_count,value_sum,min_value,min_ts,max_value,max_ts "
            "FROM metric_rollups WHERE metric_id='cpuTotalPercent' AND bucket_ts=?",
            (shared_bucket,),
        ).fetchone()
        self.assertEqual(scalar, (1, 99.0, 99.0, RAW_CUTOFF - 1, 99.0, RAW_CUTOFF - 1))
        weighted = metric.execute(
            "SELECT sample_count,value_sum,min_value,max_value FROM metric_rollups "
            "WHERE metric_id='cpuTotalPercent' AND bucket_ts=?",
            (compact_history.bucket_for(NOW - 24 * 60 * 60),),
        ).fetchone()
        self.assertEqual(weighted, (2, 30.0, 10.0, 20.0))
        self.assertEqual(metric.execute("SELECT key,value FROM store_metadata").fetchall(), [("migration.marker", "preserve-me")])
        self.assertEqual(metric.execute("SELECT metric_id FROM latest_metric_samples").fetchall(), [("cpuTotalPercent",)])
        self.assertEqual(metric.execute("SELECT COUNT(*) FROM metric_rollups").fetchone()[0], 4)
        self.assertEqual(metric.execute("SELECT COUNT(*) FROM metric_rollups WHERE metric_id='expiredOnlyMetric'").fetchone()[0], 0)
        self.assertEqual(metric.execute("PRAGMA auto_vacuum").fetchone()[0], 2)
        self.assertEqual(
            {row[1] for row in metric.execute("PRAGMA index_list(metric_samples)")},
            {"idx_metric_samples_expiry", "sqlite_autoindex_metric_samples_1"},
        )
        metric.close()

        sensor = sqlite3.connect(output / self.sources[1].name)
        self.assertEqual(sensor.execute("SELECT MIN(ts) FROM sensor_samples").fetchone()[0], RAW_CUTOFF)
        self.assertEqual(sensor.execute("SELECT COUNT(*) FROM sensor_rollups").fetchone()[0], 3)
        sensor.close()

        memory = sqlite3.connect(output / self.sources[2].name)
        self.assertEqual(memory.execute("SELECT MIN(ts) FROM memory_samples").fetchone()[0], RAW_CUTOFF)
        memory_row = memory.execute(
            "SELECT sample_count,app_sum,wired_sum,pressure_sum FROM memory_rollups "
            "WHERE bucket_ts=?", (compact_history.bucket_for(RAW_CUTOFF - 1),),
        ).fetchone()
        self.assertEqual(memory_row, (1, 100.0, 20.0, 10.0))
        self.assertEqual(memory.execute("SELECT COUNT(*) FROM memory_rollups").fetchone()[0], 2)
        memory.close()

    def test_recompaction_is_idempotent_and_does_not_fill_gaps(self) -> None:
        first = self.root / "first"
        second = self.root / "second"
        self.run_compaction(first)
        first_metric = sqlite3.connect(first / self.sources[0].name)
        before = first_metric.execute(
            "SELECT metric_id,unit,bucket_ts,sample_count,value_sum,min_value,max_value "
            "FROM metric_rollups ORDER BY metric_id,unit,bucket_ts"
        ).fetchall()
        self.assertEqual(first_metric.execute("SELECT COUNT(*) FROM metric_rollups").fetchone()[0], 4)
        first_metric.close()

        compact_history.compact(
            first / self.sources[0].name,
            first / self.sources[1].name,
            first / self.sources[2].name,
            second,
            now=NOW,
            check_process=False,
        )
        second_metric = sqlite3.connect(second / self.sources[0].name)
        after = second_metric.execute(
            "SELECT metric_id,unit,bucket_ts,sample_count,value_sum,min_value,max_value "
            "FROM metric_rollups ORDER BY metric_id,unit,bucket_ts"
        ).fetchall()
        self.assertEqual(after, before)
        second_metric.close()

    def test_interleaved_reverse_timestamps_survive_bounded_rollup_flushes(self) -> None:
        db = sqlite3.connect(self.sources[0])
        start = NOW - 12 * 60 * 60
        a_late, a_middle, a_early = start + 35, start + 15, start + 5
        interleaved = [
            ("interleaved", "scalar", 9.0, a_late),
            ("interleaved", "scalar", 20.0, start - 60 * 60),
            ("interleaved", "scalar", 30.0, start - 2 * 60 * 60),
            ("interleaved", "scalar", 1.0, a_early),
            ("interleaved", "scalar", 40.0, start - 3 * 60 * 60),
            ("interleaved", "scalar", 5.0, a_middle),
            ("interleaved", "scalar", 50.0, start - 4 * 60 * 60),
        ]
        db.executemany("INSERT INTO metric_samples VALUES (?,?,?,?)", interleaved)
        db.commit()
        db.close()

        output = self.root / "bounded-flush"
        with mock.patch.object(compact_history, "ROLLUP_BATCH_BUCKETS", 2):
            summary = self.run_compaction(output)
        self.assertEqual(summary["databases"][0]["data_digest"], "matched")

        compacted = sqlite3.connect(output / self.sources[0].name)
        first_bucket = compact_history.bucket_for(start)
        self.assertEqual(
            compacted.execute(
                "SELECT sample_count,value_sum,first_ts,last_ts,min_value,min_ts,max_value,max_ts "
                "FROM metric_rollups WHERE metric_id='interleaved' AND bucket_ts=?",
                (first_bucket,),
            ).fetchone(),
            (3, 15.0, a_early, a_late, 1.0, a_early, 9.0, a_late),
        )
        self.assertEqual(
            compacted.execute(
                "SELECT COUNT(*) FROM metric_rollups WHERE metric_id='interleaved'"
            ).fetchone()[0],
            5,
        )
        compacted.close()

    def test_refuses_existing_output_and_sidecar_sources(self) -> None:
        existing = self.root / "already-there"
        existing.mkdir()
        with self.assertRaisesRegex(compact_history.CompactionError, "already exists"):
            self.run_compaction(existing)

        sidecar = Path(str(self.sources[0]) + "-wal")
        sidecar.write_bytes(b"not empty")
        with self.assertRaisesRegex(compact_history.CompactionError, "sidecar"):
            compact_history.compact(*self.sources, self.root / "blocked", now=NOW, check_process=False)

    def test_install_failure_restores_every_original_and_staging_file(self) -> None:
        install_root = self.root / "install"
        install_root.mkdir()
        staging = install_root / "staging"
        staging.mkdir()
        sources: list[Path] = []
        replacements: list[Path] = []
        for index in range(3):
            source = install_root / f"source-{index}.sqlite"
            replacement = staging / source.name
            source.write_text(f"original-{index}")
            replacement.write_text(f"replacement-{index}")
            sources.append(source)
            replacements.append(replacement)

        original_replace = compact_history.os.replace
        failed = False

        def fail_second_install(src, dst):
            nonlocal failed
            if not failed and Path(src) == replacements[1] and Path(dst) == sources[1]:
                failed = True
                raise OSError("synthetic rename failure")
            return original_replace(src, dst)

        with mock.patch.object(compact_history.os, "replace", side_effect=fail_second_install):
            with self.assertRaisesRegex(compact_history.CompactionError, "original databases were restored"):
                compact_history._install_replacements(
                    list(zip(sources, replacements)), output_dir=staging,
                )

        self.assertEqual([path.read_text() for path in sources], [f"original-{i}" for i in range(3)])
        self.assertEqual([path.read_text() for path in replacements], [f"replacement-{i}" for i in range(3)])
        self.assertEqual(list(install_root.glob("PulseBar-history-originals-*")), [])


if __name__ == "__main__":
    unittest.main()

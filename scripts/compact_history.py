#!/usr/bin/env python3
"""Build verified, compact PulseBar history databases while the app is offline.

The source databases are opened read-only. By default this writes three new
databases into a newly created directory. ``--install`` replaces the source
files only after every replacement database has passed validation, and keeps
the originals in a sibling backup directory.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass, field
import json
import math
import os
from pathlib import Path
import shlex
import sqlite3
import subprocess
import sys
import time
import uuid
from typing import Any, Iterable, Sequence


RETENTION_SECONDS = 30 * 24 * 60 * 60
RAW_SECONDS = 6 * 60 * 60
BUCKET_SECONDS = 60
FETCH_ROWS = 2000
ROLLUP_BATCH_BUCKETS = 10_000
APP_BUNDLE_PATHS = (
    Path("/Applications/PulseBar.app/Contents/MacOS/PulseBar"),
    Path.home() / "Applications/PulseBar.app/Contents/MacOS/PulseBar",
)

MEMORY_VALUE_COLUMNS = (
    "app_bytes", "wired_bytes", "active_bytes", "compressed_bytes",
    "cache_bytes", "free_bytes", "total_bytes", "pressure_percent",
)
MEMORY_SUM_COLUMNS = tuple(f"{name.removesuffix('_bytes') if name.endswith('_bytes') else 'pressure'}_sum" for name in MEMORY_VALUE_COLUMNS)


class CompactionError(RuntimeError):
    """A source, destination, validation, or installation safety failure."""


@dataclass
class ScalarDigest:
    count: int = 0
    value_sum: float = 0.0
    first_ts: int | None = None
    last_ts: int | None = None
    min_value: float | None = None
    min_ts: int | None = None
    max_value: float | None = None
    max_ts: int | None = None

    def add_sample(self, ts: int, value: float) -> None:
        self.add_summary(1, value, ts, ts, value, ts, value, ts)

    def add_summary(
        self,
        count: int,
        value_sum: float,
        first_ts: int,
        last_ts: int,
        min_value: float,
        min_ts: int,
        max_value: float,
        max_ts: int,
    ) -> None:
        if count <= 0:
            raise CompactionError(f"Invalid scalar summary count: {count}")
        self.count += count
        self.value_sum += value_sum
        self.first_ts = first_ts if self.first_ts is None else min(self.first_ts, first_ts)
        self.last_ts = last_ts if self.last_ts is None else max(self.last_ts, last_ts)
        if (self.min_value is None or min_value < self.min_value or
                (min_value == self.min_value and min_ts < (self.min_ts if self.min_ts is not None else min_ts))):
            self.min_value, self.min_ts = min_value, min_ts
        if (self.max_value is None or max_value > self.max_value or
                (max_value == self.max_value and max_ts < (self.max_ts if self.max_ts is not None else max_ts))):
            self.max_value, self.max_ts = max_value, max_ts


@dataclass
class MemoryDigest:
    count: int = 0
    sums: list[float] = field(default_factory=lambda: [0.0] * len(MEMORY_VALUE_COLUMNS))
    first_ts: int | None = None
    last_ts: int | None = None

    def add_sample(self, ts: int, values: Sequence[float]) -> None:
        self.add_summary(1, values, ts, ts)

    def add_summary(self, count: int, sums: Sequence[float], first_ts: int, last_ts: int) -> None:
        if count <= 0:
            raise CompactionError(f"Invalid memory summary count: {count}")
        self.count += count
        self.sums = [left + float(right) for left, right in zip(self.sums, sums)]
        self.first_ts = first_ts if self.first_ts is None else min(self.first_ts, first_ts)
        self.last_ts = last_ts if self.last_ts is None else max(self.last_ts, last_ts)


def ceil_bucket(timestamp: int) -> int:
    return ((timestamp + BUCKET_SECONDS - 1) // BUCKET_SECONDS) * BUCKET_SECONDS


def bucket_for(timestamp: int) -> int:
    return (timestamp // BUCKET_SECONDS) * BUCKET_SECONDS


def _say(message: str) -> None:
    print(message, flush=True)


def _reject_symlink_components(path: Path, *, include_leaf: bool = True) -> None:
    absolute = Path(os.path.abspath(path))
    parts = absolute.parts
    current = Path(parts[0])
    end = len(parts) if include_leaf else len(parts) - 1
    for part in parts[1:end]:
        current = current / part
        try:
            if current.is_symlink():
                raise CompactionError(f"Refusing symlink path component: {current}")
        except OSError as error:
            raise CompactionError(f"Unable to inspect path {current}: {error}") from error


def _check_source_file(path: Path) -> Path:
    _reject_symlink_components(path)
    if not path.exists() or not path.is_file():
        raise CompactionError(f"Source database is missing or not a regular file: {path}")
    for suffix in ("-wal", "-shm", "-journal"):
        sidecar = Path(str(path) + suffix)
        if sidecar.exists():
            raise CompactionError(
                f"Refusing database with SQLite sidecar {sidecar}; stop PulseBar and close/checkpoint the database first"
            )
    return path.absolute()


def _check_pulsebar_stopped() -> None:
    expected = {os.path.realpath(path) for path in APP_BUNDLE_PATHS}
    try:
        output = subprocess.run(
            ["ps", "-axo", "pid=,command="], check=True, capture_output=True, text=True
        ).stdout
    except (OSError, subprocess.CalledProcessError) as error:
        raise CompactionError(f"Could not confirm PulseBar is stopped: {error}") from error
    for line in output.splitlines():
        try:
            parts = shlex.split(line.strip())
        except ValueError:
            continue
        if len(parts) < 2:
            continue
        executable = os.path.realpath(parts[1])
        if executable in expected:
            raise CompactionError(
                f"PulseBar is running from {parts[1]} (pid {parts[0]}); quit it before compaction"
            )


def _source_connection(path: Path) -> sqlite3.Connection:
    uri = path.as_uri() + "?mode=ro"
    db: sqlite3.Connection | None = None
    try:
        db = sqlite3.connect(uri, uri=True, timeout=5)
        db.execute("PRAGMA query_only=ON")
        db.execute("BEGIN")
        db.row_factory = sqlite3.Row
        return db
    except sqlite3.Error as error:
        if db is not None:
            db.close()
        raise CompactionError(f"Unable to open source database read-only ({path}): {error}") from error


def _new_connection(path: Path) -> sqlite3.Connection:
    db: sqlite3.Connection | None = None
    try:
        db = sqlite3.connect(path, timeout=30)
        db.execute("PRAGMA auto_vacuum=INCREMENTAL")
        if db.execute("PRAGMA auto_vacuum").fetchone()[0] != 2:
            raise CompactionError(f"Incremental auto-vacuum was not enabled for {path}")
        db.execute("PRAGMA journal_mode=DELETE")
        db.execute("PRAGMA synchronous=FULL")
        db.execute("PRAGMA temp_store=FILE")
        db.execute("PRAGMA cache_size=-8192")
        db.row_factory = sqlite3.Row
        return db
    except (sqlite3.Error, OSError) as error:
        if db is not None:
            db.close()
        raise CompactionError(f"Unable to create replacement database ({path}): {error}") from error
    except BaseException:
        if db is not None:
            db.close()
        raise


def _table_exists(db: sqlite3.Connection, name: str) -> bool:
    return db.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (name,)
    ).fetchone() is not None


def _table_columns(db: sqlite3.Connection, name: str) -> set[str]:
    if not _table_exists(db, name):
        return set()
    return {row[1] for row in db.execute(f"PRAGMA table_info({name})")}


def _require_columns(db: sqlite3.Connection, table: str, columns: Iterable[str]) -> None:
    actual = _table_columns(db, table)
    missing = set(columns) - actual
    if missing:
        raise CompactionError(f"{table} is missing expected columns: {', '.join(sorted(missing))}")


def _create_metric_schema(db: sqlite3.Connection) -> None:
    db.executescript("""
        CREATE TABLE metric_samples(
            metric_id TEXT NOT NULL,
            unit TEXT NOT NULL,
            value REAL NOT NULL,
            ts INTEGER NOT NULL,
            PRIMARY KEY(metric_id, ts)
        );
        CREATE TABLE latest_metric_samples(
            metric_id TEXT PRIMARY KEY,
            unit TEXT NOT NULL,
            value REAL NOT NULL,
            ts INTEGER NOT NULL
        );
        CREATE TABLE store_metadata(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE metric_rollups(
            metric_id TEXT NOT NULL,
            unit TEXT NOT NULL,
            bucket_ts INTEGER NOT NULL,
            sample_count INTEGER NOT NULL,
            value_sum REAL NOT NULL,
            first_ts INTEGER NOT NULL,
            last_ts INTEGER NOT NULL,
            min_value REAL NOT NULL,
            min_ts INTEGER NOT NULL,
            max_value REAL NOT NULL,
            max_ts INTEGER NOT NULL,
            PRIMARY KEY(metric_id, unit, bucket_ts)
        );
    """)


def _create_sensor_schema(db: sqlite3.Connection) -> None:
    db.executescript("""
        CREATE TABLE sensor_samples(
            sensor_id TEXT NOT NULL,
            channel_type TEXT NOT NULL,
            value REAL NOT NULL,
            ts INTEGER NOT NULL,
            PRIMARY KEY(sensor_id, channel_type, ts)
        );
        CREATE TABLE sensor_rollups(
            sensor_id TEXT NOT NULL,
            channel_type TEXT NOT NULL,
            bucket_ts INTEGER NOT NULL,
            sample_count INTEGER NOT NULL,
            value_sum REAL NOT NULL,
            first_ts INTEGER NOT NULL,
            last_ts INTEGER NOT NULL,
            min_value REAL NOT NULL,
            min_ts INTEGER NOT NULL,
            max_value REAL NOT NULL,
            max_ts INTEGER NOT NULL,
            PRIMARY KEY(sensor_id, channel_type, bucket_ts)
        );
    """)


def _create_memory_schema(db: sqlite3.Connection) -> None:
    db.executescript("""
        CREATE TABLE memory_samples(
            ts INTEGER PRIMARY KEY,
            app_bytes REAL NOT NULL,
            wired_bytes REAL NOT NULL,
            active_bytes REAL NOT NULL,
            compressed_bytes REAL NOT NULL,
            cache_bytes REAL NOT NULL,
            free_bytes REAL NOT NULL,
            total_bytes REAL NOT NULL,
            pressure_percent REAL NOT NULL
        );
        CREATE TABLE memory_rollups(
            bucket_ts INTEGER PRIMARY KEY,
            sample_count INTEGER NOT NULL,
            first_ts INTEGER NOT NULL,
            last_ts INTEGER NOT NULL,
            app_sum REAL NOT NULL,
            wired_sum REAL NOT NULL,
            active_sum REAL NOT NULL,
            compressed_sum REAL NOT NULL,
            cache_sum REAL NOT NULL,
            free_sum REAL NOT NULL,
            total_sum REAL NOT NULL,
            pressure_sum REAL NOT NULL
        );
    """)


def _scalar_upsert_sql(table: str, key_columns: Sequence[str]) -> str:
    names = (*key_columns, "bucket_ts", "sample_count", "value_sum", "first_ts", "last_ts",
             "min_value", "min_ts", "max_value", "max_ts")
    names_sql = ", ".join(names)
    marks = ", ".join("?" for _ in names)
    key_sql = ", ".join(key_columns)
    return f"""
        INSERT INTO {table}({names_sql}) VALUES ({marks})
        ON CONFLICT({key_sql}, bucket_ts) DO UPDATE SET
            sample_count={table}.sample_count + excluded.sample_count,
            value_sum={table}.value_sum + excluded.value_sum,
            first_ts=MIN({table}.first_ts, excluded.first_ts),
            last_ts=MAX({table}.last_ts, excluded.last_ts),
            min_value=CASE
                WHEN excluded.min_value < {table}.min_value OR
                     (excluded.min_value = {table}.min_value AND excluded.min_ts < {table}.min_ts)
                THEN excluded.min_value ELSE {table}.min_value END,
            min_ts=CASE
                WHEN excluded.min_value < {table}.min_value OR
                     (excluded.min_value = {table}.min_value AND excluded.min_ts < {table}.min_ts)
                THEN excluded.min_ts ELSE {table}.min_ts END,
            max_value=CASE
                WHEN excluded.max_value > {table}.max_value OR
                     (excluded.max_value = {table}.max_value AND excluded.max_ts < {table}.max_ts)
                THEN excluded.max_value ELSE {table}.max_value END,
            max_ts=CASE
                WHEN excluded.max_value > {table}.max_value OR
                     (excluded.max_value = {table}.max_value AND excluded.max_ts < {table}.max_ts)
                THEN excluded.max_ts ELSE {table}.max_ts END
    """


class ScalarBucket:
    def __init__(self, key: tuple[str, str], bucket_ts: int):
        self.key = key
        self.bucket_ts = bucket_ts
        self.digest = ScalarDigest()

    def add(self, ts: int, value: float) -> None:
        self.digest.add_sample(ts, value)

    def row(self) -> tuple[Any, ...]:
        d = self.digest
        return (*self.key, self.bucket_ts, d.count, d.value_sum, d.first_ts, d.last_ts,
                d.min_value, d.min_ts, d.max_value, d.max_ts)


def _record_day_progress(prefix: str, ts: int, last_day: str | None) -> str:
    day = time.strftime("%Y-%m-%d", time.gmtime(ts))
    if day != last_day:
        _say(f"  {prefix} {day}")
    return day


def _copy_scalar_store(
    source: sqlite3.Connection,
    destination: sqlite3.Connection,
    *,
    table: str,
    rollup_table: str,
    key_columns: Sequence[str],
    cutoff: int,
    raw_cutoff: int,
) -> tuple[dict[tuple[str, str], ScalarDigest], dict[str, int]]:
    raw_columns = (*key_columns, "value", "ts")
    _require_columns(source, table, raw_columns)
    has_rollups = _table_exists(source, rollup_table)
    if has_rollups:
        rollup_columns = (*key_columns, "bucket_ts", "sample_count", "value_sum", "first_ts",
                          "last_ts", "min_value", "min_ts", "max_value", "max_ts")
        _require_columns(source, rollup_table, rollup_columns)

    output_table = "metric_rollups" if table == "metric_samples" else "sensor_rollups"
    insert_rollup = _scalar_upsert_sql(output_table, key_columns)
    digests: dict[tuple[str, str], ScalarDigest] = {}
    counts = {"source_raw_rows": 0, "retained_raw_rows": 0, "rolled_raw_rows": 0,
              "source_rollup_rows": 0, "retained_rollup_rows": 0}
    raw_counts: dict[tuple[str, str], int] = {}
    summarized_counts: dict[tuple[str, str], int] = {}

    if has_rollups:
        source_rollup_sql = (
            f"SELECT {', '.join(rollup_columns)} FROM {rollup_table} "
            "ORDER BY " + ", ".join((*key_columns, "bucket_ts"))
        )
        last_day: str | None = None
        for row in source.execute(source_rollup_sql):
            counts["source_rollup_rows"] += 1
            key = tuple(str(row[column]) for column in key_columns)
            bucket_ts = int(row["bucket_ts"])
            first_ts = int(row["first_ts"])
            if bucket_ts < cutoff or first_ts < cutoff:
                continue
            digest = digests.setdefault(key, ScalarDigest())
            digest.add_summary(
                int(row["sample_count"]), float(row["value_sum"]), first_ts,
                int(row["last_ts"]), float(row["min_value"]), int(row["min_ts"]),
                float(row["max_value"]), int(row["max_ts"]),
            )
            destination.execute(insert_rollup, tuple(row[column] for column in rollup_columns))
            counts["retained_rollup_rows"] += 1
            last_day = _record_day_progress(rollup_table, first_ts, last_day)

    key_sql = ", ".join(key_columns)
    raw_sql = f"INSERT INTO {table}({', '.join(raw_columns)}) VALUES (?, ?, ?, ?)"
    cursor = source.execute(
        f"SELECT {key_sql},value,ts FROM {table} NOT INDEXED WHERE ts >= ?",
        (cutoff,),
    )
    raw_batch: list[tuple[str, str, float, int]] = []
    bucket_batch: dict[tuple[str, str, int], ScalarBucket] = {}

    def flush_buckets() -> None:
        if bucket_batch:
            destination.executemany(insert_rollup, (bucket.row() for bucket in bucket_batch.values()))
            bucket_batch.clear()

    scanned = 0
    while rows := cursor.fetchmany(FETCH_ROWS):
        for row in rows:
            key = (str(row[0]), str(row[1]))
            value, ts = float(row[2]), int(row[3])
            scanned += 1
            counts["source_raw_rows"] += 1
            digests.setdefault(key, ScalarDigest()).add_sample(ts, value)
            if ts >= raw_cutoff:
                raw_batch.append((*key, value, ts))
                raw_counts[key] = raw_counts.get(key, 0) + 1
                counts["retained_raw_rows"] += 1
                continue

            summarized_counts[key] = summarized_counts.get(key, 0) + 1
            counts["rolled_raw_rows"] += 1
            bucket_ts = bucket_for(ts)
            bucket_key = (*key, bucket_ts)
            bucket = bucket_batch.get(bucket_key)
            if bucket is None:
                bucket = bucket_batch[bucket_key] = ScalarBucket(key, bucket_ts)
            bucket.add(ts, value)
            if len(bucket_batch) >= ROLLUP_BATCH_BUCKETS:
                flush_buckets()

        if raw_batch:
            destination.executemany(raw_sql, raw_batch)
            raw_batch.clear()
        if scanned and scanned % (FETCH_ROWS * 50) == 0:
            _say(f"{table}: scanned {scanned:,} retained-window rows; "
                 f"raw={counts['retained_raw_rows']:,} summarized={counts['rolled_raw_rows']:,}")

    flush_buckets()
    if raw_batch:
        destination.executemany(raw_sql, raw_batch)
    for key in sorted(digests):
        _say(f"{table}: {'/'.join(key)} raw={raw_counts.get(key, 0):,} "
             f"summarized={summarized_counts.get(key, 0):,}")

    return digests, counts


def _copy_memory_store(
    source: sqlite3.Connection,
    destination: sqlite3.Connection,
    *,
    cutoff: int,
    raw_cutoff: int,
) -> tuple[MemoryDigest, dict[str, int]]:
    raw_columns = ("ts", *MEMORY_VALUE_COLUMNS)
    _require_columns(source, "memory_samples", raw_columns)
    has_rollups = _table_exists(source, "memory_rollups")
    if has_rollups:
        rollup_columns = ("bucket_ts", "sample_count", "first_ts", "last_ts", *MEMORY_SUM_COLUMNS)
        _require_columns(source, "memory_rollups", rollup_columns)
    else:
        rollup_columns = ()

    counts = {"source_raw_rows": 0, "retained_raw_rows": 0, "rolled_raw_rows": 0,
              "source_rollup_rows": 0, "retained_rollup_rows": 0}
    digest = MemoryDigest()
    insert_rollup = (
        "INSERT INTO memory_rollups(bucket_ts, sample_count, first_ts, last_ts, "
        + ", ".join(MEMORY_SUM_COLUMNS)
        + ") VALUES (" + ", ".join("?" for _ in range(4 + len(MEMORY_SUM_COLUMNS))) + ") "
        "ON CONFLICT(bucket_ts) DO UPDATE SET "
        "sample_count=memory_rollups.sample_count+excluded.sample_count, "
        "first_ts=MIN(memory_rollups.first_ts,excluded.first_ts), "
        "last_ts=MAX(memory_rollups.last_ts,excluded.last_ts), "
        + ", ".join(f"{name}=memory_rollups.{name}+excluded.{name}" for name in MEMORY_SUM_COLUMNS)
    )

    if has_rollups:
        rollup_sql = f"SELECT {', '.join(rollup_columns)} FROM memory_rollups ORDER BY bucket_ts"
        last_day: str | None = None
        for row in source.execute(rollup_sql):
            counts["source_rollup_rows"] += 1
            bucket_ts, first_ts = int(row["bucket_ts"]), int(row["first_ts"])
            if bucket_ts < cutoff or first_ts < cutoff:
                continue
            sums = [float(row[name]) for name in MEMORY_SUM_COLUMNS]
            digest.add_summary(int(row["sample_count"]), sums, first_ts, int(row["last_ts"]))
            destination.execute(insert_rollup, tuple(row[column] for column in rollup_columns))
            counts["retained_rollup_rows"] += 1
            last_day = _record_day_progress("memory_rollups", first_ts, last_day)

    bucket_ts: int | None = None
    bucket_count = 0
    bucket_first: int | None = None
    bucket_last: int | None = None
    bucket_sums = [0.0] * len(MEMORY_VALUE_COLUMNS)
    raw_batch: list[tuple[Any, ...]] = []
    raw_insert = f"INSERT INTO memory_samples({', '.join(raw_columns)}) VALUES ({', '.join('?' for _ in raw_columns)})"
    last_day = None

    def flush_bucket() -> None:
        nonlocal bucket_ts, bucket_count, bucket_first, bucket_last, bucket_sums
        if bucket_ts is None:
            return
        destination.execute(insert_rollup, (bucket_ts, bucket_count, bucket_first, bucket_last, *bucket_sums))
        bucket_ts, bucket_count, bucket_first, bucket_last = None, 0, None, None
        bucket_sums = [0.0] * len(MEMORY_VALUE_COLUMNS)

    cursor = source.execute(
        f"SELECT {', '.join(raw_columns)} FROM memory_samples WHERE ts >= ? ORDER BY ts ASC",
        (cutoff,),
    )
    while rows := cursor.fetchmany(FETCH_ROWS):
        for row in rows:
            ts = int(row["ts"])
            values = [float(row[column]) for column in MEMORY_VALUE_COLUMNS]
            counts["source_raw_rows"] += 1
            last_day = _record_day_progress("memory_samples", ts, last_day)
            digest.add_sample(ts, values)
            if ts >= raw_cutoff:
                raw_batch.append((ts, *values))
                counts["retained_raw_rows"] += 1
                continue

            counts["rolled_raw_rows"] += 1
            current_bucket = bucket_for(ts)
            if bucket_ts is not None and current_bucket != bucket_ts:
                flush_bucket()
            if bucket_ts is None:
                bucket_ts, bucket_first = current_bucket, ts
            bucket_last = ts
            bucket_count += 1
            bucket_sums = [left + right for left, right in zip(bucket_sums, values)]
        if raw_batch:
            destination.executemany(raw_insert, raw_batch)
            raw_batch.clear()
    flush_bucket()
    _say(f"memory_samples: raw={counts['retained_raw_rows']} summarized={counts['rolled_raw_rows']}")
    return digest, counts


def _copy_metric_auxiliary(
    source: sqlite3.Connection,
    destination: sqlite3.Connection,
    cutoff: int,
) -> dict[str, int]:
    counts = {"metadata_rows": 0, "latest_rows": 0, "source_latest_rows": 0}
    if _table_exists(source, "store_metadata"):
        _require_columns(source, "store_metadata", ("key", "value"))
        source_rows: list[tuple[str, str]] = []
        for row in source.execute("SELECT key, value FROM store_metadata ORDER BY key"):
            source_rows.append((str(row[0]), str(row[1])))
        destination.executemany("INSERT INTO store_metadata(key,value) VALUES (?,?)", source_rows)
        counts["metadata_rows"] = len(source_rows)
        copied_rows = [tuple(row) for row in destination.execute("SELECT key,value FROM store_metadata ORDER BY key")]
        if copied_rows != source_rows:
            raise CompactionError("store_metadata did not copy exactly")
    if _table_exists(source, "latest_metric_samples"):
        _require_columns(source, "latest_metric_samples", ("metric_id", "unit", "value", "ts"))
        insert_sql = "INSERT INTO latest_metric_samples(metric_id,unit,value,ts) VALUES (?,?,?,?)"
        expected_latest: list[tuple[Any, ...]] = []
        for row in source.execute("SELECT metric_id,unit,value,ts FROM latest_metric_samples ORDER BY metric_id"):
            counts["source_latest_rows"] += 1
            if int(row["ts"]) >= cutoff:
                values = tuple(row)
                destination.execute(insert_sql, values)
                expected_latest.append(values)
                counts["latest_rows"] += 1
        copied_latest = [
            tuple(row) for row in destination.execute(
                "SELECT metric_id,unit,value,ts FROM latest_metric_samples ORDER BY metric_id"
            )
        ]
        if copied_latest != expected_latest:
            raise CompactionError("latest_metric_samples did not copy exactly within the 30-day cutoff")
    return counts


def _create_runtime_indexes(db: sqlite3.Connection, kind: str) -> None:
    if kind == "metric":
        db.executescript("""
            CREATE INDEX idx_metric_samples_expiry ON metric_samples(ts);
            CREATE INDEX idx_metric_rollups_expiry ON metric_rollups(bucket_ts);
        """)
    elif kind == "sensor":
        db.executescript("""
            CREATE INDEX idx_sensor_samples_expiry ON sensor_samples(ts);
            CREATE INDEX idx_sensor_rollups_expiry ON sensor_rollups(bucket_ts);
        """)


def _scalar_digest(
    db: sqlite3.Connection,
    raw_table: str,
    rollup_table: str,
    key_columns: Sequence[str],
) -> dict[tuple[str, str], ScalarDigest]:
    first_key, second_key = key_columns
    results: dict[tuple[str, str], ScalarDigest] = {}
    raw_sql = (
        f"SELECT {first_key},{second_key},value,ts FROM {raw_table} "
        f"ORDER BY {first_key},{second_key},ts"
    )
    for row in db.execute(raw_sql):
        results.setdefault((str(row[0]), str(row[1])), ScalarDigest()).add_sample(int(row[3]), float(row[2]))
    if _table_exists(db, rollup_table):
        rollup_sql = (
            f"SELECT {first_key},{second_key},sample_count,value_sum,first_ts,last_ts,"
            f"min_value,min_ts,max_value,max_ts FROM {rollup_table}"
        )
        for row in db.execute(rollup_sql):
            results.setdefault((str(row[0]), str(row[1])), ScalarDigest()).add_summary(
                int(row[2]), float(row[3]), int(row[4]), int(row[5]), float(row[6]), int(row[7]),
                float(row[8]), int(row[9]),
            )
    return results


def _memory_digest(db: sqlite3.Connection) -> MemoryDigest:
    result = MemoryDigest()
    for row in db.execute(f"SELECT ts,{', '.join(MEMORY_VALUE_COLUMNS)} FROM memory_samples ORDER BY ts"):
        result.add_sample(int(row[0]), [float(value) for value in row[1:]])
    if _table_exists(db, "memory_rollups"):
        query = "SELECT sample_count,first_ts,last_ts," + ", ".join(MEMORY_SUM_COLUMNS) + " FROM memory_rollups"
        for row in db.execute(query):
            result.add_summary(int(row[0]), [float(value) for value in row[3:]], int(row[1]), int(row[2]))
    return result


def _assert_scalar_digests_equal(
    label: str,
    expected: dict[tuple[str, str], ScalarDigest],
    actual: dict[tuple[str, str], ScalarDigest],
) -> None:
    if expected.keys() != actual.keys():
        missing = sorted(expected.keys() - actual.keys())[:3]
        extra = sorted(actual.keys() - expected.keys())[:3]
        raise CompactionError(f"{label} digest series mismatch (missing={missing}, extra={extra})")
    for key, left in expected.items():
        right = actual[key]
        if (left.count, left.first_ts, left.last_ts, left.min_ts, left.max_ts) != (
            right.count, right.first_ts, right.last_ts, right.min_ts, right.max_ts
        ):
            raise CompactionError(f"{label} count/timestamp/extrema mismatch for {key}")
        for name in ("value_sum", "min_value", "max_value"):
            a, b = float(getattr(left, name)), float(getattr(right, name))
            if not math.isclose(a, b, rel_tol=1e-10, abs_tol=1e-7):
                raise CompactionError(f"{label} {name} mismatch for {key}: source={a}, replacement={b}")


def _assert_memory_digests_equal(label: str, expected: MemoryDigest, actual: MemoryDigest) -> None:
    if (expected.count, expected.first_ts, expected.last_ts) != (actual.count, actual.first_ts, actual.last_ts):
        raise CompactionError(f"{label} count/timestamp mismatch")
    for column, left, right in zip(MEMORY_VALUE_COLUMNS, expected.sums, actual.sums):
        if not math.isclose(left, right, rel_tol=1e-10, abs_tol=1e-6):
            raise CompactionError(f"{label} {column} sum mismatch: source={left}, replacement={right}")


def _assert_age_bounds(db: sqlite3.Connection, *, kind: str, cutoff: int, raw_cutoff: int) -> None:
    raw_table = {"metric": "metric_samples", "sensor": "sensor_samples", "memory": "memory_samples"}[kind]
    raw_min = db.execute(f"SELECT MIN(ts) FROM {raw_table}").fetchone()[0]
    if raw_min is not None and int(raw_min) < raw_cutoff:
        raise CompactionError(f"{raw_table} still contains data older than the six-hour raw window")
    if kind == "metric":
        rollup_table, first_col = "metric_rollups", "first_ts"
        latest_min = db.execute("SELECT MIN(ts) FROM latest_metric_samples").fetchone()[0]
        if latest_min is not None and int(latest_min) < cutoff:
            raise CompactionError("latest_metric_samples contains an entry older than 30 days")
    elif kind == "sensor":
        rollup_table, first_col = "sensor_rollups", "first_ts"
    else:
        rollup_table, first_col = "memory_rollups", "first_ts"
    row = db.execute(f"SELECT MIN(bucket_ts), MIN({first_col}) FROM {rollup_table}").fetchone()
    if row[0] is not None and (int(row[0]) < cutoff or int(row[1]) < cutoff):
        raise CompactionError(f"{rollup_table} contains a bucket older than the 30-day cutoff")
    if kind in ("metric", "sensor"):
        stale_extrema = db.execute(
            f"SELECT 1 FROM {rollup_table} "
            "WHERE min_ts < ? OR max_ts < ? OR last_ts < first_ts LIMIT 1",
            (cutoff, cutoff),
        ).fetchone()
        if stale_extrema is not None:
            raise CompactionError(f"{rollup_table} contains an invalid or expired extrema timestamp")


def _check_integrity(db: sqlite3.Connection, path: Path) -> None:
    rows = db.execute("PRAGMA integrity_check").fetchall()
    if len(rows) != 1 or rows[0][0] != "ok":
        details = "; ".join(str(row[0]) for row in rows[:5])
        raise CompactionError(f"Integrity check failed for {path}: {details}")


def _copy_one_database(
    source_path: Path,
    destination_path: Path,
    *,
    kind: str,
    cutoff: int,
    raw_cutoff: int,
) -> dict[str, Any]:
    source = _source_connection(source_path)
    destination: sqlite3.Connection | None = None
    try:
        destination = _new_connection(destination_path)
        if kind == "metric":
            _create_metric_schema(destination)
            source_digest, counts = _copy_scalar_store(
                source, destination, table="metric_samples", rollup_table="metric_rollups",
                key_columns=("metric_id", "unit"), cutoff=cutoff, raw_cutoff=raw_cutoff,
            )
            auxiliary = _copy_metric_auxiliary(source, destination, cutoff)
            counts.update(auxiliary)
            _create_runtime_indexes(destination, kind)
            destination.commit()
            _assert_scalar_digests_equal(
                "metrics", source_digest,
                _scalar_digest(destination, "metric_samples", "metric_rollups", ("metric_id", "unit")),
            )
            _assert_age_bounds(destination, kind=kind, cutoff=cutoff, raw_cutoff=raw_cutoff)
        elif kind == "sensor":
            _create_sensor_schema(destination)
            source_digest, counts = _copy_scalar_store(
                source, destination, table="sensor_samples", rollup_table="sensor_rollups",
                key_columns=("sensor_id", "channel_type"), cutoff=cutoff, raw_cutoff=raw_cutoff,
            )
            _create_runtime_indexes(destination, kind)
            destination.commit()
            _assert_scalar_digests_equal(
                "sensors", source_digest,
                _scalar_digest(destination, "sensor_samples", "sensor_rollups", ("sensor_id", "channel_type")),
            )
            _assert_age_bounds(destination, kind=kind, cutoff=cutoff, raw_cutoff=raw_cutoff)
        else:
            _create_memory_schema(destination)
            source_digest, counts = _copy_memory_store(source, destination, cutoff=cutoff, raw_cutoff=raw_cutoff)
            destination.commit()
            _assert_memory_digests_equal("memory", source_digest, _memory_digest(destination))
            _assert_age_bounds(destination, kind=kind, cutoff=cutoff, raw_cutoff=raw_cutoff)

        _check_integrity(destination, destination_path)
        result = {
            "source": str(source_path),
            "replacement": str(destination_path),
            "bytes": destination_path.stat().st_size,
            "counts": counts,
            "integrity_check": "ok",
            "data_digest": "matched",
            "auto_vacuum": "incremental",
        }
        return result
    except BaseException:
        try:
            destination.rollback()
        except sqlite3.Error:
            pass
        raise
    finally:
        if destination is not None:
            destination.close()
        source.close()


def _same_device(paths: Sequence[Path]) -> int:
    devices = {path.parent.stat().st_dev for path in paths}
    if len(devices) != 1:
        raise CompactionError("All source databases must be on the same filesystem for safe installation")
    return next(iter(devices))


def _install_replacements(
    pairs: Sequence[tuple[Path, Path]],
    *,
    output_dir: Path,
) -> Path:
    sources = [source for source, _ in pairs]
    device = _same_device(sources)
    for source, replacement in pairs:
        if source.parent.stat().st_dev != device or replacement.stat().st_dev != device:
            raise CompactionError("Replacement databases and sources must share a filesystem for atomic renames")
    backup_dir = sources[0].parent / f"PulseBar-history-originals-{int(time.time())}-{uuid.uuid4().hex[:8]}"
    if backup_dir.exists() or backup_dir.is_symlink():
        raise CompactionError(f"Backup path already exists: {backup_dir}")
    backup_dir.mkdir()
    moved_originals: list[tuple[Path, Path]] = []
    installed: list[tuple[Path, Path]] = []
    try:
        for source, _ in pairs:
            backup = backup_dir / source.name
            if backup.exists():
                raise CompactionError(f"Backup target already exists: {backup}")
            os.replace(source, backup)
            moved_originals.append((source, backup))
        for source, replacement in pairs:
            os.replace(replacement, source)
            installed.append((source, replacement))
    except BaseException as original_error:
        rollback_errors: list[str] = []
        for source, replacement in reversed(installed):
            try:
                if source.exists():
                    os.replace(source, replacement)
            except OSError as error:
                rollback_errors.append(f"move replacement back for {source}: {error}")
        for source, backup in reversed(moved_originals):
            try:
                if backup.exists():
                    os.replace(backup, source)
            except OSError as error:
                rollback_errors.append(f"restore original {source}: {error}")
        if rollback_errors:
            raise CompactionError(
                f"Install failed ({original_error}); rollback also failed: {'; '.join(rollback_errors)}. "
                f"Originals and replacements remain at {backup_dir} and {output_dir} where possible."
            ) from original_error
        try:
            backup_dir.rmdir()
        except OSError:
            pass
        raise CompactionError(f"Install failed; original databases were restored: {original_error}") from original_error
    return backup_dir


def _validate_inputs(paths: Sequence[Path]) -> list[Path]:
    resolved = [_check_source_file(path) for path in paths]
    if len({os.path.realpath(path) for path in resolved}) != len(resolved):
        raise CompactionError("Metric, temperature, and memory inputs must be three distinct database files")
    _same_device(resolved)
    return resolved


def _source_signature(path: Path) -> tuple[int, int, int, int, int]:
    info = path.stat()
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _verify_sources_stable(paths: Sequence[Path], signatures: Sequence[tuple[int, int, int, int, int]]) -> None:
    for path, before in zip(paths, signatures):
        _check_source_file(path)
        if _source_signature(path) != before:
            raise CompactionError(f"Source database changed during compaction: {path}; discard these outputs and retry offline")


def _default_paths() -> tuple[Path, Path, Path]:
    root = Path.home() / "Library/Application Support/PulseBar"
    return (
        root / "MetricHistory.sqlite",
        root / "temperature-history.sqlite3",
        root / "memory-history.sqlite3",
    )


def _make_output_dir(requested: Path | None, source_paths: Sequence[Path]) -> Path:
    if requested is None:
        base = source_paths[0].parent / f"PulseBar-history-compacted-{int(time.time())}-{uuid.uuid4().hex[:8]}"
    else:
        base = requested.absolute()
    _reject_symlink_components(base, include_leaf=False)
    if base.exists() or base.is_symlink():
        raise CompactionError(f"Output directory already exists; refusing to overwrite: {base}")
    base.parent.mkdir(parents=True, exist_ok=True)
    if base.parent.stat().st_dev != source_paths[0].parent.stat().st_dev:
        raise CompactionError("Output directory must be on the same filesystem as the source databases")
    base.mkdir()
    return base


def compact(
    metric_db: Path,
    temperature_db: Path,
    memory_db: Path,
    output_dir: Path | None = None,
    *,
    now: int | None = None,
    install: bool = False,
    check_process: bool = True,
) -> dict[str, Any]:
    if check_process:
        _check_pulsebar_stopped()
    sources = _validate_inputs((metric_db, temperature_db, memory_db))
    source_signatures = [_source_signature(path) for path in sources]
    now_value = int(time.time()) if now is None else int(now)
    # Match the runtime raw/rollup split at complete minute boundaries.
    raw_cutoff = bucket_for(now_value - RAW_SECONDS)
    cutoff = ceil_bucket(now_value - RETENTION_SECONDS)
    output = _make_output_dir(output_dir, sources)
    names = ("MetricHistory.sqlite", "temperature-history.sqlite3", "memory-history.sqlite3")
    kinds = ("metric", "sensor", "memory")
    results: list[dict[str, Any]] = []

    _say(f"Compacting offline history through {time.strftime('%Y-%m-%d %H:%M:%S UTC', time.gmtime(now_value))}")
    _say(f"Keeping raw from {time.strftime('%Y-%m-%d %H:%M:%S UTC', time.gmtime(raw_cutoff))}; "
         f"retaining summaries from {time.strftime('%Y-%m-%d %H:%M:%S UTC', time.gmtime(cutoff))}")
    for source, name, kind in zip(sources, names, kinds):
        destination = output / name
        results.append(_copy_one_database(
            source, destination, kind=kind, cutoff=cutoff, raw_cutoff=raw_cutoff,
        ))

    _verify_sources_stable(sources, source_signatures)
    if check_process:
        _check_pulsebar_stopped()

    backup: Path | None = None
    if install:
        backup = _install_replacements(
            list(zip(sources, (Path(item["replacement"]) for item in results))),
            output_dir=output,
        )
        for item, source in zip(results, sources):
            item["installed_at"] = str(source)
        _say(f"Installed all three verified databases; originals preserved in {backup}")

    summary = {
        "now": now_value,
        "raw_cutoff": raw_cutoff,
        "retention_cutoff": cutoff,
        "raw_window_seconds": RAW_SECONDS,
        "summary_bucket_seconds": BUCKET_SECONDS,
        "retention_seconds": RETENTION_SECONDS,
        "output_dir": str(output),
        "installed": bool(install),
        "originals_backup_dir": str(backup) if backup else None,
        "databases": results,
    }
    return summary


def build_parser() -> argparse.ArgumentParser:
    defaults = _default_paths()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--metric-db", type=Path, default=defaults[0], help=f"metric DB (default: {defaults[0]})")
    parser.add_argument("--temperature-db", type=Path, default=defaults[1], help=f"temperature DB (default: {defaults[1]})")
    parser.add_argument("--memory-db", type=Path, default=defaults[2], help=f"memory DB (default: {defaults[2]})")
    parser.add_argument("--output-dir", type=Path, help="new destination directory; must not already exist")
    parser.add_argument("--now", type=int, help="fixed Unix timestamp for reproducible compaction")
    parser.add_argument("--install", action="store_true", help="install replacements after validation and preserve originals")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        summary = compact(
            args.metric_db, args.temperature_db, args.memory_db, args.output_dir,
            now=args.now, install=args.install,
        )
    except (CompactionError, sqlite3.Error, OSError) as error:
        print(f"Compaction failed: {error}", file=sys.stderr)
        return 2
    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

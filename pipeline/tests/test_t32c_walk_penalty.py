"""Tests for T32c heuristic walk_penalty ETL and seed invariants."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.etl.pedestrian_penalty import (
    CAP_MAX,
    DEFAULT_WALK_PENALTY_SEED,
    cap_count,
    load_walk_penalty_to_sqlite,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"


def test_cap_count_bounds() -> None:
    assert cap_count(-2) == 0
    assert cap_count(0) == 0
    assert cap_count(2) == 2
    assert cap_count(99) == CAP_MAX


def test_seed_schema_and_caps() -> None:
    assert DEFAULT_WALK_PENALTY_SEED.is_file()
    data = json.loads(DEFAULT_WALK_PENALTY_SEED.read_text(encoding="utf-8"))
    for key in ("source_ids", "licence", "attribution", "fetched_at", "stats", "profiles"):
        assert key in data
    profiles = data["profiles"]
    assert len(profiles) > 0
    for uid, row in profiles.items():
        assert uid
        for f in ("signalized", "zebra", "footbridge", "subway", "stairs", "escalator", "lift"):
            v = row[f]
            assert isinstance(v, int) and 0 <= v <= CAP_MAX
        cf = row["covered_frac"]
        assert isinstance(cf, (int, float)) and 0.0 <= cf <= 1.0
        assert any(row[f] > 0 for f in ("signalized", "zebra", "footbridge", "subway", "stairs", "escalator", "lift")) or cf > 0.0
    assert profiles["MTR:CAB"]["signalized"] > 0
    assert profiles["MTR:MOK"]["signalized"] > 0


def test_load_walk_penalty_to_sqlite_round_trip() -> None:
    conn = sqlite3.connect(":memory:")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    summary = load_walk_penalty_to_sqlite(conn, DEFAULT_WALK_PENALTY_SEED)
    assert summary["row_count"] > 0
    cnt = conn.execute("SELECT COUNT(*) FROM walk_penalty").fetchone()[0]
    assert cnt == summary["row_count"]
    conn.close()

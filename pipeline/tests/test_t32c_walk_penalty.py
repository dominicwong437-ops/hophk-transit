"""Tests for T32c-fix4 full-stop heuristic walk_penalty ETL and seed invariants."""

from __future__ import annotations

import gzip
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


def test_seed_schema_headers_coverage_and_caps() -> None:
    assert DEFAULT_WALK_PENALTY_SEED.is_file()
    raw = DEFAULT_WALK_PENALTY_SEED.read_bytes()
    assert len(gzip.compress(raw)) < 500_000

    data = json.loads(raw.decode("utf-8"))
    for key in ("source_ids", "sources", "live_db", "licence", "attribution", "fetched_at", "stats", "profiles"):
        assert key in data

    # Source and live DB provenance headers
    for src_key in ("outdoor", "indoor"):
        assert src_key in data["sources"]
        assert data["sources"][src_key]["raw_bytes"] > 0
        assert len(data["sources"][src_key]["sha256"]) == 64
    assert data["live_db"]["data_version"] == "20261226T131102Z"
    assert data["live_db"]["gz_bytes"] > 0
    assert len(data["live_db"]["gz_sha256"]) == 64
    assert data["live_db"]["raw_bytes"] > 0
    assert len(data["live_db"]["raw_sha256"]) == 64

    # Coverage denominator across all 25,048 live DB stops
    assert data["stats"]["stops_total"] == 25048
    profiles = data["profiles"]
    assert data["stats"]["profiles_emitted"] == len(profiles)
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

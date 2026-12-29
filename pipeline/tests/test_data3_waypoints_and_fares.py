"""Targeted unit tests for DATA-3 waypoints seed integrity & fare fixture live-format proof."""

from __future__ import annotations

import json
import sqlite3
import sys
from pathlib import Path

PIPELINE_DIR = Path(__file__).resolve().parent.parent
if str(PIPELINE_DIR) not in sys.path:
    sys.path.insert(0, str(PIPELINE_DIR))

from etl.td_gtfs_fares import load_compressed_td_gtfs_fares  # noqa: E402


def test_fixtures_gtfs_en_uses_live_4part_fare_ids():
    gtfs_dir = PIPELINE_DIR / "fixtures" / "gtfs_en"
    compressed, stats = load_compressed_td_gtfs_fares(gtfs_dir)
    assert stats["fare_rules_ok"] >= 5
    assert stats["fare_rules_skipped"] == 0
    assert ("1001", "1") in compressed  # KMB
    assert ("1002", "1") in compressed  # LWB
    assert ("1003", "1") in compressed  # CTB
    assert ("2006408", "1") in compressed  # GMB
    assert ("1009", "1") in compressed  # KMB+CTB


def test_waypoints_shape_seed_provenance_and_fit_guard():
    seed_path = PIPELINE_DIR / "data" / "waypoints_shape_seed.json"
    assert seed_path.is_file()
    payload = json.loads(seed_path.read_text(encoding="utf-8"))
    assert payload["upstream_repo"] == "hkbus/route-waypoints"
    assert len(payload["pinned_commit"]) == 40
    assert payload["row_count"] == len(payload["rows"])
    assert payload["row_count"] >= 70
    for row in payload["rows"]:
        assert row["source_type"] == "waypoints"
        assert row["point_count"] >= 2
        assert row["median_m"] <= 60.0
        assert row["p95_m"] <= 250.0
        assert len(row["source_sha256"]) == 64
        assert row["source_file"] in payload["sources"]
        assert payload["sources"][row["source_file"]]["sha256"] == row["source_sha256"]


def test_ddl_allows_waypoints_source_type():
    ddl = (PIPELINE_DIR / "schema" / "ddl.sql").read_text(encoding="utf-8")
    conn = sqlite3.connect(":memory:")
    conn.executescript(ddl)
    conn.execute(
        "INSERT INTO route_shape (route_uid, polyline, source_type, point_count, length_m) "
        "VALUES ('MTR:ISL:O:1', '??', 'waypoints', 2, 100.0)"
    )
    row = conn.execute("SELECT source_type FROM route_shape WHERE route_uid='MTR:ISL:O:1'").fetchone()
    assert row == ("waypoints",)

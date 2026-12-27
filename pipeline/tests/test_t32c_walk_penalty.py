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


def _make_feature(
    lat: float,
    lon: float,
    feature_type: int,
    length_m: float = 20.0,
    weather_proof: int = 0,
) -> dict:
    return {
        "attributes": {
            "FeatureType": feature_type,
            "WeatherProof": weather_proof,
            "Shape__Length": length_m,
        },
        "geometry": {
            "paths": [[[lon - 0.00005, lat], [lon + 0.00005, lat]]],
        },
    }


def test_aggregate_spatial_join_radius_cap_folding_covered_and_omission() -> None:
    from pipeline.etl.pedestrian_penalty import aggregate_walk_penalties

    stops = [
        ("S:IN", "MTR", 22.280000, 114.180000),
        ("S:ZERO", "CTB", 22.350000, 114.250000),  # far from all features -> omitted
    ]
    # ~50m north of S:IN (inside 120m) and ~250m north of S:IN (outside 120m)
    lat_in = 22.280450
    lat_out = 22.282250
    lon0 = 114.180000

    features = [
        # 4 signalized inside 120m -> capped at 3
        _make_feature(lat_in, lon0, 30, length_m=10.0, weather_proof=1),
        _make_feature(lat_in, lon0, 30, length_m=10.0, weather_proof=1),
        _make_feature(lat_in, lon0, 30, length_m=20.0, weather_proof=0),
        _make_feature(lat_in, lon0, 30, length_m=60.0, weather_proof=0),
        # Type folding: 31 (zebra) + 32 (cautionary) -> zebra == 2
        _make_feature(lat_in, lon0, 31, length_m=10.0, weather_proof=1),
        _make_feature(lat_in, lon0, 32, length_m=10.0, weather_proof=0),
        # Outside 120m -> must NOT be counted
        _make_feature(lat_out, lon0, 2, length_m=500.0, weather_proof=1),
    ]
    # Total inside length = 10+10+20+60+10+10 = 120.0, covered = 10+10+10 = 30.0 -> 0.25
    profiles, stats = aggregate_walk_penalties(stops, features, radius_m=120.0)

    assert stats["stops_total"] == 2
    assert stats["profiles_emitted"] == 1
    assert "S:ZERO" not in profiles
    assert "S:IN" in profiles
    prof = profiles["S:IN"]
    assert prof["signalized"] == 3  # capped from 4
    assert prof["zebra"] == 2  # 31 + 32 folded
    assert prof["footbridge"] == 0  # outside 120m ignored
    assert prof["covered_frac"] == 0.25
    assert stats["coverage_by_operator"] == {
        "CTB": {"covered": 0, "total": 1},
        "MTR": {"covered": 1, "total": 1},
    }

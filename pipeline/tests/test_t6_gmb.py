"""Offline tests for T6 GMB ETL parser."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.etl.ctb import load_ctb_to_sqlite
from pipeline.etl.gmb import load_gmb_to_sqlite
from pipeline.etl.kmb_lwb import load_kmb_lwb_to_sqlite
from pipeline.etl.nlb import load_nlb_to_sqlite
from pipeline.etl.td_gtfs import load_gtfs_to_sqlite

REPO_ROOT = Path(__file__).resolve().parents[2]
GMB_DIR = REPO_ROOT / "pipeline" / "fixtures" / "gmb"


def test_t6_fixtures_under_50kb():
    files = [f for f in GMB_DIR.iterdir() if f.is_file()]
    assert len(files) > 0
    for f in files:
        assert f.stat().st_size <= 50 * 1024, f"{f.name} exceeds 50KB"


def test_t3_t4_t5_t6_merge_and_upsert_preservation():
    conn = sqlite3.connect(":memory:")
    load_gtfs_to_sqlite(conn)
    load_kmb_lwb_to_sqlite(conn)
    load_ctb_to_sqlite(conn)
    load_nlb_to_sqlite(conn)

    # Seed fields owned by other stages on GMB:HKI-1:O:1 and GMB:20000001
    conn.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, is_joint_op, gtfs_id, bbi_scheme_id, start_date, end_date, active, source_id) "
        "VALUES ('GMB:HKI-1:O:1', 'GMB', 'GMB', '1', 'O', '1', 0, 'GTFS_GMB_1', 'BBI_GMB', '20260101', '20261231', 1, 'td_gtfs_en')"
    )
    conn.execute(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source, gtfs_stop_id) "
        "VALUES ('GMB:20000001', 'GMB', 'GMB', '20000001', 'x', 'x', 22.28, 114.15, 1, 'td_gtfs_en', 'gtfs', 'G_GMB_1')"
    )

    report = load_gmb_to_sqlite(conn)
    assert report["quarantine"] == []

    # Both cross-region routes must coexist with no PK collision
    assert conn.execute(
        "SELECT COUNT(*) FROM route WHERE route_uid IN ('GMB:HKI-1:O:1', 'GMB:NT-1:O:1')"
    ).fetchone()[0] == 2

    # GMB route_id (200002) must NOT be written into route.gtfs_id
    nt_route = conn.execute(
        "SELECT operator, mode, gtfs_id FROM route WHERE route_uid = 'GMB:NT-1:O:1'"
    ).fetchone()
    assert nt_route == ("GMB", "GMB", None)

    # Upsert must preserve gtfs_id, bbi_scheme_id, start_date, end_date, stop.gtfs_stop_id
    hki_route = conn.execute(
        "SELECT gtfs_id, bbi_scheme_id, start_date, end_date FROM route WHERE route_uid = 'GMB:HKI-1:O:1'"
    ).fetchone()
    assert hki_route == ("GTFS_GMB_1", "BBI_GMB", "20260101", "20261231")

    assert conn.execute(
        "SELECT gtfs_stop_id FROM stop WHERE stop_uid = 'GMB:20000001'"
    ).fetchone()[0] == "G_GMB_1"

    # All loaded GMB route_stop rows must have has_eta = 1
    assert conn.execute(
        "SELECT MIN(has_eta) FROM route_stop WHERE route_uid IN ('GMB:HKI-1:O:1', 'GMB:NT-1:O:1')"
    ).fetchone()[0] == 1
    conn.close()


def _write_json(path: Path, data: dict) -> None:
    path.write_text(json.dumps(data), encoding="utf-8")


def test_gmb_quarantine_cases(tmp_path: Path):
    gmb_dir = tmp_path / "gmb"
    gmb_dir.mkdir()
    _write_json(
        gmb_dir / "routes.json",
        {
            "data": [
                {"region": "HKI", "route_code": "R_FLOAT"},
                {"region": "HKI", "route_code": "R_BOOL"},
                {"region": "HKI", "route_code": "R_SUP"},
                {"region": "HKI", "route_code": "R_GAP"},
                {"region": "HKI", "route_code": "R_DUP"},
                {"region": "HKI", "route_code": "R_TAIL"},
                {"region": "HKI", "route_code": "R_RS_BAD"},
                {"region": "KLN", "route_code": "R_BADBOUND"},
                {"region": "ZZZ", "route_code": "R_BADREG"},
                {"route_code": "R_NOREG"},
            ]
        },
    )
    _write_json(
        gmb_dir / "route_details.json",
        {
            "data": [
                {"route_id": 1, "region": "HKI", "route_code": "R_FLOAT", "route_seq": 1},
                {"route_id": 2, "region": "HKI", "route_code": "R_BOOL", "route_seq": 1},
                {"route_id": 3, "region": "HKI", "route_code": "R_SUP", "route_seq": 1},
                {"route_id": 4, "region": "HKI", "route_code": "R_GAP", "route_seq": 1},
                {"route_id": 5, "region": "HKI", "route_code": "R_DUP", "route_seq": 1},
                {"route_id": 6, "region": "HKI", "route_code": "R_TAIL", "route_seq": 1},
                {"route_id": 7, "region": "HKI", "route_code": "R_RS_BAD", "route_seq": 1},
                {"route_id": 8, "region": "KLN", "route_code": "R_BADBOUND", "route_seq": 9},
            ]
        },
    )
    _write_json(
        gmb_dir / "stops.json",
        {
            "data": [
                {"stop_id": 1, "name_tc": "站1", "name_en": "S1", "lat": 22.3, "lon": 114.2},
                {"stop_id": 2, "name_tc": "站2", "name_en": "S2", "lat": 22.31, "lon": 114.21},
                {"stop_id": 3, "name_tc": "外", "name_en": "OOB", "lat": 24.0, "lon": 114.2},
            ]
        },
    )
    _write_json(
        gmb_dir / "route_stops.json",
        {
            "data": [
                {"region": "HKI", "route_code": "R_FLOAT", "route_seq": 1, "stop_seq": 1.5, "stop_id": 1},
                {"region": "HKI", "route_code": "R_BOOL", "route_seq": 1, "stop_seq": True, "stop_id": 1},
                {"region": "HKI", "route_code": "R_SUP", "route_seq": 1, "stop_seq": "²", "stop_id": 1},
                {"region": "HKI", "route_code": "R_GAP", "route_seq": 1, "stop_seq": 1, "stop_id": 1},
                {"region": "HKI", "route_code": "R_GAP", "route_seq": 1, "stop_seq": 3, "stop_id": 2},
                {"region": "HKI", "route_code": "R_DUP", "route_seq": 1, "stop_seq": 1, "stop_id": 1},
                {"region": "HKI", "route_code": "R_DUP", "route_seq": 1, "stop_seq": 1, "stop_id": 2},
                {"region": "HKI", "route_code": "R_TAIL", "route_seq": 1, "stop_seq": 1, "stop_id": 1},
                {"region": "HKI", "route_code": "R_TAIL", "route_seq": 1, "stop_seq": 2, "stop_id": 999},
                {"region": "HKI", "route_code": "R_RS_BAD", "route_seq": 1, "stop_seq": 1, "stop_id": 1},
                {"region": "HKI", "route_code": "R_RS_BAD", "stop_seq": 2, "stop_id": 2},
            ]
        },
    )

    conn = sqlite3.connect(":memory:")
    report = load_gmb_to_sqlite(conn, gmb_dir=gmb_dir)
    reasons = [q["reason"] for q in report["quarantine"]]
    assert "unknown_region:ZZZ" in reasons
    assert "unknown_region:" in reasons
    assert "invalid_route_seq:9" in reasons
    assert "invalid_route_seq:None" in reasons
    assert "invalid_or_out_of_hk_coords" in reasons
    assert "orphan_stop:999" in reasons
    assert "tainted_by_quarantined_stop" in reasons
    assert "invalid_seq:1.5" in reasons
    assert "invalid_seq:True" in reasons
    assert "invalid_seq:²" in reasons
    assert "gap_seq" in reasons
    assert "dup_seq" in reasons

    # Tail-stop tainted routes must write 0 route_stop rows
    assert conn.execute(
        "SELECT COUNT(*) FROM route_stop WHERE route_uid = 'GMB:HKI-R_TAIL:O:1'"
    ).fetchone()[0] == 0
    assert conn.execute(
        "SELECT COUNT(*) FROM route_stop WHERE route_uid = 'GMB:HKI-R_RS_BAD:O:1'"
    ).fetchone()[0] == 0
    conn.close()

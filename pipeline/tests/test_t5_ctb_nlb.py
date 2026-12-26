"""Offline tests for T5 CTB and NLB ETL parsers."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.etl.ctb import load_ctb_to_sqlite
from pipeline.etl.kmb_lwb import load_kmb_lwb_to_sqlite
from pipeline.etl.nlb import load_nlb_to_sqlite
from pipeline.etl.td_gtfs import load_gtfs_to_sqlite

REPO_ROOT = Path(__file__).resolve().parents[2]
CTB_DIR = REPO_ROOT / "pipeline" / "fixtures" / "ctb"
NLB_DIR = REPO_ROOT / "pipeline" / "fixtures" / "nlb"
GTFS_EN_DIR = REPO_ROOT / "pipeline" / "fixtures" / "gtfs_en"


def test_t5_fixtures_under_50kb():
    for d in (CTB_DIR, NLB_DIR):
        files = [f for f in d.iterdir() if f.is_file()]
        assert len(files) > 0
        for f in files:
            assert f.stat().st_size <= 50 * 1024, f"{f.name} exceeds 50KB"


def test_t3_t4_t5_merge_same_db_and_preserves_fields():
    conn = sqlite3.connect(":memory:")
    load_gtfs_to_sqlite(conn)
    load_kmb_lwb_to_sqlite(conn)

    # Seed BBI / date / gtfs_stop_id fields owned by other stages
    conn.execute(
        "UPDATE route SET bbi_scheme_id = 'BBI_TEST', start_date = '20260101', end_date = '20261231' "
        "WHERE route_uid IN ('CTB:10:O:1', 'NLB:1:O:1')"
    )
    conn.execute(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source, gtfs_stop_id) "
        "VALUES ('CTB:001101', 'CTB', 'BUS', '001101', 'x', 'x', 22.29, 114.20, 1, 'td_gtfs_en', 'gtfs', 'G_CTB_1')"
    )
    conn.execute(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source, gtfs_stop_id) "
        "VALUES ('NLB:2', 'NLB', 'BUS', '2', 'x', 'x', 22.26, 114.00, 1, 'td_gtfs_en', 'gtfs', 'G_NLB_2')"
    )

    ctb_report = load_ctb_to_sqlite(conn)
    nlb_report = load_nlb_to_sqlite(conn)

    assert ctb_report["quarantine"] == []
    assert nlb_report["quarantine"] == []

    # Joint-op routes must appear only once per route_uid (no double-count across T3/T4/T5)
    for uid in ("KMB+CTB:101:O:1", "LWB+CTB:A11:O:1"):
        row = conn.execute(
            "SELECT COUNT(*), MAX(is_joint_op) FROM route WHERE route_uid = ?",
            (uid,),
        ).fetchone()
        assert row == (1, 1), f"Expected 1 joint-op row for {uid}, got {row}"

    # NLB gtfs_id must remain '1005' from TD GTFS (never overwritten by NLB routeId '1')
    nlb_route = conn.execute(
        "SELECT gtfs_id, bbi_scheme_id, start_date, end_date FROM route WHERE route_uid = 'NLB:1:O:1'"
    ).fetchone()
    assert nlb_route == ("1005", "BBI_TEST", "20260101", "20261231")

    # CTB upsert must preserve bbi_scheme_id, start_date, end_date
    ctb_route = conn.execute(
        "SELECT gtfs_id, bbi_scheme_id, start_date, end_date FROM route WHERE route_uid = 'CTB:10:O:1'"
    ).fetchone()
    assert ctb_route == ("1003", "BBI_TEST", "20260101", "20261231")

    # Stop upserts must preserve gtfs_stop_id
    assert conn.execute(
        "SELECT gtfs_stop_id FROM stop WHERE stop_uid = 'CTB:001101'"
    ).fetchone()[0] == "G_CTB_1"
    assert conn.execute(
        "SELECT gtfs_stop_id FROM stop WHERE stop_uid = 'NLB:2'"
    ).fetchone()[0] == "G_NLB_2"

    # CTB and NLB route_stop rows must have has_eta = 1
    assert conn.execute(
        "SELECT MIN(has_eta) FROM route_stop WHERE route_uid = 'CTB:10:O:1'"
    ).fetchone()[0] == 1
    assert conn.execute(
        "SELECT MIN(has_eta) FROM route_stop WHERE route_uid = 'NLB:1:O:1'"
    ).fetchone()[0] == 1

    # NLB fare_stage must have source_id='nlb_stop' and concession_eligible IS NULL
    nlb_fares = conn.execute(
        "SELECT source_id, concession_eligible, fare_full_cents FROM fare_stage WHERE route_uid = 'NLB:1:O:1' AND from_seq = 1"
    ).fetchall()
    assert len(nlb_fares) == 2
    for src, conc, cents in nlb_fares:
        assert src == "nlb_stop"
        assert conc is None
        assert cents in (1280, 2100)

    conn.close()


def _write_json(path: Path, data: dict) -> None:
    path.write_text(json.dumps(data), encoding="utf-8")


def test_ctb_quarantine_invalid_seq_coords_orphan_lookup_miss_bound_and_tail_stop(tmp_path: Path):
    # Mini GTFS routes.txt for CTB unit test
    gtfs_dir = tmp_path / "gtfs_en"
    gtfs_dir.mkdir()
    (gtfs_dir / "routes.txt").write_text(
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        "1,CTB,R_FLOAT,Float,3\n"
        "2,CTB,R_BOOL,Bool,3\n"
        "3,CTB,R_SUP,Sup,3\n"
        "4,CTB,R_GAP,Gap,3\n"
        "5,CTB,R_DUP,Dup,3\n"
        "6,CTB,R_TAIL,Tail,3\n"
        "7,CTB,R_BOUND_TAIL,BoundTail,3\n",
        encoding="utf-8",
    )

    ctb_dir = tmp_path / "ctb"
    ctb_dir.mkdir()
    _write_json(
        ctb_dir / "routes.json",
        {
            "data": [
                {"route": "R_FLOAT", "bound": "O"},
                {"route": "R_BOOL", "bound": "O"},
                {"route": "R_SUP", "bound": "O"},
                {"route": "R_GAP", "bound": "O"},
                {"route": "R_DUP", "bound": "O"},
                {"route": "R_TAIL", "bound": "O"},
                {"route": "R_BOUND_TAIL", "bound": "O"},
                {"route": "R_MISS", "bound": "O"},
                {"route": "R_NOBOUND"},
                {"route": "R_BADBOUND", "bound": "X"},
            ]
        },
    )
    _write_json(
        ctb_dir / "stops.json",
        {
            "data": [
                {"stop": "S1", "name_tc": "站1", "name_en": "S1", "lat": "22.3", "long": "114.2"},
                {"stop": "S2", "name_tc": "站2", "name_en": "S2", "lat": "22.31", "long": "114.21"},
                {"stop": "S_OOB", "name_tc": "外", "name_en": "OOB", "lat": "23.5", "long": "114.2"},
            ]
        },
    )
    _write_json(
        ctb_dir / "route_stops.json",
        {
            "data": [
                {"route": "R_FLOAT", "dir": "O", "seq": 1.5, "stop": "S1"},
                {"route": "R_BOOL", "dir": "O", "seq": True, "stop": "S1"},
                {"route": "R_SUP", "dir": "O", "seq": "²", "stop": "S1"},
                {"route": "R_GAP", "dir": "O", "seq": 1, "stop": "S1"},
                {"route": "R_GAP", "dir": "O", "seq": 3, "stop": "S2"},
                {"route": "R_DUP", "dir": "O", "seq": 1, "stop": "S1"},
                {"route": "R_DUP", "dir": "O", "seq": 1, "stop": "S2"},
                {"route": "R_TAIL", "dir": "O", "seq": 1, "stop": "S1"},
                {"route": "R_TAIL", "dir": "O", "seq": 2, "stop": "S_MISSING"},
                {"route": "R_BOUND_TAIL", "dir": "O", "seq": 1, "stop": "S1"},
                {"route": "R_BOUND_TAIL", "seq": 2, "stop": "S2"},
            ]
        },
    )

    conn = sqlite3.connect(":memory:")
    report = load_ctb_to_sqlite(conn, ctb_dir=ctb_dir, gtfs_en_dir=gtfs_dir)
    reasons = [q["reason"] for q in report["quarantine"]]
    assert "unknown_bound:" in reasons
    assert "unknown_bound:X" in reasons
    assert "gtfs_lookup_miss" in reasons
    assert "invalid_or_out_of_hk_coords" in reasons
    assert "orphan_stop:S_MISSING" in reasons
    assert "tainted_by_quarantined_stop" in reasons
    assert "invalid_seq:1.5" in reasons
    assert "invalid_seq:True" in reasons
    assert "invalid_seq:²" in reasons
    assert "gap_seq" in reasons
    assert "dup_seq" in reasons

    # Tail-stop quarantined routes must write 0 route_stop rows (no silent truncation)
    assert conn.execute(
        "SELECT COUNT(*) FROM route_stop WHERE route_uid = 'CTB:R_TAIL:O:1'"
    ).fetchone()[0] == 0
    assert conn.execute(
        "SELECT COUNT(*) FROM route_stop WHERE route_uid = 'CTB:R_BOUND_TAIL:O:1'"
    ).fetchone()[0] == 0
    conn.close()


def test_nlb_quarantine_invalid_seq_coords_bound_fare_and_tail_stop(tmp_path: Path):
    nlb_dir = tmp_path / "nlb"
    nlb_dir.mkdir()
    _write_json(
        nlb_dir / "routes.json",
        {
            "routes": [
                {"routeId": 1, "routeNo": "N1", "bound": "O", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 2, "routeNo": "N2", "bound": "O", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 3, "routeNo": "N3", "bound": "O", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 4, "routeNo": "N4", "bound": "Z", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 5, "routeNo": "N5", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 6, "routeNo": "N6", "bound": "O", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 7, "routeNo": "N7", "bound": "O", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 8, "routeNo": "N8", "bound": "O", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 9, "routeNo": "N9", "bound": "O", "routeName_c": "A > B", "routeName_e": "A > B"},
            ]
        },
    )
    _write_json(
        nlb_dir / "stops.json",
        {
            "routeStops": {
                "1": [{"stopId": "10", "latitude": "22.25", "longitude": "113.95", "seq": 1.2, "fare": "10.0"}],
                "2": [{"stopId": "11", "latitude": "22.25", "longitude": "113.95", "seq": False, "fare": "10.0"}],
                "3": [
                    {"stopId": "12", "latitude": "22.25", "longitude": "113.95", "seq": 1, "fare": "10.0"},
                    {"stopId": "13", "latitude": "10.0", "longitude": "113.95", "seq": 2, "fare": "10.0"},
                ],
                "9": [{"stopId": "21", "latitude": "22.25", "longitude": "113.95", "seq": "²", "fare": "10.0"}],
                "6": [
                    {"stopId": "14", "latitude": "22.25", "longitude": "113.95", "seq": 1, "fare": "10.0"},
                    {"stopId": "15", "latitude": "22.25", "longitude": "113.95", "seq": 3, "fare": "10.0"},
                ],
                "7": [
                    {"stopId": "16", "latitude": "22.25", "longitude": "113.95", "seq": 1, "fare": "10.0"},
                    {"stopId": "17", "latitude": "22.25", "longitude": "113.95", "seq": 1, "fare": "10.0"},
                ],
                "8": [
                    {"stopId": "18", "latitude": "22.25", "longitude": "113.95", "seq": 1, "fare": "NaN", "fareHoliday": "-5.0"},
                    {"stopId": "19", "latitude": "22.26", "longitude": "113.96", "seq": 2, "fare": "12.345", "fareHoliday": True},
                    {"stopId": "22", "latitude": "22.27", "longitude": "113.97", "seq": 3, "fare": "1e30", "fareHoliday": "999999999999999999999"},
                ],
                "999": [{"stopId": "20", "latitude": "22.25", "longitude": "113.95", "seq": 1, "fare": "5.0"}],
            }
        },
    )

    conn = sqlite3.connect(":memory:")
    report = load_nlb_to_sqlite(conn, nlb_dir=nlb_dir)
    reasons = [q["reason"] for q in report["quarantine"]]
    assert "unknown_bound:Z" in reasons
    assert "unknown_bound:" in reasons
    assert "orphan_route" in reasons
    assert "invalid_or_out_of_hk_coords" in reasons
    assert "tainted_by_quarantined_stop" in reasons
    assert "invalid_seq:1.2" in reasons
    assert "invalid_seq:False" in reasons
    assert "invalid_seq:²" in reasons
    assert "gap_seq" in reasons
    assert "dup_seq" in reasons
    assert "invalid_fare:NaN" in reasons
    assert "invalid_fare:-5.0" in reasons
    assert "invalid_fare:12.345" in reasons
    assert "invalid_fare:True" in reasons
    assert "invalid_fare:1e30" in reasons
    assert "invalid_fare:999999999999999999999" in reasons

    # Tail-stop quarantined route N3 must write 0 route_stop and 0 fare_stage rows
    assert conn.execute(
        "SELECT COUNT(*) FROM route_stop WHERE route_uid = 'NLB:N3:O:1'"
    ).fetchone()[0] == 0
    assert conn.execute(
        "SELECT COUNT(*) FROM fare_stage WHERE route_uid = 'NLB:N3:O:1'"
    ).fetchone()[0] == 0
    # N8 invalid fares must not insert bad fare_stage rows
    assert conn.execute(
        "SELECT COUNT(*) FROM fare_stage WHERE route_uid = 'NLB:N8:O:1'"
    ).fetchone()[0] == 0
    conn.close()

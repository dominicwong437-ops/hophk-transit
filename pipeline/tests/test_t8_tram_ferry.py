"""Offline tests for T8 Tram/Ferry static-only ETL parser."""

from __future__ import annotations

import sqlite3
from pathlib import Path

from pipeline.etl.ctb import load_ctb_to_sqlite
from pipeline.etl.gmb import load_gmb_to_sqlite
from pipeline.etl.kmb_lwb import load_kmb_lwb_to_sqlite
from pipeline.etl.nlb import load_nlb_to_sqlite
from pipeline.etl.td_gtfs import load_gtfs_to_sqlite
from pipeline.etl.tram_ferry import load_tram_ferry_to_sqlite


def test_t3_t4_t5_t6_t8_merge_and_upsert_preservation():
    conn = sqlite3.connect(":memory:")
    load_gtfs_to_sqlite(conn)
    load_kmb_lwb_to_sqlite(conn)
    load_ctb_to_sqlite(conn)
    load_nlb_to_sqlite(conn)
    load_gmb_to_sqlite(conn)

    # Seed fields owned by other stages on TRAM:E:O:1 and verify preservation
    conn.execute(
        "UPDATE route SET bbi_scheme_id = 'BBI_TRAM', start_date = '20260101', end_date = '20261231' "
        "WHERE route_uid = 'TRAM:E:O:1'"
    )

    report = load_tram_ferry_to_sqlite(conn)
    # Excluded agencies (DB/XB/PI/PTRAM) in gtfs_en fixture must be quarantined
    assert any(q["reason"].startswith("excluded_agency:") for q in report["quarantine"])

    # TRAM and FERRY routes must exist with mode TRAM/FERRY and has_eta == 0
    tram_row = conn.execute(
        "SELECT operator, mode, gtfs_id, bbi_scheme_id, start_date, end_date FROM route WHERE route_uid = 'TRAM:E:O:1'"
    ).fetchone()
    assert tram_row == ("TRAM", "TRAM", "1006", "BBI_TRAM", "20260101", "20261231")

    ferry_row = conn.execute(
        "SELECT operator, mode, gtfs_id FROM route WHERE route_uid = 'FERRY:SF:O:1'"
    ).fetchone()
    assert ferry_row == ("FERRY", "FERRY", "1007")

    assert conn.execute(
        "SELECT MAX(has_eta) FROM route_stop WHERE route_uid IN ('TRAM:E:O:1', 'FERRY:SF:O:1')"
    ).fetchone()[0] == 0

    # Tier-B HKKF and excluded agencies must be absent from route table
    bad_count = conn.execute(
        "SELECT COUNT(*) FROM route WHERE operator IN ('HKKF', 'FORTUNE', 'DB', 'XB', 'PI', 'PTRAM')"
    ).fetchone()[0]
    assert bad_count == 0
    conn.close()


def _write_gtfs(base: Path, routes: str, stops: str, trips: str, stop_times: str) -> tuple[Path, Path]:
    en = base / "gtfs_en"
    tc = base / "gtfs_tc"
    en.mkdir()
    tc.mkdir()
    for d in (en, tc):
        (d / "routes.txt").write_text(routes, encoding="utf-8")
        (d / "stops.txt").write_text(stops, encoding="utf-8")
        (d / "trips.txt").write_text(trips, encoding="utf-8")
        (d / "stop_times.txt").write_text(stop_times, encoding="utf-8")
    return en, tc


def test_tram_ferry_quarantine_and_tail_stop_taint(tmp_path: Path):
    routes = (
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        "1,HKKF,HK1,Central - Yung Shue Wan,4\n"
        "2,FORTUNE,FF1,North Point - Kwun Tong,4\n"
        "3,PTRAM,PT,Garden Road - Peak,7\n"
        "4,TRAM,BADB,A - B,0\n"
        "5,TRAM,GAP,A - B,0\n"
        "6,TRAM,DUP,A - B,0\n"
        "7,TRAM,SUP,A - B,0\n"
        "8,FERRY,FLT,A - B,4\n"
        "9,FERRY,TAIL,A - B,4\n"
    )
    stops = (
        "stop_id,stop_name,stop_lat,stop_lon\n"
        "S1,Stop 1,22.28,114.15\n"
        "S2,Stop 2,22.29,114.16\n"
        "S_OOB,Out,24.0,114.15\n"
    )
    trips = (
        "route_id,service_id,trip_id,direction_id\n"
        "4,WK,T4,9\n"
        "5,WK,T5,0\n"
        "6,WK,T6,0\n"
        "7,WK,T7,0\n"
        "8,WK,T8,0\n"
        "9,WK,T9,0\n"
    )
    stop_times = (
        "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n"
        "T5,07:00:00,07:00:00,S1,1\n"
        "T5,07:10:00,07:10:00,S2,3\n"
        "T6,07:00:00,07:00:00,S1,1\n"
        "T6,07:10:00,07:10:00,S2,1\n"
        "T7,07:00:00,07:00:00,S1,²\n"
        "T8,07:00:00,07:00:00,S1,1.5\n"
        "T9,07:00:00,07:00:00,S1,1\n"
        "T9,07:10:00,07:10:00,S_MISSING,2\n"
    )
    en, tc = _write_gtfs(tmp_path, routes, stops, trips, stop_times)
    conn = sqlite3.connect(":memory:")
    report = load_tram_ferry_to_sqlite(conn, gtfs_en_dir=en, gtfs_tc_dir=tc)
    reasons = [q["reason"] for q in report["quarantine"]]

    assert "excluded_agency:HKKF" in reasons
    assert "excluded_agency:FORTUNE" in reasons
    assert "excluded_agency:PTRAM" in reasons
    assert "unknown_bound:9" in reasons
    assert "invalid_or_out_of_hk_coords" in reasons
    assert "orphan_stop:S_MISSING" in reasons
    assert "tainted_by_quarantined_stop" in reasons
    assert "gap_seq" in reasons
    assert "dup_seq" in reasons
    assert "invalid_seq:²" in reasons
    assert "invalid_seq:1.5" in reasons

    assert conn.execute(
        "SELECT COUNT(*) FROM route_stop WHERE route_uid = 'FERRY:TAIL:O:1'"
    ).fetchone()[0] == 0
    conn.close()

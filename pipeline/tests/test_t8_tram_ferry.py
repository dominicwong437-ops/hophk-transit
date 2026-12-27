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
    assert any(q["reason"].startswith("excluded_agency:") for q in report["quarantine"])

    # Empty route_short_name TRAM/FERRY routes must NOT collapse into one row
    tram_uids = {
        r[0] for r in conn.execute("SELECT route_uid FROM route WHERE operator = 'TRAM'").fetchall()
    }
    ferry_uids = {
        r[0] for r in conn.execute("SELECT route_uid FROM route WHERE operator = 'FERRY'").fetchall()
    }
    assert {"TRAM:E:O:1", "TRAM:4001:O:1", "TRAM:4002:O:1"}.issubset(tram_uids)
    assert {"FERRY:SF:O:1", "FERRY:7005:O:1", "FERRY:7006:O:1"}.issubset(ferry_uids)
    assert len(tram_uids) >= 3
    assert len(ferry_uids) >= 3

    tram_row = conn.execute(
        "SELECT operator, mode, gtfs_id, bbi_scheme_id, start_date, end_date FROM route WHERE route_uid = 'TRAM:E:O:1'"
    ).fetchone()
    assert tram_row == ("TRAM", "TRAM", "1006", "BBI_TRAM", "20260101", "20261231")

    assert conn.execute(
        "SELECT MAX(has_eta) FROM route_stop WHERE route_uid IN ('TRAM:E:O:1', 'TRAM:4001:O:1', 'TRAM:4002:O:1', 'FERRY:SF:O:1', 'FERRY:7005:O:1', 'FERRY:7006:O:1')"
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


def test_tram_ferry_quarantine_and_order_independent_taint(tmp_path: Path):
    routes = (
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        ",TRAM,EMPTYID,A - B,0\n"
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
        "4,WK,T4_BAD,9\n"
        "4,WK,T4_OK,0\n"
        "5,WK,T5,0\n"
        "6,WK,T6,0\n"
        "7,WK,T7,0\n"
        "8,WK,T8,0\n"
        "9,WK,T9,0\n"
    )
    stop_times = (
        "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n"
        "T4_OK,07:00:00,07:00:00,S1,1\n"
        "T4_OK,07:10:00,07:10:00,S2,2\n"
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

    assert "missing_route_id" in reasons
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

    # Bad-bound trip BEFORE valid trip must still taint the route -> 0 route_stop rows
    assert conn.execute(
        "SELECT COUNT(*) FROM route_stop WHERE route_uid = 'TRAM:BADB:O:1'"
    ).fetchone()[0] == 0
    assert conn.execute(
        "SELECT COUNT(*) FROM route_stop WHERE route_uid = 'FERRY:TAIL:O:1'"
    ).fetchone()[0] == 0
    conn.close()


def _write_gtfs_full(
    base: Path,
    *,
    routes: str,
    stops: str,
    trips: str,
    stop_times: str,
    calendar: str,
    fare_attributes: str,
    fare_rules: str,
) -> tuple[Path, Path]:
    en = base / "gtfs_en"
    tc = base / "gtfs_tc"
    en.mkdir(exist_ok=True)
    tc.mkdir(exist_ok=True)
    for d in (en, tc):
        (d / "routes.txt").write_text(routes, encoding="utf-8")
        (d / "stops.txt").write_text(stops, encoding="utf-8")
        (d / "trips.txt").write_text(trips, encoding="utf-8")
        (d / "stop_times.txt").write_text(stop_times, encoding="utf-8")
        (d / "calendar.txt").write_text(calendar, encoding="utf-8")
        (d / "fare_attributes.txt").write_text(fare_attributes, encoding="utf-8")
        (d / "fare_rules.txt").write_text(fare_rules, encoding="utf-8")
    return en, tc


def test_ferry_fare_rules_decimal_collision_dayclass_and_sched_offset(tmp_path: Path):
    """Golden Central-Cheung Chau + fare filter, Decimal bounds, collision-lowest, Mon-Sat split, sched_offset_sec."""
    routes = (
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        "7005,FERRY,,Central - Cheung Chau,4\n"
        "7099,FERRY,,Unmapped Pier A - B,4\n"
        "1006,TRAM,E,Shau Kei Wan - Kennedy Town,0\n"
        "9001,KMB,1A,Star Ferry - Sau Mau Ping,3\n"
    )
    stops = (
        "stop_id,stop_name,stop_lat,stop_lon\n"
        "CEN5,Central Pier No. 5,22.2869,114.1592\n"
        "CCW,Cheung Chau Pier,22.2089,114.0282\n"
        "PA,Pier A,22.2800,114.1500\n"
        "PB,Pier B,22.2900,114.1600\n"
        "T1,Tram Stop 1,22.2790,114.2290\n"
        "T2,Tram Stop 2,22.2800,114.2190\n"
    )
    calendar = (
        "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date\n"
        "MS,1,1,1,1,1,1,0,20260101,20261231\n"
        "SUN,0,0,0,0,0,0,1,20260101,20261231\n"
    )
    trips = (
        "route_id,service_id,trip_id,direction_id\n"
        "7005,MS,7005-1-1,0\n"
        "7005,MS,7005-1-2,0\n"
        "7005,MS,7005-1-3,0\n"
        "7005,SUN,7005-1-4,0\n"
        "7005,MS,7005-2-1,1\n"
        "7099,MS,7099-1-1,0\n"
        "1006,MS,1006-1-1,0\n"
    )
    # 7005 outbound: two 55-min (3300s) ordinary trips + one 35-min (2100s) fast trip -> median 3300s
    stop_times = (
        "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n"
        "7005-1-1,06:00:00,06:00:00,CEN5,1\n"
        "7005-1-1,06:55:00,06:55:00,CCW,2\n"
        "7005-1-2,07:00:00,07:00:00,CEN5,1\n"
        "7005-1-2,07:55:00,07:55:00,CCW,2\n"
        "7005-1-3,08:00:00,08:00:00,CEN5,1\n"
        "7005-1-3,08:35:00,08:35:00,CCW,2\n"
        "7005-1-4,09:00:00,09:00:00,CEN5,1\n"
        "7005-1-4,09:55:00,09:55:00,CCW,2\n"
        "7005-2-1,06:30:00,06:30:00,CCW,1\n"
        "7005-2-1,07:25:00,07:25:00,CEN5,2\n"
        "7099-1-1,07:00:00,07:00:00,PA,1\n"
        "7099-1-1,07:20:00,07:20:00,PB,2\n"
        "1006-1-1,06:00:00,06:00:00,T1,1\n"
        "1006-1-1,06:08:00,06:08:00,T2,2\n"
    )
    # Include non-ferry KMB bad fare_attributes (must be ignored/filtered, NOT quarantined)
    # plus invalid/non-finite/OOB ferry fare_attributes, plus colliding ordinary/fast fares
    fare_attributes = (
        "fare_id,price,currency_type,payment_method,transfers\n"
        "KMB_BAD,NaN,HKD,0,0\n"
        "KMB_OOB,999999,HKD,0,0\n"
        "F_ORD,14.80,HKD,0,0\n"
        "F_FAST,29.20,HKD,0,0\n"
        "F_NAN,NaN,HKD,0,0\n"
        "F_NEG,-5.00,HKD,0,0\n"
        "F_OOB,10000.01,HKD,0,0\n"
        "F_TRAM,3.30,HKD,0,0\n"
    )
    fare_rules = (
        "fare_id,route_id,origin_id,destination_id,contains_id\n"
        "KMB_BAD,9001,,,\n"
        "KMB_OOB,9001,,,\n"
        "F_FAST,7005,CEN5,CCW,\n"
        "F_ORD,7005,CEN5,CCW,\n"
        "F_ORD,7005,CCW,CEN5,\n"
        "F_NAN,7005,CEN5,CCW,\n"
        "F_NEG,7005,CEN5,CCW,\n"
        "F_OOB,7005,CEN5,CCW,\n"
        "F_ORD,7099,UNKNOWN_ORIGIN,PB,\n"
        "F_TRAM,1006,T1,T2,\n"
    )
    en, tc = _write_gtfs_full(
        tmp_path,
        routes=routes,
        stops=stops,
        trips=trips,
        stop_times=stop_times,
        calendar=calendar,
        fare_attributes=fare_attributes,
        fare_rules=fare_rules,
    )
    conn = sqlite3.connect(":memory:")
    report = load_tram_ferry_to_sqlite(conn, gtfs_en_dir=en, gtfs_tc_dir=tc)

    # 1. Non-ferry bad fare_attributes must NOT appear in quarantine
    q_ids = {q["id"] for q in report["quarantine"]}
    assert "KMB_BAD" not in q_ids
    assert "KMB_OOB" not in q_ids
    q_by_id = {q["id"]: q["reason"] for q in report["quarantine"] if q["entity"] == "fare_attr"}
    assert q_by_id["F_NAN"].startswith("non_finite_fare_price:")
    assert q_by_id["F_NEG"].startswith("out_of_bounds_fare_price:")
    assert q_by_id["F_OOB"].startswith("out_of_bounds_fare_price:")

    # 2. Collision keeps lowest standard fare (1480 cents, NOT 2920)
    cc_out_fare = conn.execute(
        "SELECT fare_full_cents, source_id FROM fare_stage "
        "WHERE route_uid='FERRY:7005:O:1' AND from_seq=1 AND to_seq=2 AND day_type='ALL'"
    ).fetchone()
    assert cc_out_fare == (1480, "ferry_gtfs")
    cc_in_fare = conn.execute(
        "SELECT fare_full_cents FROM fare_stage "
        "WHERE route_uid='FERRY:7005:I:1' AND from_seq=1 AND to_seq=2 AND day_type='ALL'"
    ).fetchone()
    assert cc_in_fare == (1480,)

    # 3. Split TRAM vs FERRY reconciliation holds strictly
    f_stats = report["by_operator"]["FERRY"]
    assert f_stats["fare_rules_total"] == 7
    assert (
        f_stats["fare_rules_matched"]
        + f_stats["fare_rules_dir_skipped"]
        + f_stats["fare_rules_unmapped"]
        == f_stats["fare_rules_total"]
    )
    assert f_stats["fare_rule_collisions"] == 1
    assert f_stats["direction_skipped_pairs"] == 3  # CEN5->CCW on I:1 (x2) + CCW->CEN5 on O:1 (x1)
    assert f_stats["directed_routes_total"] == 3
    assert f_stats["directed_routes_with_fare"] == 2
    assert f_stats["directed_routes_missing_fare"] == ["FERRY:7099:O:1"]

    t_stats = report["by_operator"]["TRAM"]
    assert t_stats["fare_rules_total"] == 1
    assert t_stats["fare_rules_matched"] == 1
    assert t_stats["fare_rules_unmapped"] == 0

    # 4. Mon-Sat calendar emits BOTH WEEKDAY and SATURDAY first_last rows, plus SUNDAY
    fl_rows = {
        r[0]: (r[1], r[2])
        for r in conn.execute(
            "SELECT day_type, first_time, last_time FROM first_last WHERE route_uid='FERRY:7005:O:1'"
        ).fetchall()
    }
    assert fl_rows == {
        "WEEKDAY": ("06:00:00", "08:00:00"),
        "SATURDAY": ("06:00:00", "08:00:00"),
        "SUNDAY": ("09:00:00", "09:00:00"),
    }

    # 5. sched_offset_sec populated from median stop_times (3300s for 7005 O/I, 480s for tram 1006)
    off_cc = conn.execute(
        "SELECT seq, sched_offset_sec FROM route_stop WHERE route_uid='FERRY:7005:O:1' ORDER BY seq"
    ).fetchall()
    assert off_cc == [(1, 0), (2, 3300)]
    off_tram = conn.execute(
        "SELECT seq, sched_offset_sec FROM route_stop WHERE route_uid='TRAM:E:O:1' ORDER BY seq"
    ).fetchall()
    assert off_tram == [(1, 0), (2, 480)]
    conn.close()


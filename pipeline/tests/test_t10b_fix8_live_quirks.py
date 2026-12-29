"""Regression tests for T10b-fix8 real live-data parser quirks and strict exclusions."""

from __future__ import annotations

import io
import json
import sqlite3
import zipfile
from pathlib import Path

from pipeline.build_db import (
    LIVE_OPERATOR_ROUTE_FLOORS,
    LIVE_OPERATOR_STOP_FLOORS,
    classify_quarantine,
)
from pipeline.etl.ctb import load_ctb_to_sqlite
from pipeline.etl.kmb_lwb import load_kmb_lwb_to_sqlite
from pipeline.etl.mtr import load_mtr_x4_to_sqlite
from pipeline.etl.nlb import load_nlb_to_sqlite
from pipeline.etl.td_gtfs import load_gtfs_to_sqlite
from pipeline.etl.tram_ferry import load_tram_ferry_to_sqlite
from pipeline.fetch_live import LiveFetcher, fetch_all_tier_a_snapshots
from pipeline.tests.bbi_fixture_transport import mock_bbi_fixture_response

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURES_DIR = REPO_ROOT / "pipeline" / "fixtures"


def _write_gtfs_no_dir_col(base: Path, *, include_ambiguous: bool = False) -> tuple[Path, Path]:
    en = base / "gtfs_en"
    tc = base / "gtfs_tc"
    en.mkdir(parents=True, exist_ok=True)
    tc.mkdir(parents=True, exist_ok=True)
    routes = (
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        "4001,TRAM,,SHAU KEI WAN - WESTERN MARKET,0\n"
        "7005,FERRY,,CENTRAL - CHEUNG CHAU,4\n"
        "2006408,GMB,1,CENTRAL - THE PEAK,3\n"
        "1862,LRTFeeder,506,TUEN MUN FERRY PIER - SIU LUN,3\n"
    )
    stops = (
        "stop_id,stop_name,stop_lat,stop_lon\n"
        "S1,Stop One,22.28,114.15\n"
        "S2,Stop Two,22.29,114.16\n"
    )
    # Live TD GTFS trips.txt has NO direction_id column at all.
    trips = (
        "route_id,service_id,trip_id\n"
        "4001,WK,4001-1-WK-0600\n"
        "4001,WK,4001-2-WK-0630\n"
        "7005,WK,7005-1-WK-0700\n"
        "7005,WK,7005-2-WK-0745\n"
        "2006408,WK,2006408-1-WK-0800\n"
        "1862,WK,1862-1-WK-0530\n"
        "1862,WK,1862-1-WK-2330\n"
    )
    if include_ambiguous:
        trips += "1862,WK,BAD_TRIP_FORMAT\n"
    stop_times = (
        "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n"
        "4001-1-WK-0600,06:00:00,06:00:00,S1,1\n"
        "4001-1-WK-0600,06:10:00,06:10:00,S2,2\n"
        "4001-2-WK-0630,06:30:00,06:30:00,S2,1\n"
        "4001-2-WK-0630,06:40:00,06:40:00,S1,2\n"
        "7005-1-WK-0700,07:00:00,07:00:00,S1,1\n"
        "7005-1-WK-0700,07:30:00,07:30:00,S2,2\n"
        "7005-2-WK-0745,07:45:00,07:45:00,S2,1\n"
        "7005-2-WK-0745,08:15:00,08:15:00,S1,2\n"
        "2006408-1-WK-0800,08:00:00,08:00:00,S1,1\n"
        "1862-1-WK-0530,05:30:00,05:30:00,S1,1\n"
        "1862-1-WK-0530,05:45:00,05:45:00,S2,2\n"
        "1862-1-WK-2330,23:30:00,23:30:00,S1,1\n"
        "1862-1-WK-2330,23:45:00,23:45:00,S2,2\n"
    )
    for d in (en, tc):
        (d / "routes.txt").write_text(routes, encoding="utf-8")
        (d / "stops.txt").write_text(stops, encoding="utf-8")
        (d / "trips.txt").write_text(trips, encoding="utf-8")
        (d / "stop_times.txt").write_text(stop_times, encoding="utf-8")
        (d / "calendar.txt").write_text(
            "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date\n"
            "WK,1,1,1,1,1,0,0,20260101,20261231\n",
            encoding="utf-8",
        )
        (d / "calendar_dates.txt").write_text("service_id,date,exception_type\n", encoding="utf-8")
        (d / "frequencies.txt").write_text("trip_id,start_time,end_time,headway_secs\n", encoding="utf-8")
        (d / "fare_rules.txt").write_text("route_id,origin_id,destination_id,fare_id\n", encoding="utf-8")
    return en, tc


def test_td_gtfs_and_tram_ferry_infer_bound_from_live_trip_id(tmp_path: Path):
    en, tc = _write_gtfs_no_dir_col(tmp_path)
    conn = sqlite3.connect(":memory:")
    r_gtfs = load_gtfs_to_sqlite(conn, gtfs_en_dir=en, gtfs_tc_dir=tc)
    assert r_gtfs["quarantine"] == []

    # GMB svc_type must be route_id (2006408), not hardcoded "1".
    gmb_svc = conn.execute("SELECT svc_type FROM route WHERE route_uid='GMB:1:O:2006408'").fetchone()[0]
    assert gmb_svc == "2006408"

    # Multiple trips on LRTFeeder:506:O:1 must yield 2 route_stops (not 4), full first_last window.
    rs_cnt = conn.execute("SELECT COUNT(*) FROM route_stop WHERE route_uid='LRTFeeder:506:O:1'").fetchone()[0]
    fl = conn.execute("SELECT first_time, last_time FROM first_last WHERE route_uid='LRTFeeder:506:O:1'").fetchone()
    assert rs_cnt == 2
    assert fl == ("05:30:00", "23:45:00")

    r_tf = load_tram_ferry_to_sqlite(conn, gtfs_en_dir=en, gtfs_tc_dir=tc)
    assert r_tf["quarantine"] == []
    assert r_tf["operator_route_counts"] == {"FERRY": 2, "TRAM": 2}
    assert conn.execute(
        "SELECT MAX(has_eta) FROM route_stop WHERE route_uid LIKE 'TRAM:%' OR route_uid LIKE 'FERRY:%'"
    ).fetchone()[0] == 0
    conn.close()

    # Ambiguous trip_id without direction_id must STILL quarantine!
    en2, tc2 = _write_gtfs_no_dir_col(tmp_path / "ambig", include_ambiguous=True)
    conn2 = sqlite3.connect(":memory:")
    r2 = load_gtfs_to_sqlite(conn2, gtfs_en_dir=en2, gtfs_tc_dir=tc2)
    assert any(q["id"] == "BAD_TRIP_FORMAT" and q["reason"] == "unknown_bound:" for q in r2["quarantine"])
    conn2.close()


def test_mtr_branches_blank_rows_and_racecourse_fare_exclusion(tmp_path: Path):
    d = tmp_path / "mtr_x4"
    d.mkdir()
    (d / "mtr_lines_and_stations.csv").write_text(
        '"Line Code","Direction","Station Code","Station ID","Chinese Name","English Name","Sequence"\n'
        '"EAL","UT","ADM","2","金鐘","Admiralty",1.00\n'
        '"EAL","UT","LOW","76","羅湖","Lo Wu",2.00\n'
        '"EAL","DT","LOW","76","羅湖","Lo Wu",1.00\n'
        '"EAL","DT","ADM","2","金鐘","Admiralty",2.00\n'
        '"EAL","LMC-UT","ADM","2","金鐘","Admiralty",1.00\n'
        '"EAL","LMC-UT","LMC","78","落馬洲","Lok Ma Chau",2.00\n'
        '"EAL","LMC-DT","LMC","78","落馬洲","Lok Ma Chau",1.00\n'
        '"EAL","LMC-DT","ADM","2","金鐘","Admiralty",2.00\n'
        '"TKL","TKS-UT","TIK","49","調景嶺","Tiu Keng Leng",1.00\n'
        '"TKL","TKS-UT","LHP","57","康城","LOHAS Park",2.00\n'
        '"TKL","TKS-DT","LHP","57","康城","LOHAS Park",1.00\n'
        '"TKL","TKS-DT","TIK","49","調景嶺","Tiu Keng Leng",2.00\n'
        ',,,,,,\n'
        ',,,,,,\n',
        encoding="utf-8",
    )
    (d / "mtr_lines_fares.csv").write_text(
        '"SRC_STATION_ID","DEST_STATION_ID","OCT_ADT_FARE"\n'
        '"2","78",52.0\n'
        '"49","57",5.5\n'
        '"2","70",40.0\n'
        '"2","999",10.0\n',
        encoding="utf-8",
    )
    (d / "lrt_routes_and_stops.csv").write_text(
        '"Line Code","Direction","Stop ID","Stop Code","Chinese Name","English Name","Sequence"\n',
        encoding="utf-8",
    )
    (d / "lrt_fares.csv").write_text(
        '"from_station_id","to_station_id","fare_octo_adult"\n', encoding="utf-8"
    )
    (d / "mtr_bus_routes.csv").write_text('"REFERENCE_ID","ROUTE_NAME_CHI","ROUTE_NAME_ENG"\n', encoding="utf-8")
    (d / "mtr_bus_stops.csv").write_text(
        '"REFERENCE_ID","DIRECTION","STATION_ID","STATION_NAME_CHI","STATION_NAME_ENG","STATION_SEQNO","STATION_LATITUDE","STATION_LONGITUDE"\n',
        encoding="utf-8",
    )

    conn = sqlite3.connect(":memory:")
    rep = load_mtr_x4_to_sqlite(conn, mtr_dir=d)

    # All 4 EAL routes (UT, DT, LMC-UT, LMC-DT) + 2 TKL branch routes inserted with distinct route_uids.
    ruids = {r[0] for r in conn.execute("SELECT route_uid FROM route WHERE operator='MTR'").fetchall()}
    assert {
        "MTR:EAL:O:1",
        "MTR:EAL:I:1",
        "MTR:EAL:O:LMC",
        "MTR:EAL:I:LMC",
        "MTR:TKL:O:LHP",
        "MTR:TKL:I:LHP",
    } == ruids

    # LMC & LHP fares resolved into fare_matrix!
    assert conn.execute(
        "SELECT cents FROM fare_matrix WHERE from_stop_uid='MTR:ADM' AND to_stop_uid='MTR:LMC' AND fare_type='oct_adult'"
    ).fetchone() == (5200,)
    assert conn.execute(
        "SELECT cents FROM fare_matrix WHERE from_stop_uid='MTR:TIK' AND to_stop_uid='MTR:LHP' AND fare_type='oct_adult'"
    ).fetchone() == (550,)

    # Blank rows skipped; Racecourse 70 excluded distinctly; genuine unknown 999 stays unknown_station!
    q_reasons = {q["reason"] for q in rep["quarantine"]}
    assert "missing_line_code" not in q_reasons
    assert "excluded_racecourse_station:70" in q_reasons
    assert "unknown_station" in q_reasons
    conn.close()


def test_kmb_ctb_cascade_orphan_route_from_gtfs_miss_and_strict_classification(tmp_path: Path):
    gtfs_dir = tmp_path / "gtfs_en"
    gtfs_dir.mkdir()
    (gtfs_dir / "routes.txt").write_text(
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        "1001,KMB,1A,A - B,3\n"
        "1002,CTB,10,A - B,3\n",
        encoding="utf-8",
    )

    kmb_dir = tmp_path / "kmb"
    kmb_dir.mkdir()
    (kmb_dir / "routes.json").write_text(
        json.dumps({"data": [
            {"route": "1A", "bound": "O", "service_type": "1"},
            {"route": "891", "bound": "O", "service_type": "1"},
        ]}),
        encoding="utf-8",
    )
    (kmb_dir / "stops.json").write_text(
        json.dumps({"data": [{"stop": "S1", "name_en": "S1", "name_tc": "S1", "lat": "22.30", "long": "114.17"}]}),
        encoding="utf-8",
    )
    (kmb_dir / "route_stops.json").write_text(
        json.dumps({"data": [
            {"route": "1A", "bound": "O", "service_type": "1", "seq": "1", "stop": "S1"},
            {"route": "891", "bound": "O", "service_type": "1", "seq": "1", "stop": "S1"},
            {"route": "999Z", "bound": "O", "service_type": "1", "seq": "1", "stop": "S1"},
        ]}),
        encoding="utf-8",
    )

    ctb_dir = tmp_path / "ctb"
    ctb_dir.mkdir()
    (ctb_dir / "routes.json").write_text(
        json.dumps({"data": [
            {"route": "10", "bound": "O"},
            {"route": "ONPA", "bound": "O"},
        ]}),
        encoding="utf-8",
    )
    (ctb_dir / "stops.json").write_text(
        json.dumps({"data": [{"stop": "C1", "name_en": "C1", "name_tc": "C1", "lat": "22.29", "long": "114.18"}]}),
        encoding="utf-8",
    )
    (ctb_dir / "route_stops.json").write_text(
        json.dumps({"data": [
            {"route": "10", "dir": "O", "seq": "1", "stop": "C1"},
            {"route": "ONPA", "dir": "O", "seq": "1", "stop": "C1"},
            {"route": "BADZ", "dir": "O", "seq": "1", "stop": "C1"},
        ]}),
        encoding="utf-8",
    )

    conn = sqlite3.connect(":memory:")
    rk = load_kmb_lwb_to_sqlite(conn, kmb_dir=kmb_dir, gtfs_en_dir=gtfs_dir)
    rc = load_ctb_to_sqlite(conn, ctb_dir=ctb_dir, gtfs_en_dir=gtfs_dir)
    conn.close()

    tagged = [{**q, "module": "kmb_lwb"} for q in rk["quarantine"]] + [{**q, "module": "ctb"} for q in rc["quarantine"]]
    split = classify_quarantine(tagged)
    # 891 + ONPA routes and their cascading stops are expected; 999Z + BADZ remain unexpected orphan_route!
    assert split["expected_excluded_count"] == 4
    assert split["unexpected_count"] == 2
    assert split["unexpected_by_reason"] == {"orphan_route": 2}


def test_fetch_live_adapts_raw_nlb_routes_and_stops_without_bound_or_seq(tmp_path: Path):
    def make_zip(d: Path) -> bytes:
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            for p in sorted(d.glob("*.txt")):
                zf.write(p, arcname=p.name)
        return buf.getvalue()

    nlb_live_routes = {
        "routes": [
            {"routeId": 13, "routeNo": "11", "routeName_c": "東涌 > 大澳", "routeName_e": "Tung Chung > Tai O"},
            {"routeId": 14, "routeNo": "11", "routeName_c": "大澳 > 東涌", "routeName_e": "Tai O > Tung Chung"},
            {"routeId": 17, "routeNo": "11", "routeName_c": "大澳(沙咀) > 東涌", "routeName_e": "Tai O (from Sha Tsui) > Tung Chung"},
            {"routeId": 87, "routeNo": "B4", "routeName_c": "大橋 > 機場", "routeName_e": "HZMB > Airport (Circular)"},
        ]
    }
    nlb_live_stops = {
        "stops": [
            {"stopId": 10, "stopName_c": "甲", "stopName_e": "A", "latitude": "22.26", "longitude": "113.94", "fare": "10.0", "fareHoliday": "15.0"},
            {"stopId": 11, "stopName_c": "乙", "stopName_e": "B", "latitude": "22.25", "longitude": "113.86", "fare": "0.0", "fareHoliday": "0.0"},
        ]
    }

    static_map = {
        "https://static.data.gov.hk/td/pt-headway-en/gtfs.zip": make_zip(FIXTURES_DIR / "gtfs_en"),
        "https://static.data.gov.hk/td/pt-headway-tc/gtfs.zip": make_zip(FIXTURES_DIR / "gtfs_tc"),
        "https://data.etabus.gov.hk/v1/transport/kmb/route/": (FIXTURES_DIR / "kmb" / "routes.json").read_bytes(),
        "https://data.etabus.gov.hk/v1/transport/kmb/stop": (FIXTURES_DIR / "kmb" / "stops.json").read_bytes(),
        "https://data.etabus.gov.hk/v1/transport/kmb/route-stop": (FIXTURES_DIR / "kmb" / "route_stops.json").read_bytes(),
        "https://rt.data.gov.hk/v2/transport/citybus/route/CTB": b'{"data":[]}',
        "https://rt.data.gov.hk/v2/transport/nlb/route.php?action=list": json.dumps(nlb_live_routes).encode("utf-8"),
        "https://data.etagmb.gov.hk/route": b'{"data":{"routes":{}}}',
        "https://opendata.mtr.com.hk/data/mtr_lines_and_stations.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_and_stations.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_lines_fares.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_routes_and_stops.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_routes_and_stops.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_fares.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_routes.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_routes.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_stops.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_stops.csv").read_bytes(),
    }

    def transport(url: str, _m: str, _b: bytes | None, _t: float):
        if url in static_map:
            return 200, static_map[url], {}
        if "nlb/stop.php?action=list&routeId=" in url:
            return 200, json.dumps(nlb_live_stops).encode("utf-8"), {}
        if (bbi_resp := mock_bbi_fixture_response(url)) is not None:
            return bbi_resp
        return 404, b"", {}

    fetcher = LiveFetcher(tmp_path / "live", min_interval_sec=0.0, host_min_intervals={}, transport=transport)
    fetch_all_tier_a_snapshots(fetcher)

    conn = sqlite3.connect(":memory:")
    rep = load_nlb_to_sqlite(conn, nlb_dir=tmp_path / "live" / "snapshots" / "nlb")
    assert rep["quarantine"] == []
    ruids = {r[0] for r in conn.execute("SELECT route_uid FROM route WHERE operator='NLB'").fetchall()}
    assert ruids == {"NLB:11:O:1", "NLB:11:I:1", "NLB:11:I:17", "NLB:B4:O:1"}
    assert conn.execute("SELECT COUNT(*) FROM route_stop WHERE route_uid LIKE 'NLB:%'").fetchone()[0] == 8
    conn.close()


def test_live_floors_tuned_for_all_11_operators():
    assert LIVE_OPERATOR_ROUTE_FLOORS["NLB"] >= 50
    assert LIVE_OPERATOR_ROUTE_FLOORS["TRAM"] >= 10
    assert LIVE_OPERATOR_ROUTE_FLOORS["FERRY"] >= 80
    assert LIVE_OPERATOR_ROUTE_FLOORS["MTR"] >= 18
    assert LIVE_OPERATOR_STOP_FLOORS["GMB"] >= 4000
    assert LIVE_OPERATOR_STOP_FLOORS["KMB/LWB"] >= 5500

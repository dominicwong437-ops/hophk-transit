"""Offline tests for T7 MTRx4 ETL parser (MTR, AEL, LRT, MTR Bus)."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.etl.ctb import load_ctb_to_sqlite
from pipeline.etl.gmb import load_gmb_to_sqlite
from pipeline.etl.kmb_lwb import load_kmb_lwb_to_sqlite
from pipeline.etl.mtr import _parse_strict_pos_seq, load_mtr_x4_to_sqlite
from pipeline.etl.nlb import load_nlb_to_sqlite
from pipeline.etl.td_gtfs import load_gtfs_to_sqlite
from pipeline.etl.tram_ferry import load_tram_ferry_to_sqlite

REPO_ROOT = Path(__file__).resolve().parents[2]
MTR_DIR = REPO_ROOT / "pipeline" / "fixtures" / "mtr_x4"


def test_t7_fixtures_under_50kb():
    files = [f for f in MTR_DIR.iterdir() if f.is_file()]
    assert len(files) > 0
    for f in files:
        assert f.stat().st_size <= 50 * 1024, f"{f.name} exceeds 50KB"


def test_t7_seq_parser_accepts_zero_fraction_str_and_rejects_bad():
    assert _parse_strict_pos_seq("1.00") == 1
    assert _parse_strict_pos_seq("12") == 12
    assert _parse_strict_pos_seq(3) == 3
    for bad in (0, -1, True, False, 1.5, 1.0, "1.5", "0", "0.00", "²", "", None, "1.0a"):
        assert _parse_strict_pos_seq(bad) is None, f"Expected None for {bad!r}"


def test_t3_t4_t5_t6_t8_t7_merge_and_upsert_preservation():
    conn = sqlite3.connect(":memory:")
    load_gtfs_to_sqlite(conn)
    load_kmb_lwb_to_sqlite(conn)
    load_ctb_to_sqlite(conn)
    load_nlb_to_sqlite(conn)
    load_gmb_to_sqlite(conn)
    load_tram_ferry_to_sqlite(conn)

    # Seed cross-stage fields to verify ON CONFLICT DO UPDATE preservation
    conn.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, is_joint_op, gtfs_id, bbi_scheme_id, start_date, end_date, active, source_id) "
        "VALUES ('MTR:TCL:O:1', 'MTR', 'MTR', 'TCL', 'O', '1', 0, 'G_TCL', 'BBI_TCL', '20260101', '20261231', 1, 'seed')"
    )
    conn.execute(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source, gtfs_stop_id) "
        "VALUES ('MTR:HOK', 'MTR', 'MTR', 'HOK', 'x', 'x', 22.28, 114.15, 1, 'seed', 'seed', 'G_HOK')"
    )

    report = load_mtr_x4_to_sqlite(conn)
    assert report["quarantine"] == []

    # All 4 modes present
    ops = {r[0] for r in conn.execute("SELECT DISTINCT operator FROM route").fetchall()}
    assert {"MTR", "AEL", "LRT", "MTR_BUS"}.issubset(ops)

    # All MTRx4 route_stop rows have has_eta == 1
    assert conn.execute(
        "SELECT MIN(has_eta) FROM route_stop WHERE route_uid LIKE 'MTR:%' OR route_uid LIKE 'AEL:%' OR route_uid LIKE 'LRT:%' OR route_uid LIKE 'MTR_BUS:%'"
    ).fetchone()[0] == 1

    # Separate poles for shared interchange HOK on MTR vs AEL
    assert conn.execute(
        "SELECT COUNT(*) FROM stop WHERE stop_uid IN ('MTR:HOK', 'AEL:HOK')"
    ).fetchone()[0] == 2

    # Domestic shared pair HOK->KOW without OPERATOR must emit MTR only (never AEL $5.50)
    assert conn.execute(
        "SELECT COUNT(*) FROM fare_matrix WHERE from_stop_uid = 'AEL:HOK' AND to_stop_uid = 'AEL:KOW'"
    ).fetchone()[0] == 0
    assert conn.execute(
        "SELECT cents, operator FROM fare_matrix WHERE from_stop_uid = 'MTR:HOK' AND to_stop_uid = 'MTR:KOW' AND fare_type = 'oct_adult'"
    ).fetchone() == (550, "MTR")
    assert conn.execute(
        "SELECT cents, operator FROM fare_matrix WHERE from_stop_uid = 'AEL:HOK' AND to_stop_uid = 'AEL:AIR' AND fare_type = 'oct_adult'"
    ).fetchone() == (11500, "AEL")

    # All fare_matrix rows written by T7 have route_uid IS NULL
    assert conn.execute(
        "SELECT COUNT(*) FROM fare_matrix WHERE source_id IN ('mtr_lines_fares', 'lrt_fares') AND route_uid IS NOT NULL"
    ).fetchone()[0] == 0

    # Upsert preservation
    assert conn.execute(
        "SELECT gtfs_id, bbi_scheme_id, start_date, end_date FROM route WHERE route_uid = 'MTR:TCL:O:1'"
    ).fetchone() == ("G_TCL", "BBI_TCL", "20260101", "20261231")
    assert conn.execute(
        "SELECT gtfs_stop_id FROM stop WHERE stop_uid = 'MTR:HOK'"
    ).fetchone()[0] == "G_HOK"

    # Coord coverage reported per operator with 100% match on trimmed fixture, coord_source=osm_odbl
    for op in ("MTR", "AEL", "LRT", "MTR_BUS"):
        cov = report["coord_coverage"][op]
        assert cov["total"] > 0
        assert cov["matched"] == cov["total"]
        assert cov["ratio"] == 1.0
    assert report["coverage_below_threshold"] == []
    assert {r[0] for r in conn.execute("SELECT DISTINCT coord_source FROM stop WHERE operator IN ('MTR','AEL','LRT')").fetchall()} == {"osm_odbl"}

    conn.close()


def test_mtr_x4_quarantine_and_taint_cases(tmp_path: Path):
    d = tmp_path / "mtr_x4"
    d.mkdir()

    (d / "mtr_lines_and_stations.csv").write_text(
        '"Line Code","Direction","Station Code","Station ID","Chinese Name","English Name","Sequence"\n'
        '"BADDIR","XX","AAA","1","甲","Alpha",1.00\n'
        '"BADDIR","UT","BBB","2","乙","Beta",1.00\n'
        '"UNMATCH","UT","UM1","3","唔知","Unknown",1.00\n'
        '"AMBIG","UT","AM1","4","雙站","Twin",1.00\n'
        '"OOB","UT","OB1","5","外站","Outside",1.00\n'
        '"GAP","UT","G1","6","站一","One",1.00\n'
        '"GAP","UT","G2","7","站二","Two",3.00\n'
        '"DUP","UT","G1","6","站一","One",1.00\n'
        '"DUP","UT","G2","7","站二","Two",1.00\n'
        '"BADSEQ","UT","G1","6","站一","One",1.5\n'
        '"BADSEQ2","UT","G1","6","站一","One",²\n',
        encoding="utf-8",
    )
    (d / "osm_rail_stations.json").write_text(
        json.dumps(
            {
                "source_id": "osm_rail_stations",
                "licence": "ODbL-1.0",
                "licence_url": "https://opendatacommons.org/licenses/odbl/1-0/",
                "attribution": "© OpenStreetMap contributors (ODbL 1.0)",
                "fetched_at": "2026-12-26T00:00:00Z",
                "stations": [
                    {"mode": "MTR", "ref": "AAA", "name_zh": "甲站", "name_en": "Alpha Station", "lat": 22.28, "lon": 114.15},
                    {"mode": "MTR", "ref": "BBB", "name_zh": "乙站", "name_en": "Beta Station", "lat": 22.29, "lon": 114.16},
                    {"mode": "MTR", "ref": "AM1", "name_zh": "雙站", "name_en": "Twin", "lat": 22.28, "lon": 114.15},
                    {"mode": "MTR", "ref": "AM1", "name_zh": "雙站", "name_en": "Twin", "lat": 22.29, "lon": 114.16},
                    {"mode": "MTR", "ref": "OB1", "name_zh": "外站", "name_en": "Outside", "lat": 24.5, "lon": 114.15},
                    {"mode": "MTR", "ref": "G1", "name_zh": "站一", "name_en": "One", "lat": 22.30, "lon": 114.17},
                    {"mode": "MTR", "ref": "G2", "name_zh": "站二", "name_en": "Two", "lat": 22.31, "lon": 114.18},
                    {"mode": "LRT", "ref": "SAS", "name_zh": "三聖", "name_en": "Sam Shing", "lat": 22.3822, "lon": 113.9768},
                ],
            }
        ),
        encoding="utf-8",
    )
    (d / "mtr_lines_fares.csv").write_text(
        '"SRC_STATION_NAME","SRC_STATION_ID","DEST_STATION_NAME","DEST_STATION_ID","OCT_ADT_FARE","OCT_STD_FARE"\n'
        '"One",6,"Two",7,NaN,1e30\n'
        '"One",6,"Missing",999,5.00,3.00\n',
        encoding="utf-8",
    )
    (d / "lrt_routes_and_stops.csv").write_text(
        "Line Code,Direction,Stop Code,Stop ID,Chinese Name,English Name,Sequence\n"
        "505,9,X,900,錯,Wrong,1\n"
        "505,1,SAS,920,三聖,Sam Shing,1\n",
        encoding="utf-8",
    )
    (d / "lrt_fares.csv").write_text(
        '"from_station_id","to_station_id","fare_octo_adult"\n'
        '"920","999",5.10\n'
        '"920","920",-1.00\n',
        encoding="utf-8",
    )
    (d / "mtr_bus_routes.csv").write_text(
        "ROUTE_ID,ROUTE_NAME_CHI,ROUTE_NAME_ENG,IS_CIRCULAR,LINE_UP,LINE_DOWN,REFERENCE_ID\n"
        "K12,大埔,Tai Po,0,U,D,K12\n",
        encoding="utf-8",
    )
    (d / "mtr_bus_stops.csv").write_text(
        "ROUTE_ID,DIRECTION,STATION_SEQNO,STATION_ID,STATION_LATITUDE,STATION_LONGITUDE,STATION_NAME_CHI,STATION_NAME_ENG,REFERENCE_ID\n"
        "K12,O,1,K12-1,,114.17,甲,A,K12\n"
        "K12,O,2,K12-2,22.45,114.17,乙,B,K12\n",
        encoding="utf-8",
    )

    conn = sqlite3.connect(":memory:")
    report = load_mtr_x4_to_sqlite(conn, mtr_dir=d)
    reasons = [q["reason"] for q in report["quarantine"]]

    assert "unknown_bound:XX" in reasons
    assert "unknown_bound:9" in reasons
    assert "coord_unmatched" in reasons
    assert "coord_ambiguous" in reasons
    assert "invalid_or_out_of_hk_coords" in reasons
    assert "tainted_by_quarantined_stop" in reasons
    assert "gap_seq" in reasons
    assert "dup_seq" in reasons
    assert "invalid_seq:1.5" in reasons
    assert "invalid_seq:²" in reasons
    assert "invalid_fare:NaN" in reasons
    assert "invalid_fare:1e30" in reasons
    assert "invalid_fare:-1.00" in reasons
    assert "unknown_station" in reasons
    assert any(b["operator"] == "MTR" for b in report["coverage_below_threshold"])

    # Tainted routes must write 0 route_stop rows
    for uid in (
        "MTR:BADDIR:O:1",
        "MTR:UNMATCH:O:1",
        "MTR:AMBIG:O:1",
        "MTR:OOB:O:1",
        "LRT:505:O:1",
        "MTR_BUS:K12:O:1",
    ):
        assert conn.execute(
            "SELECT COUNT(*) FROM route_stop WHERE route_uid = ?", (uid,)
        ).fetchone()[0] == 0

    conn.close()

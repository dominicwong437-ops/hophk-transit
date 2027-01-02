"""Regression tests for Batch 2 pipeline fixes (#3, #4, #5, #7, #12, #17, #18, #19)."""

from __future__ import annotations

import gzip
import json
import sqlite3
import struct
from pathlib import Path

from pipeline.etl.bbi import BbiRule, resolve_bbi_rules_against_db
from pipeline.etl.mtr import load_mtr_x4_to_sqlite
from pipeline.etl.route_shape import load_route_shape_to_sqlite
from pipeline.etl.td_gtfs import load_gtfs_canonical_route_lookup
from pipeline.etl.tram_ferry import load_tram_ferry_to_sqlite
from pipeline.map.build_pedestrian_graph import (
    HPED_VERSION_V2,
    PACK_V2_FILENAME,
    build_pedestrian_graph_pack,
    verify_hped_gz,
)

DDL_PATH = Path(__file__).resolve().parents[1] / "schema" / "ddl.sql"


def _make_db() -> sqlite3.Connection:
    conn = sqlite3.connect(":memory:")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    return conn


def test_canonical_gtfs_route_lookup_prefers_both_bounds_mainline(tmp_path: Path) -> None:
    gtfs_dir = tmp_path / "gtfs"
    gtfs_dir.mkdir()
    (gtfs_dir / "routes.txt").write_text(
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        "1001,KMB,67M,Siu Hong - Kwai Fong,3\n"
        "9999,KMB,67M,Siu Hong - Tuen Mun Road (Short Working),3\n",
        encoding="utf-8",
    )
    (gtfs_dir / "trips.txt").write_text(
        "route_id,service_id,trip_id\n"
        "1001,31,1001-1-31-0600\n"
        "1001,31,1001-2-31-0630\n"
        "9999,31,9999-1-31-0730\n",
        encoding="utf-8",
    )
    (gtfs_dir / "fare_rules.txt").write_text(
        "fare_id,route_id,origin_id,destination_id\n"
        "1001-1-1-10,1001,1,10\n"
        "1001-2-1-10,1001,1,10\n"
        "9999-1-1-4,9999,1,4\n",
        encoding="utf-8",
    )

    lookup, collisions, _all = load_gtfs_canonical_route_lookup(gtfs_dir, {"KMB"})
    assert collisions == set()
    assert lookup["67M"] == ("KMB", "1001")


def test_ferry_fixed_clock_departures_extracted_into_route_departure() -> None:
    conn = _make_db()
    load_tram_ferry_to_sqlite(conn)
    count = conn.execute("SELECT COUNT(*) FROM route_departure").fetchone()[0]
    assert count > 0
    sample = conn.execute(
        "SELECT route_uid, day_type, dep_time FROM route_departure ORDER BY route_uid, day_type, dep_time LIMIT 1"
    ).fetchone()
    assert sample is not None
    assert sample[0].startswith("FERRY:")
    assert len(sample[2]) == 5 and ":" in sample[2]


def test_mtr_first_last_populated_for_rail_routes() -> None:
    conn = _make_db()
    load_mtr_x4_to_sqlite(conn)
    fl_count = conn.execute(
        """
        SELECT COUNT(*) FROM first_last fl
        JOIN route r ON r.route_uid = fl.route_uid
        WHERE r.operator IN ('MTR', 'AEL', 'LRT')
        """
    ).fetchone()[0]
    assert fl_count > 0
    sample = conn.execute(
        """
        SELECT fl.first_time, fl.last_time
        FROM first_last fl
        JOIN route r ON r.route_uid = fl.route_uid
        WHERE r.operator IN ('MTR', 'AEL', 'LRT')
        LIMIT 1
        """
    ).fetchone()
    assert sample is not None
    assert sample[0] <= "06:00:00"
    assert sample[1] >= "24:00:00"


def test_bbi_match_route_poles_falls_back_to_to_route() -> None:
    conn = _make_db()
    conn.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, active, source_id) "
        "VALUES ('KMB:40:O:1', 'KMB', 'bus', '40', 'O', '1', 1, 'kmb')"
    )
    conn.execute(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id) "
        "VALUES ('KMB:S1', 'KMB', 'bus', 'S1', '荃灣富華街', 'FU WAH STREET TSUEN WAN', 22.371, 114.118, 1, 'kmb')"
    )
    conn.execute(
        "INSERT INTO route_stop (route_uid, seq, stop_uid) VALUES ('KMB:40:O:1', 1, 'KMB:S1')"
    )
    rule = BbiRule(
        rule_id="test_kmb_fallback",
        scheme_id="KMB_TEST",
        from_op="KMB",
        from_route="49X",
        from_bound="O",
        to_op="KMB",
        to_route="40",
        to_bound="O",
        interchange_stop_uid=None,
        interchange_group_id=None,
        interchange_name="荃灣富華街",
        match_method="name_fallback",
        window_min=150,
        discount_type="flat_discount",
        amount_cents=420,
        discount_order="before_concession",
        adult_octopus_only=0,
        max_successive=1,
        source_id="kmb_bbi",
        confidence="operator_web",
        source_url=None,
        rev_id=None,
        raw_discount_text="-$4.2",
        fetched_at="2027-01-01T00:00:00Z",
        effective_from=None,
        effective_to=None,
        recheck_after="2027-02-01",
    )
    resolved, _stats = resolve_bbi_rules_against_db(conn, [rule], direction_alias_seed={})
    assert len(resolved) == 1
    assert resolved[0].interchange_stop_uid == "KMB:S1"
    assert resolved[0].match_method in ("route_name_match", "name_match")


def test_osm_route_shape_and_venue_entrance_tables(tmp_path: Path) -> None:
    conn = _make_db()
    conn.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, active, source_id) "
        "VALUES ('TRAM:E:O:1', 'TRAM', 'tram', 'E', 'O', '1', 1, 'td_gtfs')"
    )
    seed_file = tmp_path / "route_shape_seed.json"
    seed_file.write_text(
        json.dumps(
            {
                "rows": [
                    {
                        "route_uid": "TRAM:E:O:1",
                        "polyline": "mock_poly",
                        "source_type": "osm",
                        "point_count": 5,
                        "length_m": 1200.0,
                    }
                ]
            }
        ),
        encoding="utf-8",
    )
    res = load_route_shape_to_sqlite(conn, seed_file)
    assert res["row_count"] == 1
    assert conn.execute(
        "SELECT source_type FROM route_shape WHERE route_uid = 'TRAM:E:O:1'"
    ).fetchone() == ("osm",)
    seed_path = Path(__file__).resolve().parents[1] / "data" / "osm_venue_entrances_seed.json"
    seed = json.loads(seed_path.read_text(encoding="utf-8"))
    assert seed["venue_count"] >= 10
    assert seed["entrance_count"] >= 30


def test_hped_v2_roundtrip_preserves_3d_elevation(tmp_path: Path) -> None:
    geojson = {
        "type": "FeatureCollection",
        "features": [
            {
                "type": "Feature",
                "geometry": {
                    "type": "LineString",
                    "coordinates": [
                        [114.2000, 22.4200, 12.5],
                        [114.2015, 22.4205, 48.0],
                        [114.2020, 22.4220, 85.2],
                    ],
                },
                "properties": {},
            }
        ],
    }
    in_path = tmp_path / "ped_3d.geojson"
    in_path.write_text(json.dumps(geojson), encoding="utf-8")
    empty_indoor = tmp_path / "indoor.geojson"
    empty_indoor.write_text(json.dumps({"type": "FeatureCollection", "features": []}), encoding="utf-8")
    out_dir = tmp_path / "out"
    manifest = build_pedestrian_graph_pack(
        outdoor_geojson=in_path,
        indoor_geojson=empty_indoor,
        out_dir=out_dir,
        release_tag="ped-test-v2",
        github_repository="dominicwong437-ops/hophk-transit",
        hped_version=HPED_VERSION_V2,
    )
    gz_path = out_dir / PACK_V2_FILENAME
    check = verify_hped_gz(gz_path)
    assert check["version"] == 2
    assert check["node_count"] == manifest["node_count"]
    assert check["node_count"] >= 3

    # Verify quantized int16 decimeter elevations are stored in the HPED v2 payload.
    raw = gzip.decompress(gz_path.read_bytes())
    elevs = [
        struct.unpack_from("<iih", raw, 16 + i * 10)[2]
        for i in range(check["node_count"])
    ]
    assert set(elevs) >= {125, 480, 852}

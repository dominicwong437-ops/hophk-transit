"""Unit and seed-verification tests for Item 6a route_shape ETL & schema."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.etl.route_shape import (
    CSDI_ATTRIBUTION,
    CSDI_FB_BUS_DATASET,
    CSDI_GMB_DATASET,
    CSDI_LICENCE,
    DEFAULT_ROUTE_SHAPE_SEED,
    build_route_shapes,
    decode_polyline,
    encode_polyline,
    load_route_shape_to_sqlite,
    orient_polyline,
    polyline_length_m,
    simplify_douglas_peucker,
)

DDL_PATH = Path(__file__).resolve().parent.parent / "schema" / "ddl.sql"


def test_encode_decode_polyline_roundtrip():
    coords = [
        (22.28191, 114.15813),
        (22.28250, 114.16022),
        (22.28914, 114.16895),
        (22.30412, 114.17205),
    ]
    encoded = encode_polyline(coords)
    decoded = decode_polyline(encoded)
    assert len(decoded) == len(coords)
    for (lat1, lon1), (lat2, lon2) in zip(coords, decoded):
        assert abs(lat1 - lat2) < 1e-5
        assert abs(lon1 - lon2) < 1e-5


def test_simplify_douglas_peucker_removes_collinear_and_keeps_corners():
    line = [
        (22.30000, 114.17000),
        (22.30001, 114.17050),  # ~1m off straight line
        (22.30000, 114.17100),
        (22.30100, 114.17100),  # ~111m turn -> must keep
        (22.30100, 114.17200),
    ]
    simp = simplify_douglas_peucker(line, tolerance_m=12.0)
    assert simp[0] == line[0]
    assert simp[-1] == line[-1]
    assert (22.30000, 114.17100) in simp
    assert (22.30001, 114.17050) not in simp
    assert len(simp) == 4


def test_orient_polyline_reverses_when_inverted():
    stops = [(22.280, 114.150), (22.290, 114.160), (22.300, 114.170)]
    fwd = [(22.2801, 114.1501), (22.2900, 114.1600), (22.3001, 114.1701)]
    rev = list(reversed(fwd))

    oriented_fwd, was_rev_fwd = orient_polyline(fwd, stops)
    assert was_rev_fwd is False
    assert oriented_fwd == fwd

    oriented_rev, was_rev_rev = orient_polyline(rev, stops)
    assert was_rev_rev is True
    assert oriented_rev == fwd


def test_build_route_shapes_csdi_orientation_and_schematic_fallback():
    stops_kmb = [(22.3000, 114.1700), (22.3050, 114.1700), (22.3100, 114.1700)]
    stops_unmatched = [(22.2800, 114.1500), (22.2850, 114.1550)]
    stops_mtr = [(22.2810, 114.1280), (22.2820, 114.1400), (22.2840, 114.1580)]
    stops_tram = [(22.2820, 114.1290), (22.2815, 114.1580)]

    routes = [
        {"route_uid": "KMB:1:O:1", "operator": "KMB", "bound": "O", "gtfs_id": "1001"},
        {"route_uid": "KMB:999:I:1", "operator": "KMB", "bound": "I", "gtfs_id": "9999"},
        {"route_uid": "MTR:ISL:O:1", "operator": "MTR", "bound": "O", "gtfs_id": None},
        {"route_uid": "TRAM:1:O:1", "operator": "TRAM", "bound": "O", "gtfs_id": None},
    ]
    stops_by_route = {
        "KMB:1:O:1": stops_kmb,
        "KMB:999:I:1": stops_unmatched,
        "MTR:ISL:O:1": stops_mtr,
        "TRAM:1:O:1": stops_tram,
    }
    # Deliberately supply reversed CSDI geometry for KMB:1:O:1
    fb_features = [
        {
            "properties": {"ROUTE_ID": 1001, "ROUTE_SEQ": 1},
            "geometry": {
                "type": "LineString",
                "coordinates": [[114.1700, 22.3100], [114.1700, 22.3050], [114.1700, 22.3000]],
            },
        }
    ]
    rows, stats = build_route_shapes(
        routes=routes,
        stops_by_route=stops_by_route,
        fb_features=fb_features,
        gmb_features=[],
        tolerance_m=12.0,
    )
    by_uid = {r["route_uid"]: r for r in rows}
    assert stats["routes_total"] == 4
    assert stats["csdi_count"] == 1
    assert stats["schematic_count"] == 3
    assert stats["reversed_count"] == 1

    assert by_uid["KMB:1:O:1"]["source_type"] == "csdi"
    dec_kmb = decode_polyline(by_uid["KMB:1:O:1"]["polyline"])
    assert abs(dec_kmb[0][0] - 22.3000) < 1e-4  # oriented forward

    assert by_uid["KMB:999:I:1"]["source_type"] == "schematic"
    assert by_uid["MTR:ISL:O:1"]["source_type"] == "schematic"
    assert by_uid["TRAM:1:O:1"]["source_type"] == "schematic"
    assert by_uid["MTR:ISL:O:1"]["length_m"] > 0
    assert abs(by_uid["MTR:ISL:O:1"]["length_m"] - polyline_length_m(stops_mtr)) < 1.0


def test_ddl_and_sqlite_loader_enforce_source_type_check(tmp_path: Path):
    ddl = DDL_PATH.read_text(encoding="utf-8")
    assert "CREATE TABLE IF NOT EXISTS route_shape" in ddl
    assert "CHECK (source_type IN ('csdi', 'waypoints', 'osm', 'schematic'))" in ddl

    seed_path = tmp_path / "seed.json"
    seed_path.write_text(
        json.dumps(
            {
                "rows": [
                    {
                        "route_uid": "KMB:1:O:1",
                        "polyline": encode_polyline([(22.30, 114.17), (22.31, 114.18)]),
                        "source_type": "csdi",
                        "point_count": 2,
                        "length_m": 1500.0,
                    }
                ]
            }
        ),
        encoding="utf-8",
    )

    conn = sqlite3.connect(":memory:")
    conn.executescript(ddl)
    conn.execute("INSERT INTO route (route_uid, operator) VALUES ('KMB:1:O:1', 'KMB')")
    summary = load_route_shape_to_sqlite(conn, seed_path)
    assert summary == {"row_count": 1, "csdi_count": 1, "schematic_count": 0}

    try:
        conn.execute(
            "INSERT INTO route_shape VALUES ('BAD:1:O:1', 'abc', 'gpl_hkbus', 2, 100.0)"
        )
        raise AssertionError("Expected CHECK constraint failure for invalid source_type")
    except sqlite3.IntegrityError:
        pass
    finally:
        conn.close()


def test_route_shape_seed_header_coverage_and_goldens():
    assert DEFAULT_ROUTE_SHAPE_SEED.is_file()
    seed = json.loads(DEFAULT_ROUTE_SHAPE_SEED.read_text(encoding="utf-8"))

    assert seed["schema_version"] == 3
    assert seed["licence"] == CSDI_LICENCE
    assert seed["attribution"] == CSDI_ATTRIBUTION
    assert seed["fetched_at"]
    assert 10.0 <= seed["tolerance_m"] <= 15.0

    src_ids = {s["dataset_id"] for s in seed["sources"]}
    assert src_ids == {CSDI_FB_BUS_DATASET, CSDI_GMB_DATASET}
    for s in seed["sources"]:
        assert s["raw_bytes"] > 0
        assert len(s["raw_sha256"]) == 64

    stats = seed["stats"]
    assert stats["routes_total"] == 3516
    assert stats["mapped_total"] == stats["csdi_count"] + stats["schematic_count"]
    assert stats["mapped_total"] + stats["no_stops_count"] == 3516

    rows = seed["rows"]
    assert len(rows) == stats["mapped_total"]
    by_uid = {r["route_uid"]: r for r in rows}

    for r in rows:
        assert r["source_type"] in ("csdi", "schematic")
        assert r["point_count"] >= 2
        assert r["polyline"]

    # Golden assertions: KMB trunk 'csdi', GMB 'csdi', MTR ISL 'schematic', TRAM 'schematic', FERRY 'schematic'
    kmb_gold = next(
        (r for r in rows if r["route_uid"].startswith("KMB:1:O:")), None
    )
    assert kmb_gold is not None and kmb_gold["source_type"] == "csdi"

    gmb_gold = next(
        (r for r in rows if r["route_uid"].startswith("GMB:") and r["source_type"] == "csdi"),
        None,
    )
    assert gmb_gold is not None

    mtr_isl = next(
        (r for r in rows if r["route_uid"].startswith("MTR:ISL:O:")), None
    )
    assert mtr_isl is not None and mtr_isl["source_type"] == "schematic"

    tram_gold = next(
        (r for r in rows if r["route_uid"].startswith("TRAM:")), None
    )
    assert tram_gold is not None and tram_gold["source_type"] == "schematic"

    ferry_gold = next(
        (r for r in rows if r["route_uid"].startswith("FERRY:")), None
    )
    assert ferry_gold is not None and ferry_gold["source_type"] == "schematic"

    # Also verify golden_checks header matches rows
    assert len(seed["golden_checks"]) == 5
    for g in seed["golden_checks"]:
        assert g["route_uid"] in by_uid


def test_publish_data_workflow_refreshes_csdi_shapes_without_git_commit() -> None:
    wf_path = Path(__file__).resolve().parents[2] / ".github" / "workflows" / "publish_data.yml"
    wf = wf_path.read_text(encoding="utf-8")

    # Automated CSDI bus + GMB refresh into /tmp before DB build.
    assert "CSDI_FB_BUS_DATASET" in wf
    assert "CSDI_GMB_DATASET" in wf
    assert "fetch_csdi_geojson" in wf
    assert "/tmp/t10_build/csdi_fb_bus.geojson" in wf
    assert "/tmp/t10_build/csdi_gmb.geojson" in wf
    assert "--csdi-fb-geojson" in wf
    assert "--csdi-gmb-geojson" in wf

    # Clean fallback to repo seed with explicit logging.
    assert "--route-shape-seed pipeline/data/route_shape_seed.json" in wf
    assert "repo_seed" in wf
    assert "csdi_live_refresh" in wf

    # Refresh step appears strictly before pipeline.build_db in publish_live.
    publish_section = wf.split("publish_live:", 1)[1]
    assert publish_section.index("fetch_csdi_geojson") < publish_section.index(
        "python3 -m pipeline.build_db"
    )

    # Zero git commit / git push anywhere in the workflow.
    assert "git commit" not in wf
    assert "git push" not in wf


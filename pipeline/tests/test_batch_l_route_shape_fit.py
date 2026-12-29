"""Targeted regression tests for Batch L Item 2 CSDI shape-to-stop fit matching."""

from __future__ import annotations

import sys
from pathlib import Path

PIPELINE_DIR = Path(__file__).resolve().parent.parent
if str(PIPELINE_DIR) not in sys.path:
    sys.path.insert(0, str(PIPELINE_DIR))

from etl.route_shape import (  # noqa: E402
    build_route_shapes,
    decode_polyline,
    point_to_polyline_min_dist_m,
)


def _line_feature(route_id: str, route_seq: str, coords_latlon: list[tuple[float, float]]) -> dict:
    return {
        "type": "Feature",
        "properties": {"ROUTE_ID": route_id, "ROUTE_SEQ": route_seq},
        "geometry": {
            "type": "LineString",
            "coordinates": [[lon, lat] for lat, lon in coords_latlon],
        },
    }


def test_swapped_oi_route_seq_reassigned_like_ctb_10():
    """CTB 10 case: same gtfs_id has both ROUTE_SEQ 1 & 2, swapped vs canonical stops."""
    corridor_north = [(22.280, 114.150 + i * 0.005) for i in range(6)]
    corridor_south = [(22.275, 114.150 + i * 0.005) for i in range(6)]  # ~556m south

    # Deliberately swapped: ROUTE_SEQ=1 lies on south, ROUTE_SEQ=2 lies on north.
    fb_features = [
        _line_feature("1000296", "1", corridor_south),
        _line_feature("1000296", "2", corridor_north),
    ]
    routes = [
        {"route_uid": "CTB:10:O:1", "operator": "CTB", "route_code": "10", "bound": "O", "gtfs_id": "1000296"},
        {"route_uid": "CTB:10:I:1", "operator": "CTB", "route_code": "10", "bound": "I", "gtfs_id": "1000296"},
    ]
    stops_by_route = {
        "CTB:10:O:1": list(corridor_north),
        "CTB:10:I:1": list(reversed(corridor_south)),
    }

    rows, stats = build_route_shapes(
        routes=routes,
        stops_by_route=stops_by_route,
        fb_features=fb_features,
        gmb_features=[],
    )
    by_uid = {r["route_uid"]: r for r in rows}

    assert stats["alt_fit_swapped_count"] == 2
    for uid, stops in stops_by_route.items():
        assert by_uid[uid]["source_type"] == "csdi"
        coords = decode_polyline(by_uid[uid]["polyline"])
        max_dist = max(point_to_polyline_min_dist_m(s, coords) for s in stops)
        assert max_dist < 5.0


def test_different_gtfs_id_variant_reassigned_to_better_sibling_like_ctb_952():
    """CTB 952 case: O has wrong-variant gtfs_id; sibling I shares (operator, route_code) and fits."""
    corridor_good = [(22.300, 114.150 + i * 0.005) for i in range(6)]
    corridor_wrong = [(22.320, 114.150 + i * 0.005) for i in range(6)]  # ~2.2km north

    fb_features = [
        _line_feature("1000246", "1", corridor_wrong),
        _line_feature("1657", "2", corridor_good),
    ]
    routes = [
        {"route_uid": "CTB:952:O:1", "operator": "CTB", "route_code": "952", "bound": "O", "gtfs_id": "1000246"},
        {"route_uid": "CTB:952:I:1", "operator": "CTB", "route_code": "952", "bound": "I", "gtfs_id": "1657"},
    ]
    stops_by_route = {
        "CTB:952:O:1": list(corridor_good),
        "CTB:952:I:1": list(reversed(corridor_good)),
    }

    rows, stats = build_route_shapes(
        routes=routes,
        stops_by_route=stops_by_route,
        fb_features=fb_features,
        gmb_features=[],
    )
    by_uid = {r["route_uid"]: r for r in rows}

    assert stats["sibling_reassigned_count"] == 1
    assert by_uid["CTB:952:O:1"]["source_type"] == "csdi"
    coords = decode_polyline(by_uid["CTB:952:O:1"]["polyline"])
    assert max(point_to_polyline_min_dist_m(s, coords) for s in stops_by_route["CTB:952:O:1"]) < 5.0

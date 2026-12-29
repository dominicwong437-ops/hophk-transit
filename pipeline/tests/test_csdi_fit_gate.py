"""Targeted tests for CSDI-FIT-GATE: strict build-time fit gate (median <= 60m AND p95 <= 250m)."""

from __future__ import annotations

from pipeline.etl.route_shape import (
    RECOVERY_MAX_MEDIAN_M,
    RECOVERY_MAX_P95_M,
    build_route_shapes,
    decode_polyline,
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


def test_csdi_fit_gate_accepts_healthy_route() -> None:
    """Healthy CSDI polyline (median <= 60m AND p95 <= 250m) is accepted as source_type='csdi'."""
    stops = [
        (22.3000, 114.1700),
        (22.3050, 114.1700),
        (22.3100, 114.1700),
        (22.3150, 114.1700),
    ]
    # Polyline runs ~10m east of every stop (well within 60m median / 250m p95).
    csdi_coords = [(lat, lon + 0.0001) for lat, lon in stops]
    routes = [
        {"route_uid": "KMB:290E:O:1", "operator": "KMB", "route_code": "290E", "bound": "O", "gtfs_id": "1000315"}
    ]
    rows, stats = build_route_shapes(
        routes=routes,
        stops_by_route={"KMB:290E:O:1": stops},
        fb_features=[_line_feature("1000315", "1", csdi_coords)],
        gmb_features=[],
    )
    assert len(rows) == 1
    assert rows[0]["source_type"] == "csdi"
    assert stats["csdi_count"] == 1
    assert stats["schematic_count"] == 0
    assert stats["fit_gate_demoted_count"] == 0
    assert stats["fit_gate_max_median_m"] == RECOVERY_MAX_MEDIAN_M == 60.0
    assert stats["fit_gate_max_p95_m"] == RECOVERY_MAX_P95_M == 250.0


def test_csdi_fit_gate_demotes_median_gt_60m_to_schematic() -> None:
    """Lagging/mismatched CSDI polyline (median > 60m) is demoted to schematic and counted."""
    stops = [
        (22.3000, 114.1700),
        (22.3050, 114.1700),
        (22.3100, 114.1700),
        (22.3150, 114.1700),
    ]
    # Shift polyline ~120m east (fails median <= 60m even though p95 < 250m).
    csdi_coords = [(lat, lon + 0.0012) for lat, lon in stops]
    routes = [
        {"route_uid": "KMB:999:O:1", "operator": "KMB", "route_code": "999", "bound": "O", "gtfs_id": "999999"}
    ]
    rows, stats = build_route_shapes(
        routes=routes,
        stops_by_route={"KMB:999:O:1": stops},
        fb_features=[_line_feature("999999", "1", csdi_coords)],
        gmb_features=[],
    )
    assert len(rows) == 1
    assert rows[0]["source_type"] == "schematic"
    assert decode_polyline(rows[0]["polyline"]) == [(round(a, 5), round(b, 5)) for a, b in stops]
    assert stats["csdi_count"] == 0
    assert stats["schematic_count"] == 1
    assert stats["fit_gate_demoted_count"] == 1
    assert stats["fit_gate_demoted_reasons"] == {"median_gt_60m": 1}
    assert stats["fit_gate_demoted_by_operator"] == {"KMB": 1}


def test_csdi_fit_gate_demotes_p95_gt_250m_route6_corridor_mismatch() -> None:
    """Corridor detour mismatch (median <= 60m but p95 > 250m) is demoted to schematic and counted."""
    stops = [(22.3000 + i * 0.002, 114.1700) for i in range(18)] + [
        (22.3360, 114.1750),  # ~500m east detour stop (e.g. Route 6 corridor)
        (22.3380, 114.1750),  # ~500m east detour stop
    ]
    # Old CSDI geometry goes straight north, missing both ~500m corridor stops.
    csdi_coords = [(22.3000 + i * 0.002, 114.1700) for i in range(20)]
    routes = [
        {"route_uid": "CTB:795X:O:1", "operator": "CTB", "route_code": "795X", "bound": "O", "gtfs_id": "1000688"}
    ]
    rows, stats = build_route_shapes(
        routes=routes,
        stops_by_route={"CTB:795X:O:1": stops},
        fb_features=[_line_feature("1000688", "1", csdi_coords)],
        gmb_features=[],
    )
    assert len(rows) == 1
    assert rows[0]["source_type"] == "schematic"
    assert stats["csdi_count"] == 0
    assert stats["schematic_count"] == 1
    assert stats["fit_gate_demoted_count"] == 1
    assert stats["fit_gate_demoted_reasons"] == {"p95_gt_250m": 1}
    assert stats["fit_gate_demoted_by_operator"] == {"CTB": 1}

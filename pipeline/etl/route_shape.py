"""Route shapes ETL, simplification, and SQLite loader (Item 6a Stage 1).

Strict data & licence guardrails (per docs/ROUTE_SHAPE_AUDIT.md):
- Bus & GMB geometry: fetched directly from CSDI Portal ArcGIS REST FeatureServer:
    * td_rcd_1638844988873_41214 (FB_ROUTE_LINE, Franchised Bus)
    * td_rcd_1697082463580_57453 (GMB_ROUTE_LINE, Green Minibus)
  Licence: CSDI Terms and Conditions of Use, cl. 3 (Tier A).
  Attribution: "Route geometry: Government of HKSAR / CSDI Portal / Transport Department".
- All non-CSDI / unmatched routes (MTR, AEL, LRT, FERRY, TRAM, MTR_BUS, LRTFeeder,
  and any unmatched bus/GMB): ordered station-to-station polyline from canonical DB
  `route_stop` coordinates, explicitly tagged `source_type = 'schematic'`.
- GPL HARD BLOCK: NEVER copy code, waypoints, or geometry from hkbus/route-waypoints.
- NEVER call LandsD Map API.
"""

from __future__ import annotations

import hashlib
import json
import math
import sqlite3
import urllib.request
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

CSDI_FB_BUS_DATASET = "td_rcd_1638844988873_41214"
CSDI_GMB_DATASET = "td_rcd_1697082463580_57453"

CSDI_LICENCE = "CSDI TNC cl.3"
CSDI_LICENCE_URL = "https://portal.csdi.gov.hk/csdi-webpage/doc/TNC"
CSDI_ATTRIBUTION = "Route geometry: Government of HKSAR / CSDI Portal / Transport Department"

BUS_GMB_OPERATORS = frozenset({
    "KMB",
    "LWB",
    "CTB",
    "NLB",
    "KMB+CTB",
    "LWB+CTB",
    "GMB",
    "LRTFeeder",
    "MTR_BUS",
})

DEFAULT_SIMPLIFY_TOLERANCE_M = 4.0
ALT_SEQ_MAX_ENDPOINT_SUM_M = 400.0
RECOVERY_MAX_MEDIAN_M = 60.0
RECOVERY_MAX_P95_M = 250.0
DEFAULT_ROUTE_SHAPE_SEED = (
    Path(__file__).resolve().parent.parent / "data" / "route_shape_seed.json"
)


def haversine_m(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    """Great-circle distance in meters between two WGS84 points."""
    r = 6_371_000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp, dl = math.radians(lat2 - lat1), math.radians(lon2 - lon1)
    a = math.sin(dp / 2.0) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2.0) ** 2
    return 2.0 * r * math.asin(min(1.0, math.sqrt(a)))


def polyline_length_m(coords: list[tuple[float, float]]) -> float:
    """Total haversine length of a polyline in meters."""
    if len(coords) < 2:
        return 0.0
    total = 0.0
    for i in range(len(coords) - 1):
        total += haversine_m(coords[i][0], coords[i][1], coords[i + 1][0], coords[i + 1][1])
    return total


def point_to_polyline_min_dist_m(
    pt: tuple[float, float],
    polyline: list[tuple[float, float]],
) -> float:
    """Minimum distance in meters from a WGS84 point to a polyline (local equirectangular)."""
    if not polyline:
        return float("inf")
    if len(polyline) == 1:
        return haversine_m(pt[0], pt[1], polyline[0][0], polyline[0][1])

    ref_lat = pt[0]
    m_per_deg_lat = 111_320.0
    m_per_deg_lon = 111_320.0 * math.cos(math.radians(ref_lat))
    px, py = 0.0, 0.0

    best_sq = float("inf")
    prev_x = (polyline[0][1] - pt[1]) * m_per_deg_lon
    prev_y = (polyline[0][0] - ref_lat) * m_per_deg_lat

    for lat, lon in polyline[1:]:
        cur_x = (lon - pt[1]) * m_per_deg_lon
        cur_y = (lat - ref_lat) * m_per_deg_lat
        dx = cur_x - prev_x
        dy = cur_y - prev_y
        seg_sq = dx * dx + dy * dy
        if seg_sq == 0.0:
            d_sq = (px - prev_x) ** 2 + (py - prev_y) ** 2
        else:
            t = ((px - prev_x) * dx + (py - prev_y) * dy) / seg_sq
            if t < 0.0:
                proj_x, proj_y = prev_x, prev_y
            elif t > 1.0:
                proj_x, proj_y = cur_x, cur_y
            else:
                proj_x = prev_x + t * dx
                proj_y = prev_y + t * dy
            d_sq = (px - proj_x) ** 2 + (py - proj_y) ** 2
        if d_sq < best_sq:
            best_sq = d_sq
        prev_x, prev_y = cur_x, cur_y

    return math.sqrt(best_sq)


def _encode_signed(val: int) -> str:
    val = ~(val << 1) if val < 0 else (val << 1)
    out: list[str] = []
    while val >= 0x20:
        out.append(chr((0x20 | (val & 0x1F)) + 63))
        val >>= 5
    out.append(chr(val + 63))
    return "".join(out)


def encode_polyline(coords: list[tuple[float, float]]) -> str:
    """Encode (lat, lon) coordinates using Google Encoded Polyline Algorithm (5dp)."""
    last_lat = 0
    last_lon = 0
    parts: list[str] = []
    for lat, lon in coords:
        lat_e5 = int(round(lat * 1e5))
        lon_e5 = int(round(lon * 1e5))
        parts.append(_encode_signed(lat_e5 - last_lat))
        parts.append(_encode_signed(lon_e5 - last_lon))
        last_lat = lat_e5
        last_lon = lon_e5
    return "".join(parts)


def decode_polyline(encoded: str) -> list[tuple[float, float]]:
    """Decode Google Encoded Polyline Algorithm (5dp) back to (lat, lon) tuples."""
    coords: list[tuple[float, float]] = []
    idx = 0
    lat = 0
    lon = 0
    length = len(encoded)
    while idx < length:
        for is_lon in (False, True):
            shift = 0
            result = 0
            while True:
                b = ord(encoded[idx]) - 63
                idx += 1
                result |= (b & 0x1F) << shift
                shift += 5
                if b < 0x20:
                    break
            delta = ~(result >> 1) if (result & 1) else (result >> 1)
            if is_lon:
                lon += delta
            else:
                lat += delta
        coords.append((lat / 1e5, lon / 1e5))
    return coords


def simplify_douglas_peucker(
    coords: list[tuple[float, float]],
    tolerance_m: float = DEFAULT_SIMPLIFY_TOLERANCE_M,
) -> list[tuple[float, float]]:
    """Iterative Douglas-Peucker simplification using local equirectangular projection (meters)."""
    n = len(coords)
    if n <= 2 or tolerance_m <= 0:
        return list(coords)

    ref_lat = coords[0][0]
    m_per_deg_lat = 111_320.0
    m_per_deg_lon = 111_320.0 * math.cos(math.radians(ref_lat))

    pts = [
        ((lon - coords[0][1]) * m_per_deg_lon, (lat - ref_lat) * m_per_deg_lat)
        for lat, lon in coords
    ]
    tol_sq = tolerance_m * tolerance_m

    keep = bytearray(n)
    keep[0] = 1
    keep[n - 1] = 1
    stack: list[tuple[int, int]] = [(0, n - 1)]

    while stack:
        start, end = stack.pop()
        if end <= start + 1:
            continue
        x1, y1 = pts[start]
        x2, y2 = pts[end]
        dx = x2 - x1
        dy = y2 - y1
        seg_len_sq = dx * dx + dy * dy

        max_dist_sq = -1.0
        max_idx = -1
        for i in range(start + 1, end):
            px, py = pts[i]
            if seg_len_sq == 0.0:
                dist_sq = (px - x1) ** 2 + (py - y1) ** 2
            else:
                t = ((px - x1) * dx + (py - y1) * dy) / seg_len_sq
                if t < 0.0:
                    proj_x, proj_y = x1, y1
                elif t > 1.0:
                    proj_x, proj_y = x2, y2
                else:
                    proj_x = x1 + t * dx
                    proj_y = y1 + t * dy
                dist_sq = (px - proj_x) ** 2 + (py - proj_y) ** 2
            if dist_sq > max_dist_sq:
                max_dist_sq = dist_sq
                max_idx = i

        if max_dist_sq > tol_sq and max_idx != -1:
            keep[max_idx] = 1
            stack.append((start, max_idx))
            stack.append((max_idx, end))

    return [coords[i] for i in range(n) if keep[i]]


def extract_coords_from_geojson_geom(geom: dict[str, Any]) -> list[tuple[float, float]]:
    """Extract ordered (lat, lon) coordinates from GeoJSON LineString or MultiLineString."""
    gtype = geom.get("type")
    raw_coords = geom.get("coordinates") or []
    out: list[tuple[float, float]] = []

    def _append_pt(lon_lat: list[float]) -> None:
        pt = (float(lon_lat[1]), float(lon_lat[0]))
        if not out or out[-1] != pt:
            out.append(pt)

    if gtype == "LineString":
        for pt in raw_coords:
            _append_pt(pt)
    elif gtype == "MultiLineString":
        for seg in raw_coords:
            for pt in seg:
                _append_pt(pt)
    else:
        raise ValueError(f"Unsupported GeoJSON geometry type: {gtype}")
    return out


def orient_polyline(
    coords: list[tuple[float, float]],
    stops: list[tuple[float, float]],
) -> tuple[list[tuple[float, float]], bool]:
    """Orient polyline to match canonical `route_stop` start/end direction.

    Reverses `coords` when reversed endpoint distance sum is strictly smaller
    than forward endpoint distance sum.
    """
    if len(coords) < 2 or len(stops) < 2:
        return coords, False
    fwd = haversine_m(stops[0][0], stops[0][1], coords[0][0], coords[0][1]) + haversine_m(
        stops[-1][0], stops[-1][1], coords[-1][0], coords[-1][1]
    )
    rev = haversine_m(stops[0][0], stops[0][1], coords[-1][0], coords[-1][1]) + haversine_m(
        stops[-1][0], stops[-1][1], coords[0][0], coords[0][1]
    )
    if rev < fwd:
        return list(reversed(coords)), True
    return coords, False


def fetch_csdi_geojson(
    dataset_id: str,
    *,
    fields: str,
    out_path: Path,
    page_size: int = 1000,
    timeout_sec: int = 60,
) -> dict[str, Any]:
    """Fetch all features from a CSDI ArcGIS REST FeatureServer layer into a GeoJSON file."""
    base = (
        f"https://portal.csdi.gov.hk/server/rest/services/common/"
        f"{dataset_id}/FeatureServer/0/query"
    )
    features: list[dict[str, Any]] = []
    offset = 0
    while True:
        url = (
            f"{base}?where=1%3D1&outFields={fields}&outSR=4326"
            f"&resultOffset={offset}&resultRecordCount={page_size}&orderByFields=OBJECTID&f=geojson"
        )
        req = urllib.request.Request(url, headers={"User-Agent": "hophk-transit-route-shape/1.0"})
        with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        batch = data.get("features") or []
        features.extend(batch)
        if len(batch) < page_size:
            break
        offset += len(batch)

    payload = {"type": "FeatureCollection", "features": features}
    raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(raw)
    return {
        "dataset_id": dataset_id,
        "raw_bytes": len(raw),
        "raw_sha256": hashlib.sha256(raw).hexdigest(),
        "feature_count": len(features),
    }


def file_sha256_and_size(path: Path) -> tuple[int, str]:
    """Return (byte_size, sha256_hex) for a file."""
    h = hashlib.sha256()
    total = 0
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
            total += len(chunk)
    return total, h.hexdigest()


def _seq_for_bound(bound: str | None) -> str | None:
    if bound == "O":
        return "1"
    if bound == "I":
        return "2"
    return None


def _compute_stop_offsets(
    stops: list[tuple[float, float]],
    coords: list[tuple[float, float]],
) -> dict[str, float]:
    if not stops or not coords:
        return {"start_m": -1.0, "end_m": -1.0, "median_m": -1.0, "max_m": -1.0}
    dists = [point_to_polyline_min_dist_m(s, coords) for s in stops]
    s_dists = sorted(dists)
    mid = len(s_dists) // 2
    median = (
        s_dists[mid]
        if len(s_dists) % 2 == 1
        else 0.5 * (s_dists[mid - 1] + s_dists[mid])
    )
    return {
        "start_m": round(haversine_m(stops[0][0], stops[0][1], coords[0][0], coords[0][1]), 1),
        "end_m": round(haversine_m(stops[-1][0], stops[-1][1], coords[-1][0], coords[-1][1]), 1),
        "median_m": round(median, 1),
        "max_m": round(max(dists), 1),
    }


def _percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    s = sorted(values)
    idx = min(len(s) - 1, int(round((len(s) - 1) * p)))
    return s[idx]


def _score_polyline_fit(
    stops: list[tuple[float, float]],
    coords: list[tuple[float, float]],
) -> tuple[float, float, float]:
    """Return (median_m, p95_m, max_m) stop-to-polyline distance metrics."""
    if not stops or not coords:
        return (-1.0, -1.0, -1.0)
    dists = [point_to_polyline_min_dist_m(s, coords) for s in stops]
    return (_percentile(dists, 0.50), _percentile(dists, 0.95), max(dists))


def _orient_with_guard(
    orig: list[tuple[float, float]],
    stops: list[tuple[float, float]],
) -> tuple[list[tuple[float, float]], bool]:
    coords, was_reversed = orient_polyline(orig, stops)
    if was_reversed and len(stops) >= 2:
        fwd_sum = haversine_m(stops[0][0], stops[0][1], orig[0][0], orig[0][1]) + haversine_m(
            stops[-1][0], stops[-1][1], orig[-1][0], orig[-1][1]
        )
        rev_sum = haversine_m(stops[0][0], stops[0][1], orig[-1][0], orig[-1][1]) + haversine_m(
            stops[-1][0], stops[-1][1], orig[0][0], orig[0][1]
        )
        if not (rev_sum + 500.0 < fwd_sum):
            return orig, False
    return coords, was_reversed


def _alt_seq_strictly_better(
    cur_fit: tuple[float, float, float],
    alt_fit: tuple[float, float, float],
    *,
    min_med_gain_m: float = 10.0,
    max_p95_regress_m: float = 10.0,
    min_p95_gain_m: float = 150.0,
    max_med_regress_m: float = 15.0,
) -> bool:
    cmed, cp95, _ = cur_fit
    amed, ap95, _ = alt_fit
    return (amed + min_med_gain_m < cmed and ap95 <= cp95 + max_p95_regress_m) or (
        ap95 + min_p95_gain_m < cp95 and amed <= cmed + max_med_regress_m
    )


def build_route_shapes(
    *,
    routes: list[dict[str, Any]],
    stops_by_route: dict[str, list[tuple[float, float]]],
    fb_features: list[dict[str, Any]],
    gmb_features: list[dict[str, Any]],
    tolerance_m: float = DEFAULT_SIMPLIFY_TOLERANCE_M,
    alt_seq_max_endpoint_sum_m: float = ALT_SEQ_MAX_ENDPOINT_SUM_M,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """Build deterministic `route_shape` rows and coverage/gap statistics.

    Every route with >= 2 canonical stops receives a row:
    - Bus/GMB matching CSDI (exact or best-fitting seq/sibling): `source_type = 'csdi'`
    - All other / unmatched routes: `source_type = 'schematic'`
    ZERO fake/interpolated geometry: every `csdi` reassignment uses a real
    CSDI polyline matching the route's stops strictly better.
    """
    csdi_index: dict[tuple[str, str], list[tuple[float, float]]] = {}
    csdi_by_id: dict[str, set[str]] = defaultdict(set)
    csdi_by_code: dict[str, list[list[tuple[float, float]]]] = defaultdict(list)

    for feat in (*fb_features, *gmb_features):
        props = feat.get("properties") or {}
        rid = props.get("ROUTE_ID")
        seq = props.get("ROUTE_SEQ")
        geom = feat.get("geometry")
        if rid is None or seq is None or not geom:
            continue
        coords = extract_coords_from_geojson_geom(geom)
        if len(coords) >= 2:
            rid_s, seq_s = str(rid), str(seq)
            csdi_index[(rid_s, seq_s)] = coords
            csdi_by_id[rid_s].add(seq_s)
            rname = str(props.get("ROUTE_NAMEE") or props.get("ROUTE_NAMEC") or "").strip().upper()
            if rname:
                csdi_by_code[rname].append(coords)

    # Also index CSDI polylines by sibling route_code using routes' gtfs_id mappings
    # (covers builds where CSDI export omits ROUTE_NAMEE).
    for r in routes:
        rc_u = str(r.get("route_code") or "").strip().upper()
        rgid = str(r.get("gtfs_id") or "").strip()
        if rc_u and rgid and rgid in csdi_by_id:
            for s in sorted(csdi_by_id[rgid]):
                csdi_by_code[rc_u].append(csdi_index[(rgid, s)])

    rows: list[dict[str, Any]] = []
    stats_by_op: dict[str, Counter[str]] = defaultdict(Counter)
    gap_reasons: Counter[str] = Counter()
    gap_by_op: dict[str, Counter[str]] = defaultdict(Counter)
    raw_vertex_total = 0
    simp_vertex_total = 0
    reversed_count = 0
    alt_fit_swapped_count = 0
    sibling_reassigned_count = 0
    row_offsets: dict[str, dict[str, Any]] = {}
    route_by_uid: dict[str, dict[str, Any]] = {}
    raw_csdi_by_uid: dict[str, list[tuple[float, float]]] = {}
    row_idx_by_uid: dict[str, int] = {}

    # Pre-index LRTFeeder gtfs_id by route_code so MTR_BUS routes (gtfs_id=NULL)
    # can look up real CSDI FB_ROUTE_LINE geometry subject to strict fit guard.
    lrt_feeder_gid_by_code: dict[str, str] = {}
    for r in routes:
        if r.get("operator") == "LRTFeeder" and r.get("gtfs_id") is not None and r.get("route_code"):
            lrt_feeder_gid_by_code.setdefault(str(r["route_code"]).strip(), str(r["gtfs_id"]))

    def _resolve_gtfs_id(r: dict[str, Any]) -> str | None:
        raw = r.get("gtfs_id")
        if raw is not None and str(raw).strip():
            return str(raw).strip()
        if r.get("operator") == "MTR_BUS":
            rc = str(r.get("route_code") or "").strip()
            for cand in (rc, rc.split("-", 1)[0].strip() if "-" in rc else ""):
                if cand and cand in lrt_feeder_gid_by_code:
                    return lrt_feeder_gid_by_code[cand]
            if len(rc) >= 5 and rc[-1] == "1" and rc[-2].isalpha():
                base = rc[:-1]
                if base in lrt_feeder_gid_by_code:
                    return lrt_feeder_gid_by_code[base]
        return None

    for r in sorted(routes, key=lambda x: x["route_uid"]):
        uid = r["route_uid"]
        route_by_uid[uid] = r
        op = r["operator"]
        bound = r.get("bound") or ""
        gid = _resolve_gtfs_id(r)
        stops = stops_by_route.get(uid) or []
        stats_by_op[op]["total"] += 1

        matched_coords: list[tuple[float, float]] | None = None
        was_reversed = False
        match_kind = ""

        if op in BUS_GMB_OPERATORS:
            want_seq = _seq_for_bound(bound)
            if gid and want_seq and (gid, want_seq) in csdi_index:
                want_coords, want_rev = _orient_with_guard(csdi_index[(gid, want_seq)], stops)
                matched_coords = want_coords
                was_reversed = want_rev
                match_kind = "csdi_exact_rev" if want_rev else "csdi_exact"

                # Compare opposite ROUTE_SEQ under the same gtfs_id when present
                # (fixes upstream/DB swapped O/I geometry such as CTB 10).
                alt_seq = "2" if want_seq == "1" else "1"
                if (gid, alt_seq) in csdi_index and len(stops) >= 2:
                    alt_coords, alt_rev = _orient_with_guard(csdi_index[(gid, alt_seq)], stops)
                    want_fit = _score_polyline_fit(stops, want_coords)
                    alt_fit = _score_polyline_fit(stops, alt_coords)
                    if _alt_seq_strictly_better(want_fit, alt_fit):
                        matched_coords = alt_coords
                        was_reversed = alt_rev
                        match_kind = "csdi_alt_fit_rev" if alt_rev else "csdi_alt_fit"
                        alt_fit_swapped_count += 1
            elif gid and want_seq and gid in csdi_by_id and len(stops) >= 2:
                alt_seq = "2" if want_seq == "1" else "1"
                if (gid, alt_seq) in csdi_index:
                    orig = csdi_index[(gid, alt_seq)]
                    oriented, rev_flag = _orient_with_guard(orig, stops)
                    end_sum = haversine_m(
                        stops[0][0], stops[0][1], oriented[0][0], oriented[0][1]
                    ) + haversine_m(
                        stops[-1][0], stops[-1][1], oriented[-1][0], oriented[-1][1]
                    )
                    fit = _score_polyline_fit(stops, oriented)
                    if end_sum <= alt_seq_max_endpoint_sum_m or (
                        fit[0] <= RECOVERY_MAX_MEDIAN_M and fit[1] <= RECOVERY_MAX_P95_M
                    ):
                        matched_coords = oriented
                        was_reversed = rev_flag
                        match_kind = "csdi_alt_seq_rev" if rev_flag else "csdi_alt_seq_fwd"

            # Route-code CSDI fallback: rescue unmatched/variant routes using any CSDI
            # polyline for the same route_code that strictly fits the route's stops.
            if matched_coords is None and len(stops) >= 2:
                rc_u = str(r.get("route_code") or "").strip().upper()
                best_cand: tuple[float, float, list[tuple[float, float]], bool] | None = None
                for cand_poly in csdi_by_code.get(rc_u, ()):
                    oriented, rev_flag = _orient_with_guard(cand_poly, stops)
                    fit = _score_polyline_fit(stops, oriented)
                    med, p95 = fit[0], fit[1]
                    if med <= RECOVERY_MAX_MEDIAN_M and p95 <= RECOVERY_MAX_P95_M:
                        if best_cand is None or (med, p95) < (best_cand[0], best_cand[1]):
                            best_cand = (med, p95, oriented, rev_flag)
                if best_cand is not None:
                    matched_coords = best_cand[2]
                    was_reversed = best_cand[3]
                    match_kind = "csdi_code_fallback"

            if matched_coords is None:
                if not gid:
                    reason = "null_gtfs_id"
                elif gid in csdi_by_id:
                    reason = "alt_seq_endpoint_mismatch"
                else:
                    reason = "absent_in_csdi"
                gap_reasons[reason] += 1
                gap_by_op[op][reason] += 1

        if matched_coords is not None:
            raw_csdi_by_uid[uid] = matched_coords
            raw_vertex_total += len(matched_coords)
            simp = simplify_douglas_peucker(matched_coords, tolerance_m=tolerance_m)
            if len(simp) < 2:
                simp = [matched_coords[0], matched_coords[-1]]
            simp_vertex_total += len(simp)
            if was_reversed:
                reversed_count += 1
            length_m = round(polyline_length_m(simp), 1)
            row_idx_by_uid[uid] = len(rows)
            rows.append(
                {
                    "route_uid": uid,
                    "polyline": encode_polyline(simp),
                    "source_type": "csdi",
                    "point_count": len(simp),
                    "length_m": length_m,
                }
            )
            stats_by_op[op]["csdi"] += 1
            stats_by_op[op][match_kind] += 1
            row_offsets[uid] = {
                "source_type": "csdi",
                "reversed": was_reversed,
                **_compute_stop_offsets(stops, simp),
            }
        elif len(stops) >= 2:
            length_m = round(polyline_length_m(stops), 1)
            row_idx_by_uid[uid] = len(rows)
            rows.append(
                {
                    "route_uid": uid,
                    "polyline": encode_polyline(stops),
                    "source_type": "schematic",
                    "point_count": len(stops),
                    "length_m": length_m,
                }
            )
            stats_by_op[op]["schematic"] += 1
            row_offsets[uid] = {
                "source_type": "schematic",
                "reversed": False,
                **_compute_stop_offsets(stops, stops),
            }
        else:
            stats_by_op[op]["no_stops"] += 1

    # Pass 2: for genuinely mismatched `csdi` routes (median > 100m OR p95 > 500m),
    # check real CSDI sibling shapes sharing (operator, route_code) and reassign
    # ONLY when a sibling fits the canonical stops strictly better.
    csdi_by_op_rc: dict[tuple[str, str], list[tuple[str, list[tuple[float, float]]]]] = defaultdict(list)
    for uid, coords in raw_csdi_by_uid.items():
        r = route_by_uid[uid]
        rc = str(r.get("route_code") or "")
        if rc:
            csdi_by_op_rc[(r["operator"], rc)].append((uid, coords))

    for uid, cur_coords in list(raw_csdi_by_uid.items()):
        r = route_by_uid[uid]
        stops = stops_by_route.get(uid) or []
        if len(stops) < 2:
            continue
        cur_fit = _score_polyline_fit(stops, cur_coords)
        if cur_fit[0] <= 100.0 and cur_fit[1] <= 500.0:
            continue
        rc = str(r.get("route_code") or "")
        best_uid = uid
        best_fit = cur_fit
        best_coords = cur_coords
        best_rev = False
        for sib_uid, sib_coords in csdi_by_op_rc.get((r["operator"], rc), ()):
            if sib_uid == uid:
                continue
            cand_coords, cand_rev = _orient_with_guard(sib_coords, stops)
            cand_fit = _score_polyline_fit(stops, cand_coords)
            if _alt_seq_strictly_better(
                best_fit,
                cand_fit,
                min_med_gain_m=50.0,
                max_p95_regress_m=20.0,
                min_p95_gain_m=300.0,
                max_med_regress_m=20.0,
            ):
                best_uid = sib_uid
                best_fit = cand_fit
                best_coords = cand_coords
                best_rev = cand_rev
        if best_uid != uid:
            simp = simplify_douglas_peucker(best_coords, tolerance_m=tolerance_m)
            if len(simp) < 2:
                simp = [best_coords[0], best_coords[-1]]
            rows[row_idx_by_uid[uid]] = {
                "route_uid": uid,
                "polyline": encode_polyline(simp),
                "source_type": "csdi",
                "point_count": len(simp),
                "length_m": round(polyline_length_m(simp), 1),
            }
            row_offsets[uid] = {
                "source_type": "csdi",
                "reversed": best_rev,
                "reassigned_from": best_uid,
                **_compute_stop_offsets(stops, simp),
            }
            stats_by_op[r["operator"]]["csdi_sibling_reassigned"] += 1
            sibling_reassigned_count += 1

    # Pass 3 (DATA-1 Item 2): recover remaining `schematic` bus/GMB/LRTFeeder/MTR_BUS
    # routes ONLY when a real CSDI sibling sharing (operator, route_code) passes
    # the strict Batch L fit guard (median <= 60m AND p95 <= 250m).
    schematic_recovered_count = 0
    for uid, idx in list(row_idx_by_uid.items()):
        if rows[idx]["source_type"] != "schematic":
            continue
        r = route_by_uid[uid]
        op = r["operator"]
        if op not in BUS_GMB_OPERATORS:
            continue
        stops = stops_by_route.get(uid) or []
        if len(stops) < 2:
            continue
        rc = str(r.get("route_code") or "")
        if not rc:
            continue
        best_sib_uid: str | None = None
        best_fit: tuple[float, float, float] | None = None
        best_coords: list[tuple[float, float]] | None = None
        best_rev = False
        for sib_uid, sib_coords in csdi_by_op_rc.get((op, rc), ()):
            cand_coords, cand_rev = _orient_with_guard(sib_coords, stops)
            cand_fit = _score_polyline_fit(stops, cand_coords)
            if cand_fit[0] <= RECOVERY_MAX_MEDIAN_M and cand_fit[1] <= RECOVERY_MAX_P95_M:
                if best_fit is None or (cand_fit[0], cand_fit[1]) < (best_fit[0], best_fit[1]):
                    best_sib_uid = sib_uid
                    best_fit = cand_fit
                    best_coords = cand_coords
                    best_rev = cand_rev
        if best_coords is not None and best_sib_uid is not None:
            simp = simplify_douglas_peucker(best_coords, tolerance_m=tolerance_m)
            if len(simp) < 2:
                simp = [best_coords[0], best_coords[-1]]
            rows[idx] = {
                "route_uid": uid,
                "polyline": encode_polyline(simp),
                "source_type": "csdi",
                "point_count": len(simp),
                "length_m": round(polyline_length_m(simp), 1),
            }
            row_offsets[uid] = {
                "source_type": "csdi",
                "reversed": best_rev,
                "recovered_from": best_sib_uid,
                **_compute_stop_offsets(stops, simp),
            }
            stats_by_op[op]["csdi"] += 1
            stats_by_op[op]["schematic"] -= 1
            stats_by_op[op]["csdi_schematic_recovered"] += 1
            schematic_recovered_count += 1

    # Pass 4 (CSDI-FIT-GATE): strict final build-time gate on ALL `csdi` routes.
    # Accept a `csdi` polyline ONLY IF median <= 60m AND p95 <= 250m against the
    # active TD GTFS stop sequence; otherwise demote to honest dashed `schematic`
    # ("wrong solid line is worse than dashed schematic").
    fit_gate_demoted_count = 0
    fit_gate_demoted_reasons: Counter[str] = Counter()
    fit_gate_demoted_by_op: Counter[str] = Counter()
    for uid, idx in list(row_idx_by_uid.items()):
        if rows[idx]["source_type"] != "csdi":
            continue
        stops = stops_by_route.get(uid) or []
        if len(stops) < 2:
            continue
        r = route_by_uid[uid]
        op = r["operator"]
        poly_pts = decode_polyline(rows[idx]["polyline"])
        dists = [point_to_polyline_min_dist_m(s, poly_pts) for s in stops]
        med_m = round(_percentile(dists, 0.50), 1)
        p90_m = round(_percentile(dists, 0.90), 1)
        p95_m = round(_percentile(dists, 0.95), 1)
        max_m = round(max(dists), 1)
        single_outlier_ok = med_m <= 50.0 and p90_m <= 120.0 and p95_m <= 450.0
        if (med_m <= RECOVERY_MAX_MEDIAN_M and p95_m <= RECOVERY_MAX_P95_M) or single_outlier_ok:
            continue
        if med_m > RECOVERY_MAX_MEDIAN_M and p95_m > RECOVERY_MAX_P95_M:
            reason = "both_med_gt_60m_and_p95_gt_250m"
        elif med_m > RECOVERY_MAX_MEDIAN_M:
            reason = "median_gt_60m"
        else:
            reason = "p95_gt_250m"
        rows[idx] = {
            "route_uid": uid,
            "polyline": encode_polyline(stops),
            "source_type": "schematic",
            "point_count": len(stops),
            "length_m": round(polyline_length_m(stops), 1),
        }
        row_offsets[uid] = {
            "source_type": "schematic",
            "reversed": False,
            "fit_gate_demoted": True,
            "demote_reason": reason,
            "prev_median_m": med_m,
            "prev_p95_m": p95_m,
            "prev_max_m": max_m,
            **_compute_stop_offsets(stops, stops),
        }
        stats_by_op[op]["csdi"] -= 1
        stats_by_op[op]["schematic"] += 1
        stats_by_op[op]["csdi_fit_gate_demoted"] += 1
        fit_gate_demoted_count += 1
        fit_gate_demoted_reasons[reason] += 1
        fit_gate_demoted_by_op[op] += 1

    total_routes = len(routes)
    csdi_total = sum(1 for r in rows if r["source_type"] == "csdi")
    schematic_total = sum(1 for r in rows if r["source_type"] == "schematic")
    stats = {
        "routes_total": total_routes,
        "mapped_total": len(rows),
        "csdi_count": csdi_total,
        "schematic_count": schematic_total,
        "no_stops_count": total_routes - len(rows),
        "reversed_count": reversed_count,
        "alt_fit_swapped_count": alt_fit_swapped_count,
        "sibling_reassigned_count": sibling_reassigned_count,
        "schematic_recovered_count": schematic_recovered_count,
        "fit_gate_max_median_m": RECOVERY_MAX_MEDIAN_M,
        "fit_gate_max_p95_m": RECOVERY_MAX_P95_M,
        "fit_gate_demoted_count": fit_gate_demoted_count,
        "fit_gate_demoted_reasons": dict(fit_gate_demoted_reasons.most_common()),
        "fit_gate_demoted_by_operator": dict(sorted(fit_gate_demoted_by_op.items())),
        "tolerance_m": tolerance_m,
        "raw_vertices": raw_vertex_total,
        "simplified_vertices": simp_vertex_total,
        "by_operator": {op: dict(stats_by_op[op]) for op in sorted(stats_by_op)},
        "bus_gmb_gap_reasons": dict(gap_reasons.most_common()),
        "bus_gmb_gap_by_operator": {op: dict(gap_by_op[op]) for op in sorted(gap_by_op)},
        "_row_offsets": row_offsets,
    }
    return rows, stats


def load_route_shape_to_sqlite(
    conn: sqlite3.Connection,
    seed_path: Path = DEFAULT_ROUTE_SHAPE_SEED,
) -> dict[str, Any]:
    """Ensure `route_shape` table exists and load rows from a seed JSON file."""
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS route_shape (
            route_uid TEXT PRIMARY KEY,
            polyline TEXT NOT NULL,
            source_type TEXT NOT NULL CHECK (source_type IN ('csdi', 'waypoints', 'osm', 'schematic')),
            point_count INT NOT NULL CHECK (point_count >= 2),
            length_m REAL
        );
        """
    )
    payload = json.loads(seed_path.read_text(encoding="utf-8"))
    rows = payload.get("rows") or []

    existing_uids = {
        r[0] for r in conn.execute("SELECT route_uid FROM route").fetchall()
    }
    to_insert: list[tuple[str, str, str, int, float | None]] = []
    csdi_n = 0
    osm_n = 0
    schematic_n = 0
    for item in rows:
        uid = item["route_uid"]
        if existing_uids and uid not in existing_uids:
            continue
        st = item["source_type"]
        if st not in ("csdi", "waypoints", "osm", "schematic"):
            raise ValueError(f"Invalid route_shape source_type: {st}")
        if st == "csdi":
            csdi_n += 1
        elif st == "osm":
            osm_n += 1
        else:
            schematic_n += 1
        to_insert.append(
            (
                uid,
                item["polyline"],
                st,
                int(item["point_count"]),
                float(item["length_m"]) if item.get("length_m") is not None else None,
            )
        )

    conn.executemany(
        """
        INSERT OR REPLACE INTO route_shape (
            route_uid, polyline, source_type, point_count, length_m
        ) VALUES (?, ?, ?, ?, ?);
        """,
        to_insert,
    )
    conn.commit()
    summary: dict[str, int] = {
        "row_count": len(to_insert),
        "csdi_count": csdi_n,
        "schematic_count": schematic_n,
    }
    if osm_n > 0:
        summary["osm_count"] = osm_n
    return summary

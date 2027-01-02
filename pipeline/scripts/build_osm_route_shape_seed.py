#!/usr/bin/env python3
"""Build isolated OSM (ODbL 1.0) route_shape seed for routes lacking CSDI/waypoints shapes.

Targets: TRAM, MTR_BUS, LRTFeeder, NLB, and remaining FERRY routes.
Attribution: © OpenStreetMap contributors (ODbL 1.0).
Usage:
    PYTHONPATH=. python3 pipeline/scripts/build_osm_route_shape_seed.py \
        --db /tmp/hophk.db --out pipeline/data/osm_route_shape_seed.json
"""
from __future__ import annotations

import argparse
import json
import math
import sqlite3
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from pipeline.etl.route_shape import (
    DEFAULT_SIMPLIFY_TOLERANCE_M,
    encode_polyline,
    haversine_m,
    polyline_length_m,
    simplify_douglas_peucker,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_OUT = REPO_ROOT / "pipeline" / "data" / "osm_route_shape_seed.json"
OVERPASS_URLS = (
    "https://overpass-api.de/api/interpreter",
    "https://overpass.openstreetmap.fr/api/interpreter",
)
HK_BBOX = "22.14,113.82,22.58,114.45"
TARGET_OPS = (
    "TRAM",
    "MTR_BUS",
    "LRTFeeder",
    "NLB",
    "FERRY",
    "KMB",
    "CTB",
    "LWB",
    "KMB+CTB",
    "LWB+CTB",
    "GMB",
)


def _overpass_query(ql: str, timeout: int = 90) -> dict[str, Any]:
    data = urllib.parse.urlencode({"data": ql}).encode("utf-8")
    last_err: Exception | None = None
    for url in OVERPASS_URLS:
        try:
            req = urllib.request.Request(
                url,
                data=data,
                headers={"User-Agent": "hophk-transit-pipeline/1.0"},
            )
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except Exception as exc:
            last_err = exc
    raise RuntimeError(f"All Overpass mirrors failed: {last_err}")


def _stitch_relation_ways(rel: dict[str, Any]) -> list[tuple[float, float]]:
    """Order way geometries from an Overpass `out geom` relation into one continuous polyline."""
    segments: list[list[tuple[float, float]]] = []
    for m in rel.get("members") or []:
        if m.get("type") != "way":
            continue
        role = (m.get("role") or "").strip().lower()
        if role in ("platform", "stop", "stop_entry_only", "stop_exit_only"):
            continue
        geom = m.get("geometry") or []
        pts = [
            (float(pt["lat"]), float(pt["lon"]))
            for pt in geom
            if isinstance(pt, dict) and "lat" in pt and "lon" in pt
        ]
        if len(pts) >= 2:
            segments.append(pts)
    if not segments:
        return []
    out = list(segments[0])
    for seg in segments[1:]:
        d_fwd = haversine_m(out[-1][0], out[-1][1], seg[0][0], seg[0][1])
        d_rev = haversine_m(out[-1][0], out[-1][1], seg[-1][0], seg[-1][1])
        chosen = seg if d_fwd <= d_rev else list(reversed(seg))
        if haversine_m(out[-1][0], out[-1][1], chosen[0][0], chosen[0][1]) < 5.0:
            out.extend(chosen[1:])
        else:
            out.extend(chosen)
    return out


def _point_to_polyline_min_m(pt: tuple[float, float], poly: list[tuple[float, float]]) -> float:
    best = 1e9
    for p in poly:
        d = haversine_m(pt[0], pt[1], p[0], p[1])
        if d < best:
            best = d
    return best


def _score_stops_vs_poly(
    stops: list[tuple[float, float]], poly: list[tuple[float, float]]
) -> tuple[float, float, float]:
    dists = sorted(_point_to_polyline_min_m(s, poly) for s in stops)
    med = dists[len(dists) // 2]
    p90 = dists[min(len(dists) - 1, int(math.ceil(0.90 * len(dists))) - 1)]
    end_d = haversine_m(stops[0][0], stops[0][1], poly[0][0], poly[0][1]) + haversine_m(
        stops[-1][0], stops[-1][1], poly[-1][0], poly[-1][1]
    )
    return med, p90, end_d


def build_osm_route_shape_seed(
    db_path: Path,
    out_path: Path = DEFAULT_OUT,
    *,
    tolerance_m: float = DEFAULT_SIMPLIFY_TOLERANCE_M,
) -> dict[str, Any]:
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        placeholders = ",".join("?" for _ in TARGET_OPS)
        target_routes = con.execute(
            f"""
            SELECT r.route_uid, r.operator, r.mode, r.route_code, r.bound
            FROM route r
            LEFT JOIN route_shape rs ON rs.route_uid = r.route_uid
            WHERE r.active = 1
              AND r.operator IN ({placeholders})
              AND (rs.source_type IS NULL OR rs.source_type = 'schematic')
            ORDER BY r.route_uid
            """,
            TARGET_OPS,
        ).fetchall()
        stops_by_uid: dict[str, list[tuple[float, float]]] = {}
        for uid, *_ in target_routes:
            pts = [
                (float(la), float(lo))
                for la, lo in con.execute(
                    """
                    SELECT s.lat, s.lon
                    FROM route_stop rs JOIN stop s ON s.stop_uid = rs.stop_uid
                    WHERE rs.route_uid = ? AND s.lat IS NOT NULL AND s.lon IS NOT NULL
                    ORDER BY rs.seq
                    """,
                    (uid,),
                ).fetchall()
            ]
            if len(pts) >= 2:
                stops_by_uid[uid] = pts
    finally:
        con.close()

    ql = f"""
    [out:json][timeout:120];
    (
      relation["type"="route"]["route"="tram"]({HK_BBOX});
      relation["type"="route"]["route"="ferry"]({HK_BBOX});
      relation["type"="route"]["route"="bus"]["ref"~"^[A-Z0-9][A-Z0-9-]*$"]({HK_BBOX});
      relation["type"="route"]["route"="minibus"]["ref"~"^[A-Z0-9][A-Z0-9-]*$"]({HK_BBOX});
    );
    out geom;
    """
    payload = _overpass_query(ql)
    rels = [e for e in (payload.get("elements") or []) if e.get("type") == "relation"]

    by_mode_ref: dict[tuple[str, str], list[list[tuple[float, float]]]] = {}
    all_by_mode: dict[str, list[list[tuple[float, float]]]] = {
        "tram": [],
        "ferry": [],
        "bus": [],
        "minibus": [],
    }
    for rel in rels:
        tags = rel.get("tags") or {}
        rmode = (tags.get("route") or "").strip().lower()
        ref = (tags.get("ref") or "").strip().upper()
        pts = _stitch_relation_ways(rel)
        if len(pts) < 2:
            continue
        if rmode in all_by_mode:
            all_by_mode[rmode].append(pts)
        if ref:
            by_mode_ref.setdefault((rmode, ref), []).append(pts)

    rows: list[dict[str, Any]] = []
    for uid, op, mode, rc, bound in target_routes:
        stops = stops_by_uid.get(uid)
        if not stops:
            continue
        if op == "TRAM":
            osm_mode = "tram"
        elif op == "FERRY":
            osm_mode = "ferry"
        elif op == "GMB":
            osm_mode = "minibus"
        else:
            osm_mode = "bus"
        rc_up = (rc or "").strip().upper()
        cands = list(by_mode_ref.get((osm_mode, rc_up), ()))
        if not cands and osm_mode == "minibus":
            cands = list(by_mode_ref.get(("bus", rc_up), ()))
        if not cands and "-" in rc_up:
            stripped_rc = rc_up.split("-", 1)[-1]
            cands = list(by_mode_ref.get((osm_mode, stripped_rc), ())) or list(
                by_mode_ref.get((osm_mode, rc_up.split("-", 1)[0]), ())
            )
        if not cands and osm_mode in ("tram", "ferry"):
            cands = all_by_mode[osm_mode]

        max_med = 220.0 if osm_mode == "ferry" else 80.0
        max_p90 = 400.0 if osm_mode == "ferry" else 170.0
        best_pts: list[tuple[float, float]] | None = None
        best_score: tuple[float, float] = (1e9, 1e9)
        for cand in cands:
            for oriented in (cand, list(reversed(cand))):
                med, p90, end_d = _score_stops_vs_poly(stops, oriented)
                if med <= max_med and p90 <= max_p90:
                    sc = (med, end_d)
                    if sc < best_score:
                        best_score = sc
                        best_pts = oriented
        if best_pts is None:
            continue
        simp = simplify_douglas_peucker(best_pts, tolerance_m)
        if len(simp) < 2:
            continue
        rows.append(
            {
                "route_uid": uid,
                "polyline": encode_polyline(simp),
                "source_type": "osm",
                "point_count": len(simp),
                "length_m": round(polyline_length_m(simp), 1),
            }
        )

    out_obj = {
        "source_id": "osm_route_shape",
        "licence": "ODbL 1.0",
        "attribution": "© OpenStreetMap contributors (ODbL 1.0)",
        "generated_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "row_count": len(rows),
        "rows": rows,
    }
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(out_obj, ensure_ascii=False, indent=2), encoding="utf-8")
    return {"matched": len(rows), "target_total": len(target_routes), "out": str(out_path)}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--db", required=True)
    ap.add_argument("--out", default=str(DEFAULT_OUT))
    args = ap.parse_args()
    res = build_osm_route_shape_seed(Path(args.db), Path(args.out))
    print(json.dumps(res, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

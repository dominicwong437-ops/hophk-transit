#!/usr/bin/env python3
"""Fetch & validate MTR/AEL/LRT/TRAM/FERRY/LRTFeeder/MTR_BUS polylines from
`hkbus/route-waypoints` (Doll-approved GPL-2.0 exception, 2026-12-29).

Usage:
  python3 pipeline/scripts/build_waypoints_shape_seed.py \\
    --db /path/to/hophk.db \\
    --out pipeline/data/waypoints_shape_seed.json

Strict guardrails:
- Pins exact upstream commit SHA on `gh-pages`.
- Records exact source URL + raw SHA-256 for every fetched JSON blob.
- Orients undirected / reversed polylines against canonical `route_stop` sequence.
- Enforces strict stop-to-polyline fit guard: `median <= 60m` AND `p95 <= 250m`.
- Routes failing fit guard (or absent upstream) are omitted so `route_shape`
  keeps them honestly tagged `schematic`.
"""

from __future__ import annotations

import argparse
import collections
import hashlib
import json
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

PIPELINE_DIR = Path(__file__).resolve().parent.parent
if str(PIPELINE_DIR) not in sys.path:
    sys.path.insert(0, str(PIPELINE_DIR))

from etl.route_shape import (  # noqa: E402
    DEFAULT_SIMPLIFY_TOLERANCE_M,
    RECOVERY_MAX_MEDIAN_M,
    RECOVERY_MAX_P95_M,
    _orient_with_guard,
    _score_polyline_fit,
    encode_polyline,
    extract_coords_from_geojson_geom,
    polyline_length_m,
    simplify_douglas_peucker,
)

UPSTREAM_REPO = "hkbus/route-waypoints"
PINNED_COMMIT = "62c6fb7b081ce02ba11d7c15eaad57d05a7703db"
RAW_BASE_URL = f"https://raw.githubusercontent.com/{UPSTREAM_REPO}/{PINNED_COMMIT}"
TARGET_OPERATORS = ("MTR", "AEL", "LRT", "TRAM", "FERRY", "LRTFeeder", "MTR_BUS")


def _candidate_filenames(
    operator: str,
    route_code: str,
    bound: str,
    gtfs_id: str | None,
) -> list[str]:
    op = operator.upper()
    rc = (route_code or "").strip()
    b = (bound or "").strip().upper()
    b_alt = "I" if b == "O" else "O"
    cands: list[str] = []
    if op in ("MTR", "AEL"):
        cands.append(f"{rc.lower()}.json")
    elif op == "LRT":
        cands.extend([f"{rc}_{b}.json", f"{rc}_{b_alt}.json", f"{rc}.json"])
    elif op == "FERRY":
        if gtfs_id:
            cands.extend([f"{gtfs_id}-{b}.json", f"{gtfs_id}-{b_alt}.json", f"{gtfs_id}.json"])
        if rc:
            cands.append(f"{rc.upper()}.json")
    else:
        # TRAM, LRTFeeder, MTR_BUS
        if gtfs_id:
            cands.extend([f"{gtfs_id}-{b}.json", f"{gtfs_id}-{b_alt}.json", f"{gtfs_id}.json"])
    # Preserve order while deduplicating
    seen: set[str] = set()
    return [x for x in cands if not (x in seen or seen.add(x))]


def _extract_coords_any(payload: Any) -> list[tuple[float, float]]:
    if isinstance(payload, dict):
        if payload.get("type") == "FeatureCollection":
            feats = payload.get("features") or []
            out: list[tuple[float, float]] = []
            for feat in feats:
                geom = feat.get("geometry") if isinstance(feat, dict) else None
                if geom:
                    seg = extract_coords_from_geojson_geom(geom)
                    for pt in seg:
                        if not out or out[-1] != pt:
                            out.append(pt)
            return out
        if payload.get("type") == "Feature" and payload.get("geometry"):
            return extract_coords_from_geojson_geom(payload["geometry"])
        if "coordinates" in payload:
            return extract_coords_from_geojson_geom(payload)
    return []


def fetch_json_cached(url: str, cache: dict[str, tuple[Any, str] | None]) -> tuple[Any, str] | None:
    if url in cache:
        return cache[url]
    req = urllib.request.Request(url, headers={"User-Agent": "hophk-transit-waypoints/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            raw = resp.read()
    except urllib.error.HTTPError:
        cache[url] = None
        return None
    except Exception:
        cache[url] = None
        return None
    sha = hashlib.sha256(raw).hexdigest()
    try:
        parsed = json.loads(raw.decode("utf-8"))
    except Exception:
        cache[url] = None
        return None
    cache[url] = (parsed, sha)
    return cache[url]


def build_waypoints_seed(
    db_path: Path,
    *,
    available_files: set[str] | None = None,
    tolerance_m: float = DEFAULT_SIMPLIFY_TOLERANCE_M,
    max_median_m: float = RECOVERY_MAX_MEDIAN_M,
    max_p95_m: float = RECOVERY_MAX_P95_M,
) -> dict[str, Any]:
    import sqlite3

    conn = sqlite3.connect(str(db_path))
    cur = conn.cursor()
    placeholders = ",".join("?" for _ in TARGET_OPERATORS)
    routes = cur.execute(
        f"""
        SELECT route_uid, operator, route_code, bound, gtfs_id
        FROM route
        WHERE active = 1 AND operator IN ({placeholders})
        ORDER BY route_uid
        """,
        TARGET_OPERATORS,
    ).fetchall()

    stops_by_route: dict[str, list[tuple[float, float]]] = collections.defaultdict(list)
    for uid, lat, lon in cur.execute(
        """
        SELECT rs.route_uid, s.lat, s.lon
        FROM route_stop rs JOIN stop s ON s.stop_uid = rs.stop_uid
        WHERE s.lat IS NOT NULL AND s.lon IS NOT NULL
        ORDER BY rs.route_uid, rs.seq
        """
    ).fetchall():
        stops_by_route[uid].append((lat, lon))
    conn.close()

    cache: dict[str, tuple[Any, str] | None] = {}
    out_rows: list[dict[str, Any]] = []
    sources: dict[str, dict[str, str]] = {}
    stats: dict[str, dict[str, int]] = {
        op: {"total": 0, "accepted": 0, "rejected_fit": 0, "missing_upstream": 0}
        for op in TARGET_OPERATORS
    }

    for uid, op, rc, b, gid in routes:
        stats[op]["total"] += 1
        stops = stops_by_route.get(uid) or []
        if len(stops) < 2:
            stats[op]["missing_upstream"] += 1
            continue

        cands = _candidate_filenames(op, str(rc or ""), str(b or ""), str(gid) if gid else None)
        if available_files is not None:
            cands = [f for f in cands if f in available_files]

        matched_file: str | None = None
        best_coords: list[tuple[float, float]] | None = None
        best_fit: tuple[float, float, float] | None = None
        best_sha = ""
        best_rev = False
        saw_upstream = False

        for fname in cands:
            url = f"{RAW_BASE_URL}/{fname}"
            fetched = fetch_json_cached(url, cache)
            if fetched is None:
                continue
            saw_upstream = True
            payload, sha = fetched
            raw_coords = _extract_coords_any(payload)
            if len(raw_coords) < 2:
                continue
            oriented, was_rev = _orient_with_guard(raw_coords, stops)
            fit = _score_polyline_fit(stops, oriented)
            if fit[0] <= max_median_m and fit[1] <= max_p95_m:
                if best_fit is None or (fit[0], fit[1]) < (best_fit[0], best_fit[1]):
                    best_fit = fit
                    best_coords = oriented
                    best_sha = sha
                    best_rev = was_rev
                    matched_file = fname

        if best_coords is not None and matched_file is not None and best_fit is not None:
            simp = simplify_douglas_peucker(best_coords, tolerance_m=tolerance_m)
            if len(simp) < 2:
                simp = [best_coords[0], best_coords[-1]]
            url = f"{RAW_BASE_URL}/{matched_file}"
            sources[matched_file] = {"url": url, "sha256": best_sha}
            out_rows.append(
                {
                    "route_uid": uid,
                    "polyline": encode_polyline(simp),
                    "source_type": "waypoints",
                    "point_count": len(simp),
                    "length_m": round(polyline_length_m(simp), 1),
                    "source_file": matched_file,
                    "source_sha256": best_sha,
                    "reversed": best_rev,
                    "median_m": round(best_fit[0], 1),
                    "p95_m": round(best_fit[1], 1),
                }
            )
            stats[op]["accepted"] += 1
        elif saw_upstream:
            stats[op]["rejected_fit"] += 1
        else:
            stats[op]["missing_upstream"] += 1

    return {
        "schema_version": 1,
        "upstream_repo": UPSTREAM_REPO,
        "pinned_commit": PINNED_COMMIT,
        "licence": "GPL-2.0 (Doll exception approved 2026-12-29)",
        "fit_guard": {"max_median_m": max_median_m, "max_p95_m": max_p95_m},
        "row_count": len(out_rows),
        "source_file_count": len(sources),
        "stats_by_operator": stats,
        "sources": sources,
        "rows": out_rows,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Build fit-guarded hkbus/route-waypoints seed JSON.")
    ap.add_argument("--db", type=Path, required=True, help="Path to canonical HopHK SQLite DB.")
    ap.add_argument("--tree", type=Path, default=None, help="Optional newline-delimited list of available gh-pages filenames.")
    ap.add_argument("--out", type=Path, required=True, help="Output seed JSON path.")
    args = ap.parse_args()

    available = None
    if args.tree and args.tree.exists():
        available = {ln.strip() for ln in args.tree.read_text(encoding="utf-8").splitlines() if ln.strip()}

    seed = build_waypoints_seed(args.db, available_files=available)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(seed, ensure_ascii=False, indent=2), encoding="utf-8")
    raw_bytes = args.out.stat().st_size
    file_sha = hashlib.sha256(args.out.read_bytes()).hexdigest()
    print(f"Wrote {args.out} ({raw_bytes:,} B, sha256={file_sha})")
    print(f"Accepted rows: {seed['row_count']} across {seed['source_file_count']} source files")
    for op, st in seed["stats_by_operator"].items():
        print(f"  {op:<10}: total={st['total']:>3} accepted={st['accepted']:>3} rejected_fit={st['rejected_fit']:>3} missing={st['missing_upstream']:>3}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

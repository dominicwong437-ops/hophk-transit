"""Reproducible generator for pipeline/data/stop_elevation_seed.json (PLAN-12-FIX1 Item 4).

Uses CSDI 3D Pedestrian Network (landsd_rcd_1637222018065_52265, returnZ=true)
to compute nearest real vertex elevation (meters, HKPD/m) for every active stop
in the live SQLite DB.

Licence: CSDI Terms and Conditions of Use, cl. 3 (Tier A with attribution:
  "Source: Government of HKSAR / CSDI Portal / Lands Department").
"""

from __future__ import annotations

import argparse
import concurrent.futures
import gzip
import hashlib
import json
import math
import sqlite3
import sys
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DATASET_ID = "landsd_rcd_1637222018065_52265"
FEATURE_SERVER = f"https://portal.csdi.gov.hk/server/rest/services/common/{DATASET_ID}/FeatureServer/0/query"
DEFAULT_OUT = REPO_ROOT / "pipeline" / "data" / "stop_elevation_seed.json"
DEFAULT_STEP = 3000
DEFAULT_WORKERS = 8
MAX_DIST_M = 120.0
GRID_DEG = 0.0015  # ~165m grid cell


def _fetch_json(url: str, retries: int = 3, timeout: int = 60) -> dict[str, Any]:
    for attempt in range(retries):
        try:
            req = urllib.request.Request(
                url, headers={"User-Agent": "HopHK-Transit/1.0 (open-data ETL)"}
            )
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except Exception:
            if attempt == retries - 1:
                raise
    raise RuntimeError("unreachable")


def _haversine_m(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.atan2(math.sqrt(a), math.sqrt(max(0.0, 1.0 - a)))


def _cell(lat: float, lon: float) -> tuple[int, int]:
    return int(math.floor(lat / GRID_DEG)), int(math.floor(lon / GRID_DEG))


def _fetch_page(offset: int, step: int) -> list[tuple[float, float, float]]:
    params = urllib.parse.urlencode({
        "where": "1=1",
        "outFields": "OBJECTID",
        "returnGeometry": "true",
        "returnZ": "true",
        "outSR": "4326",
        "resultOffset": str(offset),
        "resultRecordCount": str(step),
        "orderByFields": "OBJECTID ASC",
        "f": "json",
    })
    data = _fetch_json(f"{FEATURE_SERVER}?{params}")
    pts: list[tuple[float, float, float]] = []
    for feat in data.get("features") or []:
        geom = feat.get("geometry") or {}
        paths = geom.get("paths") or []
        if not paths or not paths[0]:
            continue
        p0 = paths[0][0]
        p1 = paths[0][-1]
        for pt in (p0, p1):
            if len(pt) >= 3 and pt[2] is not None:
                lon, lat, z = float(pt[0]), float(pt[1]), float(pt[2])
                if -50.0 <= z <= 1000.0:
                    pts.append((lat, lon, z))
    return pts


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--db", required=True, type=Path)
    parser.add_argument("--out", default=DEFAULT_OUT, type=Path)
    parser.add_argument("--step", default=DEFAULT_STEP, type=int)
    parser.add_argument("--workers", default=DEFAULT_WORKERS, type=int)
    args = parser.parse_args()

    conn = sqlite3.connect(f"file:{args.db}?mode=ro", uri=True)
    stops = [
        (r[0], float(r[1]), float(r[2]))
        for r in conn.execute(
            "SELECT stop_uid, lat, lon FROM stop WHERE lat IS NOT NULL AND lon IS NOT NULL"
        ).fetchall()
    ]
    conn.close()
    print(f"[elev_seed] loaded {len(stops)} stops", flush=True)

    # Index stops into spatial grid.
    grid: dict[tuple[int, int], list[tuple[str, float, float]]] = {}
    for uid, lat, lon in stops:
        grid.setdefault(_cell(lat, lon), []).append((uid, lat, lon))

    # Query total count from FeatureServer.
    cnt_params = urllib.parse.urlencode({"where": "1=1", "returnCountOnly": "true", "f": "json"})
    total = int(_fetch_json(f"{FEATURE_SERVER}?{cnt_params}")["count"])
    offsets = list(range(0, total, args.step))
    print(f"[elev_seed] dataset={DATASET_ID} features={total} pages={len(offsets)}", flush=True)

    best: dict[str, tuple[float, float]] = {}  # stop_uid -> (dist_m, elev_m)

    def process_pts(pts: list[tuple[float, float, float]]) -> None:
        for lat, lon, z in pts:
            cy, cx = _cell(lat, lon)
            for dy in (-1, 0, 1):
                for dx in (-1, 0, 1):
                    bucket = grid.get((cy + dy, cx + dx))
                    if not bucket:
                        continue
                    for uid, slat, slon in bucket:
                        d = _haversine_m(lat, lon, slat, slon)
                        if d > MAX_DIST_M:
                            continue
                        prev = best.get(uid)
                        if prev is None or d < prev[0]:
                            best[uid] = (d, z)

    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as ex:
        futs = {ex.submit(_fetch_page, off, args.step): off for off in offsets}
        for fut in concurrent.futures.as_completed(futs):
            process_pts(fut.result())
            done += 1
            if done % 20 == 0 or done == len(offsets):
                print(f"[elev_seed] pages={done}/{len(offsets)} matched={len(best)}/{len(stops)}", flush=True)

    elevations = {uid: round(best[uid][1], 1) for uid in sorted(best)}
    payload = {
        "source_id": DATASET_ID,
        "licence": "CSDI Terms and Conditions of Use, cl. 3 (Tier A)",
        "attribution": "Source: Government of HKSAR / CSDI Portal / Lands Department",
        "feature_count": total,
        "total_stops": len(stops),
        "matched_stops": len(elevations),
        "max_snap_distance_m": MAX_DIST_M,
        "elevations": elevations,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    args.out.write_bytes(raw)
    gz_len = len(gzip.compress(raw, compresslevel=9))
    sha = hashlib.sha256(raw).hexdigest()
    print(
        f"[elev_seed] wrote {args.out} raw={len(raw)}B gz={gz_len}B "
        f"coverage={len(elevations)}/{len(stops)} ({100*len(elevations)/max(1,len(stops)):.2f}%) "
        f"sha256={sha}",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

"""Build compact `pipeline/data/route_shape_seed.json` from CSDI GeoJSON + live DB.

Usage:
    python3 -m pipeline.scripts.build_route_shape_seed \
        --db /tmp/item6_work/hophk_v3.db \
        --fb-geojson /tmp/item6_work/csdi_fb_bus.geojson \
        --gmb-geojson /tmp/item6_work/csdi_gmb.geojson \
        --out pipeline/data/route_shape_seed.json
"""

from __future__ import annotations

import argparse
import json
import sqlite3
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path

from pipeline.etl.route_shape import (
    CSDI_ATTRIBUTION,
    CSDI_FB_BUS_DATASET,
    CSDI_GMB_DATASET,
    CSDI_LICENCE,
    CSDI_LICENCE_URL,
    DEFAULT_ROUTE_SHAPE_SEED,
    DEFAULT_SIMPLIFY_TOLERANCE_M,
    build_route_shapes,
    fetch_csdi_geojson,
    file_sha256_and_size,
)


def _pick_golden_checks(
    routes: list[dict],
    row_offsets: dict[str, dict],
) -> list[dict]:
    """Select 5 representative golden routes (KMB, GMB, MTR ISL, TRAM, FERRY)."""
    targets = [
        ("KMB trunk", lambda r: r["operator"] == "KMB" and r["route_code"] == "1" and r["bound"] == "O"),
        ("GMB", lambda r: r["operator"] == "GMB" and r["route_uid"] in row_offsets and row_offsets[r["route_uid"]]["source_type"] == "csdi"),
        ("MTR ISL", lambda r: r["operator"] == "MTR" and r["route_code"] == "ISL" and r["bound"] == "O"),
        ("TRAM", lambda r: r["operator"] == "TRAM" and r["route_uid"] in row_offsets),
        ("FERRY", lambda r: r["operator"] == "FERRY" and r["route_uid"] in row_offsets),
    ]
    out: list[dict] = []
    for label, pred in targets:
        match = next((r for r in sorted(routes, key=lambda x: x["route_uid"]) if pred(r)), None)
        if match is None:
            continue
        uid = match["route_uid"]
        info = row_offsets.get(uid, {})
        out.append({"label": label, "route_uid": uid, "operator": match["operator"], **info})
    return out


def main() -> None:
    parser = argparse.ArgumentParser(description="Build HopHK route_shape seed JSON.")
    parser.add_argument("--db", required=True, type=Path, help="Path to live SQLite DB.")
    parser.add_argument("--fb-geojson", type=Path, default=None, help="Cached CSDI FB bus GeoJSON.")
    parser.add_argument("--gmb-geojson", type=Path, default=None, help="Cached CSDI GMB GeoJSON.")
    parser.add_argument("--tolerance-m", type=float, default=DEFAULT_SIMPLIFY_TOLERANCE_M)
    parser.add_argument("--out", type=Path, default=DEFAULT_ROUTE_SHAPE_SEED)
    args = parser.parse_args()

    fb_path = args.fb_geojson
    gmb_path = args.gmb_geojson
    work_dir = args.db.parent

    if fb_path is None or not fb_path.is_file():
        fb_path = work_dir / "csdi_fb_bus.geojson"
        fb_meta = fetch_csdi_geojson(
            CSDI_FB_BUS_DATASET,
            fields="OBJECTID,ROUTE_ID,ROUTE_SEQ",
            out_path=fb_path,
        )
    else:
        fb_bytes, fb_sha = file_sha256_and_size(fb_path)
        fb_meta = {"dataset_id": CSDI_FB_BUS_DATASET, "raw_bytes": fb_bytes, "raw_sha256": fb_sha}

    if gmb_path is None or not gmb_path.is_file():
        gmb_path = work_dir / "csdi_gmb.geojson"
        gmb_meta = fetch_csdi_geojson(
            CSDI_GMB_DATASET,
            fields="OBJECTID,ROUTE_ID,ROUTE_SEQ",
            out_path=gmb_path,
        )
    else:
        gmb_bytes, gmb_sha = file_sha256_and_size(gmb_path)
        gmb_meta = {"dataset_id": CSDI_GMB_DATASET, "raw_bytes": gmb_bytes, "raw_sha256": gmb_sha}

    fb_features = json.loads(fb_path.read_text(encoding="utf-8")).get("features") or []
    gmb_features = json.loads(gmb_path.read_text(encoding="utf-8")).get("features") or []
    fb_meta["feature_count"] = len(fb_features)
    gmb_meta["feature_count"] = len(gmb_features)

    conn = sqlite3.connect(f"file:{args.db}?mode=ro", uri=True)
    try:
        db_dv_row = conn.execute(
            "SELECT build_id FROM build_meta WHERE module='td_gtfs' LIMIT 1"
        ).fetchone()
        db_data_version = db_dv_row[0] if db_dv_row else "unknown"
        routes = [
            {
                "route_uid": r[0],
                "operator": r[1],
                "route_code": r[2],
                "bound": r[3],
                "gtfs_id": r[4],
            }
            for r in conn.execute(
                "SELECT route_uid, operator, route_code, bound, gtfs_id "
                "FROM route ORDER BY route_uid"
            ).fetchall()
        ]
        stops_by_route: dict[str, list[tuple[float, float]]] = defaultdict(list)
        for uid, lat, lon in conn.execute(
            """
            SELECT rs.route_uid, s.lat, s.lon
            FROM route_stop rs
            JOIN stop s ON s.stop_uid = rs.stop_uid
            ORDER BY rs.route_uid, rs.seq
            """
        ).fetchall():
            if lat is not None and lon is not None:
                stops_by_route[uid].append((float(lat), float(lon)))
    finally:
        conn.close()

    rows, stats = build_route_shapes(
        routes=routes,
        stops_by_route=stops_by_route,
        fb_features=fb_features,
        gmb_features=gmb_features,
        tolerance_m=args.tolerance_m,
    )
    row_offsets = stats.pop("_row_offsets", {})
    golden_checks = _pick_golden_checks(routes, row_offsets)

    seed = {
        "schema_version": 3,
        "db_data_version": db_data_version,
        "fetched_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "licence": CSDI_LICENCE,
        "licence_url": CSDI_LICENCE_URL,
        "attribution": CSDI_ATTRIBUTION,
        "tolerance_m": args.tolerance_m,
        "sources": [fb_meta, gmb_meta],
        "stats": stats,
        "golden_checks": golden_checks,
        "rows": rows,
    }

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(
        json.dumps(seed, ensure_ascii=False, separators=(",", ":")),
        encoding="utf-8",
    )
    print(json.dumps({"out": str(args.out), "stats": stats, "golden_checks": golden_checks}, indent=2))


if __name__ == "__main__":
    main()

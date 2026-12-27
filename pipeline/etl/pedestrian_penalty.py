"""Heuristic walk-penalty seed ETL (T32c, Option A).

Source: CSDI Portal downloadable datasets (NO Map API calls):
  - 3D Pedestrian Network: landsd_rcd_1637222018065_52265
  - 3D Indoor Network:     landsd_rcd_1742809197336_78665
Licence: CSDI Terms and Conditions of Use, cl. 3 (Tier A with attribution:
  "Source: Government of HKSAR / CSDI Portal / Lands Department").
"""

from __future__ import annotations

import json
import math
import sqlite3
from pathlib import Path
from typing import Any, Iterable

CAP_MAX = 3
PENALTY_FIELDS: tuple[str, ...] = (
    "signalized",
    "zebra",
    "footbridge",
    "subway",
    "stairs",
    "escalator",
    "lift",
)
FIELD_IDX: dict[str, int] = {k: i for i, k in enumerate(PENALTY_FIELDS)}

RADIUS_M = 120.0
CELL_LAT = 0.0012  # ~133 m in latitude
CELL_LON = 0.0013  # ~133 m in longitude at HK latitude (~22.3 N)

FEATURE_TYPE_MAP: dict[int, str] = {
    30: "signalized",
    31: "zebra",
    32: "zebra",  # Crossing - Cautionary folded into zebra/unsignalized bucket per T32c spec
    2: "footbridge",
    4: "subway",
    12: "stairs",
    8: "escalator",
    10: "lift",
}

DEFAULT_WALK_PENALTY_SEED = (
    Path(__file__).resolve().parent.parent / "data" / "walk_penalty_seed.json"
)


def cap_count(value: int) -> int:
    return max(0, min(CAP_MAX, int(value)))


def haversine_meters(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = p2 - p1
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return r * 2.0 * math.atan2(math.sqrt(a), math.sqrt(max(0.0, 1.0 - a)))


def build_stop_grid(
    stops: Iterable[tuple[str, str, float, float]],
    cell_lat: float = CELL_LAT,
    cell_lon: float = CELL_LON,
) -> tuple[dict[tuple[int, int], list[tuple[str, float, float]]], dict[str, int], dict[str, str]]:
    """Index stops (stop_uid, operator, lat, lon) into a lat/lon grid."""
    grid: dict[tuple[int, int], list[tuple[str, float, float]]] = {}
    op_totals: dict[str, int] = {}
    stop_ops: dict[str, str] = {}
    for uid, op, lat, lon in stops:
        op_totals[op] = op_totals.get(op, 0) + 1
        stop_ops[uid] = op
        cy, cx = int(math.floor(lat / cell_lat)), int(math.floor(lon / cell_lon))
        grid.setdefault((cy, cx), []).append((uid, float(lat), float(lon)))
    return grid, op_totals, stop_ops


def accumulate_feature_into_grid(
    feature: dict[str, Any],
    grid: dict[tuple[int, int], list[tuple[str, float, float]]],
    counts: dict[str, list[int]],
    cov_len: dict[str, float],
    tot_len: dict[str, float],
    radius_m: float = RADIUS_M,
    cell_lat: float = CELL_LAT,
    cell_lon: float = CELL_LON,
) -> bool:
    """Match a single Esri JSON polyline feature (midpoint of first/last vertex) against stops within radius_m."""
    attrs = feature.get("attributes") or {}
    geom = feature.get("geometry") or {}
    paths = geom.get("paths") or []
    if not paths or not paths[0]:
        return False
    p0 = paths[0][0]
    p1 = paths[-1][-1]
    lon = 0.5 * (float(p0[0]) + float(p1[0]))
    lat = 0.5 * (float(p0[1]) + float(p1[1]))
    cy, cx = int(math.floor(lat / cell_lat)), int(math.floor(lon / cell_lon))

    ft = attrs.get("FeatureType")
    fidx = FIELD_IDX[FEATURE_TYPE_MAP[ft]] if ft in FEATURE_TYPE_MAP else -1
    ln = float(attrs.get("Shape__Length") or 0.0)
    is_cov = attrs.get("WeatherProof") == 1

    matched = False
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            bucket = grid.get((cy + dy, cx + dx))
            if not bucket:
                continue
            for uid, slat, slon in bucket:
                if haversine_meters(lat, lon, slat, slon) <= radius_m:
                    matched = True
                    if fidx >= 0:
                        counts[uid][fidx] += 1
                    tot_len[uid] += ln
                    if is_cov:
                        cov_len[uid] += ln
    return matched


def build_profiles_from_accumulators(
    stop_uids: Iterable[str],
    stop_ops: dict[str, str],
    counts: dict[str, list[int]],
    cov_len: dict[str, float],
    tot_len: dict[str, float],
) -> tuple[dict[str, dict[str, Any]], dict[str, int]]:
    """Build capped walk_penalty profiles, omitting all-zero entries."""
    profiles: dict[str, dict[str, Any]] = {}
    op_covered: dict[str, int] = {}
    for uid in stop_uids:
        vals = [cap_count(v) for v in counts[uid]]
        cf = round(cov_len[uid] / tot_len[uid], 4) if tot_len[uid] > 0 else 0.0
        if any(v > 0 for v in vals) or cf > 0.0:
            profiles[uid] = {
                PENALTY_FIELDS[i]: vals[i] for i in range(len(PENALTY_FIELDS))
            }
            profiles[uid]["covered_frac"] = cf
            op = stop_ops[uid]
            op_covered[op] = op_covered.get(op, 0) + 1
    return profiles, op_covered


def aggregate_walk_penalties(
    stops: list[tuple[str, str, float, float]],
    features: Iterable[dict[str, Any]],
    radius_m: float = RADIUS_M,
) -> tuple[dict[str, dict[str, Any]], dict[str, Any]]:
    """End-to-end pure spatial join for unit tests and CLI generator."""
    grid, op_totals, stop_ops = build_stop_grid(stops)
    counts: dict[str, list[int]] = {uid: [0] * len(PENALTY_FIELDS) for uid, _, _, _ in stops}
    cov_len: dict[str, float] = {uid: 0.0 for uid, _, _, _ in stops}
    tot_len: dict[str, float] = {uid: 0.0 for uid, _, _, _ in stops}

    for feat in features:
        accumulate_feature_into_grid(
            feat, grid, counts, cov_len, tot_len, radius_m=radius_m
        )

    profiles, op_covered = build_profiles_from_accumulators(
        (uid for uid, _, _, _ in stops), stop_ops, counts, cov_len, tot_len
    )
    stats = {
        "stops_total": len(stops),
        "profiles_emitted": len(profiles),
        "radius_m": int(radius_m),
        "cap_max": CAP_MAX,
        "coverage_by_operator": {
            op: {"covered": op_covered.get(op, 0), "total": op_totals[op]}
            for op in sorted(op_totals.keys())
        },
    }
    return profiles, stats


def load_walk_penalty_to_sqlite(
    conn: sqlite3.Connection,
    seed_path: Path = DEFAULT_WALK_PENALTY_SEED,
) -> dict[str, Any]:
    """Load walk_penalty_seed.json into the optional v3 walk_penalty table."""
    payload = json.loads(Path(seed_path).read_text(encoding="utf-8"))
    profiles = payload.get("profiles", {})
    inserted = 0
    quarantined = 0
    seen: set[str] = set()

    if isinstance(profiles, dict):
        items = list(profiles.items())
    else:
        items = [(row.get("stop_uid", ""), row) for row in profiles if isinstance(row, dict)]

    for stop_uid, row in items:
        uid = str(stop_uid or "").strip()
        if not uid or uid in seen or not isinstance(row, dict):
            quarantined += 1
            continue
        seen.add(uid)
        vals = {
            k: cap_count(row.get(k, 0))
            for k in ("signalized", "zebra", "footbridge", "subway", "stairs", "escalator", "lift")
        }
        try:
            covered_frac = float(row.get("covered_frac", 0.0))
        except (TypeError, ValueError):
            covered_frac = 0.0
        covered_frac = max(0.0, min(1.0, covered_frac))
        if all(v == 0 for v in vals.values()) and covered_frac == 0.0:
            quarantined += 1
            continue
        conn.execute(
            """
            INSERT OR REPLACE INTO walk_penalty (
                stop_uid, signalized, zebra, footbridge, subway,
                stairs, escalator, lift, covered_frac
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                uid,
                vals["signalized"],
                vals["zebra"],
                vals["footbridge"],
                vals["subway"],
                vals["stairs"],
                vals["escalator"],
                vals["lift"],
                round(covered_frac, 4),
            ),
        )
        inserted += 1

    return {"row_count": inserted, "quarantined": quarantined}

"""Audit route_shape accuracy and classify schematic/high-error causes (#13).

Tier-A inspection only — never mutates the DB or ingests Tier-B geometry.

Usage:
    python3 pipeline/scripts/audit_route_shape.py --db /tmp/hophk_live.db --json-out /tmp/shape.json
"""

from __future__ import annotations

import argparse
import json
import sqlite3
import statistics
import sys
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from pipeline.etl.route_shape import (  # noqa: E402
    decode_polyline,
    point_to_polyline_min_dist_m,
)

DEFAULT_SEED_PATH = REPO_ROOT / "pipeline" / "data" / "route_shape_seed.json"
DEFAULT_ERROR_THRESHOLD_M = 100.0
CSDI_ELIGIBLE_OPERATORS: frozenset[str] = frozenset(
    {"KMB", "CTB", "LWB", "NLB", "KMB+CTB", "LWB+CTB", "GMB"}
)


def _polyline_stop_errors(
    polyline: str,
    stops: list[tuple[float, float]],
) -> tuple[float, float] | None:
    if not polyline or not stops:
        return None
    pts = decode_polyline(polyline)
    if not pts:
        return None
    dists = sorted(point_to_polyline_min_dist_m((lat, lon), pts) for lat, lon in stops)
    med = float(statistics.median(dists))
    p95 = float(dists[min(len(dists) - 1, int(0.95 * (len(dists) - 1)))])
    return (round(med, 1), round(p95, 1))


def audit_route_shape(
    db_path: Path,
    seed_path: Path | None = DEFAULT_SEED_PATH,
    error_threshold_m: float = DEFAULT_ERROR_THRESHOLD_M,
) -> dict[str, Any]:
    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    try:
        build_row = conn.execute(
            "SELECT build_id FROM build_meta WHERE module = 'td_gtfs' LIMIT 1"
        ).fetchone()
        build_id = str(build_row["build_id"]) if build_row else "unknown"

        routes = conn.execute(
            """
            SELECT r.route_uid, r.operator, r.mode, r.route_code, r.bound, r.gtfs_id,
                   rs.source_type, rs.polyline, rs.point_count, rs.length_m
            FROM route r
            LEFT JOIN route_shape rs ON r.route_uid = rs.route_uid
            WHERE r.active = 1
            ORDER BY r.route_uid
            """
        ).fetchall()

        stops_by_route: dict[str, list[tuple[float, float]]] = defaultdict(list)
        for s in conn.execute(
            """
            SELECT rs.route_uid, s.lat, s.lon
            FROM route_stop rs
            JOIN stop s ON rs.stop_uid = s.stop_uid
            ORDER BY rs.route_uid, rs.seq
            """
        ):
            if s["lat"] is not None and s["lon"] is not None:
                stops_by_route[str(s["route_uid"])].append((float(s["lat"]), float(s["lon"])))
    finally:
        conn.close()

    seed_by_uid: dict[str, dict[str, Any]] = {}
    if seed_path is not None and seed_path.exists():
        seed_payload = json.loads(seed_path.read_text(encoding="utf-8"))
        for row in seed_payload.get("rows", []):
            if isinstance(row, dict) and row.get("route_uid"):
                seed_by_uid[str(row["route_uid"])] = row

    gtfs_by_uid = {
        str(r["route_uid"]): str(r["gtfs_id"]).strip()
        for r in routes
        if r["gtfs_id"] is not None and str(r["gtfs_id"]).strip()
    }
    gtfs_ids_with_csdi_seed = {
        gtfs_by_uid[uid]
        for uid, srow in seed_by_uid.items()
        if srow.get("source_type") == "csdi" and uid in gtfs_by_uid
    }

    by_source_type: Counter[str] = Counter()
    by_source_cause: Counter[tuple[str, str]] = Counter()
    by_op_mode_cause: Counter[tuple[str, str, str]] = Counter()
    flagged_routes: list[dict[str, Any]] = []
    high_error_csdi_count = 0
    high_error_waypoints_count = 0
    schematic_count = 0
    missing_count = 0
    tier_a_recoverable_count = 0

    for r in routes:
        uid = str(r["route_uid"])
        op = str(r["operator"] or "")
        mode = str(r["mode"] or "")
        gtfs_id = str(r["gtfs_id"] or "").strip()
        source_type = str(r["source_type"]) if r["source_type"] is not None else "missing"
        by_source_type[source_type] += 1

        stops = stops_by_route.get(uid, [])
        errs = _polyline_stop_errors(str(r["polyline"] or ""), stops) if r["polyline"] else None
        med_m, p95_m = errs if errs is not None else (None, None)

        flagged = False
        cause = ""
        tier_a_recoverable = False
        seed_med_m: float | None = None
        seed_p95_m: float | None = None

        if source_type in ("csdi", "waypoints"):
            if (med_m is not None and med_m > error_threshold_m) or (
                p95_m is not None and p95_m > error_threshold_m
            ):
                flagged = True
                cause = "fit_fail"
                if source_type == "csdi":
                    high_error_csdi_count += 1
                else:
                    high_error_waypoints_count += 1
        else:
            flagged = True
            if source_type == "schematic":
                schematic_count += 1
            else:
                missing_count += 1

            if op not in CSDI_ELIGIBLE_OPERATORS or not gtfs_id:
                cause = "no_source"
            else:
                srow = seed_by_uid.get(uid)
                if srow is not None and srow.get("source_type") == "csdi":
                    cause = "fit_fail"
                    seed_errs = _polyline_stop_errors(str(srow.get("polyline") or ""), stops)
                    if seed_errs is not None:
                        seed_med_m, seed_p95_m = seed_errs
                        if seed_med_m <= error_threshold_m and seed_p95_m <= error_threshold_m:
                            tier_a_recoverable = True
                            tier_a_recoverable_count += 1
                elif gtfs_id in gtfs_ids_with_csdi_seed:
                    cause = "fit_fail"
                else:
                    cause = "not_in_csdi"

        if flagged:
            by_source_cause[(source_type, cause)] += 1
            by_op_mode_cause[(op, mode, cause)] += 1
            flagged_routes.append(
                {
                    "route_uid": uid,
                    "operator": op,
                    "mode": mode,
                    "gtfs_id": gtfs_id or None,
                    "source_type": source_type,
                    "stop_count": len(stops),
                    "median_m": med_m,
                    "p95_m": p95_m,
                    "cause": cause,
                    "tier_a_recoverable": tier_a_recoverable,
                    "seed_median_m": seed_med_m,
                    "seed_p95_m": seed_p95_m,
                }
            )

    flagged_routes.sort(
        key=lambda x: (
            x["source_type"],
            x["cause"],
            -(x["p95_m"] if x["p95_m"] is not None else -1.0),
            x["route_uid"],
        )
    )

    return {
        "audit": "route_shape",
        "build_id": build_id,
        "error_threshold_m": error_threshold_m,
        "total_active_routes": len(routes),
        "by_source_type": dict(sorted(by_source_type.items())),
        "high_error_csdi_count": high_error_csdi_count,
        "high_error_waypoints_count": high_error_waypoints_count,
        "schematic_count": schematic_count,
        "missing_count": missing_count,
        "flagged_total": len(flagged_routes),
        "tier_a_recoverable_count": tier_a_recoverable_count,
        "by_source_and_cause": [
            {"source_type": st, "cause": c, "count": cnt}
            for (st, c), cnt in sorted(by_source_cause.items())
        ],
        "by_operator_mode_cause": [
            {"operator": op, "mode": mode, "cause": c, "count": cnt}
            for (op, mode, c), cnt in sorted(by_op_mode_cause.items())
        ],
        "flagged_routes": flagged_routes,
    }


def render_markdown(report: dict[str, Any]) -> str:
    total = report["total_active_routes"]
    thr = report["error_threshold_m"]
    lines = [
        f"### Source Distribution (`{total}` active routes, error threshold `>{thr:.0f}m`, build `{report['build_id']}`)",
        "",
        "| `source_type` | Routes | Share |",
        "|---|---:|---:|",
    ]
    for st, cnt in report["by_source_type"].items():
        pct = f"{(100.0 * cnt / total):.1f}%" if total > 0 else "0.0%"
        lines.append(f"| `{st}` | `{cnt}` | `{pct}` |")

    lines.extend(
        [
            "",
            f"- Flagged total: `{report['flagged_total']}` "
            f"(`schematic={report['schematic_count']}`, `missing={report['missing_count']}`, "
            f"`csdi >{thr:.0f}m={report['high_error_csdi_count']}`, "
            f"`waypoints >{thr:.0f}m={report['high_error_waypoints_count']}`, "
            f"`tier_a_recoverable={report['tier_a_recoverable_count']}`)",
            "",
            "### Flagged Routes by `(source_type, cause)`",
            "",
            "| `source_type` | `cause` | Routes |",
            "|---|---|---:|",
        ]
    )
    for row in report["by_source_and_cause"]:
        lines.append(f"| `{row['source_type']}` | `{row['cause']}` | `{row['count']}` |")

    lines.extend(
        [
            "",
            "### Breakdown by `(operator, mode, cause)`",
            "",
            "| Operator | Mode | `cause` | Routes |",
            "|---|---|---|---:|",
        ]
    )
    for row in report["by_operator_mode_cause"]:
        lines.append(f"| `{row['operator']}` | `{row['mode']}` | `{row['cause']}` | `{row['count']}` |")

    high_err = [
        r for r in report["flagged_routes"] if r["source_type"] in ("csdi", "waypoints")
    ][:15]
    if high_err:
        lines.extend(
            [
                "",
                f"### Worst Fitted Routes (`>{thr:.0f}m`, top 15 by `p95_m`)",
                "",
                "| `route_uid` | `source_type` | Stops | Median (m) | p95 (m) | `cause` |",
                "|---|---|---:|---:|---:|---|",
            ]
        )
        high_err_sorted = sorted(high_err, key=lambda x: -(x["p95_m"] or 0.0))
        for r in high_err_sorted:
            med = f"{r['median_m']:.1f}" if r["median_m"] is not None else "n/a"
            p95 = f"{r['p95_m']:.1f}" if r["p95_m"] is not None else "n/a"
            lines.append(
                f"| `{r['route_uid']}` | `{r['source_type']}` | `{r['stop_count']}` | `{med}` | `{p95}` | `{r['cause']}` |"
            )

    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description="Audit route_shape accuracy and schematic causes.")
    parser.add_argument("--db", type=Path, required=True, help="Path to SQLite DB.")
    parser.add_argument("--seed", type=Path, default=DEFAULT_SEED_PATH, help="Optional CSDI seed JSON.")
    parser.add_argument(
        "--error-threshold-m",
        type=float,
        default=DEFAULT_ERROR_THRESHOLD_M,
        help="Stop-to-polyline error threshold in meters (default 100.0).",
    )
    parser.add_argument("--json-out", type=Path, default=None, help="Optional JSON report path.")
    args = parser.parse_args()

    report = audit_route_shape(
        args.db,
        seed_path=args.seed,
        error_threshold_m=args.error_threshold_m,
    )
    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    print(render_markdown(report), end="")


if __name__ == "__main__":
    main()

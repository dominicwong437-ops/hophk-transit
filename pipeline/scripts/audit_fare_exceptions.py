"""Audit active routes lacking fare_stage / fare_matrix coverage (#14).

Read-only audit — does NOT relax fail-closed rules in pipeline/etl/td_gtfs_fares.py.

Usage:
    python3 pipeline/scripts/audit_fare_exceptions.py --db /tmp/hophk_live.db --json-out /tmp/fares.json
"""

from __future__ import annotations

import argparse
import json
import sqlite3
from collections import Counter
from pathlib import Path
from typing import Any

RAIL_MATRIX_EXCLUDED_OPERATORS: frozenset[str] = frozenset({"MTR", "AEL", "LRT"})


def audit_fare_exceptions(db_path: Path) -> dict[str, Any]:
    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    try:
        build_row = conn.execute(
            "SELECT build_id FROM build_meta WHERE module = 'td_gtfs' LIMIT 1"
        ).fetchone()
        build_id = str(build_row["build_id"]) if build_row else "unknown"

        fs_uids = {str(r[0]) for r in conn.execute("SELECT DISTINCT route_uid FROM fare_stage")}
        # IMPORTANT: fare_matrix.route_uid is NULL on operator-level MTR/LRT stop-pair rows.
        fm_uids = {
            str(r[0])
            for r in conn.execute("SELECT DISTINCT route_uid FROM fare_matrix WHERE route_uid IS NOT NULL")
        }
        fm_operators = {
            str(r[0])
            for r in conn.execute("SELECT DISTINCT operator FROM fare_matrix WHERE operator IS NOT NULL")
        }
        gtfs_with_fare = {
            str(r[0]).strip()
            for r in conn.execute(
                """
                SELECT DISTINCT r.gtfs_id
                FROM route r
                JOIN fare_stage fs ON r.route_uid = fs.route_uid
                WHERE r.gtfs_id IS NOT NULL AND r.gtfs_id != ''
                """
            )
        }

        active_routes = conn.execute(
            """
            SELECT r.route_uid, r.operator, r.mode, r.route_code, r.bound, r.svc_type, r.gtfs_id,
                   (SELECT COUNT(*) FROM route_stop rs WHERE rs.route_uid = r.route_uid) AS stop_cnt
            FROM route r
            WHERE r.active = 1
            ORDER BY r.operator, r.route_uid
            """
        ).fetchall()
    finally:
        conn.close()

    by_reason: Counter[str] = Counter()
    by_op_reason: Counter[tuple[str, str]] = Counter()
    exceptions: list[dict[str, Any]] = []
    fare_stage_covered = 0
    rail_fare_matrix_routes = 0

    for row in active_routes:
        uid = str(row["route_uid"])
        op = str(row["operator"] or "")
        gtfs_id = str(row["gtfs_id"] or "").strip()
        stop_cnt = int(row["stop_cnt"] or 0)

        if uid in fs_uids:
            fare_stage_covered += 1
            continue
        if uid in fm_uids:
            rail_fare_matrix_routes += 1
            continue

        if stop_cnt == 0:
            reason_code = "zero_stops"
        elif op in RAIL_MATRIX_EXCLUDED_OPERATORS or op in fm_operators:
            reason_code = "operator_excluded"
            if op in fm_operators:
                rail_fare_matrix_routes += 1
        elif op == "MTR_BUS":
            reason_code = "mtr_bus_no_lrt_feeder_match"
        elif not gtfs_id:
            reason_code = "null_gtfs_id"
        elif gtfs_id in gtfs_with_fare:
            reason_code = "single_bound_gtfs"
        else:
            reason_code = "no_rule"

        by_reason[reason_code] += 1
        by_op_reason[(op, reason_code)] += 1
        exceptions.append(
            {
                "route_uid": uid,
                "operator": op,
                "mode": str(row["mode"] or ""),
                "route_code": str(row["route_code"] or ""),
                "bound": str(row["bound"] or ""),
                "gtfs_id": gtfs_id or None,
                "stop_count": stop_cnt,
                "reason_code": reason_code,
            }
        )

    unpriced_exception_count = sum(
        cnt for rc, cnt in by_reason.items() if rc != "operator_excluded"
    )
    return {
        "audit": "fare_exceptions",
        "build_id": build_id,
        "total_active_routes": len(active_routes),
        "fare_stage_covered": fare_stage_covered,
        "rail_fare_matrix_routes": rail_fare_matrix_routes,
        "unpriced_exception_count": unpriced_exception_count,
        "by_reason_code": dict(sorted(by_reason.items())),
        "by_operator_reason": [
            {"operator": op, "reason_code": rc, "count": cnt}
            for (op, rc), cnt in sorted(by_op_reason.items())
        ],
        "exceptions": exceptions,
    }


def render_markdown(report: dict[str, Any]) -> str:
    total = report["total_active_routes"]
    fs = report["fare_stage_covered"]
    pct = f"{(100.0 * fs / total):.1f}%" if total > 0 else "0.0%"
    lines = [
        f"### Summary (`{total}` active routes, build `{report['build_id']}`)",
        "",
        f"- `fare_stage` covered: `{fs} / {total}` (`{pct}`)",
        f"- Rail `fare_matrix` stop-pair routes (`MTR`/`LRT`): `{report['rail_fare_matrix_routes']}`",
        f"- Unpriced fail-closed exceptions (excl. `operator_excluded`): `{report['unpriced_exception_count']}`",
        "",
        "### Exceptions by `(operator, reason_code)`",
        "",
        "| Operator | `reason_code` | Routes |",
        "|---|---|---:|",
    ]
    for row in report["by_operator_reason"]:
        lines.append(f"| `{row['operator']}` | `{row['reason_code']}` | `{row['count']}` |")

    sample_non_single = [
        e
        for e in report["exceptions"]
        if e["reason_code"] not in ("operator_excluded", "single_bound_gtfs")
    ]
    if sample_non_single:
        lines.extend(
            [
                "",
                "### Non-Single-Bound Unpriced Routes",
                "",
                "| `route_uid` | Operator | `gtfs_id` | Stops | `reason_code` |",
                "|---|---|---|---:|---|",
            ]
        )
        for e in sample_non_single[:25]:
            lines.append(
                f"| `{e['route_uid']}` | `{e['operator']}` | `{e['gtfs_id'] or ''}` "
                f"| `{e['stop_count']}` | `{e['reason_code']}` |"
            )

    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description="Audit routes missing fare_stage/fare_matrix.")
    parser.add_argument("--db", type=Path, required=True, help="Path to SQLite DB.")
    parser.add_argument("--json-out", type=Path, default=None, help="Optional JSON report path.")
    args = parser.parse_args()

    report = audit_fare_exceptions(args.db)
    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    print(render_markdown(report), end="")


if __name__ == "__main__":
    main()

"""Audit frequency coverage and export DB-derived mode-typical headway medians (#16).

Usage:
    python3 pipeline/scripts/audit_frequency.py \
      --db /tmp/hophk_live.db \
      --json-out /tmp/frequency.json \
      --headway-table-out /tmp/mode_typical_headway.json
"""

from __future__ import annotations

import argparse
import json
import sqlite3
import statistics
from collections import defaultdict
from pathlib import Path
from typing import Any

PEAK_START_HOURS: frozenset[int] = frozenset({7, 8, 9, 17, 18, 19})

# Reference fallback values matching app/lib/routing/schedule_and_fare.dart
# ONLY emitted when a mode/operator has zero rows in the DB frequency table.
ZERO_DB_FREQ_FALLBACKS: tuple[tuple[str, str, int, int], ...] = (
    ("AEL", "AEL", 600, 600),
    ("MTR", "MTR", 240, 360),
    ("LRT", "LRT", 240, 360),
    ("MTR_BUS", "MTR_BUS", 720, 900),
)


def _is_peak_start_time(raw: str | None) -> bool:
    if not raw:
        return False
    try:
        hour = int(str(raw).split(":", 1)[0])
    except ValueError:
        return False
    return hour in PEAK_START_HOURS


def _service_class(operator: str, svc_type: str) -> str:
    if operator == "GMB" and svc_type.isdigit() and len(svc_type) >= 5:
        return "route_specific"
    return svc_type or "unknown"


def audit_frequency(db_path: Path) -> dict[str, Any]:
    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    try:
        build_row = conn.execute(
            "SELECT build_id FROM build_meta WHERE module = 'td_gtfs' LIMIT 1"
        ).fetchone()
        build_id = str(build_row["build_id"]) if build_row else "unknown"

        exact_rows = conn.execute(
            """
            SELECT r.operator, r.mode, r.svc_type,
                   COUNT(*) AS total,
                   SUM(CASE WHEN r.route_uid IN (SELECT DISTINCT route_uid FROM frequency) THEN 1 ELSE 0 END) AS has_freq,
                   SUM(CASE WHEN r.route_uid IN (SELECT DISTINCT route_uid FROM first_last) THEN 1 ELSE 0 END) AS has_fl
            FROM route r
            WHERE r.active = 1
            GROUP BY r.operator, r.mode, r.svc_type
            ORDER BY r.operator, r.mode, r.svc_type
            """
        ).fetchall()

        freq_rows = conn.execute(
            """
            SELECT r.operator, r.mode, f.headway_sec, f.start_time
            FROM frequency f
            JOIN route r ON r.route_uid = f.route_uid
            WHERE r.active = 1 AND f.headway_sec > 0
            """
        ).fetchall()
    finally:
        conn.close()

    by_operator_svc_type: list[dict[str, Any]] = []
    rolled: dict[tuple[str, str, str], list[int]] = defaultdict(lambda: [0, 0, 0])
    total_routes = 0
    total_has_freq = 0

    for row in exact_rows:
        op = str(row["operator"] or "")
        mode = str(row["mode"] or "")
        svc = str(row["svc_type"] or "")
        total = int(row["total"] or 0)
        has_freq = int(row["has_freq"] or 0)
        has_fl = int(row["has_fl"] or 0)
        missing = total - has_freq
        pct = round((100.0 * has_freq / total), 1) if total > 0 else 0.0
        total_routes += total
        total_has_freq += has_freq

        by_operator_svc_type.append(
            {
                "operator": op,
                "mode": mode,
                "svc_type": svc,
                "total": total,
                "has_frequency": has_freq,
                "missing_frequency": missing,
                "has_first_last": has_fl,
                "coverage_pct": pct,
            }
        )

        sclass = _service_class(op, svc)
        bucket = rolled[(op, mode, sclass)]
        bucket[0] += total
        bucket[1] += has_freq
        bucket[2] += has_fl

    summary_by_operator_service_class = [
        {
            "operator": op,
            "mode": mode,
            "service_class": sclass,
            "total": vals[0],
            "has_frequency": vals[1],
            "missing_frequency": vals[0] - vals[1],
            "has_first_last": vals[2],
            "coverage_pct": round((100.0 * vals[1] / vals[0]), 1) if vals[0] > 0 else 0.0,
        }
        for (op, mode, sclass), vals in sorted(rolled.items())
    ]

    samples: dict[tuple[str, str], dict[str, list[int]]] = defaultdict(
        lambda: {"all": [], "peak": [], "offpeak": []}
    )
    for row in freq_rows:
        key = (str(row["operator"] or ""), str(row["mode"] or ""))
        hw = int(row["headway_sec"])
        samples[key]["all"].append(hw)
        if _is_peak_start_time(row["start_time"]):
            samples[key]["peak"].append(hw)
        else:
            samples[key]["offpeak"].append(hw)

    mode_typical_headway_sec: dict[str, dict[str, Any]] = {}
    for (op, mode), buckets in sorted(samples.items()):
        all_vals = buckets["all"]
        pk_vals = buckets["peak"]
        opk_vals = buckets["offpeak"]
        mode_typical_headway_sec[f"{op}:{mode}"] = {
            "operator": op,
            "mode": mode,
            "sample_count": len(all_vals),
            "all_median_sec": int(round(statistics.median(all_vals))),
            "peak_median_sec": int(round(statistics.median(pk_vals))) if pk_vals else None,
            "offpeak_median_sec": int(round(statistics.median(opk_vals))) if opk_vals else None,
            "source": "db_frequency_median",
        }

    for op, mode, peak_fb, offpeak_fb in ZERO_DB_FREQ_FALLBACKS:
        key = f"{op}:{mode}"
        if key not in mode_typical_headway_sec:
            mode_typical_headway_sec[key] = {
                "operator": op,
                "mode": mode,
                "sample_count": 0,
                "all_median_sec": None,
                "peak_median_sec": peak_fb,
                "offpeak_median_sec": offpeak_fb,
                "source": "mode_fallback_no_db_frequency",
            }

    return {
        "audit": "frequency",
        "build_id": build_id,
        "total_active_routes": total_routes,
        "has_frequency_total": total_has_freq,
        "missing_frequency_total": total_routes - total_has_freq,
        "by_operator_svc_type": by_operator_svc_type,
        "summary_by_operator_service_class": summary_by_operator_service_class,
        "mode_typical_headway_sec": mode_typical_headway_sec,
    }


def render_markdown(report: dict[str, Any]) -> str:
    total = report["total_active_routes"]
    has_fr = report["has_frequency_total"]
    pct = f"{(100.0 * has_fr / total):.1f}%" if total > 0 else "0.0%"
    lines = [
        f"### Summary (`{has_fr} / {total}` active routes have `frequency`, `{pct}`, missing `{report['missing_frequency_total']}`, build `{report['build_id']}`)",
        "",
        "### Coverage by `(operator, mode, service_class)`",
        "",
        "| Operator | Mode | `service_class` | Has Freq | Total | Missing | `first_last` | Coverage |",
        "|---|---|---|---:|---:|---:|---:|---:|",
    ]
    for row in report["summary_by_operator_service_class"]:
        lines.append(
            f"| `{row['operator']}` | `{row['mode']}` | `{row['service_class']}` "
            f"| `{row['has_frequency']}` | `{row['total']}` | `{row['missing_frequency']}` "
            f"| `{row['has_first_last']}` | `{row['coverage_pct']:.1f}%` |"
        )

    lines.extend(
        [
            "",
            "### Mode-Typical Median Headway Table (seconds)",
            "",
            "| Key | Samples | All Med (s) | Peak Med (s) | Off-peak Med (s) | Source |",
            "|---|---:|---:|---:|---:|---|",
        ]
    )
    for key, entry in sorted(report["mode_typical_headway_sec"].items()):
        all_m = f"{entry['all_median_sec']}" if entry["all_median_sec"] is not None else "n/a"
        pk_m = f"{entry['peak_median_sec']}" if entry["peak_median_sec"] is not None else "n/a"
        opk_m = f"{entry['offpeak_median_sec']}" if entry["offpeak_median_sec"] is not None else "n/a"
        lines.append(
            f"| `{key}` | `{entry['sample_count']}` | `{all_m}` | `{pk_m}` | `{opk_m}` | `{entry['source']}` |"
        )

    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Audit frequency coverage and export mode-typical median headways."
    )
    parser.add_argument("--db", type=Path, required=True, help="Path to SQLite DB.")
    parser.add_argument("--json-out", type=Path, default=None, help="Optional JSON report path.")
    parser.add_argument(
        "--headway-table-out",
        type=Path,
        default=None,
        help="Optional output path for mode_typical_headway_sec JSON table.",
    )
    args = parser.parse_args()

    report = audit_frequency(args.db)
    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    if args.headway_table_out is not None:
        args.headway_table_out.parent.mkdir(parents=True, exist_ok=True)
        args.headway_table_out.write_text(
            json.dumps(report["mode_typical_headway_sec"], ensure_ascii=False, indent=2),
            encoding="utf-8",
        )
    print(render_markdown(report), end="")


if __name__ == "__main__":
    main()

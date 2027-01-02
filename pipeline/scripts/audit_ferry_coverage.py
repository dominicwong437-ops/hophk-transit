"""Audit active FERRY route coverage across schedule, fare, variant, and ETA (#3, #15).

Usage:
    python3 pipeline/scripts/audit_ferry_coverage.py --db /tmp/hophk_live.db --json-out /tmp/ferry.json
"""

from __future__ import annotations

import argparse
import json
import sqlite3
from collections import Counter
from pathlib import Path
from typing import Any

# Verified Tier-A live ETA adapter sets matching app/lib/eta/tram_ferry_mappings.dart
# and docs/TRAM_FERRY_ETA_AUDIT.md.
SUN_FERRY_LIVE_CODES: frozenset[str] = frozenset({"7005", "7006", "7019", "7020"})
HKKF_LIVE_CODES: frozenset[str] = frozenset({"7007", "7008", "7009", "7014"})
SUN_FERRY_INTER_ISLAND_CODES: frozenset[str] = frozenset({"7000008", "7000009", "7000010", "7015"})
FORTUNE_WATERTAXI_CODES: frozenset[str] = frozenset(
    {"7021", "7022", "7023", "7056", "7059", "7000037", "7000038", "7000039", "7000040"}
)
STAR_FERRY_CODES: frozenset[str] = frozenset({"7030", "7031"})


def classify_ferry_eta_tier(route_code: str) -> str:
    code = str(route_code or "").strip()
    if code in SUN_FERRY_LIVE_CODES:
        return "tier_a_live_sunferry"
    if code in HKKF_LIVE_CODES:
        return "tier_a_live_hkkf"
    if code in SUN_FERRY_INTER_ISLAND_CODES:
        return "gap_sunferry_inter_island_spec"
    if code in FORTUNE_WATERTAXI_CODES:
        return "gap_cloudflare_403_fortune_watertaxi"
    if code in STAR_FERRY_CODES:
        return "audited_none_starferry"
    return "audited_none_no_eta_feed"


def audit_ferry_coverage(db_path: Path) -> dict[str, Any]:
    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    try:
        build_row = conn.execute(
            "SELECT build_id FROM build_meta WHERE module = 'td_gtfs' LIMIT 1"
        ).fetchone()
        build_id = str(build_row["build_id"]) if build_row else "unknown"

        ferries = conn.execute(
            """
            SELECT route_uid, operator, route_code, bound, svc_type,
                   orig_zh, dest_zh, gtfs_id
            FROM route
            WHERE mode = 'FERRY' AND active = 1
            ORDER BY route_uid
            """
        ).fetchall()

        fl_set = {r[0] for r in conn.execute("SELECT DISTINCT route_uid FROM first_last")}
        fr_set = {r[0] for r in conn.execute("SELECT DISTINCT route_uid FROM frequency")}
        fs_set = {r[0] for r in conn.execute("SELECT DISTINCT route_uid FROM fare_stage")}
        fv_pairs = {
            (str(r[0]).strip(), str(r[1]).strip().upper())
            for r in conn.execute("SELECT DISTINCT route_code, bound FROM ferry_variant")
        }
    finally:
        conn.close()

    routes: list[dict[str, Any]] = []
    by_eta_tier: Counter[str] = Counter()
    by_reason_code: Counter[str] = Counter()

    fl_covered = 0
    fr_covered = 0
    fs_covered = 0
    fv_covered = 0
    live_eta_covered = 0

    for row in ferries:
        uid = str(row["route_uid"])
        code = str(row["route_code"] or "").strip()
        bound = str(row["bound"] or "").strip().upper()
        has_fl = uid in fl_set
        has_fr = uid in fr_set
        has_fs = uid in fs_set
        has_fv = (code, bound) in fv_pairs
        eta_tier = classify_ferry_eta_tier(code)

        if has_fl:
            fl_covered += 1
        if has_fr:
            fr_covered += 1
        if has_fs:
            fs_covered += 1
        if has_fv:
            fv_covered += 1
        if eta_tier.startswith("tier_a_live"):
            live_eta_covered += 1

        reason_codes: list[str] = []
        if not has_fl:
            reason_codes.append("missing_first_last")
        if not has_fr:
            reason_codes.append("missing_frequency_gtfs_omits_headway")
        if not has_fs:
            reason_codes.append("missing_fare_stage_no_gtfs_rule")
        if not has_fv:
            reason_codes.append("missing_ferry_variant_unseeded")
        if not eta_tier.startswith("tier_a_live"):
            reason_codes.append(eta_tier)

        by_eta_tier[eta_tier] += 1
        for rc in reason_codes:
            by_reason_code[rc] += 1

        routes.append(
            {
                "route_uid": uid,
                "operator": str(row["operator"]),
                "route_code": code,
                "bound": bound,
                "orig_zh": row["orig_zh"],
                "dest_zh": row["dest_zh"],
                "gtfs_id": row["gtfs_id"],
                "has_first_last": has_fl,
                "has_frequency": has_fr,
                "has_fare_stage": has_fs,
                "has_ferry_variant": has_fv,
                "eta_tier": eta_tier,
                "reason_codes": reason_codes,
            }
        )

    total = len(routes)
    return {
        "audit": "ferry_coverage",
        "build_id": build_id,
        "total_routes": total,
        "first_last_covered": fl_covered,
        "frequency_covered": fr_covered,
        "fare_stage_covered": fs_covered,
        "ferry_variant_covered": fv_covered,
        "live_eta_covered": live_eta_covered,
        "unique_route_codes": len({r["route_code"] for r in routes}),
        "by_eta_tier": dict(sorted(by_eta_tier.items())),
        "by_reason_code": dict(sorted(by_reason_code.items())),
        "routes": routes,
    }


def _pct(num: int, den: int) -> str:
    if den <= 0:
        return "0.0%"
    return f"{(100.0 * num / den):.1f}%"


def render_markdown(report: dict[str, Any]) -> str:
    total = report["total_routes"]
    lines = [
        f"### Summary (`{total}` directed routes / `{report['unique_route_codes']}` unique `route_code`s, build `{report['build_id']}`)",
        "",
        "| Field | Covered | Total | Coverage |",
        "|---|---:|---:|---:|",
        f"| `first_last` | `{report['first_last_covered']}` | `{total}` | `{_pct(report['first_last_covered'], total)}` |",
        f"| `frequency` | `{report['frequency_covered']}` | `{total}` | `{_pct(report['frequency_covered'], total)}` |",
        f"| `fare_stage` | `{report['fare_stage_covered']}` | `{total}` | `{_pct(report['fare_stage_covered'], total)}` |",
        f"| `ferry_variant` | `{report['ferry_variant_covered']}` | `{total}` | `{_pct(report['ferry_variant_covered'], total)}` |",
        f"| Tier-A Live ETA | `{report['live_eta_covered']}` | `{total}` | `{_pct(report['live_eta_covered'], total)}` |",
        "",
        "### Breakdown by ETA Tier",
        "",
        "| `eta_tier` | Directed Routes | Share |",
        "|---|---:|---:|",
    ]
    for tier, count in report["by_eta_tier"].items():
        lines.append(f"| `{tier}` | `{count}` | `{_pct(count, total)}` |")

    lines.extend(
        [
            "",
            "### Gap Distribution by `reason_code`",
            "",
            "| `reason_code` | Affected Routes |",
            "|---|---:|",
        ]
    )
    for rc, count in report["by_reason_code"].items():
        lines.append(f"| `{rc}` | `{count}` |")

    critical = [
        r for r in report["routes"] if (not r["has_first_last"]) or (not r["has_fare_stage"])
    ]
    lines.extend(["", "### Routes Missing `first_last` or `fare_stage`", ""])
    if critical:
        lines.extend(
            [
                "| `route_uid` | Origin → Dest | `first_last` | `frequency` | `fare_stage` | `ferry_variant` | `reason_codes` |",
                "|---|---|---|---|---|---|---|",
            ]
        )
        for r in critical:
            codes = ", ".join(f"`{c}`" for c in r["reason_codes"])
            lines.append(
                f"| `{r['route_uid']}` | {r['orig_zh'] or ''} → {r['dest_zh'] or ''} "
                f"| `{r['has_first_last']}` | `{r['has_frequency']}` | `{r['has_fare_stage']}` "
                f"| `{r['has_ferry_variant']}` | {codes} |"
            )
    else:
        lines.append("None — all active ferry routes have both `first_last` and `fare_stage`.")

    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description="Audit FERRY coverage across tables and ETA tiers.")
    parser.add_argument("--db", type=Path, required=True, help="Path to SQLite DB.")
    parser.add_argument("--json-out", type=Path, default=None, help="Optional JSON report path.")
    args = parser.parse_args()

    report = audit_ferry_coverage(args.db)
    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    print(render_markdown(report), end="")


if __name__ == "__main__":
    main()

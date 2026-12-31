#!/usr/bin/env python3
"""Emit coverage facts from a HopHK live SQLite DB (read-only, stdlib only).

Usage: python3 pipeline/scripts/probe_live_db.py --db /tmp/hophk_live.db --out /tmp/db_facts.json
"""
from __future__ import annotations

import argparse
import json
import sqlite3
import sys


def _tables(con: sqlite3.Connection) -> set[str]:
    return {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}


def _cols(con: sqlite3.Connection, table: str) -> set[str]:
    return {r[1] for r in con.execute(f"PRAGMA table_info({table})")}


def _pct(n: int, d: int) -> float | None:
    return round(100.0 * n / d, 2) if d else None


def _uids(con: sqlite3.Connection, table: str) -> set[str]:
    return {r[0] for r in con.execute(f"SELECT DISTINCT route_uid FROM {table} WHERE route_uid IS NOT NULL")}


def _coverage_by_group(con: sqlite3.Connection, route_cols: set[str], covered: set[str]) -> dict:
    """Per (operator, service_type) coverage of routes whose route_uid is in `covered`."""
    svc = "COALESCE(svc_type, '')" if "svc_type" in route_cols else "''"
    agg: dict[str, list[int]] = {}
    for uid, op, st in con.execute(f"SELECT route_uid, operator, {svc} FROM route"):
        c = agg.setdefault(f"{op}|{st}", [0, 0])
        c[0] += 1
        c[1] += uid in covered
    return {
        k: {"routes_total": t, "routes_with_rows": c, "pct": _pct(c, t)}
        for k, (t, c) in sorted(agg.items())
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--db", required=True)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()

    con = sqlite3.connect(f"file:{a.db}?mode=ro", uri=True)
    tables = _tables(con)
    facts: dict = {}

    if "build_meta" in tables:
        row = con.execute("SELECT MAX(build_id) FROM build_meta").fetchone()
        facts["data_version"] = row[0] if row else None
    else:
        facts["data_version"] = None

    facts["bbi_rule_count"] = (
        con.execute("SELECT COUNT(*) FROM bbi_rule").fetchone()[0] if "bbi_rule" in tables else None
    )
    if "bbi_rule" not in tables:
        facts["bbi_rule_count_note"] = "missing_table"

    if "route" not in tables:
        facts["error"] = "missing_table:route"
    else:
        rcols = _cols(con, "route")
        total = con.execute("SELECT COUNT(*) FROM route").fetchone()[0]
        stage = _uids(con, "fare_stage") if "fare_stage" in tables else None
        matrix = (
            _uids(con, "fare_matrix")
            if "fare_matrix" in tables and "route_uid" in _cols(con, "fare_matrix")
            else None
        )
        all_routes = [(u, o) for u, o in con.execute("SELECT route_uid, operator FROM route")]
        either = (stage or set()) | (matrix or set())
        covered = sum(1 for u, _ in all_routes if u in either) if stage is not None else None
        facts["fare_stage_coverage"] = {
            "routes_total": total,
            "routes_with_fare_stage": sum(1 for u, _ in all_routes if u in (stage or set())) if stage is not None else None,
            "routes_with_fare_matrix": sum(1 for u, _ in all_routes if u in (matrix or set())) if matrix is not None else None,
            "routes_covered_either": covered,
            "pct": _pct(covered, total) if covered is not None else None,
        }
        by_op: dict[str, list[int]] = {}
        for u, o in all_routes:
            c = by_op.setdefault(o, [0, 0])
            c[0] += 1
            c[1] += u in either
        facts["fare_stage_coverage_by_operator"] = {
            o: {"routes_total": t, "covered": c, "pct": _pct(c, t)} for o, (t, c) in sorted(by_op.items())
        }
        facts["frequency_coverage"] = (
            _coverage_by_group(con, rcols, _uids(con, "frequency")) if "frequency" in tables else None
        )
        facts["first_last_coverage"] = (
            _coverage_by_group(con, rcols, _uids(con, "first_last")) if "first_last" in tables else None
        )
        for t in ("frequency", "first_last"):
            if t not in tables:
                facts[f"{t}_coverage_note"] = "missing_table"

    for name in ("frequency_coverage", "first_last_coverage"):
        roll: dict[str, list[int]] = {}
        for k, v in (facts.get(name) or {}).items():
            c = roll.setdefault(k.split("|")[0], [0, 0])
            c[0] += v["routes_total"]
            c[1] += v["routes_with_rows"]
        facts[name + "_by_operator"] = {
            o: {"routes_total": t, "routes_with_rows": c, "pct": _pct(c, t)} for o, (t, c) in sorted(roll.items())
        }

    with open(a.out, "w", encoding="utf-8") as fh:
        json.dump(facts, fh, ensure_ascii=False, indent=2)

    # Compact Markdown summary
    print("| metric | value |\n|---|---|")
    print(f"| data_version | {facts.get('data_version')} |")
    print(f"| bbi_rule_count | {facts.get('bbi_rule_count')} |")
    fc = facts.get("fare_stage_coverage") or {}
    print(f"| fare coverage (stage or matrix) | {fc.get('routes_covered_either')}/{fc.get('routes_total')} ({fc.get('pct')}%) |")
    for name in ("frequency_coverage", "first_last_coverage"):
        print(f"\n**{name}** by operator (covered/total)\n")
        print("| operator | covered | total | pct |\n|---|---|---|---|")
        for k, v in (facts.get(name + "_by_operator") or {}).items():
            print(f"| {k} | {v['routes_with_rows']} | {v['routes_total']} | {v['pct']} |")
    return 0


if __name__ == "__main__":
    sys.exit(main())

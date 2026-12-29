#!/usr/bin/env python3
"""Automated All-Route Audit over a HopHK SQLite DB (Batch G Item 7).

Checks every active route and directional pair across four dimensions:
  (a) Directional pairs: distinct, accurate destinations (flags identical/swapped headers like B3A)
  (b) Fare data: present (`fare_stage` or `fare_matrix`) vs missing exception
  (c) Frequency bands: real headway bands vs first/last-only vs neither
  (d) ETA adapter binding: per-operator coverage and static-only/unbound exceptions

Usage:
  python3 pipeline/scripts/audit_all_routes_live.py /path/to/hophk.db
"""

from __future__ import annotations

import collections
import sqlite3
import sys
from pathlib import Path

# Mirrors app/lib/eta/tram_ferry_mappings.dart and route.supportsLiveEta.
LIVE_ETA_OPERATORS = {
    "KMB",
    "LWB",
    "CTB",
    "KMB+CTB",
    "LWB+CTB",
    "GMB",
    "NLB",
    "MTR",
    "AEL",
    "LRT",
    "MTR_BUS",
    "TRAM",
}
SUN_FERRY_CODES = {"7005", "7006", "7019", "7020"}
HKKF_CODES = {"7007", "7008", "7009", "7014"}


def _norm(s: str | None) -> str:
    return (s or "").strip()


def _is_circular(orig_zh: str, dest_zh: str, orig_en: str, dest_en: str, bound: str) -> bool:
    if bound.upper() == "C":
        return True
    combined = f"{orig_zh} {dest_zh} {orig_en} {dest_en}".lower()
    return "循環" in combined or "circular" in combined


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: audit_all_routes_live.py <path-to-hophk.db>", file=sys.stderr)
        return 2
    db_path = Path(sys.argv[1])
    if not db_path.exists():
        print(f"DB not found: {db_path}", file=sys.stderr)
        return 2

    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    cur = conn.cursor()

    meta_row = cur.execute("SELECT build_id FROM build_meta LIMIT 1").fetchone()
    build_id = meta_row["build_id"] if meta_row else "unknown"
    schema_v = cur.execute("PRAGMA user_version").fetchone()[0]
    print(f"=== HopHK Live-DB All-Route Audit ===")
    print(f"DB: {db_path.name} | build_id={build_id} | user_version={schema_v}")

    routes = cur.execute(
        """
        SELECT route_uid, operator, mode, route_code, bound, svc_type,
               orig_zh, orig_en, dest_zh, dest_en
        FROM route
        WHERE active = 1
        ORDER BY operator, route_code, svc_type, bound
        """
    ).fetchall()
    print(f"Total active routes: {len(routes)}")

    op_counts: dict[str, int] = collections.Counter()
    for r in routes:
        op_counts[r["operator"]] += 1

    # Preload route stops (first & last) per route_uid
    first_stop: dict[str, str] = {}
    last_stop: dict[str, str] = {}
    for row in cur.execute(
        """
        SELECT rs.route_uid, rs.seq, s.name_zh, s.name_en
        FROM route_stop rs
        JOIN stop s ON s.stop_uid = rs.stop_uid
        ORDER BY rs.route_uid, rs.seq ASC
        """
    ):
        uid = row["route_uid"]
        name = _norm(row["name_zh"]) or _norm(row["name_en"])
        if uid not in first_stop:
            first_stop[uid] = name
        last_stop[uid] = name

    # (a) Directional pairs
    by_family: dict[tuple[str, str, str], dict[str, sqlite3.Row]] = collections.defaultdict(dict)
    for r in routes:
        by_family[(r["operator"], r["route_code"], r["svc_type"])][r["bound"].upper()] = r

    import re

    def _norm_dest_key(s: str) -> str:
        s = re.sub(r"[\(（][^\)）]*[\)）]", "", s or "")
        return re.sub(r"\s+", "", s).lower()

    pair_total = 0
    pair_distinct = 0
    identical_dest_by_op: dict[str, list[str]] = collections.defaultdict(list)
    normalized_dup_by_op: dict[str, list[str]] = collections.defaultdict(list)
    app_resolvable_by_op: dict[str, int] = collections.Counter()
    app_unresolved_by_op: dict[str, list[str]] = collections.defaultdict(list)
    circular_count = 0

    for (op, code, svc), bounds in sorted(by_family.items()):
        if "O" in bounds and "I" in bounds:
            ro, ri = bounds["O"], bounds["I"]
            if _is_circular(ro["orig_zh"], ro["dest_zh"], ro["orig_en"], ro["dest_en"], ro["bound"]) or \
               _is_circular(ri["orig_zh"], ri["dest_zh"], ri["orig_en"], ri["dest_en"], ri["bound"]):
                circular_count += 1
                continue
            pair_total += 1
            dest_o = _norm(ro["dest_zh"]) or _norm(ro["dest_en"])
            dest_i = _norm(ri["dest_zh"]) or _norm(ri["dest_en"])
            orig_i = _norm(ri["orig_zh"]) or _norm(ri["orig_en"])
            last_i = last_stop.get(ri["route_uid"], "")
            key_o = _norm_dest_key(dest_o)
            key_i = _norm_dest_key(dest_i)
            is_raw_dup = bool(dest_o and dest_i and dest_o == dest_i)
            is_norm_dup = bool(not is_raw_dup and key_o and key_i and key_o == key_i)
            if is_raw_dup or is_norm_dup:
                identical_dest_by_op[op].append(f"{op}:{code}:{svc}")
                if is_norm_dup:
                    normalized_dup_by_op[op].append(f"{op}:{code}:{svc}")
                # Check whether app resolveRouteHeaderDestination resolves distinct I-bound header
                resolved_i = dest_i
                if orig_i and _norm_dest_key(orig_i) != key_i and last_i and (orig_i in last_i or last_i in orig_i):
                    resolved_i = orig_i
                elif last_i and _norm_dest_key(last_i) != key_i:
                    resolved_i = last_i
                if _norm_dest_key(resolved_i) != key_o:
                    app_resolvable_by_op[op] += 1
                else:
                    app_unresolved_by_op[op].append(f"{op}:{code}:{svc}")
            else:
                pair_distinct += 1

    norm_dup_total = sum(len(v) for v in normalized_dup_by_op.values())
    print("\n--- (a) Directional O/I Pairs ---")
    print(f"Total non-circular O/I pairs: {pair_total} (circular skipped: {circular_count})")
    print(f"DB distinct dest pairs: {pair_distinct} | DB identical/norm-dup dest pairs: {pair_total - pair_distinct} (incl. {norm_dup_total} parenthetical variants like NR88/84M)")
    for op in sorted(identical_dest_by_op):
        items = identical_dest_by_op[op]
        resolved = app_resolvable_by_op[op]
        unresolved = len(app_unresolved_by_op[op])
        sample = ", ".join(items[:5])
        norm_items = normalized_dup_by_op.get(op, [])
        norm_note = f" | norm_dup={','.join(norm_items)}" if norm_items else ""
        print(f"  [{op}] identical_or_norm_dup={len(items)} | app_resolved={resolved} | unresolved={unresolved} | samples={sample}{norm_note}")

    # (b) Fare data
    fare_stage_uids = {
        r[0]
        for r in cur.execute(
            "SELECT DISTINCT route_uid FROM fare_stage WHERE fare_full_cents IS NOT NULL AND fare_full_cents > 0"
        )
    }
    fare_matrix_ops = {r[0] for r in cur.execute("SELECT DISTINCT operator FROM fare_matrix")} if cur.execute(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='fare_matrix'"
    ).fetchone() else set()
    fare_present_by_op: dict[str, int] = collections.Counter()
    fare_missing_by_op: dict[str, list[str]] = collections.defaultdict(list)
    fare_by_code_op: dict[tuple[str, str], bool] = {}
    for r in routes:
        if r["route_uid"] in fare_stage_uids:
            fare_by_code_op[(r["operator"], r["route_code"])] = True
    for r in routes:
        op = r["operator"]
        uid = r["route_uid"]
        has_direct = uid in fare_stage_uids
        has_matrix = op in fare_matrix_ops and op in {"MTR", "AEL", "LRT"}
        has_sibling = fare_by_code_op.get((op, r["route_code"]), False)
        if has_direct or has_matrix or has_sibling:
            fare_present_by_op[op] += 1
        else:
            fare_missing_by_op[op].append(uid)

    print("\n--- (b) Fare Data Coverage (fare_stage + fare_matrix + sibling) ---")
    total_fare_ok = sum(fare_present_by_op.values())
    total_fare_miss = sum(len(v) for v in fare_missing_by_op.values())
    print(f"Present: {total_fare_ok}/{len(routes)} | Missing: {total_fare_miss}")
    for op in sorted(op_counts):
        ok = fare_present_by_op[op]
        miss = fare_missing_by_op[op]
        reason = ""
        if miss:
            reason = f" | samples={', '.join(miss[:4])}"
        print(f"  [{op}] {ok}/{op_counts[op]} present, {len(miss)} missing{reason}")

    # (c) Frequency bands vs first/last-only vs neither
    freq_uids = {
        r[0]
        for r in cur.execute("SELECT DISTINCT route_uid FROM frequency WHERE headway_sec IS NOT NULL AND headway_sec > 0")
    }
    fl_uids = {
        r[0]
        for r in cur.execute(
            "SELECT DISTINCT route_uid FROM first_last WHERE first_time != '' AND last_time != ''"
        )
    }
    print("\n--- (c) Frequency Bands vs First/Last-Only ---")
    total_freq = 0
    total_fl_only = 0
    total_neither = 0
    for op in sorted(op_counts):
        f_cnt = fl_cnt = n_cnt = 0
        for r in routes:
            if r["operator"] != op:
                continue
            uid = r["route_uid"]
            if uid in freq_uids:
                f_cnt += 1
            elif uid in fl_uids:
                fl_cnt += 1
            else:
                n_cnt += 1
        total_freq += f_cnt
        total_fl_only += fl_cnt
        total_neither += n_cnt
        print(f"  [{op}] real_bands={f_cnt} | first_last_only={fl_cnt} | neither={n_cnt} | total={op_counts[op]}")
    print(f"TOTAL: real_bands={total_freq} | first_last_only={total_fl_only} | neither={total_neither}")

    # (d) ETA adapter binding
    print("\n--- (d) ETA Adapter Binding Coverage ---")
    eta_bound = 0
    eta_unbound = 0
    for op in sorted(op_counts):
        bound_cnt = 0
        unbound_cnt = 0
        reason = ""
        for r in routes:
            if r["operator"] != op:
                continue
            if op in LIVE_ETA_OPERATORS:
                bound_cnt += 1
            elif op == "FERRY":
                code = r["route_code"]
                if code in SUN_FERRY_CODES or code in HKKF_CODES:
                    bound_cnt += 1
                else:
                    unbound_cnt += 1
            else:
                unbound_cnt += 1
        if op == "LRTFeeder":
            reason = " (static-only: no official Tier-A live ETA API)"
        elif op == "FERRY" and unbound_cnt > 0:
            reason = " (gap/audited-none: Fortune 403, Sun inter-island PDF 404, Star/kaito no ETA API)"
        elif op in LIVE_ETA_OPERATORS:
            reason = " (bound)"
        eta_bound += bound_cnt
        eta_unbound += unbound_cnt
        print(f"  [{op}] bound={bound_cnt} | unbound={unbound_cnt}{reason}")
    print(f"TOTAL: bound={eta_bound}/{len(routes)} | unbound={eta_unbound}/{len(routes)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

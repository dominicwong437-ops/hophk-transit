"""Compact Tier-A TD GTFS boarding-fare ETL into canonical `fare_stage` (DATA-1).

Root cause fixed:
- Live TD GTFS (`td_gtfs_en`, Tier A) publishes 100% route fare coverage in
  `fare_rules.txt` (~884k rows) + `fare_attributes.txt`, but `td_gtfs.py`
  previously skipped importing them (`fare_rules_imported=False`).
- Every `fare_id` follows `<route_id>-<bound_seq>-<from_seq>-<to_seq>`.
  For each `(route_id, bound_seq, from_seq)`, the Hong Kong boarding-stop
  section fare is `max(price_cents)` over all `to_seq >= from_seq`.
- Collapsing consecutive `from_seq` values with identical boarding fare reduces
  ~883k raw rows to ~7k compact `fare_stage` rows (< 0.5 MB raw SQLite).
"""

from __future__ import annotations

import collections
import csv
import re
import sqlite3
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Any

SOURCE_ID = "td_gtfs_en"
BUS_GMB_TARGET_OPERATORS = frozenset({
    "KMB",
    "LWB",
    "CTB",
    "KMB+CTB",
    "LWB+CTB",
    "GMB",
    "LRTFeeder",
})
_MAX_FARE_HKD = Decimal("500")
_MTR_BUS_BASE_RE = re.compile(r"^([A-Za-z0-9]+?)(?:-\d+|1)$")


def _bound_seq_for_bound(bound: str | None) -> str:
    b = (bound or "").strip().upper()
    if b == "I":
        return "2"
    return "1"


def _mtr_bus_base_codes(route_code: str) -> list[str]:
    """Return exact and base route code candidates for MTR_BUS -> LRTFeeder matching."""
    rc = route_code.strip()
    cands = [rc]
    if "-" in rc:
        base = rc.split("-", 1)[0].strip()
        if base and base not in cands:
            cands.append(base)
    elif len(rc) >= 5 and rc[-1] == "1" and rc[-2].isalpha():
        # Handle special suffix variants like K75P1 -> K75P, K75S1 -> K75S
        base = rc[:-1]
        if base not in cands:
            cands.append(base)
    return cands


def load_compressed_td_gtfs_fares(
    gtfs_en_dir: Path,
) -> tuple[dict[tuple[str, str], list[tuple[int, int]]], dict[str, int]]:
    """Parse TD GTFS `fare_attributes.txt` + `fare_rules.txt` into compact stages.

    Returns:
      - `compressed_by_rb`: mapping `(route_id, bound_seq)` -> sorted list of
        `(from_seq, fare_full_cents)` where consecutive identical fares are merged.
      - `stats`: parse metrics (`fare_attributes_valid`, `fare_rules_ok`, `fare_rules_skipped`).
    """
    fa_path = gtfs_en_dir / "fare_attributes.txt"
    fr_path = gtfs_en_dir / "fare_rules.txt"
    if not fa_path.exists() or not fr_path.exists():
        return {}, {
            "fare_attributes_valid": 0,
            "fare_rules_ok": 0,
            "fare_rules_skipped": 0,
            "compressed_stages": 0,
        }

    prices: dict[str, int] = {}
    with fa_path.open(encoding="utf-8-sig", newline="") as f:
        for row in csv.DictReader(f):
            fid = (row.get("fare_id") or "").strip()
            price_s = (row.get("price") or "").strip()
            if not fid or not price_s:
                continue
            try:
                dec = Decimal(price_s)
            except InvalidOperation:
                continue
            if not dec.is_finite() or dec <= 0 or dec >= _MAX_FARE_HKD:
                continue
            prices[fid] = int((dec * 100).quantize(Decimal("1")))

    boarding_max: dict[tuple[str, str, int], int] = {}
    ok = 0
    skipped = 0
    with fr_path.open(encoding="utf-8-sig", newline="") as f:
        for row in csv.DictReader(f):
            fid = (row.get("fare_id") or "").strip()
            cents = prices.get(fid)
            if cents is None:
                skipped += 1
                continue
            parts = fid.split("-")
            if len(parts) != 4:
                skipped += 1
                continue
            rid, bseq, fseq_s, _tseq_s = parts
            try:
                fseq = int(fseq_s)
            except ValueError:
                skipped += 1
                continue
            if fseq < 1:
                skipped += 1
                continue
            key = (rid, bseq, fseq)
            prev = boarding_max.get(key)
            if prev is None or cents > prev:
                boarding_max[key] = cents
            ok += 1

    by_rb: dict[tuple[str, str], list[tuple[int, int]]] = collections.defaultdict(list)
    for (rid, bseq, fseq), cents in boarding_max.items():
        by_rb[(rid, bseq)].append((fseq, cents))

    compressed_by_rb: dict[tuple[str, str], list[tuple[int, int]]] = {}
    total_stages = 0
    for rb, items in by_rb.items():
        items.sort(key=lambda x: x[0])
        stages: list[tuple[int, int]] = []
        for fseq, cents in items:
            if not stages or stages[-1][1] != cents:
                stages.append((fseq, cents))
        compressed_by_rb[rb] = stages
        total_stages += len(stages)

    return compressed_by_rb, {
        "fare_attributes_valid": len(prices),
        "fare_rules_ok": ok,
        "fare_rules_skipped": skipped,
        "compressed_stages": total_stages,
    }


def apply_td_gtfs_fares_to_sqlite(
    conn: sqlite3.Connection,
    gtfs_en_dir: Path,
    *,
    include_mtr_bus_from_lrt_feeder: bool = True,
) -> dict[str, Any]:
    """Populate compact `fare_stage` rows for bus/GMB/LRTFeeder (and MTR_BUS via LRTFeeder)."""
    compressed_by_rb, parse_stats = load_compressed_td_gtfs_fares(gtfs_en_dir)
    if not compressed_by_rb:
        return {
            "parse_stats": parse_stats,
            "inserted_rows": 0,
            "by_operator": {},
            "exceptions": {},
        }

    target_ops = tuple(sorted(BUS_GMB_TARGET_OPERATORS))
    placeholders = ",".join("?" for _ in target_ops)
    routes = conn.execute(
        f"""
        SELECT r.route_uid, r.operator, r.route_code, r.bound, r.gtfs_id,
               COALESCE((SELECT MAX(rs.seq) FROM route_stop rs WHERE rs.route_uid = r.route_uid), 0) AS max_seq
        FROM route r
        WHERE r.active = 1 AND r.operator IN ({placeholders})
        ORDER BY r.route_uid
        """,
        target_ops,
    ).fetchall()

    # Track routes that already have non-td_gtfs_en fares (never clobber them).
    existing_routes = {
        row[0]
        for row in conn.execute(
            "SELECT DISTINCT route_uid FROM fare_stage WHERE source_id != ?",
            (SOURCE_ID,),
        ).fetchall()
    }

    rows_to_insert: list[tuple[Any, ...]] = []
    routes_to_clear: list[str] = []
    by_op: dict[str, dict[str, int]] = collections.defaultdict(
        lambda: {"covered": 0, "total": 0, "stages": 0}
    )
    exceptions: dict[str, list[dict[str, str]]] = collections.defaultdict(list)
    lrt_feeder_fares_by_code_bound: dict[tuple[str, str], list[tuple[int, int]]] = {}

    for uid, op, rc, bound, gid, max_seq in routes:
        by_op[op]["total"] += 1
        if uid in existing_routes:
            by_op[op]["covered"] += 1
            continue
        if max_seq < 1:
            # Skip 0-stop routes (e.g. KMB:273B:O:2) — still report honestly.
            exceptions[op].append({"route_uid": uid, "reason": "zero_stops"})
            continue
        if not gid:
            exceptions[op].append({"route_uid": uid, "reason": "null_gtfs_id"})
            continue
        bseq = _bound_seq_for_bound(bound)
        # Fail closed on missing bound: NO silent opposite-bound fallback.
        stages = compressed_by_rb.get((str(gid), bseq))
        if not stages:
            exceptions[op].append(
                {"route_uid": uid, "reason": f"missing_gtfs_fare:{gid}:{bseq}"}
            )
            continue

        clamped_max = max(max_seq, stages[-1][0])
        routes_to_clear.append(uid)
        for fseq, cents in stages:
            if fseq > clamped_max:
                continue
            rows_to_insert.append(
                (uid, fseq, clamped_max, "ALL", cents, None, SOURCE_ID, None, None)
            )
        by_op[op]["covered"] += 1
        by_op[op]["stages"] += len(stages)
        if op == "LRTFeeder" and rc:
            lrt_feeder_fares_by_code_bound.setdefault((str(rc).strip(), bseq), stages)

    if include_mtr_bus_from_lrt_feeder and lrt_feeder_fares_by_code_bound:
        mb_routes = conn.execute(
            """
            SELECT r.route_uid, r.route_code, r.bound,
                   COALESCE((SELECT MAX(rs.seq) FROM route_stop rs WHERE rs.route_uid = r.route_uid), 0) AS max_seq
            FROM route r
            WHERE r.active = 1 AND r.operator = 'MTR_BUS'
            ORDER BY r.route_uid
            """
        ).fetchall()
        for uid, rc, bound, max_seq in mb_routes:
            by_op["MTR_BUS"]["total"] += 1
            if uid in existing_routes:
                by_op["MTR_BUS"]["covered"] += 1
                continue
            if max_seq < 1:
                exceptions["MTR_BUS"].append({"route_uid": uid, "reason": "zero_stops"})
                continue
            bseq = _bound_seq_for_bound(bound)
            matched_stages: list[tuple[int, int]] | None = None
            for cand in _mtr_bus_base_codes(str(rc or "")):
                if (cand, bseq) in lrt_feeder_fares_by_code_bound:
                    matched_stages = lrt_feeder_fares_by_code_bound[(cand, bseq)]
                    break
            if not matched_stages:
                exceptions["MTR_BUS"].append(
                    {"route_uid": uid, "reason": f"no_lrt_feeder_fare_match:{rc}:{bseq}"}
                )
                continue
            clamped_max = max(max_seq, matched_stages[-1][0])
            routes_to_clear.append(uid)
            for fseq, cents in matched_stages:
                if fseq > clamped_max:
                    continue
                rows_to_insert.append(
                    (uid, fseq, clamped_max, "ALL", cents, None, SOURCE_ID, None, None)
                )
            by_op["MTR_BUS"]["covered"] += 1
            by_op["MTR_BUS"]["stages"] += len(matched_stages)

    if routes_to_clear:
        conn.executemany(
            "DELETE FROM fare_stage WHERE route_uid = ? AND source_id = ?",
            [(uid, SOURCE_ID) for uid in routes_to_clear],
        )
    if rows_to_insert:
        conn.executemany(
            """
            INSERT OR REPLACE INTO fare_stage (
                route_uid, from_seq, to_seq, day_type,
                fare_full_cents, fare_half_cents, source_id,
                concession_eligible, bbi_group
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            rows_to_insert,
        )
    conn.commit()

    return {
        "parse_stats": parse_stats,
        "inserted_rows": len(rows_to_insert),
        "by_operator": dict(sorted(by_op.items())),
        "exceptions": {k: v for k, v in sorted(exceptions.items()) if v},
    }

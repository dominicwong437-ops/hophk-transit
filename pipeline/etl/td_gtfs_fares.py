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
import math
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


def _haversine_m(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    r = 6_371_000.0
    p1 = math.radians(lat1)
    p2 = math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2.0) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2.0) ** 2
    return 2.0 * r * math.asin(min(1.0, math.sqrt(a)))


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


def _load_gtfs_stop_sequences_by_rb(
    gtfs_en_dir: Path,
    *,
    target_max_seq_by_rb: dict[tuple[str, str], int] | None = None,
    fare_rule_stop_ids_by_rb: dict[tuple[str, str], dict[int, str]] | None = None,
) -> dict[tuple[str, str], dict[int, tuple[float, float]]]:
    """Load canonical `(route_id, bound_seq) -> {gtfs_seq: (lat, lon)}` from GTFS files.

    Picks the representative trip per `(route_id, bound_seq)` whose stop count best
    matches `target_max_seq_by_rb` (never blindly taking the first trip in trips.txt,
    which is often a short-working departure), and overlays exact `fare_rules.txt`
    `origin_id`/`destination_id` coordinates whenever present.
    """
    stops_path = gtfs_en_dir / "stops.txt"
    trips_path = gtfs_en_dir / "trips.txt"
    st_path = gtfs_en_dir / "stop_times.txt"
    if not stops_path.exists():
        return {}

    stop_coords: dict[str, tuple[float, float]] = {}
    with stops_path.open(encoding="utf-8-sig", newline="") as f:
        for row in csv.DictReader(f):
            sid = (row.get("stop_id") or "").strip()
            try:
                lat = float(row.get("stop_lat") or "")
                lon = float(row.get("stop_lon") or "")
            except ValueError:
                continue
            if sid and math.isfinite(lat) and math.isfinite(lon):
                stop_coords[sid] = (lat, lon)

    seq_coords: dict[tuple[str, str], dict[int, tuple[float, float]]] = collections.defaultdict(dict)

    if trips_path.exists() and st_path.exists():
        trip_to_rb: dict[str, tuple[str, str]] = {}
        with trips_path.open(encoding="utf-8-sig", newline="") as f:
            for row in csv.DictReader(f):
                rid = (row.get("route_id") or "").strip()
                tid = (row.get("trip_id") or "").strip()
                did = (row.get("direction_id") or "").strip()
                if did in ("0", "1"):
                    bseq = "1" if did == "0" else "2"
                else:
                    parts = tid.split("-")
                    bseq = parts[1] if len(parts) >= 2 and parts[0] == rid and parts[1] in ("1", "2") else ""
                if not rid or not tid or bseq not in ("1", "2"):
                    continue
                trip_to_rb[tid] = (rid, bseq)

        # Pass 1: count stops per trip_id to choose the mainline trip per (rid, bseq).
        trip_max_seq: dict[str, int] = {}
        trip_stop_cnt: dict[str, int] = collections.Counter()
        with st_path.open(encoding="utf-8-sig", newline="") as f:
            for row in csv.DictReader(f):
                tid = (row.get("trip_id") or "").strip()
                if tid not in trip_to_rb:
                    continue
                try:
                    seq = int((row.get("stop_sequence") or "").strip())
                except ValueError:
                    continue
                if seq >= 1:
                    trip_stop_cnt[tid] += 1
                    if seq > trip_max_seq.get(tid, 0):
                        trip_max_seq[tid] = seq

        best_trip_by_rb: dict[tuple[str, str], tuple[int, int, str]] = {}
        for tid, rb in trip_to_rb.items():
            cnt = trip_stop_cnt.get(tid, 0)
            mseq = trip_max_seq.get(tid, 0)
            if cnt <= 0:
                continue
            target = (target_max_seq_by_rb or {}).get(rb)
            diff = abs(mseq - target) if target else 0
            score = (diff, -mseq, tid)
            prev = best_trip_by_rb.get(rb)
            if prev is None or score < prev:
                best_trip_by_rb[rb] = score

        selected_trips = {val[2]: rb for rb, val in best_trip_by_rb.items()}
        if selected_trips:
            with st_path.open(encoding="utf-8-sig", newline="") as f:
                for row in csv.DictReader(f):
                    tid = (row.get("trip_id") or "").strip()
                    rb = selected_trips.get(tid)
                    if rb is None:
                        continue
                    sid = (row.get("stop_id") or "").strip()
                    coord = stop_coords.get(sid)
                    if coord is None:
                        continue
                    try:
                        seq = int((row.get("stop_sequence") or "").strip())
                    except ValueError:
                        continue
                    if seq >= 1:
                        seq_coords[rb][seq] = coord

    # Overlay exact stop_id coordinates directly from fare_rules.txt (origin_id/destination_id).
    if fare_rule_stop_ids_by_rb:
        for rb, seq_sids in fare_rule_stop_ids_by_rb.items():
            for seq, sid in seq_sids.items():
                coord = stop_coords.get(sid)
                if coord is not None:
                    seq_coords[rb][seq] = coord

    return dict(seq_coords)


def _load_gtfs_fares_with_two_way(
    gtfs_en_dir: Path,
) -> tuple[
    dict[tuple[str, str], list[tuple[int, int]]],
    dict[tuple[str, str], list[tuple[int, int, int]]],
    dict[str, int],
    dict[tuple[str, str], int],
    dict[tuple[str, str], dict[int, str]],
]:
    """Parse TD GTFS fares into one-way boarding stages AND two-way short-hop stages."""
    fa_path = gtfs_en_dir / "fare_attributes.txt"
    fr_path = gtfs_en_dir / "fare_rules.txt"
    if not fa_path.exists() or not fr_path.exists():
        return {}, {}, {
            "fare_attributes_valid": 0,
            "fare_rules_ok": 0,
            "fare_rules_skipped": 0,
            "compressed_stages": 0,
            "two_way_stages": 0,
        }, {}, {}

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
    pair_fares: dict[tuple[str, str], list[tuple[int, int, int]]] = collections.defaultdict(list)
    max_to_by_rb: dict[tuple[str, str], int] = {}
    rule_stop_ids_by_rb: dict[tuple[str, str], dict[int, str]] = collections.defaultdict(dict)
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
            rid, bseq, fseq_s, tseq_s = parts
            try:
                fseq = int(fseq_s)
                tseq = int(tseq_s)
            except ValueError:
                skipped += 1
                continue
            if fseq < 1 or tseq < fseq:
                skipped += 1
                continue
            key = (rid, bseq, fseq)
            prev = boarding_max.get(key)
            if prev is None or cents > prev:
                boarding_max[key] = cents
            rb = (rid, bseq)
            pair_fares[rb].append((fseq, tseq, cents))
            if tseq > max_to_by_rb.get(rb, 0):
                max_to_by_rb[rb] = tseq
            orig_sid = (row.get("origin_id") or "").strip()
            dest_sid = (row.get("destination_id") or "").strip()
            if orig_sid and fseq not in rule_stop_ids_by_rb[rb]:
                rule_stop_ids_by_rb[rb][fseq] = orig_sid
            if dest_sid and tseq not in rule_stop_ids_by_rb[rb]:
                rule_stop_ids_by_rb[rb][tseq] = dest_sid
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

    # Extract compact two-way section fares where alighting early (to_seq < max_to)
    # is strictly cheaper than the full one-way fare from the same from_seq.
    two_way_by_rb: dict[tuple[str, str], list[tuple[int, int, int]]] = {}
    total_two_way = 0
    for rb, pairs in pair_fares.items():
        max_to = max_to_by_rb.get(rb, 0)
        if max_to <= 1:
            continue
        cheaper_max_to: dict[tuple[int, int], int] = {}
        for fseq, tseq, cents in pairs:
            if tseq >= max_to:
                continue
            full_from = boarding_max.get((rb[0], rb[1], fseq))
            if full_from is not None and cents < full_from:
                k = (fseq, cents)
                if tseq > cheaper_max_to.get(k, 0):
                    cheaper_max_to[k] = tseq
        if not cheaper_max_to:
            continue
        by_to_cents: dict[tuple[int, int], list[int]] = collections.defaultdict(list)
        for (fseq, cents), max_t in cheaper_max_to.items():
            by_to_cents[(max_t, cents)].append(fseq)
        tw_list: list[tuple[int, int, int]] = []
        for (max_t, cents), fseqs in sorted(by_to_cents.items()):
            fseqs.sort()
            tw_list.append((fseqs[0], max_t, cents))
        if tw_list:
            tw_list.sort()
            two_way_by_rb[rb] = tw_list
            total_two_way += len(tw_list)

    return compressed_by_rb, two_way_by_rb, {
        "fare_attributes_valid": len(prices),
        "fare_rules_ok": ok,
        "fare_rules_skipped": skipped,
        "compressed_stages": total_stages,
        "two_way_stages": total_two_way,
    }, max_to_by_rb, dict(rule_stop_ids_by_rb)


def load_compressed_td_gtfs_fares(
    gtfs_en_dir: Path,
) -> tuple[dict[tuple[str, str], list[tuple[int, int]]], dict[str, int]]:
    """Parse TD GTFS `fare_attributes.txt` + `fare_rules.txt` into compact stages.

    Returns:
      - `compressed_by_rb`: mapping `(route_id, bound_seq)` -> sorted list of
        `(from_seq, fare_full_cents)` where consecutive identical fares are merged.
      - `stats`: parse metrics (`fare_attributes_valid`, `fare_rules_ok`, `fare_rules_skipped`).
    """
    compressed_by_rb, _, stats, _, _ = _load_gtfs_fares_with_two_way(gtfs_en_dir)
    return compressed_by_rb, stats


def _resolve_aligned_bound_seq(
    gid: str,
    bound: str | None,
    op_stops: list[tuple[int, float, float]],
    compressed_by_rb: dict[tuple[str, str], list[tuple[int, int]]],
    gtfs_seq_coords: dict[tuple[str, str], dict[int, tuple[float, float]]],
) -> str | None:
    """Resolve GTFS `bound_seq` ('1'/'2') using endpoint and corridor-direction coordinates."""
    want = _bound_seq_for_bound(bound)
    alt = "2" if want == "1" else "1"
    has_want = (gid, want) in compressed_by_rb
    has_alt = (gid, alt) in compressed_by_rb

    def _endpoint_dist(bseq: str) -> float | None:
        gcoords = gtfs_seq_coords.get((gid, bseq))
        if not gcoords or len(op_stops) < 2:
            return None
        g_seqs = sorted(gcoords.keys())
        g_start = gcoords[g_seqs[0]]
        g_end = gcoords[g_seqs[-1]]
        op_start = (op_stops[0][1], op_stops[0][2])
        op_end = (op_stops[-1][1], op_stops[-1][2])
        return _haversine_m(op_start[0], op_start[1], g_start[0], g_start[1]) + _haversine_m(
            op_end[0], op_end[1], g_end[0], g_end[1]
        )

    def _corridor_progression_score(bseq: str) -> float | None:
        """Compare directional alignment for short-working/special departures whose termini differ."""
        gcoords = gtfs_seq_coords.get((gid, bseq))
        if not gcoords or len(op_stops) < 3:
            return None
        g_items = sorted(gcoords.items())
        if len(g_items) < 3:
            return None
        idxs = sorted({0, len(op_stops) // 4, len(op_stops) // 2, (3 * len(op_stops)) // 4, len(op_stops) - 1})
        matched_gseqs: list[int] = []
        total_d = 0.0
        for idx in idxs:
            _, olat, olon = op_stops[idx]
            best_d = 1e9
            best_gs = g_items[0][0]
            for gs, (glat, glon) in g_items:
                d = _haversine_m(olat, olon, glat, glon)
                if d < best_d:
                    best_d = d
                    best_gs = gs
            total_d += best_d
            matched_gseqs.append(best_gs)
        forward_steps = sum(1 for a, b in zip(matched_gseqs, matched_gseqs[1:]) if b > a)
        backward_steps = sum(1 for a, b in zip(matched_gseqs, matched_gseqs[1:]) if b < a)
        dir_penalty = 0.0 if forward_steps >= backward_steps else 3000.0
        return (total_d / len(idxs)) + dir_penalty

    if has_want and has_alt:
        d_want = _endpoint_dist(want)
        d_alt = _endpoint_dist(alt)
        if d_want is not None and d_alt is not None and d_alt + 400.0 < d_want and d_alt <= 2500.0:
            return alt
        if d_want is not None and d_want > 2500.0:
            c_want = _corridor_progression_score(want)
            c_alt = _corridor_progression_score(alt)
            if c_want is not None and c_alt is not None and c_alt + 350.0 < c_want and c_alt <= 800.0:
                return alt
        return want
    if has_want:
        return want
    if has_alt:
        d_alt = _endpoint_dist(alt)
        if d_alt is not None and d_alt <= 1500.0:
            return alt
        c_alt = _corridor_progression_score(alt)
        if c_alt is not None and c_alt <= 600.0:
            return alt
    return None


def _align_gtfs_seq_to_operator(
    gtfs_seq: int,
    gtfs_coords: dict[int, tuple[float, float]] | None,
    op_stops: list[tuple[int, float, float]],
    *,
    max_seq: int,
    min_op_seq: int = 1,
    gtfs_max_seq: int | None = None,
) -> int:
    """Align a GTFS stop_sequence to operator route_stop.seq via nearest stop with seq-delta tie-break."""
    if gtfs_seq <= 1:
        return 1
    if not gtfs_coords or not op_stops:
        return max(min_op_seq, min(gtfs_seq, max_seq))
    max_gseq = gtfs_max_seq or (max(gtfs_coords.keys()) if gtfs_coords else max_seq)
    expected_seq = (
        int(round(1 + (gtfs_seq - 1) * (max_seq - 1) / max(1, max_gseq - 1)))
        if max_gseq > 1 and max_seq > 1
        else min(gtfs_seq, max_seq)
    )
    expected_seq = max(min_op_seq, min(expected_seq, max_seq))

    coord = gtfs_coords.get(gtfs_seq)
    if coord is None:
        return expected_seq
    if len(op_stops) == len(gtfs_coords) and 1 <= gtfs_seq <= len(op_stops):
        same = op_stops[gtfs_seq - 1]
        if same[0] == gtfs_seq and same[0] >= min_op_seq and _haversine_m(coord[0], coord[1], same[1], same[2]) <= 180.0:
            return gtfs_seq
    best_seq: int | None = None
    best_score = 1e9
    for oseq, olat, olon in op_stops:
        if oseq < min_op_seq:
            continue
        d = _haversine_m(coord[0], coord[1], olat, olon)
        if d <= 300.0:
            score = d + abs(oseq - expected_seq) * 18.0
            if score < best_score:
                best_score = score
                best_seq = oseq
    if best_seq is not None:
        return best_seq
    return expected_seq


def apply_td_gtfs_fares_to_sqlite(
    conn: sqlite3.Connection,
    gtfs_en_dir: Path,
    *,
    include_mtr_bus_from_lrt_feeder: bool = True,
) -> dict[str, Any]:
    """Populate compact `fare_stage` rows for bus/GMB/LRTFeeder (and MTR_BUS via LRTFeeder)."""
    compressed_by_rb, two_way_by_rb, parse_stats, max_to_by_rb, rule_stop_ids_by_rb = (
        _load_gtfs_fares_with_two_way(gtfs_en_dir)
    )
    if not compressed_by_rb:
        return {
            "parse_stats": parse_stats,
            "inserted_rows": 0,
            "by_operator": {},
            "exceptions": {},
        }
    gtfs_seq_coords = _load_gtfs_stop_sequences_by_rb(
        gtfs_en_dir,
        target_max_seq_by_rb=max_to_by_rb,
        fare_rule_stop_ids_by_rb=rule_stop_ids_by_rb,
    )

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

    # Load operator stop coordinates per route_uid for endpoint bound & section-fare alignment.
    op_stops_by_uid: dict[str, list[tuple[int, float, float]]] = collections.defaultdict(list)
    has_stop_tbl = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'stop' LIMIT 1"
    ).fetchone()
    if has_stop_tbl:
        for uid, seq, lat, lon in conn.execute(
            f"""
            SELECT rs.route_uid, rs.seq, s.lat, s.lon
            FROM route_stop rs
            JOIN route r ON r.route_uid = rs.route_uid
            JOIN stop s ON s.stop_uid = rs.stop_uid
            WHERE r.active = 1 AND r.operator IN ({placeholders})
              AND s.lat IS NOT NULL AND s.lon IS NOT NULL
            ORDER BY rs.route_uid, rs.seq
            """,
            target_ops,
        ):
            op_stops_by_uid[str(uid)].append((int(seq), float(lat), float(lon)))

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
        op_stops = op_stops_by_uid.get(str(uid), [])
        bseq = _resolve_aligned_bound_seq(
            str(gid), bound, op_stops, compressed_by_rb, gtfs_seq_coords
        )
        if bseq is None:
            want_bseq = _bound_seq_for_bound(bound)
            exceptions[op].append(
                {"route_uid": uid, "reason": f"missing_gtfs_fare:{gid}:{want_bseq}"}
            )
            continue

        stages = compressed_by_rb[(str(gid), bseq)]
        gcoords = gtfs_seq_coords.get((str(gid), bseq))
        g_max_seq = max_to_by_rb.get((str(gid), bseq))
        clamped_max = max(max_seq, stages[-1][0]) if not gcoords else max_seq
        routes_to_clear.append(uid)

        aligned_one_way: list[tuple[int, int]] = []
        last_aligned = 1
        for fseq, cents in stages:
            aseq = _align_gtfs_seq_to_operator(
                fseq,
                gcoords,
                op_stops,
                max_seq=clamped_max,
                min_op_seq=last_aligned,
                gtfs_max_seq=g_max_seq,
            )
            if aseq > clamped_max:
                continue
            if aligned_one_way and aligned_one_way[-1][0] == aseq:
                # Keep higher boarding fare if two GTFS stages collapse to same stop.
                if cents > aligned_one_way[-1][1]:
                    aligned_one_way[-1] = (aseq, cents)
            elif not aligned_one_way or aligned_one_way[-1][1] != cents:
                aligned_one_way.append((aseq, cents))
            last_aligned = aseq

        for aseq, cents in aligned_one_way:
            rows_to_insert.append(
                (uid, aseq, clamped_max, "ALL", cents, None, SOURCE_ID, None, None)
            )

        # Also insert aligned two-way section fares (to_seq < clamped_max).
        tw_count = 0
        for fseq, tseq, cents in two_way_by_rb.get((str(gid), bseq), ()):
            af = _align_gtfs_seq_to_operator(
                fseq, gcoords, op_stops, max_seq=clamped_max, gtfs_max_seq=g_max_seq
            )
            at = _align_gtfs_seq_to_operator(
                tseq, gcoords, op_stops, max_seq=clamped_max, min_op_seq=af, gtfs_max_seq=g_max_seq
            )
            if 1 <= af <= at < clamped_max:
                rows_to_insert.append(
                    (uid, af, at, "ALL", cents, None, SOURCE_ID, None, None)
                )
                tw_count += 1

        by_op[op]["covered"] += 1
        by_op[op]["stages"] += len(aligned_one_way) + tw_count
        if op == "LRTFeeder" and rc:
            lrt_feeder_fares_by_code_bound.setdefault((str(rc).strip(), bseq), aligned_one_way)

    if include_mtr_bus_from_lrt_feeder and lrt_feeder_fares_by_code_bound:
        # Also index KMB K-prefix East Rail feeder fares (K12, K14, K17, K18) and
        # map source route_uids for copying first_last / frequency onto MTR_BUS.
        kmb_feeder_fares: dict[tuple[str, str], list[tuple[int, int]]] = {}
        donor_uid_by_code_bound: dict[tuple[str, str], str] = {}
        for d_uid, d_op, d_rc, d_bound in conn.execute(
            """
            SELECT route_uid, operator, route_code, bound
            FROM route
            WHERE active = 1 AND (operator = 'LRTFeeder' OR (operator = 'KMB' AND route_code LIKE 'K%'))
            ORDER BY CASE WHEN operator = 'LRTFeeder' THEN 0 ELSE 1 END, route_uid
            """
        ).fetchall():
            d_bseq = _bound_seq_for_bound(d_bound)
            donor_uid_by_code_bound.setdefault((str(d_rc).strip(), d_bseq), str(d_uid))
            if d_op == "KMB":
                d_stages = conn.execute(
                    "SELECT from_seq, fare_full_cents FROM fare_stage WHERE route_uid = ? ORDER BY from_seq",
                    (d_uid,),
                ).fetchall()
                if d_stages:
                    kmb_feeder_fares.setdefault(
                        (str(d_rc).strip(), d_bseq),
                        [(int(r[0]), int(r[1])) for r in d_stages],
                    )
        # Also include stages queued in rows_to_insert for KMB K-routes (not committed yet).
        kmb_queued: dict[str, list[tuple[int, int]]] = collections.defaultdict(list)
        for row in rows_to_insert:
            ru = str(row[0])
            if ru.startswith("KMB:K"):
                kmb_queued[ru].append((int(row[1]), int(row[4])))
        for ru, stgs in kmb_queued.items():
            parts = ru.split(":")
            if len(parts) >= 3:
                kmb_feeder_fares.setdefault((parts[1], _bound_seq_for_bound(parts[2])), stgs)

        mb_routes = conn.execute(
            """
            SELECT r.route_uid, r.route_code, r.bound,
                   COALESCE((SELECT MAX(rs.seq) FROM route_stop rs WHERE rs.route_uid = r.route_uid), 0) AS max_seq
            FROM route r
            WHERE r.active = 1 AND r.operator = 'MTR_BUS'
            ORDER BY r.route_uid
            """
        ).fetchall()
        mb_schedule_copies: list[tuple[str, str]] = []
        for uid, rc, bound, max_seq in mb_routes:
            by_op["MTR_BUS"]["total"] += 1
            bseq = _bound_seq_for_bound(bound)
            rc_str = str(rc or "").strip()
            cands = _mtr_bus_base_codes(rc_str)
            # Handle trailing letter variant like K66A -> K66.
            if len(rc_str) >= 4 and rc_str[-1].isalpha() and rc_str[-2].isdigit():
                base_alpha = rc_str[:-1]
                if base_alpha not in cands:
                    cands.append(base_alpha)
            # Record donor route_uid for copying first_last & frequency onto MTR_BUS.
            for cand in cands:
                donor = donor_uid_by_code_bound.get((cand, bseq)) or donor_uid_by_code_bound.get((cand, "1"))
                if donor:
                    mb_schedule_copies.append((str(uid), donor))
                    break

            if uid in existing_routes:
                by_op["MTR_BUS"]["covered"] += 1
                continue
            if max_seq < 1:
                exceptions["MTR_BUS"].append({"route_uid": uid, "reason": "zero_stops"})
                continue
            matched_stages: list[tuple[int, int]] | None = None
            for cand in cands:
                if (cand, bseq) in lrt_feeder_fares_by_code_bound:
                    matched_stages = lrt_feeder_fares_by_code_bound[(cand, bseq)]
                    break
                if (cand, bseq) in kmb_feeder_fares:
                    matched_stages = kmb_feeder_fares[(cand, bseq)]
                    break
                if (cand, "1") in kmb_feeder_fares:
                    matched_stages = kmb_feeder_fares[(cand, "1")]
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

        # Copy first_last and frequency from matched LRTFeeder/KMB donors to MTR_BUS (Issue #6).
        has_fl_tbl = conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'first_last' LIMIT 1"
        ).fetchone()
        has_freq_tbl = conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'frequency' LIMIT 1"
        ).fetchone()
        for target_uid, donor_uid in mb_schedule_copies:
            if has_fl_tbl:
                conn.execute(
                    """
                    INSERT OR IGNORE INTO first_last (route_uid, day_type, first_time, last_time)
                    SELECT ?, day_type, first_time, last_time FROM first_last WHERE route_uid = ?
                    """,
                    (target_uid, donor_uid),
                )
            if has_freq_tbl:
                conn.execute(
                    """
                    INSERT OR IGNORE INTO frequency (route_uid, service_id, start_time, end_time, headway_sec)
                    SELECT ?, service_id, start_time, end_time, headway_sec FROM frequency WHERE route_uid = ?
                    """,
                    (target_uid, donor_uid),
                )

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


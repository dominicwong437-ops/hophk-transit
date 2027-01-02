"""Tram and Ferry static-only ETL parser into HopHK canonical DDL v1.

Enforces:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml for
  tram_static, ferry_gtfs, td_gtfs_en, td_gtfs_tc.
- Strictly excludes tram_eta, hkkf_route (Tier B), fortune_ferry, and
  DB/XB/PI/PTRAM agencies (quarantined).
- Extracts TRAM (mode="TRAM") and FERRY (mode="FERRY") from TD GTFS EN/TC with
  has_eta = 0 (static-only).
- Canonical route_uid = "{operator}:{route_code}:{bound}:1",
  stop_uid = "{operator}:{stop_id}" (no cross-operator pole merging).
- Upserts route/stop via ON CONFLICT DO UPDATE preserving gtfs_id,
  bbi_scheme_id, start_date, end_date, stop.gtfs_stop_id.
- Strict ASCII-digit int seq (> 0, rejects bool/float/'²', contiguous 1..N),
  HK bounds (22.1 <= lat <= 22.6, 113.8 <= lon <= 114.5), and taints route_uid
  on any quarantined stop/bad-bound so 0 route_stop rows are written.
- Deletes prior route_stop rows per route_uid before insert.
- Records source_provenance rows with raw SHA-256 hashes.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import sqlite3
import statistics
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_REGISTER_PATH = REPO_ROOT / "pipeline" / "source_register.yaml"
DEFAULT_DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"
DEFAULT_GTFS_EN_DIR = REPO_ROOT / "pipeline" / "fixtures" / "gtfs_en"
DEFAULT_GTFS_TC_DIR = REPO_ROOT / "pipeline" / "fixtures" / "gtfs_tc"

REQUIRED_SOURCES = ("tram_static", "ferry_gtfs", "td_gtfs_en", "td_gtfs_tc")
ALLOWED_AGENCIES = {"TRAM": "TRAM", "FERRY": "FERRY"}
EXCLUDED_AGENCIES = frozenset({"HKKF", "FORTUNE", "DB", "XB", "PI", "PTRAM"})
VALID_DIRECTION_TO_BOUND = {"0": "O", "1": "I"}

HK_LAT_MIN, HK_LAT_MAX = 22.1, 22.6
HK_LON_MIN, HK_LON_MAX = 113.8, 114.5


def load_tier_a_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    entries = yaml.safe_load(register_path.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list of source entries")
    return {str(e["source_id"]): e for e in entries if e.get("licence_tier") == "A"}


def require_tier_a_tram_ferry_sources(
    register_path: Path = DEFAULT_REGISTER_PATH,
) -> dict[str, dict[str, Any]]:
    tier_a = load_tier_a_sources(register_path)
    for sid in REQUIRED_SOURCES:
        if sid not in tier_a:
            raise PermissionError(f"Source {sid} is not licence_tier == 'A' in {register_path}")
    return {sid: tier_a[sid] for sid in REQUIRED_SOURCES}


def _sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _read_csv(path: Path) -> list[dict[str, str]]:
    if not path.exists():
        return []
    with path.open("r", encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def _parse_hk_coord(lat_raw: Any, lon_raw: Any) -> tuple[float, float] | None:
    try:
        lat = float(lat_raw)
        lon = float(lon_raw)
    except (TypeError, ValueError):
        return None
    if not (HK_LAT_MIN <= lat <= HK_LAT_MAX and HK_LON_MIN <= lon <= HK_LON_MAX):
        return None
    return lat, lon


def _parse_strict_pos_int(raw: Any) -> int | None:
    if isinstance(raw, int) and not isinstance(raw, bool):
        return raw if raw > 0 else None
    if isinstance(raw, str):
        s = raw.strip()
        if s and s.isascii() and s.isdigit():
            val = int(s)
            return val if val > 0 else None
    return None


def _parse_gtfs_time_sec(raw: Any) -> int | None:
    if not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s:
        return None
    parts = s.split(":")
    if len(parts) != 3:
        return None
    try:
        h, m, sec = (int(p) for p in parts)
    except ValueError:
        return None
    if h < 0 or not (0 <= m < 60) or not (0 <= sec < 60):
        return None
    return h * 3600 + m * 60 + sec


def _split_long_name(name: str) -> tuple[str, str]:
    if " - " in name:
        a, b = name.split(" - ", 1)
        return a.strip(), b.strip()
    return name.strip(), ""


def load_tram_ferry_to_sqlite(
    conn: sqlite3.Connection,
    gtfs_en_dir: Path = DEFAULT_GTFS_EN_DIR,
    gtfs_tc_dir: Path = DEFAULT_GTFS_TC_DIR,
    register_path: Path = DEFAULT_REGISTER_PATH,
    ddl_path: Path = DEFAULT_DDL_PATH,
) -> dict[str, Any]:
    """Load static-only TRAM and FERRY routes/stops from TD GTFS EN/TC."""
    sources = require_tier_a_tram_ferry_sources(register_path)
    conn.executescript(ddl_path.read_text(encoding="utf-8"))
    rs_cols = {row[1] for row in conn.execute("PRAGMA table_info(route_stop)").fetchall()}
    if "sched_offset_sec" not in rs_cols:
        conn.execute("ALTER TABLE route_stop ADD COLUMN sched_offset_sec INTEGER")

    en_routes_path = gtfs_en_dir / "routes.txt"
    tc_routes_path = gtfs_tc_dir / "routes.txt"
    fetched_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    hash_by_source = {
        "td_gtfs_en": _sha256_file(en_routes_path) if en_routes_path.exists() else "",
        "td_gtfs_tc": _sha256_file(tc_routes_path) if tc_routes_path.exists() else "",
        "tram_static": _sha256_file(en_routes_path) if en_routes_path.exists() else "",
        "ferry_gtfs": _sha256_file(en_routes_path) if en_routes_path.exists() else "",
    }
    prov_rows = [
        (
            sid,
            meta.get("operator", ""),
            meta.get("licence_tier", "A"),
            meta.get("licence_url", ""),
            meta.get("checked_at", ""),
            fetched_at,
            hash_by_source[sid],
        )
        for sid, meta in sources.items()
    ]
    conn.executemany(
        """
        INSERT OR REPLACE INTO source_provenance (
            source_id, operator, licence_tier, licence_url, checked_at, fetched_at, raw_sha256
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        prov_rows,
    )

    routes_en = _read_csv(gtfs_en_dir / "routes.txt")
    routes_tc = {r.get("route_id", "").strip(): r for r in _read_csv(gtfs_tc_dir / "routes.txt")}
    stops_en = _read_csv(gtfs_en_dir / "stops.txt")
    stops_tc = {s.get("stop_id", "").strip(): s for s in _read_csv(gtfs_tc_dir / "stops.txt")}
    trips_en = _read_csv(gtfs_en_dir / "trips.txt")
    stop_times_en = _read_csv(gtfs_en_dir / "stop_times.txt")

    quarantine: list[dict[str, str]] = []
    operator_route_counts: Counter[str] = Counter()
    accepted_routes: dict[str, dict[str, str]] = {}

    for r in routes_en:
        route_id = r.get("route_id", "").strip()
        agency_id = r.get("agency_id", "").strip().upper()
        if not route_id:
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{agency_id}:",
                    "reason": "missing_route_id",
                }
            )
            continue
        raw_short = r.get("route_short_name", "").strip().upper()
        route_code = raw_short or route_id
        if agency_id in EXCLUDED_AGENCIES:
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{agency_id}:{route_id}",
                    "reason": f"excluded_agency:{agency_id}",
                }
            )
            continue
        if agency_id not in ALLOWED_AGENCIES:
            continue
        tc_row = routes_tc.get(route_id, {})
        accepted_routes[route_id] = {
            "agency_id": agency_id,
            "mode": ALLOWED_AGENCIES[agency_id],
            "route_code": route_code,
            "long_en": r.get("route_long_name", "").strip(),
            "long_zh": tc_row.get("route_long_name", "").strip(),
            "source_id": "tram_static" if agency_id == "TRAM" else "ferry_gtfs",
        }

    # Index stops by stop_id with validated HK coordinates
    valid_stops: dict[str, dict[str, Any]] = {}
    for s in stops_en:
        stop_id = s.get("stop_id", "").strip()
        if not stop_id:
            continue
        coords = _parse_hk_coord(s.get("stop_lat"), s.get("stop_lon"))
        if coords is None:
            quarantine.append(
                {
                    "entity": "stop",
                    "id": stop_id,
                    "reason": "invalid_or_out_of_hk_coords",
                }
            )
            continue
        lat, lon = coords
        tc_s = stops_tc.get(stop_id, {})
        valid_stops[stop_id] = {
            "name_en": s.get("stop_name", "").strip(),
            "name_zh": tc_s.get("stop_name", "").strip(),
            "lat": lat,
            "lon": lon,
        }

    # Map trips to canonical route_uid for accepted TRAM/FERRY routes
    trip_to_route_uid: dict[str, tuple[str, str]] = {}  # trip_id -> (route_uid, agency_id)
    route_rows: dict[str, tuple[Any, ...]] = {}
    tainted_routes: set[str] = set()
    tainted_route_ids: set[str] = set()
    route_uids_by_route_id: dict[str, set[str]] = defaultdict(set)

    def _resolve_gtfs_bound(route_id: str, trip_id: str, dir_id: str) -> str | None:
        if dir_id:
            return VALID_DIRECTION_TO_BOUND.get(dir_id)
        parts = trip_id.split("-")
        if len(parts) >= 2 and parts[0] == route_id and parts[1] in ("1", "2"):
            return "O" if parts[1] == "1" else "I"
        return None

    for t in trips_en:
        route_id = t.get("route_id", "").strip()
        if route_id not in accepted_routes:
            continue
        meta = accepted_routes[route_id]
        trip_id = t.get("trip_id", "").strip()
        dir_id = (t.get("direction_id") or "").strip()
        bound = _resolve_gtfs_bound(route_id, trip_id, dir_id)
        if bound is None:
            quarantine.append(
                {
                    "entity": "trip",
                    "id": f"{meta['agency_id']}:{route_id}:{trip_id}",
                    "reason": f"unknown_bound:{dir_id}",
                }
            )
            tainted_route_ids.add(route_id)
            continue

        route_uid = f"{meta['agency_id']}:{meta['route_code']}:{bound}:1"
        route_uids_by_route_id[route_id].add(route_uid)
        trip_to_route_uid[trip_id] = (route_uid, meta["agency_id"])

        orig_en, dest_en = _split_long_name(meta["long_en"])
        orig_zh, dest_zh = _split_long_name(meta["long_zh"])
        if route_uid not in route_rows:
            operator_route_counts[meta["agency_id"]] += 1

        route_rows[route_uid] = (
            route_uid,
            meta["agency_id"],
            meta["mode"],
            meta["route_code"],
            bound,
            "1",
            0,
            orig_zh,
            orig_en,
            dest_zh,
            dest_en,
            route_id,
            1,
            None,
            None,
            meta["source_id"],
        )

    for rid in tainted_route_ids:
        tainted_routes.update(route_uids_by_route_id.get(rid, set()))

    conn.executemany(
        """
        INSERT INTO route (
            route_uid, operator, mode, route_code, bound, svc_type, is_joint_op,
            orig_zh, orig_en, dest_zh, dest_en, gtfs_id, active, start_date, end_date, source_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(route_uid) DO UPDATE SET
            operator = excluded.operator,
            mode = excluded.mode,
            route_code = excluded.route_code,
            bound = excluded.bound,
            svc_type = excluded.svc_type,
            is_joint_op = excluded.is_joint_op,
            orig_zh = excluded.orig_zh,
            orig_en = excluded.orig_en,
            dest_zh = excluded.dest_zh,
            dest_en = excluded.dest_en,
            gtfs_id = COALESCE(route.gtfs_id, excluded.gtfs_id),
            active = excluded.active,
            source_id = excluded.source_id
        """,
        list(route_rows.values()),
    )

    # Group stop_times by route_uid (using first trip per route_uid for stop sequence)
    # and collect arrival/departure times across all trips for median sched_offset_sec.
    first_trip_for_route: dict[str, str] = {}
    grouped_rs: dict[str, list[tuple[Any, str, str]]] = defaultdict(list)
    trip_stop_times: dict[str, dict[int, int]] = defaultdict(dict)
    trips_by_route_uid: dict[str, list[str]] = defaultdict(list)
    seen_trips: set[str] = set()
    for st in stop_times_en:
        trip_id = st.get("trip_id", "").strip()
        if trip_id not in trip_to_route_uid:
            continue
        route_uid, agency_id = trip_to_route_uid[trip_id]
        if trip_id not in seen_trips:
            seen_trips.add(trip_id)
            trips_by_route_uid[route_uid].append(trip_id)
        seq_for_time = _parse_strict_pos_int(st.get("stop_sequence"))
        if seq_for_time is not None:
            t_sec = _parse_gtfs_time_sec(st.get("arrival_time") or st.get("departure_time") or "")
            if seq_for_time == 1:
                t_sec = _parse_gtfs_time_sec(st.get("departure_time") or st.get("arrival_time") or "")
            if t_sec is not None:
                trip_stop_times[trip_id][seq_for_time] = t_sec
        chosen = first_trip_for_route.setdefault(route_uid, trip_id)
        if trip_id != chosen:
            continue
        stop_id = st.get("stop_id", "").strip()
        if stop_id not in valid_stops:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{route_uid}:{stop_id}",
                    "reason": f"orphan_stop:{stop_id}",
                }
            )
            tainted_routes.add(route_uid)
            continue
        grouped_rs[route_uid].append((st.get("stop_sequence"), stop_id, agency_id))

    # Median schedule offset (seconds from seq 1 departure) per (route_uid, seq)
    sched_offsets_by_route_seq: dict[tuple[str, int], int] = {}
    for route_uid, tids in trips_by_route_uid.items():
        if route_uid in tainted_routes:
            continue
        samples: dict[int, list[int]] = defaultdict(list)
        for tid in tids:
            seq_times = trip_stop_times.get(tid)
            if not seq_times or 1 not in seq_times:
                continue
            t0 = seq_times[1]
            for seq_int, t_sec in seq_times.items():
                off = t_sec - t0
                if off >= 0:
                    samples[seq_int].append(off)
        for seq_int, vals in samples.items():
            if vals:
                sched_offsets_by_route_seq[(route_uid, seq_int)] = int(round(statistics.median(vals)))

    stop_rows: dict[str, tuple[Any, ...]] = {}
    rs_rows: list[tuple[str, int, str, int, int | None]] = []
    for route_uid, items in grouped_rs.items():
        if route_uid in tainted_routes:
            quarantine.append(
                {
                    "entity": "route_stop_set",
                    "id": route_uid,
                    "reason": "tainted_by_quarantined_stop",
                }
            )
            continue

        parsed_seqs: list[tuple[int, str, str]] = []
        invalid = False
        for raw_seq, stop_id, agency_id in items:
            seq_int = _parse_strict_pos_int(raw_seq)
            if seq_int is None:
                quarantine.append(
                    {
                        "entity": "route_stop_set",
                        "id": route_uid,
                        "reason": f"invalid_seq:{raw_seq}",
                    }
                )
                invalid = True
                break
            parsed_seqs.append((seq_int, stop_id, agency_id))
        if invalid:
            continue

        seq_nums = [s for s, _, _ in parsed_seqs]
        if len(seq_nums) != len(set(seq_nums)):
            quarantine.append(
                {
                    "entity": "route_stop_set",
                    "id": route_uid,
                    "reason": "dup_seq",
                }
            )
            continue

        sorted_items = sorted(parsed_seqs, key=lambda x: x[0])
        if [s for s, _, _ in sorted_items] != list(range(1, len(sorted_items) + 1)):
            quarantine.append(
                {
                    "entity": "route_stop_set",
                    "id": route_uid,
                    "reason": "gap_seq",
                }
            )
            continue

        conn.execute("DELETE FROM route_stop WHERE route_uid = ?", (route_uid,))
        for seq_int, stop_id, agency_id in sorted_items:
            stop_uid = f"{agency_id}:{stop_id}"
            smeta = valid_stops[stop_id]
            stop_rows[stop_uid] = (
                stop_uid,
                agency_id,
                ALLOWED_AGENCIES[agency_id],
                stop_id,
                smeta["name_zh"],
                smeta["name_en"],
                smeta["lat"],
                smeta["lon"],
                1,
                "tram_static" if agency_id == "TRAM" else "ferry_gtfs",
                "td_gtfs",
                stop_id,
            )
            sched_off = sched_offsets_by_route_seq.get((route_uid, seq_int))
            rs_rows.append((route_uid, seq_int, stop_uid, 0, sched_off))

    conn.executemany(
        """
        INSERT INTO stop (
            stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active,
            source_id, coord_source, gtfs_stop_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(stop_uid) DO UPDATE SET
            operator = excluded.operator,
            mode = excluded.mode,
            stop_code = excluded.stop_code,
            name_zh = excluded.name_zh,
            name_en = excluded.name_en,
            lat = excluded.lat,
            lon = excluded.lon,
            active = excluded.active,
            source_id = excluded.source_id,
            coord_source = excluded.coord_source,
            gtfs_stop_id = COALESCE(stop.gtfs_stop_id, excluded.gtfs_stop_id)
        """,
        list(stop_rows.values()),
    )
    conn.executemany(
        "INSERT OR REPLACE INTO route_stop (route_uid, seq, stop_uid, has_eta, sched_offset_sec) VALUES (?, ?, ?, ?, ?)",
        rs_rows,
    )

    # Map (route_uid, stop_id) -> seq and max seq per route_uid for fare_stage mapping
    seq_by_route_stop: dict[tuple[str, str], int] = {}
    max_seq_by_route: dict[str, int] = {}
    for route_uid, seq_int, stop_uid, _, _ in rs_rows:
        _, _, raw_stop_id = stop_uid.partition(":")
        seq_by_route_stop[(route_uid, raw_stop_id)] = seq_int
        if seq_int > max_seq_by_route.get(route_uid, 0):
            max_seq_by_route[route_uid] = seq_int

    # Index fare_rules belonging to accepted TRAM/FERRY routes FIRST so we never
    # parse/quarantine the ~884k non-ferry fare_attributes rows.
    accepted_fare_rules: list[dict[str, str]] = []
    needed_fare_ids: set[str] = set()
    for fr in _read_csv(gtfs_en_dir / "fare_rules.txt"):
        rid = fr.get("route_id", "").strip()
        if rid not in accepted_routes:
            continue
        accepted_fare_rules.append(fr)
        fid = fr.get("fare_id", "").strip()
        if fid:
            needed_fare_ids.add(fid)

    # Parse ONLY needed fare_attributes using Decimal + finite/bounds check
    from decimal import Decimal, InvalidOperation

    fare_attrs: dict[str, int] = {}
    for fa in _read_csv(gtfs_en_dir / "fare_attributes.txt"):
        fid = fa.get("fare_id", "").strip()
        if fid not in needed_fare_ids:
            continue
        raw_price = fa.get("price", "").strip()
        try:
            dec = Decimal(raw_price)
        except InvalidOperation:
            quarantine.append(
                {"entity": "fare_attr", "id": fid, "reason": f"invalid_fare_price:{raw_price}"}
            )
            continue
        if not dec.is_finite():
            quarantine.append(
                {"entity": "fare_attr", "id": fid, "reason": f"non_finite_fare_price:{raw_price}"}
            )
            continue
        if dec < 0 or dec > Decimal("10000"):
            quarantine.append(
                {"entity": "fare_attr", "id": fid, "reason": f"out_of_bounds_fare_price:{raw_price}"}
            )
            continue
        fare_attrs[fid] = int((dec * 100).quantize(Decimal("1")))

    # Map fare_rules deterministically (lowest standard fare on collision; split TRAM vs FERRY metrics)
    fare_stage_map: dict[tuple[str, int, int, str], tuple[int, str]] = {}
    fare_rule_collisions = 0
    direction_skipped_fare_rules = 0
    by_op: dict[str, dict[str, Any]] = {
        op: {
            "fare_rules_total": 0,
            "fare_rules_matched": 0,
            "fare_rules_dir_skipped": 0,
            "fare_rules_unmapped": 0,
            "fare_rule_collisions": 0,
            "direction_skipped_pairs": 0,
        }
        for op in ("TRAM", "FERRY")
    }
    for fr in accepted_fare_rules:
        rid = fr.get("route_id", "").strip()
        fid = fr.get("fare_id", "").strip()
        meta = accepted_routes[rid]
        op = meta["agency_id"]
        op_stats = by_op.setdefault(
            op,
            {
                "fare_rules_total": 0,
                "fare_rules_matched": 0,
                "fare_rules_dir_skipped": 0,
                "fare_rules_unmapped": 0,
                "fare_rule_collisions": 0,
                "direction_skipped_pairs": 0,
            },
        )
        op_stats["fare_rules_total"] += 1
        if not fid or fid not in fare_attrs:
            op_stats["fare_rules_unmapped"] += 1
            quarantine.append(
                {"entity": "fare_rule", "id": f"{rid}:{fid}", "reason": "missing_or_unknown_fare_id"}
            )
            continue
        cents = fare_attrs[fid]
        orig_id = fr.get("origin_id", "").strip()
        dest_id = fr.get("destination_id", "").strip()
        source_id = meta["source_id"]
        ruids = sorted(route_uids_by_route_id.get(rid, set()))
        matched_any_dir = False
        dir_skipped_this_rule = False
        for ruid in ruids:
            if ruid in tainted_routes or ruid not in max_seq_by_route:
                continue
            max_seq = max_seq_by_route[ruid]
            if not orig_id and not dest_id:
                from_seq, to_seq = 1, max_seq
            else:
                from_seq = seq_by_route_stop.get((ruid, orig_id)) if orig_id else 1
                to_seq = seq_by_route_stop.get((ruid, dest_id)) if dest_id else max_seq
                if from_seq is None or to_seq is None:
                    continue
                if from_seq > to_seq:
                    direction_skipped_fare_rules += 1
                    op_stats["direction_skipped_pairs"] += 1
                    dir_skipped_this_rule = True
                    continue
            matched_any_dir = True
            key = (ruid, from_seq, to_seq, "ALL")
            if key in fare_stage_map:
                fare_rule_collisions += 1
                op_stats["fare_rule_collisions"] += 1
                if cents < fare_stage_map[key][0]:
                    fare_stage_map[key] = (cents, source_id)
            else:
                fare_stage_map[key] = (cents, source_id)
        if matched_any_dir:
            op_stats["fare_rules_matched"] += 1
        elif dir_skipped_this_rule:
            op_stats["fare_rules_dir_skipped"] += 1
        else:
            op_stats["fare_rules_unmapped"] += 1
            if orig_id or dest_id:
                quarantine.append(
                    {
                        "entity": "fare_rule",
                        "id": f"{rid}:{fid}:{orig_id}->{dest_id}",
                        "reason": "unmapped_fare_zone",
                    }
                )

    fare_stage_rows = [
        (ruid, from_seq, to_seq, dt, cents, None, source_id, None, None)
        for (ruid, from_seq, to_seq, dt), (cents, source_id) in sorted(fare_stage_map.items())
    ]
    if fare_stage_rows:
        conn.executemany(
            """
            INSERT OR REPLACE INTO fare_stage (
                route_uid, from_seq, to_seq, day_type, fare_full_cents, fare_half_cents,
                source_id, concession_eligible, bbi_group
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            fare_stage_rows,
        )

    # Populate first_last per day-class (WEEKDAY / SATURDAY / SUNDAY) so mixed
    # services like Mon-Sat emit BOTH WEEKDAY and SATURDAY rows instead of losing Sat.
    service_day_types: dict[str, list[str]] = {}
    for cal in _read_csv(gtfs_en_dir / "calendar.txt"):
        sid = cal.get("service_id", "").strip()
        if not sid:
            continue
        wk = any(cal.get(d, "").strip() == "1" for d in ("monday", "tuesday", "wednesday", "thursday", "friday"))
        sat = cal.get("saturday", "").strip() == "1"
        sun = cal.get("sunday", "").strip() == "1"
        dts: list[str] = []
        if wk:
            dts.append("WEEKDAY")
        if sat:
            dts.append("SATURDAY")
        if sun:
            dts.append("SUNDAY")
        service_day_types[sid] = dts if dts else ["ALL"]

    trip_service: dict[str, str] = {
        t.get("trip_id", "").strip(): t.get("service_id", "").strip()
        for t in trips_en
        if t.get("route_id", "").strip() in accepted_routes
    }
    def _sec_to_hhmm(sec: int) -> str:
        hh = sec // 3600
        mm = (sec % 3600) // 60
        return f"{hh:02d}:{mm:02d}"

    first_last_bounds: dict[tuple[str, str], list[tuple[int, str]]] = {}
    ferry_departures: dict[tuple[str, str], set[str]] = defaultdict(set)

    def _update_first_last(key: tuple[str, str], raw_t: str) -> None:
        t_sec = _parse_gtfs_time_sec(raw_t)
        if t_sec is None:
            return
        if key not in first_last_bounds:
            first_last_bounds[key] = [(t_sec, raw_t), (t_sec, raw_t)]
        else:
            if t_sec < first_last_bounds[key][0][0]:
                first_last_bounds[key][0] = (t_sec, raw_t)
            if t_sec > first_last_bounds[key][1][0]:
                first_last_bounds[key][1] = (t_sec, raw_t)

    for st in stop_times_en:
        tid = st.get("trip_id", "").strip()
        if tid not in trip_to_route_uid:
            continue
        ruid, _ = trip_to_route_uid[tid]
        if ruid in tainted_routes:
            continue
        dep = (st.get("departure_time") or st.get("arrival_time") or "").strip()
        if not dep:
            continue
        seq_raw = st.get("stop_sequence", "").strip()
        if seq_raw != "1":
            continue
        dep_sec = _parse_gtfs_time_sec(dep)
        dep_hhmm = _sec_to_hhmm(dep_sec) if dep_sec is not None else (dep[:5] if len(dep) >= 5 and dep[2] == ":" else dep)
        for dt in service_day_types.get(trip_service.get(tid, ""), ["ALL"]):
            key = (ruid, dt)
            _update_first_last(key, dep)
            if ruid.startswith("FERRY:") and dep_hhmm:
                ferry_departures[key].add(dep_hhmm)

    # Also incorporate frequencies.txt start_time / end_time into first_last (fixes frequency-based
    # TRAM/FERRY routes like TRAM 4003 whose stop_times only record the band start, not end_time)
    # and expand periodic ferry frequency bands into discrete sailing clocks for route_departure.
    for fr in _read_csv(gtfs_en_dir / "frequencies.txt"):
        tid = fr.get("trip_id", "").strip()
        if tid not in trip_to_route_uid:
            continue
        ruid, _ = trip_to_route_uid[tid]
        if ruid in tainted_routes:
            continue
        start_t = (fr.get("start_time") or "").strip()
        end_t = (fr.get("end_time") or "").strip()
        s_sec = _parse_gtfs_time_sec(start_t)
        e_sec = _parse_gtfs_time_sec(end_t)
        hw_raw = (fr.get("headway_secs") or "").strip()
        try:
            hw_sec = int(hw_raw) if hw_raw else 0
        except ValueError:
            hw_sec = 0
        for dt in service_day_types.get(trip_service.get(tid, ""), ["ALL"]):
            key = (ruid, dt)
            if start_t:
                _update_first_last(key, start_t)
            if end_t:
                _update_first_last(key, end_t)
            if ruid.startswith("FERRY:") and s_sec is not None and e_sec is not None and hw_sec >= 300:
                t_cur = s_sec
                steps = 0
                while t_cur <= e_sec and steps < 200:
                    ferry_departures[key].add(_sec_to_hhmm(t_cur))
                    t_cur += hw_sec
                    steps += 1

    first_last_rows = [
        (ruid, dt, bounds[0][1], bounds[1][1])
        for (ruid, dt), bounds in sorted(first_last_bounds.items())
    ]
    if first_last_rows:
        conn.executemany(
            """
            INSERT OR REPLACE INTO first_last (
                route_uid, day_type, first_time, last_time
            ) VALUES (?, ?, ?, ?)
            """,
            first_last_rows,
        )

    # Populate additive `route_departure` for fixed-clock & frequency-expanded FERRY routes.
    has_rd_tbl = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'route_departure' LIMIT 1"
    ).fetchone()
    if has_rd_tbl and ferry_departures:
        rd_rows = [
            (ruid, dt, dep_hhmm, None)
            for (ruid, dt), times in sorted(ferry_departures.items())
            for dep_hhmm in sorted(times)
        ]
        conn.executemany(
            """
            INSERT OR REPLACE INTO route_departure (
                route_uid, day_type, dep_time, notes
            ) VALUES (?, ?, ?, ?)
            """,
            rd_rows,
        )

    conn.commit()

    # Per-operator directed route fare coverage & sched_offset_sec coverage
    routes_with_fare = {ruid for (ruid, _, _, _) in fare_stage_map}
    for op in sorted(by_op.keys()):
        op_ruids = sorted(ruid for ruid in route_rows if ruid.startswith(f"{op}:"))
        missing_fare = [ruid for ruid in op_ruids if ruid not in routes_with_fare]
        op_fs = sum(1 for (ruid, _, _, _) in fare_stage_map if ruid.startswith(f"{op}:"))
        op_rs_total = sum(1 for r in rs_rows if r[0].startswith(f"{op}:"))
        op_rs_with_off = sum(1 for r in rs_rows if r[0].startswith(f"{op}:") and r[4] is not None)
        by_op[op].update(
            {
                "directed_routes_total": len(op_ruids),
                "directed_routes_with_fare": len(op_ruids) - len(missing_fare),
                "directed_routes_missing_fare": missing_fare,
                "fare_stage_rows": op_fs,
                "route_stop_rows": op_rs_total,
                "route_stop_with_sched_offset": op_rs_with_off,
            }
        )

    table_counts = {
        tbl: conn.execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0]
        for tbl in ("route", "stop", "route_stop", "fare_stage", "first_last", "source_provenance")
    }
    return {
        "operator_route_counts": dict(sorted(operator_route_counts.items())),
        "table_counts": table_counts,
        "fare_rule_collisions": fare_rule_collisions,
        "direction_skipped_fare_rules": direction_skipped_fare_rules,
        "by_operator": by_op,
        "quarantine": quarantine,
    }


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Parse static-only TRAM/FERRY routes from TD GTFS EN/TC fixtures."
    )
    parser.add_argument(
        "--fixture-summary",
        action="store_true",
        help="Load TRAM/FERRY fixtures into in-memory SQLite and print JSON counts and quarantine list.",
    )
    args = parser.parse_args()
    if args.fixture_summary:
        conn = sqlite3.connect(":memory:")
        report = load_tram_ferry_to_sqlite(conn)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        conn.close()


if __name__ == "__main__":
    main()

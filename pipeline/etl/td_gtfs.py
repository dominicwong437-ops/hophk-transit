"""TD GTFS ETL parser (td_gtfs_en + td_gtfs_tc) into HopHK canonical DDL v1.

Enforces:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml.
- Agency allowlist: KMB, LWB, CTB, GMB, NLB, TRAM, FERRY, LRTFeeder.
- Joint-op agencies: KMB+CTB, LWB+CTB (is_joint_op=1, no double-count).
- Excluded agencies quarantined: DB, XB, PI, PTRAM.
- Unknown agency or unknown direction_id/bound quarantined.
- Raw fare_rules (884k rows in production) is NOT imported into SQLite;
  only derivable fare_stage coverage and gaps are reported via summary mode.
"""

from __future__ import annotations

import argparse
import csv
import json
import sqlite3
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_REGISTER_PATH = REPO_ROOT / "pipeline" / "source_register.yaml"
DEFAULT_DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"
DEFAULT_EN_DIR = REPO_ROOT / "pipeline" / "fixtures" / "gtfs_en"
DEFAULT_TC_DIR = REPO_ROOT / "pipeline" / "fixtures" / "gtfs_tc"

SINGLE_ALLOWLIST = frozenset(
    {"KMB", "LWB", "CTB", "GMB", "NLB", "TRAM", "FERRY", "LRTFeeder"}
)
JOINT_ALLOWLIST = frozenset({"KMB+CTB", "LWB+CTB"})
ALLOWLIST_AGENCIES = SINGLE_ALLOWLIST | JOINT_ALLOWLIST
EXCLUDED_AGENCIES = frozenset({"DB", "XB", "PI", "PTRAM"})

VALID_DIRECTION_TO_BOUND = {
    "0": "O",
    "1": "I",
}

AGENCY_TO_MODE = {
    "TRAM": "TRAM",
    "FERRY": "FERRY",
}


def load_tier_a_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    """Load source register entries where licence_tier == 'A'."""
    entries = yaml.safe_load(register_path.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list of source entries")
    tier_a: dict[str, dict[str, Any]] = {}
    for entry in entries:
        if entry.get("licence_tier") == "A":
            tier_a[str(entry["source_id"])] = entry
    return tier_a


def require_tier_a_gtfs_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> None:
    """Ensure td_gtfs_en and td_gtfs_tc are explicitly Tier A."""
    tier_a = load_tier_a_sources(register_path)
    for sid in ("td_gtfs_en", "td_gtfs_tc"):
        if sid not in tier_a:
            raise PermissionError(f"Source {sid} is not licence_tier == 'A' in {register_path}")


def _read_csv(path: Path) -> list[dict[str, str]]:
    if not path.exists():
        return []
    with path.open("r", encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def _split_long_name(long_name: str) -> tuple[str, str]:
    if " - " in long_name:
        orig, dest = long_name.split(" - ", 1)
        return orig.strip(), dest.strip()
    return long_name.strip(), ""


def _mode_for_agency(agency_id: str) -> str:
    return AGENCY_TO_MODE.get(agency_id, "BUS")


def _numeric_route_id_key(route_id: str) -> tuple[int, str]:
    s = route_id.strip()
    if s.isdigit():
        return (int(s), s)
    return (10**12, s)


def load_gtfs_canonical_route_lookup(
    gtfs_en_dir: Path,
    allowed_agencies: frozenset[str],
) -> tuple[dict[str, tuple[str, str]], set[str], dict[str, list[dict[str, Any]]]]:
    """Deterministically resolve `route_short_name -> (agency_id, canonical_gtfs_id)`.

    Fixes the last-row-wins overwrite bug where a single-bound short-working / peak
    GTFS `route_id` (e.g. KMB 67M `1000742` or KMB 40 `8328`) clobbered the canonical
    two-way main `route_id` (e.g. `1207`).

    Scoring preference per `(agency_id, route_short_name)`:
      1. Serves BOTH bounds (`1` and `2`) in `trips.txt` / `fare_rules.txt`
      2. Higher distinct bound count in `fare_rules.txt`
      3. Higher distinct bound count in `trips.txt`
      4. Higher trip count in `trips.txt`
      5. Lowest numeric `route_id` (canonical TD GTFS base route ID)
    """
    routes_path = gtfs_en_dir / "routes.txt"
    if not routes_path.exists():
        return {}, set(), {}

    candidates_by_code: dict[str, dict[str, list[dict[str, Any]]]] = defaultdict(
        lambda: defaultdict(list)
    )
    valid_rids: set[str] = set()
    with routes_path.open("r", encoding="utf-8-sig", newline="") as f:
        for row in csv.DictReader(f):
            agency_id = (row.get("agency_id") or "").strip()
            if agency_id not in allowed_agencies:
                continue
            code = (row.get("route_short_name") or "").strip().upper()
            gtfs_id = (row.get("route_id") or "").strip()
            if not code or not gtfs_id:
                continue
            valid_rids.add(gtfs_id)
            candidates_by_code[code][agency_id].append(
                {
                    "route_id": gtfs_id,
                    "agency_id": agency_id,
                    "route_long_name": (row.get("route_long_name") or "").strip(),
                }
            )

    # Gather bound & trip counts only for candidate route_ids.
    trip_bounds: dict[str, set[str]] = defaultdict(set)
    trip_counts: Counter[str] = Counter()
    trips_path = gtfs_en_dir / "trips.txt"
    if trips_path.exists() and valid_rids:
        with trips_path.open("r", encoding="utf-8-sig", newline="") as f:
            for row in csv.DictReader(f):
                rid = (row.get("route_id") or "").strip()
                if rid not in valid_rids:
                    continue
                trip_counts[rid] += 1
                did = (row.get("direction_id") or "").strip()
                if did in ("0", "1"):
                    trip_bounds[rid].add("1" if did == "0" else "2")
                else:
                    tid = (row.get("trip_id") or "").strip()
                    parts = tid.split("-")
                    if len(parts) >= 2 and parts[0] == rid and parts[1] in ("1", "2"):
                        trip_bounds[rid].add(parts[1])

    fare_bounds: dict[str, set[str]] = defaultdict(set)
    fr_path = gtfs_en_dir / "fare_rules.txt"
    if fr_path.exists() and valid_rids:
        with fr_path.open("r", encoding="utf-8-sig", newline="") as f:
            for row in csv.DictReader(f):
                fid = (row.get("fare_id") or "").strip()
                parts = fid.split("-")
                if len(parts) == 4 and parts[0] in valid_rids and parts[1] in ("1", "2"):
                    fare_bounds[parts[0]].add(parts[1])

    def _rank_key(item: dict[str, Any]) -> tuple[int, int, int, int, int, tuple[int, str]]:
        rid = item["route_id"]
        tb = len(trip_bounds.get(rid, ()))
        fb = len(fare_bounds.get(rid, ()))
        both_trips = 1 if tb >= 2 else 0
        both_fares = 1 if fb >= 2 else 0
        # Sort descending on counts, ascending on numeric route_id.
        return (-both_trips, -both_fares, -fb, -tb, -trip_counts.get(rid, 0), _numeric_route_id_key(rid))

    lookup: dict[str, tuple[str, str]] = {}
    collisions: set[str] = set()
    all_candidates: dict[str, list[dict[str, Any]]] = {}
    for code, agency_map in candidates_by_code.items():
        if len(agency_map) > 1:
            collisions.add(code)
            continue
        agency_id, items = next(iter(agency_map.items()))
        # Deduplicate route_id preserving metadata
        dedup: dict[str, dict[str, Any]] = {}
        for it in items:
            dedup.setdefault(it["route_id"], it)
        ranked = sorted(dedup.values(), key=_rank_key)
        for it in ranked:
            it["trip_bounds"] = sorted(trip_bounds.get(it["route_id"], ()))
            it["fare_bounds"] = sorted(fare_bounds.get(it["route_id"], ()))
            it["trip_count"] = trip_counts.get(it["route_id"], 0)
        lookup[code] = (agency_id, ranked[0]["route_id"])
        all_candidates[code] = ranked
    return lookup, collisions, all_candidates


def load_gtfs_to_sqlite(
    conn: sqlite3.Connection,
    gtfs_en_dir: Path = DEFAULT_EN_DIR,
    gtfs_tc_dir: Path = DEFAULT_TC_DIR,
    register_path: Path = DEFAULT_REGISTER_PATH,
    ddl_path: Path = DEFAULT_DDL_PATH,
) -> dict[str, Any]:
    """Parse trimmed/full TD GTFS EN + TC directories into canonical DDL tables.

    Returns a report dict containing per-agency counts, table row counts,
    quarantine list, and fare_stage coverage/gap summary (without importing fare_rules).
    """
    require_tier_a_gtfs_sources(register_path)
    conn.executescript(ddl_path.read_text(encoding="utf-8"))

    routes_en = _read_csv(gtfs_en_dir / "routes.txt")
    routes_tc = {r["route_id"]: r for r in _read_csv(gtfs_tc_dir / "routes.txt")}
    stops_en = _read_csv(gtfs_en_dir / "stops.txt")
    stops_tc = {s["stop_id"]: s for s in _read_csv(gtfs_tc_dir / "stops.txt")}
    calendar_rows = _read_csv(gtfs_en_dir / "calendar.txt")
    calendar_date_rows = _read_csv(gtfs_en_dir / "calendar_dates.txt")
    trips_rows = _read_csv(gtfs_en_dir / "trips.txt")
    stop_times_rows = _read_csv(gtfs_en_dir / "stop_times.txt")
    frequency_rows = _read_csv(gtfs_en_dir / "frequencies.txt")
    fare_rules_rows = _read_csv(gtfs_en_dir / "fare_rules.txt")

    quarantine: list[dict[str, str]] = []
    accepted_routes: dict[str, dict[str, Any]] = {}
    agency_route_counts: Counter[str] = Counter()

    for r in routes_en:
        route_id = r["route_id"].strip()
        agency_id = r["agency_id"].strip()
        if agency_id in EXCLUDED_AGENCIES:
            quarantine.append(
                {
                    "entity": "route",
                    "id": route_id,
                    "agency_id": agency_id,
                    "reason": "excluded_agency",
                }
            )
            continue
        if agency_id not in ALLOWLIST_AGENCIES:
            quarantine.append(
                {
                    "entity": "route",
                    "id": route_id,
                    "agency_id": agency_id,
                    "reason": "unknown_agency",
                }
            )
            continue

        is_joint = 1 if agency_id in JOINT_ALLOWLIST else 0
        orig_en, dest_en = _split_long_name(r.get("route_long_name", ""))
        tc_row = routes_tc.get(route_id, {})
        orig_zh, dest_zh = _split_long_name(tc_row.get("route_long_name", ""))

        raw_short = r.get("route_short_name", "").strip()
        route_code = (raw_short or route_id) if agency_id in ("TRAM", "FERRY") else raw_short

        accepted_routes[route_id] = {
            "route_id": route_id,
            "agency_id": agency_id,
            "mode": _mode_for_agency(agency_id),
            "route_code": route_code,
            "is_joint_op": is_joint,
            "orig_en": orig_en,
            "dest_en": dest_en,
            "orig_zh": orig_zh,
            "dest_zh": dest_zh,
        }
        agency_route_counts[agency_id] += 1

    # Map valid trips for accepted routes; quarantine unknown bounds.
    trip_info: dict[str, dict[str, str]] = {}
    route_uid_by_route_id: dict[str, set[str]] = defaultdict(set)
    route_rows_to_insert: dict[str, tuple[Any, ...]] = {}

    def _resolve_gtfs_bound(route_id: str, trip_id: str, direction_id: str) -> str | None:
        if direction_id:
            return VALID_DIRECTION_TO_BOUND.get(direction_id)
        # Live TD GTFS omits direction_id; trip_id deterministically encodes <route_id>-<1|2>-<service_id>-<time>.
        parts = trip_id.split("-")
        if len(parts) >= 2 and parts[0] == route_id and parts[1] in ("1", "2"):
            return "O" if parts[1] == "1" else "I"
        return None

    # Pre-score candidate route_ids per (agency_id, route_code) so secondary peak/short-working
    # GTFS route_ids never clobber the canonical two-way main route_uid's gtfs_id or frequencies.
    _rid_bounds: dict[str, set[str]] = defaultdict(set)
    _rid_trips: Counter[str] = Counter()
    for t in trips_rows:
        rid = t["route_id"].strip()
        if rid not in accepted_routes:
            continue
        b = _resolve_gtfs_bound(rid, t["trip_id"].strip(), (t.get("direction_id") or "").strip())
        if b is not None:
            _rid_bounds[rid].add(b)
            _rid_trips[rid] += 1

    _canonical_rid_for_uid: dict[str, str] = {}
    for t in trips_rows:
        rid = t["route_id"].strip()
        if rid not in accepted_routes:
            continue
        b = _resolve_gtfs_bound(rid, t["trip_id"].strip(), (t.get("direction_id") or "").strip())
        if b is None:
            continue
        meta = accepted_routes[rid]
        svc_type = str(rid) if meta["agency_id"] == "GMB" else "1"
        ruid = f"{meta['agency_id']}:{meta['route_code']}:{b}:{svc_type}"
        prev = _canonical_rid_for_uid.get(ruid)
        if prev is None:
            _canonical_rid_for_uid[ruid] = rid
        elif prev != rid:
            # Prefer route_id serving both bounds, then higher trip count, then lower numeric ID.
            prev_key = (-(1 if len(_rid_bounds[prev]) >= 2 else 0), -len(_rid_bounds[prev]), -_rid_trips[prev], _numeric_route_id_key(prev))
            curr_key = (-(1 if len(_rid_bounds[rid]) >= 2 else 0), -len(_rid_bounds[rid]), -_rid_trips[rid], _numeric_route_id_key(rid))
            if curr_key < prev_key:
                _canonical_rid_for_uid[ruid] = rid

    for t in trips_rows:
        route_id = t["route_id"].strip()
        trip_id = t["trip_id"].strip()
        service_id = t["service_id"].strip()
        direction_id = (t.get("direction_id") or "").strip()

        if route_id not in accepted_routes:
            continue
        bound = _resolve_gtfs_bound(route_id, trip_id, direction_id)
        if bound is None:
            quarantine.append(
                {
                    "entity": "trip",
                    "id": trip_id,
                    "agency_id": accepted_routes[route_id]["agency_id"],
                    "reason": f"unknown_bound:{direction_id}",
                }
            )
            continue

        meta = accepted_routes[route_id]
        # Canonical route_uid shared with operator ETLs (GMB uses svc_type=route_id
        # to match GMB API route_id 1:1; other agencies use svc_type="1").
        svc_type = str(route_id) if meta["agency_id"] == "GMB" else "1"
        route_uid = f"{meta['agency_id']}:{meta['route_code']}:{bound}:{svc_type}"
        # Skip secondary non-canonical GTFS route_ids colliding on the same svc_type="1" route_uid.
        if _canonical_rid_for_uid.get(route_uid) != route_id:
            continue
        trip_info[trip_id] = {
            "route_id": route_id,
            "route_uid": route_uid,
            "service_id": service_id,
            "bound": bound,
        }
        route_uid_by_route_id[route_id].add(route_uid)
        route_rows_to_insert[route_uid] = (
            route_uid,
            meta["agency_id"],
            meta["mode"],
            meta["route_code"],
            bound,
            svc_type,
            meta["is_joint_op"],
            meta["orig_zh"],
            meta["orig_en"],
            meta["dest_zh"],
            meta["dest_en"],
            route_id,
            1,
            None,
            None,
            "td_gtfs_en+td_gtfs_tc",
        )

    conn.executemany(
        """
        INSERT OR REPLACE INTO route (
            route_uid, operator, mode, route_code, bound, svc_type, is_joint_op,
            orig_zh, orig_en, dest_zh, dest_en, gtfs_id, active, start_date, end_date, source_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        list(route_rows_to_insert.values()),
    )

    # Stops
    stops_to_insert: list[tuple[Any, ...]] = []
    valid_stop_uids: set[str] = set()
    for s in stops_en:
        sid = s["stop_id"].strip()
        stop_uid = f"gtfs:{sid}"
        valid_stop_uids.add(stop_uid)
        tc_s = stops_tc.get(sid, {})
        stops_to_insert.append(
            (
                stop_uid,
                "TD_GTFS",
                "MULTI",
                sid,
                tc_s.get("stop_name", "").strip(),
                s.get("stop_name", "").strip(),
                float(s["stop_lat"]) if s.get("stop_lat") else None,
                float(s["stop_lon"]) if s.get("stop_lon") else None,
                1,
                "td_gtfs_en+td_gtfs_tc",
                "td_gtfs",
            )
        )
    conn.executemany(
        """
        INSERT OR REPLACE INTO stop (
            stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        stops_to_insert,
    )

    # route_stop (first canonical trip per route_uid) + first_last across all trips
    first_trip_for_route: dict[str, str] = {}
    stop_times_by_route_uid: dict[str, list[tuple[int, str]]] = defaultdict(list)
    first_last_times: dict[str, list[str]] = defaultdict(list)
    for st in stop_times_rows:
        trip_id = st["trip_id"].strip()
        if trip_id not in trip_info:
            continue
        stop_uid = f"gtfs:{st['stop_id'].strip()}"
        if stop_uid not in valid_stop_uids:
            continue
        route_uid = trip_info[trip_id]["route_uid"]
        arr = st.get("arrival_time", "").strip()
        dep = st.get("departure_time", "").strip()
        if dep:
            first_last_times[route_uid].append(dep)
        elif arr:
            first_last_times[route_uid].append(arr)
        chosen = first_trip_for_route.setdefault(route_uid, trip_id)
        if trip_id == chosen:
            seq = int(st["stop_sequence"])
            stop_times_by_route_uid[route_uid].append((seq, stop_uid))

    route_stop_rows: dict[tuple[str, int], tuple[str, int, str, int]] = {}
    for route_uid, items in stop_times_by_route_uid.items():
        items_sorted = sorted(items, key=lambda x: x[0])
        for idx, (_seq, stop_uid) in enumerate(items_sorted, start=1):
            route_stop_rows[(route_uid, idx)] = (route_uid, idx, stop_uid, 0)

    conn.executemany(
        "INSERT OR REPLACE INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES (?, ?, ?, ?)",
        list(route_stop_rows.values()),
    )

    # service_calendar
    cal_by_id = {c["service_id"].strip(): c for c in calendar_rows}
    service_cal_rows: dict[tuple[str, str], tuple[Any, ...]] = {}
    for info in trip_info.values():
        sid = info["service_id"]
        c = cal_by_id.get(sid)
        if not c:
            continue
        service_cal_rows[(info["route_uid"], sid)] = (
            info["route_uid"],
            sid,
            int(c.get("monday", 0)),
            int(c.get("tuesday", 0)),
            int(c.get("wednesday", 0)),
            int(c.get("thursday", 0)),
            int(c.get("friday", 0)),
            int(c.get("saturday", 0)),
            int(c.get("sunday", 0)),
            0,
            c.get("start_date", ""),
            c.get("end_date", ""),
            "",
        )
    conn.executemany(
        """
        INSERT OR REPLACE INTO service_calendar (
            route_uid, service_id, mon, tue, wed, thu, fri, sat, sun, ph, start_date, end_date, special_tag
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        list(service_cal_rows.values()),
    )

    # calendar_date
    cal_date_rows = [
        (cd["service_id"].strip(), cd["date"].strip(), int(cd["exception_type"]))
        for cd in calendar_date_rows
    ]
    conn.executemany(
        "INSERT OR REPLACE INTO calendar_date (service_id, date, exception_type) VALUES (?, ?, ?)",
        cal_date_rows,
    )

    # frequency
    freq_rows: dict[tuple[str, str, str], tuple[Any, ...]] = {}
    for fr in frequency_rows:
        trip_id = fr["trip_id"].strip()
        if trip_id not in trip_info:
            continue
        info = trip_info[trip_id]
        st_time = fr["start_time"].strip()
        en_time = fr["end_time"].strip()
        key = (info["route_uid"], info["service_id"], st_time)
        freq_rows[key] = (
            info["route_uid"],
            info["service_id"],
            st_time,
            en_time,
            int(fr["headway_secs"]),
        )
        if st_time:
            first_last_times[info["route_uid"]].append(st_time)
        if en_time:
            first_last_times[info["route_uid"]].append(en_time)
    conn.executemany(
        """
        INSERT OR REPLACE INTO frequency (route_uid, service_id, start_time, end_time, headway_sec)
        VALUES (?, ?, ?, ?, ?)
        """,
        list(freq_rows.values()),
    )

    # first_last (ALL day_type summary from stop_times + frequencies)
    def _gtfs_hms_key(t: str) -> tuple[int, str]:
        parts = t.split(":")
        if len(parts) == 3 and all(p.isdigit() for p in parts):
            return (int(parts[0]) * 3600 + int(parts[1]) * 60 + int(parts[2]), t)
        return (1 << 30, t)

    fl_rows: list[tuple[str, str, str, str]] = []
    for route_uid, times in first_last_times.items():
        if not times:
            continue
        fl_rows.append((route_uid, "ALL", min(times, key=_gtfs_hms_key), max(times, key=_gtfs_hms_key)))
    conn.executemany(
        "INSERT OR REPLACE INTO first_last (route_uid, day_type, first_time, last_time) VALUES (?, ?, ?, ?)",
        fl_rows,
    )

    conn.commit()

    # Summarize fare_stage coverage/gaps by agency WITHOUT importing raw fare_rules.
    fare_route_ids = {r["route_id"].strip() for r in fare_rules_rows if r.get("route_id")}
    fare_coverage: dict[str, dict[str, int]] = {}
    for agency_id in sorted(ALLOWLIST_AGENCIES):
        agency_rids = [rid for rid, m in accepted_routes.items() if m["agency_id"] == agency_id]
        covered = sum(1 for rid in agency_rids if rid in fare_route_ids)
        total = len(agency_rids)
        fare_coverage[agency_id] = {
            "routes_total": total,
            "routes_with_fare_rules": covered,
            "routes_missing_fare_rules": total - covered,
        }

    table_counts = {
        tbl: conn.execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0]
        for tbl in (
            "route",
            "stop",
            "route_stop",
            "service_calendar",
            "calendar_date",
            "frequency",
            "first_last",
            "fare_stage",
        )
    }

    return {
        "agency_route_counts": dict(sorted(agency_route_counts.items())),
        "table_counts": table_counts,
        "quarantine": quarantine,
        "fare_rules_imported": False,
        "fare_stage_summary": fare_coverage,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Parse TD GTFS fixtures into HopHK canonical DDL.")
    parser.add_argument(
        "--fixture-summary",
        action="store_true",
        help="Load EN/TC fixtures into in-memory SQLite and print counts, quarantine list, and fare_stage coverage.",
    )
    args = parser.parse_args()
    if args.fixture_summary:
        conn = sqlite3.connect(":memory:")
        report = load_gtfs_to_sqlite(conn)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        conn.close()


if __name__ == "__main__":
    main()

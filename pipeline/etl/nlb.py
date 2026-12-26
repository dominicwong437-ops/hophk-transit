"""NLB static ETL parser into HopHK canonical DDL v1.

Enforces:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml for
  nlb_route, nlb_stop.
- Canonical route_uid = "NLB:{route_code}:{bound}:1",
  stop_uid = "NLB:{stop_id}", has_eta = 1.
- Accepts only valid bounds ("O"/"I"); quarantines unknown bound or orphan stop_id.
- Strict route_stop.seq validation: original seq must be ASCII-digit ints
  forming contiguous 1..N per route_uid (rejects bool/float/'²'/gaps/dups).
- Stop coordinate validation: 22.1 <= lat <= 22.6, 113.8 <= lon <= 114.5.
- Parses fare / fareHoliday into fare_stage with source_id='nlb_stop' and
  concession_eligible=NULL.
- Records source_provenance rows with raw SHA-256 hashes.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sqlite3
from collections import Counter, defaultdict
from datetime import datetime, timezone
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Any

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_REGISTER_PATH = REPO_ROOT / "pipeline" / "source_register.yaml"
DEFAULT_DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"
DEFAULT_NLB_DIR = REPO_ROOT / "pipeline" / "fixtures" / "nlb"

REQUIRED_SOURCES = ("nlb_route", "nlb_stop")
VALID_BOUNDS = frozenset({"O", "I"})

HK_LAT_MIN, HK_LAT_MAX = 22.1, 22.6
HK_LON_MIN, HK_LON_MAX = 113.8, 114.5


def load_tier_a_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    entries = yaml.safe_load(register_path.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list of source entries")
    return {str(e["source_id"]): e for e in entries if e.get("licence_tier") == "A"}


def require_tier_a_nlb_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    tier_a = load_tier_a_sources(register_path)
    for sid in REQUIRED_SOURCES:
        if sid not in tier_a:
            raise PermissionError(f"Source {sid} is not licence_tier == 'A' in {register_path}")
    return {sid: tier_a[sid] for sid in REQUIRED_SOURCES}


def _sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _parse_hk_coord(lat_raw: Any, lon_raw: Any) -> tuple[float, float] | None:
    try:
        lat = float(lat_raw)
        lon = float(lon_raw)
    except (TypeError, ValueError):
        return None
    if not (HK_LAT_MIN <= lat <= HK_LAT_MAX and HK_LON_MIN <= lon <= HK_LON_MAX):
        return None
    return lat, lon


def _parse_strict_seq(raw_seq: Any) -> int | None:
    if isinstance(raw_seq, int) and not isinstance(raw_seq, bool):
        return raw_seq
    if isinstance(raw_seq, str):
        s = raw_seq.strip()
        if s and s.isascii() and s.isdigit():
            return int(s)
    return None


MAX_FARE_CENTS = 100_000


def _parse_cents(raw_fare: Any) -> tuple[int | None, bool]:
    """Return (cents, ok).

    Missing/blank fares return (None, True).
    Invalid fares (bool, NaN, Infinity, negative, sub-cent, > MAX_FARE_CENTS)
    return (None, False).
    """
    if raw_fare is None or raw_fare == "":
        return None, True
    if isinstance(raw_fare, bool):
        return None, False
    try:
        val = Decimal(str(raw_fare).strip())
    except (InvalidOperation, ValueError):
        return None, False
    if not val.is_finite() or val < 0:
        return None, False
    scaled = val * 100
    if scaled != scaled.to_integral_value() or scaled > MAX_FARE_CENTS:
        return None, False
    return int(scaled), True


def _split_route_name(name: str) -> tuple[str, str]:
    if ">" in name:
        parts = name.split(">", 1)
        return parts[0].strip(), parts[1].strip()
    return name.strip(), ""


def load_nlb_to_sqlite(
    conn: sqlite3.Connection,
    nlb_dir: Path = DEFAULT_NLB_DIR,
    register_path: Path = DEFAULT_REGISTER_PATH,
    ddl_path: Path = DEFAULT_DDL_PATH,
) -> dict[str, Any]:
    """Load trimmed/full NLB JSON into canonical DDL tables."""
    sources = require_tier_a_nlb_sources(register_path)
    conn.executescript(ddl_path.read_text(encoding="utf-8"))

    routes_path = nlb_dir / "routes.json"
    stops_path = nlb_dir / "stops.json"

    routes_data = json.loads(routes_path.read_text(encoding="utf-8")).get("routes", [])
    stops_payload = json.loads(stops_path.read_text(encoding="utf-8"))
    # Support either {"routeStops": {routeId: [...]}} or {"stops": [...]}
    stops_by_route: dict[str, list[dict[str, Any]]] = {}
    if isinstance(stops_payload, dict) and "routeStops" in stops_payload:
        stops_by_route = {str(k): v for k, v in stops_payload["routeStops"].items()}
    elif isinstance(stops_payload, dict) and "stops" in stops_payload:
        stops_by_route = {"": stops_payload["stops"]}

    fetched_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    file_by_source = {
        "nlb_route": routes_path,
        "nlb_stop": stops_path,
    }
    prov_rows = [
        (
            sid,
            meta.get("operator", "NLB"),
            meta.get("licence_tier", "A"),
            meta.get("licence_url", ""),
            meta.get("checked_at", ""),
            fetched_at,
            _sha256_file(file_by_source[sid]),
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

    quarantine: list[dict[str, str]] = []
    operator_route_counts: Counter[str] = Counter()
    route_uid_by_id: dict[str, str] = {}
    route_rows: dict[str, tuple[Any, ...]] = {}

    for r in routes_data:
        nlb_route_id = str(r.get("routeId", "")).strip()
        code = str(r.get("routeNo", "")).strip().upper()
        bound_raw = r.get("bound")
        bound = str(bound_raw if bound_raw is not None else "").strip().upper()

        if bound not in VALID_BOUNDS:
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{code}:{bound}",
                    "reason": f"unknown_bound:{bound}",
                }
            )
            continue

        svc_type = str(r.get("svc_type") or "1").strip() or "1"
        route_uid = f"NLB:{code}:{bound}:{svc_type}"
        if nlb_route_id:
            route_uid_by_id[nlb_route_id] = route_uid

        orig_zh, dest_zh = _split_route_name(str(r.get("routeName_c", "")))
        orig_en, dest_en = _split_route_name(str(r.get("routeName_e", "")))

        if route_uid not in route_rows:
            operator_route_counts["NLB"] += 1

        route_rows[route_uid] = (
            route_uid,
            "NLB",
            "BUS",
            code,
            bound,
            svc_type,
            0,
            orig_zh,
            orig_en,
            dest_zh,
            dest_en,
            None,
            1,
            None,
            None,
            "nlb_route",
        )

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

    stop_rows: dict[str, tuple[Any, ...]] = {}
    valid_stop_uids: set[str] = set()
    grouped_rs: dict[str, list[tuple[Any, str, dict[str, Any]]]] = defaultdict(list)
    tainted_routes: set[str] = set()

    for nlb_route_id, stops_list in stops_by_route.items():
        route_uid = route_uid_by_id.get(nlb_route_id)
        if not route_uid:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": nlb_route_id,
                    "reason": "orphan_route",
                }
            )
            continue

        for s in stops_list:
            stop_id = str(s.get("stopId", "")).strip()
            coords = _parse_hk_coord(s.get("latitude"), s.get("longitude"))
            if coords is None:
                quarantine.append(
                    {
                        "entity": "stop",
                        "id": stop_id,
                        "reason": "invalid_or_out_of_hk_coords",
                    }
                )
                tainted_routes.add(route_uid)
                continue
            lat, lon = coords
            stop_uid = f"NLB:{stop_id}"
            valid_stop_uids.add(stop_uid)
            stop_rows[stop_uid] = (
                stop_uid,
                "NLB",
                "BUS",
                stop_id,
                str(s.get("stopName_c", "")).strip(),
                str(s.get("stopName_e", "")).strip(),
                lat,
                lon,
                1,
                "nlb_stop",
                "nlb_api",
            )
            grouped_rs[route_uid].append((s.get("seq"), stop_uid, s))

    conn.executemany(
        """
        INSERT INTO stop (
            stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
            coord_source = excluded.coord_source
        """,
        list(stop_rows.values()),
    )

    rs_rows: list[tuple[str, int, str, int]] = []
    fare_rows: list[tuple[Any, ...]] = []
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

        parsed_seqs: list[tuple[int, str, dict[str, Any]]] = []
        invalid = False
        for raw_seq, stop_uid, s in items:
            seq_int = _parse_strict_seq(raw_seq)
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
            parsed_seqs.append((seq_int, stop_uid, s))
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

        last_seq = sorted_items[-1][0]
        conn.execute("DELETE FROM route_stop WHERE route_uid = ?", (route_uid,))
        conn.execute("DELETE FROM fare_stage WHERE route_uid = ?", (route_uid,))
        for seq_int, stop_uid, s in sorted_items:
            rs_rows.append((route_uid, seq_int, stop_uid, 1))
            fare_cents, ok_wd = _parse_cents(s.get("fare"))
            if not ok_wd:
                quarantine.append(
                    {
                        "entity": "fare_stage",
                        "id": f"{route_uid}:{seq_int}:weekday",
                        "reason": f"invalid_fare:{s.get('fare')}",
                    }
                )
            elif fare_cents is not None:
                fare_rows.append(
                    (route_uid, seq_int, last_seq, "weekday", fare_cents, None, "nlb_stop", None, None)
                )
            fare_hol_cents, ok_hol = _parse_cents(s.get("fareHoliday"))
            if not ok_hol:
                quarantine.append(
                    {
                        "entity": "fare_stage",
                        "id": f"{route_uid}:{seq_int}:holiday",
                        "reason": f"invalid_fare:{s.get('fareHoliday')}",
                    }
                )
            elif fare_hol_cents is not None:
                fare_rows.append(
                    (route_uid, seq_int, last_seq, "holiday", fare_hol_cents, None, "nlb_stop", None, None)
                )

    conn.executemany(
        "INSERT OR REPLACE INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES (?, ?, ?, ?)",
        rs_rows,
    )
    conn.executemany(
        """
        INSERT OR REPLACE INTO fare_stage (
            route_uid, from_seq, to_seq, day_type, fare_full_cents, fare_half_cents,
            source_id, concession_eligible, bbi_group
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        fare_rows,
    )
    conn.commit()

    table_counts = {
        tbl: conn.execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0]
        for tbl in ("route", "stop", "route_stop", "fare_stage", "source_provenance")
    }
    return {
        "operator_route_counts": dict(sorted(operator_route_counts.items())),
        "table_counts": table_counts,
        "quarantine": quarantine,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Parse NLB JSON fixtures into HopHK canonical DDL.")
    parser.add_argument(
        "--fixture-summary",
        action="store_true",
        help="Load NLB fixtures into in-memory SQLite and print JSON counts and quarantine list.",
    )
    args = parser.parse_args()
    if args.fixture_summary:
        conn = sqlite3.connect(":memory:")
        report = load_nlb_to_sqlite(conn)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        conn.close()


if __name__ == "__main__":
    main()

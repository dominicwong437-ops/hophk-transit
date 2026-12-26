"""CTB static ETL parser into HopHK canonical DDL v1.

Enforces:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml for
  ctb_route, ctb_stop, ctb_route_stop.
- Detects joint-op KMB+CTB and LWB+CTB via TD GTFS routes.txt and sets
  is_joint_op=1 with no double-count against T3/T4.
- Canonical route_uid = "{operator}:{route_code}:{bound}:1",
  stop_uid = "CTB:{stop_code}", has_eta = 1.
- Accepts only valid bounds ("O"/"I"); quarantines unknown bound or orphan stop_id.
- Strict route_stop.seq validation: original seq must be ASCII-digit ints
  forming contiguous 1..N per route_uid (rejects bool/float/'²'/gaps/dups).
- Stop coordinate validation: 22.1 <= lat <= 22.6, 113.8 <= lon <= 114.5.
- Records source_provenance rows with raw SHA-256 hashes.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import sqlite3
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_REGISTER_PATH = REPO_ROOT / "pipeline" / "source_register.yaml"
DEFAULT_DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"
DEFAULT_CTB_DIR = REPO_ROOT / "pipeline" / "fixtures" / "ctb"
DEFAULT_GTFS_EN_DIR = REPO_ROOT / "pipeline" / "fixtures" / "gtfs_en"

REQUIRED_SOURCES = ("ctb_route", "ctb_stop", "ctb_route_stop")
VALID_BOUNDS = frozenset({"O", "I"})
CTB_FAMILY_AGENCIES = frozenset({"CTB", "KMB+CTB", "LWB+CTB"})
JOINT_AGENCIES = frozenset({"KMB+CTB", "LWB+CTB"})

HK_LAT_MIN, HK_LAT_MAX = 22.1, 22.6
HK_LON_MIN, HK_LON_MAX = 113.8, 114.5


def load_tier_a_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    entries = yaml.safe_load(register_path.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list of source entries")
    return {str(e["source_id"]): e for e in entries if e.get("licence_tier") == "A"}


def require_tier_a_ctb_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    tier_a = load_tier_a_sources(register_path)
    for sid in REQUIRED_SOURCES:
        if sid not in tier_a:
            raise PermissionError(f"Source {sid} is not licence_tier == 'A' in {register_path}")
    return {sid: tier_a[sid] for sid in REQUIRED_SOURCES}


def _sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _load_gtfs_agency_lookup(
    gtfs_en_dir: Path,
) -> tuple[dict[str, tuple[str, str]], set[str]]:
    candidates: dict[str, dict[str, str]] = defaultdict(dict)
    routes_path = gtfs_en_dir / "routes.txt"
    if routes_path.exists():
        with routes_path.open("r", encoding="utf-8-sig", newline="") as f:
            for row in csv.DictReader(f):
                agency_id = row.get("agency_id", "").strip()
                if agency_id not in CTB_FAMILY_AGENCIES:
                    continue
                code = row.get("route_short_name", "").strip().upper()
                gtfs_id = row.get("route_id", "").strip()
                if code:
                    candidates[code][agency_id] = gtfs_id

    lookup: dict[str, tuple[str, str]] = {}
    collisions: set[str] = set()
    for code, agency_map in candidates.items():
        if len(agency_map) > 1:
            collisions.add(code)
        else:
            agency_id, gtfs_id = next(iter(agency_map.items()))
            lookup[code] = (agency_id, gtfs_id)
    return lookup, collisions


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


def _normalize_bound(raw: Any) -> str:
    b = str(raw if raw is not None else "").strip().upper()
    if b in ("OUTBOUND", "O"):
        return "O"
    if b in ("INBOUND", "I"):
        return "I"
    return b


def load_ctb_to_sqlite(
    conn: sqlite3.Connection,
    ctb_dir: Path = DEFAULT_CTB_DIR,
    gtfs_en_dir: Path = DEFAULT_GTFS_EN_DIR,
    register_path: Path = DEFAULT_REGISTER_PATH,
    ddl_path: Path = DEFAULT_DDL_PATH,
) -> dict[str, Any]:
    """Load trimmed/full CTB JSON into canonical DDL tables."""
    sources = require_tier_a_ctb_sources(register_path)
    conn.executescript(ddl_path.read_text(encoding="utf-8"))

    routes_path = ctb_dir / "routes.json"
    stops_path = ctb_dir / "stops.json"
    route_stops_path = ctb_dir / "route_stops.json"

    routes_data = json.loads(routes_path.read_text(encoding="utf-8")).get("data", [])
    stops_data = json.loads(stops_path.read_text(encoding="utf-8")).get("data", [])
    route_stops_data = json.loads(route_stops_path.read_text(encoding="utf-8")).get("data", [])

    fetched_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    file_by_source = {
        "ctb_route": routes_path,
        "ctb_stop": stops_path,
        "ctb_route_stop": route_stops_path,
    }
    prov_rows = [
        (
            sid,
            meta.get("operator", "CTB"),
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

    gtfs_lookup, gtfs_collisions = _load_gtfs_agency_lookup(gtfs_en_dir)
    quarantine: list[dict[str, str]] = []
    operator_route_counts: Counter[str] = Counter()
    route_uid_by_key: dict[tuple[str, str], str] = {}
    gtfs_miss_keys: set[tuple[str, str]] = set()
    route_rows: dict[str, tuple[Any, ...]] = {}

    for r in routes_data:
        code = str(r.get("route", "")).strip().upper()
        bound = _normalize_bound(r.get("bound"))

        if bound not in VALID_BOUNDS:
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{code}:{bound}",
                    "reason": f"unknown_bound:{bound}",
                }
            )
            continue

        if code in gtfs_collisions:
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{code}:{bound}",
                    "reason": "gtfs_agency_collision",
                }
            )
            continue

        if code not in gtfs_lookup:
            gtfs_miss_keys.add((code, bound))
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{code}:{bound}",
                    "reason": "gtfs_lookup_miss",
                }
            )
            continue

        agency_id, gtfs_id = gtfs_lookup[code]
        is_joint = 1 if agency_id in JOINT_AGENCIES else 0
        route_uid = f"{agency_id}:{code}:{bound}:1"
        route_uid_by_key[(code, bound)] = route_uid

        if route_uid not in route_rows:
            operator_route_counts[agency_id] += 1

        route_rows[route_uid] = (
            route_uid,
            agency_id,
            "BUS",
            code,
            bound,
            "1",
            is_joint,
            str(r.get("orig_tc", "")).strip(),
            str(r.get("orig_en", "")).strip(),
            str(r.get("dest_tc", "")).strip(),
            str(r.get("dest_en", "")).strip(),
            gtfs_id,
            1,
            None,
            None,
            "ctb_route",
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

    valid_stop_uids: set[str] = set()
    stop_rows: list[tuple[Any, ...]] = []
    for s in stops_data:
        stop_code = str(s.get("stop", "")).strip()
        coords = _parse_hk_coord(s.get("lat"), s.get("long"))
        if coords is None:
            quarantine.append(
                {
                    "entity": "stop",
                    "id": stop_code,
                    "reason": "invalid_or_out_of_hk_coords",
                }
            )
            continue
        lat, lon = coords
        stop_uid = f"CTB:{stop_code}"
        valid_stop_uids.add(stop_uid)
        stop_rows.append(
            (
                stop_uid,
                "CTB",
                "BUS",
                stop_code,
                str(s.get("name_tc", "")).strip(),
                str(s.get("name_en", "")).strip(),
                lat,
                lon,
                1,
                "ctb_stop",
                "ctb_api",
            )
        )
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
        stop_rows,
    )

    grouped_rs: dict[str, list[tuple[Any, str]]] = defaultdict(list)
    tainted_routes: set[str] = set()
    for rs in route_stops_data:
        code = str(rs.get("route", "")).strip().upper()
        bound = _normalize_bound(rs.get("dir", rs.get("bound")))
        stop_code = str(rs.get("stop", "")).strip()

        if bound not in VALID_BOUNDS:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{code}:{bound}:{stop_code}",
                    "reason": f"unknown_bound:{bound}",
                }
            )
            for (r_code, _r_bound), r_uid in route_uid_by_key.items():
                if r_code == code:
                    tainted_routes.add(r_uid)
            continue

        route_uid = route_uid_by_key.get((code, bound))
        if not route_uid:
            reason = (
                "orphan_route_from_gtfs_miss"
                if (code, bound) in gtfs_miss_keys
                else "orphan_route"
            )
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{code}:{bound}:{stop_code}",
                    "reason": reason,
                }
            )
            continue

        stop_uid = f"CTB:{stop_code}"
        if stop_uid not in valid_stop_uids:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{code}:{bound}:{stop_code}",
                    "reason": f"orphan_stop:{stop_code}",
                }
            )
            tainted_routes.add(route_uid)
            continue

        grouped_rs[route_uid].append((rs.get("seq"), stop_uid))

    rs_rows: list[tuple[str, int, str, int]] = []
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
        parsed_seqs: list[tuple[int, str]] = []
        invalid = False
        for raw_seq, stop_uid in items:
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
            parsed_seqs.append((seq_int, stop_uid))
        if invalid:
            continue

        seq_nums = [s for s, _ in parsed_seqs]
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
        if [s for s, _ in sorted_items] != list(range(1, len(sorted_items) + 1)):
            quarantine.append(
                {
                    "entity": "route_stop_set",
                    "id": route_uid,
                    "reason": "gap_seq",
                }
            )
            continue

        conn.execute("DELETE FROM route_stop WHERE route_uid = ?", (route_uid,))
        for seq_int, stop_uid in sorted_items:
            rs_rows.append((route_uid, seq_int, stop_uid, 1))

    conn.executemany(
        "INSERT OR REPLACE INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES (?, ?, ?, ?)",
        rs_rows,
    )
    conn.commit()

    table_counts = {
        tbl: conn.execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0]
        for tbl in ("route", "stop", "route_stop", "source_provenance")
    }
    return {
        "operator_route_counts": dict(sorted(operator_route_counts.items())),
        "table_counts": table_counts,
        "quarantine": quarantine,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Parse CTB JSON fixtures into HopHK canonical DDL.")
    parser.add_argument(
        "--fixture-summary",
        action="store_true",
        help="Load CTB fixtures into in-memory SQLite and print JSON counts and quarantine list.",
    )
    args = parser.parse_args()
    if args.fixture_summary:
        conn = sqlite3.connect(":memory:")
        report = load_ctb_to_sqlite(conn)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        conn.close()


if __name__ == "__main__":
    main()

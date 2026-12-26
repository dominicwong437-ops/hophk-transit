"""KMB/LWB static ETL parser into HopHK canonical DDL v1.

Enforces:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml for
  kmb_route, kmb_stop, kmb_route_stop.
- Splits KMB vs LWB using TD GTFS agency_id lookup; joint-op KMB+CTB and
  LWB+CTB set is_joint_op=1 with no double-count.
- Accepts only valid bounds ("O"/"I"); quarantines unknown bound or orphan stop_id.
- Sets has_eta=1 on all loaded route_stop rows.
- Records source_provenance rows with raw SHA-256 hashes.
- ID merge/dedupe rule vs T3 GTFS:
  Canonical route_uid = "{operator}:{route_code}:{bound}:{svc_type}".
  Operator APIs own live route/stop/route_stop (has_eta=1, native stop_code),
  preserving gtfs_id looked up from TD GTFS routes.txt.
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
DEFAULT_KMB_DIR = REPO_ROOT / "pipeline" / "fixtures" / "kmb"
DEFAULT_GTFS_EN_DIR = REPO_ROOT / "pipeline" / "fixtures" / "gtfs_en"

REQUIRED_SOURCES = ("kmb_route", "kmb_stop", "kmb_route_stop")
VALID_BOUNDS = frozenset({"O", "I"})
KMB_FAMILY_AGENCIES = frozenset({"KMB", "LWB", "KMB+CTB", "LWB+CTB"})
JOINT_AGENCIES = frozenset({"KMB+CTB", "LWB+CTB"})


def load_tier_a_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    entries = yaml.safe_load(register_path.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list of source entries")
    return {str(e["source_id"]): e for e in entries if e.get("licence_tier") == "A"}


def require_tier_a_kmb_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    tier_a = load_tier_a_sources(register_path)
    for sid in REQUIRED_SOURCES:
        if sid not in tier_a:
            raise PermissionError(f"Source {sid} is not licence_tier == 'A' in {register_path}")
    return {sid: tier_a[sid] for sid in REQUIRED_SOURCES}


def _sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _load_gtfs_agency_lookup(gtfs_en_dir: Path) -> dict[str, tuple[str, str]]:
    """Return map of route_short_name -> (agency_id, gtfs_route_id) for KMB-family routes."""
    lookup: dict[str, tuple[str, str]] = {}
    routes_path = gtfs_en_dir / "routes.txt"
    if not routes_path.exists():
        return lookup
    with routes_path.open("r", encoding="utf-8-sig", newline="") as f:
        for row in csv.DictReader(f):
            agency_id = row.get("agency_id", "").strip()
            if agency_id not in KMB_FAMILY_AGENCIES:
                continue
            code = row.get("route_short_name", "").strip().upper()
            gtfs_id = row.get("route_id", "").strip()
            if code and code not in lookup:
                lookup[code] = (agency_id, gtfs_id)
    return lookup


def load_kmb_lwb_to_sqlite(
    conn: sqlite3.Connection,
    kmb_dir: Path = DEFAULT_KMB_DIR,
    gtfs_en_dir: Path = DEFAULT_GTFS_EN_DIR,
    register_path: Path = DEFAULT_REGISTER_PATH,
    ddl_path: Path = DEFAULT_DDL_PATH,
) -> dict[str, Any]:
    """Load trimmed/full KMB/LWB JSON into canonical DDL tables."""
    sources = require_tier_a_kmb_sources(register_path)
    conn.executescript(ddl_path.read_text(encoding="utf-8"))

    routes_path = kmb_dir / "routes.json"
    stops_path = kmb_dir / "stops.json"
    route_stops_path = kmb_dir / "route_stops.json"

    routes_data = json.loads(routes_path.read_text(encoding="utf-8")).get("data", [])
    stops_data = json.loads(stops_path.read_text(encoding="utf-8")).get("data", [])
    route_stops_data = json.loads(route_stops_path.read_text(encoding="utf-8")).get("data", [])

    fetched_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    file_by_source = {
        "kmb_route": routes_path,
        "kmb_stop": stops_path,
        "kmb_route_stop": route_stops_path,
    }
    prov_rows = [
        (
            sid,
            meta.get("operator", "KMB/LWB"),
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

    gtfs_lookup = _load_gtfs_agency_lookup(gtfs_en_dir)
    quarantine: list[dict[str, str]] = []
    operator_route_counts: Counter[str] = Counter()
    route_uid_by_key: dict[tuple[str, str, str], str] = {}
    route_rows: dict[str, tuple[Any, ...]] = {}

    for r in routes_data:
        code = str(r.get("route", "")).strip().upper()
        bound = str(r.get("bound", "")).strip().upper()
        svc_type = str(r.get("service_type", "1")).strip()

        if bound not in VALID_BOUNDS:
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{code}:{bound}:{svc_type}",
                    "reason": f"unknown_bound:{bound}",
                }
            )
            continue

        agency_id, gtfs_id = gtfs_lookup.get(code, ("KMB", ""))
        is_joint = 1 if agency_id in JOINT_AGENCIES else 0
        route_uid = f"{agency_id}:{code}:{bound}:{svc_type}"
        key = (code, bound, svc_type)
        route_uid_by_key[key] = route_uid

        if route_uid not in route_rows:
            operator_route_counts[agency_id] += 1
        route_rows[route_uid] = (
            route_uid,
            agency_id,
            "BUS",
            code,
            bound,
            svc_type,
            is_joint,
            str(r.get("orig_tc", "")).strip(),
            str(r.get("orig_en", "")).strip(),
            str(r.get("dest_tc", "")).strip(),
            str(r.get("dest_en", "")).strip(),
            gtfs_id,
            1,
            None,
            None,
            "kmb_route",
        )

    conn.executemany(
        """
        INSERT OR REPLACE INTO route (
            route_uid, operator, mode, route_code, bound, svc_type, is_joint_op,
            orig_zh, orig_en, dest_zh, dest_en, gtfs_id, active, start_date, end_date, source_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        list(route_rows.values()),
    )

    valid_stop_uids: set[str] = set()
    stop_rows: list[tuple[Any, ...]] = []
    for s in stops_data:
        stop_code = str(s.get("stop", "")).strip()
        stop_uid = f"KMB:{stop_code}"
        valid_stop_uids.add(stop_uid)
        stop_rows.append(
            (
                stop_uid,
                "KMB/LWB",
                "BUS",
                stop_code,
                str(s.get("name_tc", "")).strip(),
                str(s.get("name_en", "")).strip(),
                float(s["lat"]) if s.get("lat") not in (None, "") else None,
                float(s["long"]) if s.get("long") not in (None, "") else None,
                1,
                "kmb_stop",
                "kmb_api",
            )
        )
    conn.executemany(
        """
        INSERT OR REPLACE INTO stop (
            stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        stop_rows,
    )

    grouped_rs: dict[str, list[tuple[int, str]]] = defaultdict(list)
    for rs in route_stops_data:
        code = str(rs.get("route", "")).strip().upper()
        bound = str(rs.get("bound", "")).strip().upper()
        svc_type = str(rs.get("service_type", "1")).strip()
        stop_code = str(rs.get("stop", "")).strip()

        if bound not in VALID_BOUNDS:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{code}:{bound}:{svc_type}:{stop_code}",
                    "reason": f"unknown_bound:{bound}",
                }
            )
            continue

        route_uid = route_uid_by_key.get((code, bound, svc_type))
        if not route_uid:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{code}:{bound}:{svc_type}:{stop_code}",
                    "reason": "orphan_route",
                }
            )
            continue

        stop_uid = f"KMB:{stop_code}"
        if stop_uid not in valid_stop_uids:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{code}:{bound}:{svc_type}:{stop_code}",
                    "reason": f"orphan_stop:{stop_code}",
                }
            )
            continue

        grouped_rs[route_uid].append((int(rs["seq"]), stop_uid))

    rs_rows: list[tuple[str, int, str, int]] = []
    for route_uid, items in grouped_rs.items():
        for seq_idx, (_orig_seq, stop_uid) in enumerate(sorted(items, key=lambda x: x[0]), start=1):
            rs_rows.append((route_uid, seq_idx, stop_uid, 1))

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
    parser = argparse.ArgumentParser(description="Parse KMB/LWB JSON fixtures into HopHK canonical DDL.")
    parser.add_argument(
        "--fixture-summary",
        action="store_true",
        help="Load KMB/LWB fixtures into in-memory SQLite and print JSON counts and quarantine list.",
    )
    args = parser.parse_args()
    if args.fixture_summary:
        conn = sqlite3.connect(":memory:")
        report = load_kmb_lwb_to_sqlite(conn)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        conn.close()


if __name__ == "__main__":
    main()

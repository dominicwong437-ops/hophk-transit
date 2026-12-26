"""GMB (Green Minibus) static ETL parser into HopHK canonical DDL v1.

Enforces:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml for
  gmb_route, gmb_route_detail, gmb_route_stop, gmb_stop.
- Regions restricted to HKI, KLN, NT (missing/unknown region quarantined).
- Canonical route_uid = "GMB:{region}-{route_code}:{bound}:{svc_type}"
  (prevents cross-region collisions such as HKI-1 vs NT-1).
- Maps route_seq 1 -> "O", 2 -> "I" strictly (no silent defaults; bool/float/
  missing/unknown route_seq quarantined).
- operator="GMB", mode="GMB", stop_uid="GMB:{stop_id}", has_eta=1,
  coord_source="gmb_api".
- Never writes GMB route_id into route.gtfs_id (None on insert).
- Upserts route/stop via ON CONFLICT DO UPDATE preserving gtfs_id,
  bbi_scheme_id, start_date, end_date, stop.gtfs_stop_id.
- Strict ASCII-digit int seq (rejects bool/float/'²', contiguous 1..N) and
  HK bounds (22.1 <= lat <= 22.6, 113.8 <= lon <= 114.5).
- Taints route_uid on any quarantined stop (orphan/OOB/bad-bound) so 0
  route_stop rows are written for tainted routes.
- Records source_provenance rows with raw SHA-256 hashes.
"""

from __future__ import annotations

import argparse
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
DEFAULT_GMB_DIR = REPO_ROOT / "pipeline" / "fixtures" / "gmb"

REQUIRED_SOURCES = ("gmb_route", "gmb_route_detail", "gmb_route_stop", "gmb_stop")
VALID_REGIONS = frozenset({"HKI", "KLN", "NT"})

HK_LAT_MIN, HK_LAT_MAX = 22.1, 22.6
HK_LON_MIN, HK_LON_MAX = 113.8, 114.5


def load_tier_a_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    entries = yaml.safe_load(register_path.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list of source entries")
    return {str(e["source_id"]): e for e in entries if e.get("licence_tier") == "A"}


def require_tier_a_gmb_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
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


def _map_route_seq_to_bound(raw_route_seq: Any) -> str | None:
    parsed = _parse_strict_seq(raw_route_seq)
    if parsed == 1:
        return "O"
    if parsed == 2:
        return "I"
    return None


def load_gmb_to_sqlite(
    conn: sqlite3.Connection,
    gmb_dir: Path = DEFAULT_GMB_DIR,
    register_path: Path = DEFAULT_REGISTER_PATH,
    ddl_path: Path = DEFAULT_DDL_PATH,
) -> dict[str, Any]:
    """Load trimmed/full GMB JSON into canonical DDL tables."""
    sources = require_tier_a_gmb_sources(register_path)
    conn.executescript(ddl_path.read_text(encoding="utf-8"))

    routes_path = gmb_dir / "routes.json"
    details_path = gmb_dir / "route_details.json"
    route_stops_path = gmb_dir / "route_stops.json"
    stops_path = gmb_dir / "stops.json"

    routes_data = json.loads(routes_path.read_text(encoding="utf-8")).get("data", [])
    details_data = json.loads(details_path.read_text(encoding="utf-8")).get("data", [])
    route_stops_data = json.loads(route_stops_path.read_text(encoding="utf-8")).get("data", [])
    stops_data = json.loads(stops_path.read_text(encoding="utf-8")).get("data", [])

    fetched_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    file_by_source = {
        "gmb_route": routes_path,
        "gmb_route_detail": details_path,
        "gmb_route_stop": route_stops_path,
        "gmb_stop": stops_path,
    }
    prov_rows = [
        (
            sid,
            meta.get("operator", "GMB"),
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
    valid_regions_by_code: dict[tuple[str, str], dict[str, Any]] = {}

    for r in routes_data:
        region_raw = r.get("region")
        region = str(region_raw if region_raw is not None else "").strip().upper()
        code = str(r.get("route_code", "")).strip().upper()
        if region not in VALID_REGIONS:
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{region}:{code}",
                    "reason": f"unknown_region:{region}",
                }
            )
            continue
        if not code:
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{region}:",
                    "reason": "missing_route_code",
                }
            )
            continue
        valid_regions_by_code[(region, code)] = r

    route_uid_by_key: dict[tuple[str, str, str], str] = {}
    route_rows: dict[str, tuple[Any, ...]] = {}

    for d in details_data:
        region_raw = d.get("region")
        region = str(region_raw if region_raw is not None else "").strip().upper()
        code = str(d.get("route_code", "")).strip().upper()
        if region not in VALID_REGIONS:
            quarantine.append(
                {
                    "entity": "route_detail",
                    "id": f"{region}:{code}",
                    "reason": f"unknown_region:{region}",
                }
            )
            continue
        if (region, code) not in valid_regions_by_code:
            quarantine.append(
                {
                    "entity": "route_detail",
                    "id": f"{region}:{code}",
                    "reason": "orphan_route",
                }
            )
            continue

        bound = _map_route_seq_to_bound(d.get("route_seq"))
        if bound is None:
            quarantine.append(
                {
                    "entity": "route_detail",
                    "id": f"{region}:{code}:{d.get('route_seq')}",
                    "reason": f"invalid_route_seq:{d.get('route_seq')}",
                }
            )
            continue

        svc_type = str(d.get("svc_type", "1")).strip() or "1"
        route_uid = f"GMB:{region}-{code}:{bound}:{svc_type}"
        route_uid_by_key[(region, code, bound)] = route_uid

        if route_uid not in route_rows:
            operator_route_counts[f"GMB:{region}"] += 1

        # Never write GMB route_id into route.gtfs_id (keep None on insert).
        route_rows[route_uid] = (
            route_uid,
            "GMB",
            "GMB",
            code,
            bound,
            svc_type,
            0,
            str(d.get("orig_tc", "")).strip(),
            str(d.get("orig_en", "")).strip(),
            str(d.get("dest_tc", "")).strip(),
            str(d.get("dest_en", "")).strip(),
            None,
            1,
            None,
            None,
            "gmb_route_detail",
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
        stop_id = str(s.get("stop_id", "")).strip()
        coords = _parse_hk_coord(s.get("lat"), s.get("lon", s.get("long")))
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
        stop_uid = f"GMB:{stop_id}"
        valid_stop_uids.add(stop_uid)
        stop_rows.append(
            (
                stop_uid,
                "GMB",
                "GMB",
                stop_id,
                str(s.get("name_tc", "")).strip(),
                str(s.get("name_en", "")).strip(),
                lat,
                lon,
                1,
                "gmb_stop",
                "gmb_api",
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
        region_raw = rs.get("region")
        region = str(region_raw if region_raw is not None else "").strip().upper()
        code = str(rs.get("route_code", "")).strip().upper()
        stop_id = str(rs.get("stop_id", "")).strip()

        if region not in VALID_REGIONS:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{region}:{code}:{stop_id}",
                    "reason": f"unknown_region:{region}",
                }
            )
            continue

        bound = _map_route_seq_to_bound(rs.get("route_seq"))
        if bound is None:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{region}:{code}:{stop_id}",
                    "reason": f"invalid_route_seq:{rs.get('route_seq')}",
                }
            )
            for (r_reg, r_code, _r_bound), r_uid in route_uid_by_key.items():
                if r_reg == region and r_code == code:
                    tainted_routes.add(r_uid)
            continue

        route_uid = route_uid_by_key.get((region, code, bound))
        if not route_uid:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{region}:{code}:{bound}:{stop_id}",
                    "reason": "orphan_route",
                }
            )
            continue

        stop_uid = f"GMB:{stop_id}"
        if stop_uid not in valid_stop_uids:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{region}:{code}:{bound}:{stop_id}",
                    "reason": f"orphan_stop:{stop_id}",
                }
            )
            tainted_routes.add(route_uid)
            continue

        grouped_rs[route_uid].append((rs.get("stop_seq"), stop_uid))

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
    parser = argparse.ArgumentParser(description="Parse GMB JSON fixtures into HopHK canonical DDL.")
    parser.add_argument(
        "--fixture-summary",
        action="store_true",
        help="Load GMB fixtures into in-memory SQLite and print JSON counts and quarantine list.",
    )
    args = parser.parse_args()
    if args.fixture_summary:
        conn = sqlite3.connect(":memory:")
        report = load_gmb_to_sqlite(conn)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        conn.close()


if __name__ == "__main__":
    main()

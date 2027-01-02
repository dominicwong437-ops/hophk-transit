"""KMB/LWB static ETL parser into HopHK canonical DDL v1.

Enforces:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml for
  kmb_route, kmb_stop, kmb_route_stop.
- Splits KMB vs LWB using TD GTFS agency_id lookup; joint-op KMB+CTB and
  LWB+CTB set is_joint_op=1 with no double-count.
- Eliminates silent fallback & collision overwrite: GTFS lookup miss or
  cross-agency route_short_name collision quarantines the route.
- Accepts only valid bounds ("O"/"I"); quarantines unknown bound or orphan stop_id.
- Strict route_stop.seq validation: original seq must be integers forming
  contiguous 1..N per route_uid (dup_seq / gap_seq / invalid_seq quarantined).
- Stop coordinate validation: lat/lon must parse as float within HK bounds
  (22.1 <= lat <= 22.6, 113.8 <= lon <= 114.5); otherwise quarantined.
- Sets has_eta=1 on all loaded route_stop rows and deletes prior GTFS rows
  for the same route_uid before insert so no leftover tail rows remain.
- Records source_provenance rows with raw SHA-256 hashes.
- Canonical route_uid = "{operator}:{route_code}:{bound}:{svc_type}" matches
  td_gtfs.py (GTFS uses svc_type="1"; KMB svc_type != "1" creates a separate
  row sharing gtfs_id, with GTFS calendar/frequency/first_last on svc_type="1").
- stop_uid prefix "KMB:" denotes the shared KMB-API namespace (not operator).
"""

from __future__ import annotations

import re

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

HK_LAT_MIN, HK_LAT_MAX = 22.1, 22.6
HK_LON_MIN, HK_LON_MAX = 113.8, 114.5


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


from pipeline.etl.td_gtfs import load_gtfs_canonical_route_lookup


def _load_gtfs_agency_lookup(
    gtfs_en_dir: Path,
) -> tuple[dict[str, tuple[str, str]], set[str]]:
    """Return (lookup, collisions) for KMB-family routes.

    lookup maps route_short_name -> (agency_id, canonical_gtfs_route_id).
    collisions contains route_short_name values seen across >1 distinct agency_id.
    """
    lookup, collisions, _ = load_gtfs_canonical_route_lookup(
        gtfs_en_dir, KMB_FAMILY_AGENCIES
    )
    return lookup, collisions


def _norm_terminus_tokens(s: str) -> set[str]:
    cleaned = re.sub(r"[^a-z0-9\s]", " ", (s or "").lower())
    stop_words = {
        "bus", "terminus", "station", "mtr", "public", "transport", "interchange",
        "b", "t", "estate", "court", "garden", "gardens", "circular", "express",
    }
    toks = {t for t in cleaned.split() if len(t) >= 2 and t not in stop_words}
    return toks or {t for t in cleaned.split() if len(t) >= 2}


def _match_variant_gtfs_id(
    canonical_gtfs_id: str,
    svc_type: str,
    orig_en: str,
    dest_en: str,
    candidates: list[dict[str, Any]],
) -> str:
    """For KMB special departures (`svc_type != '1'`), prefer a matching variant GTFS route_id if one exists."""
    if svc_type == "1" or len(candidates) <= 1:
        return canonical_gtfs_id
    o_norm = orig_en.strip().lower()
    d_norm = dest_en.strip().lower()
    if not o_norm or not d_norm:
        return canonical_gtfs_id
    o_toks = _norm_terminus_tokens(o_norm)
    d_toks = _norm_terminus_tokens(d_norm)
    best_id: str | None = None
    best_score = 0.0
    for cand in candidates:
        cid = str(cand["route_id"])
        if cid == canonical_gtfs_id:
            continue
        ln = str(cand.get("route_long_name") or "").lower()
        if o_norm in ln and d_norm in ln:
            return cid
        ln_toks = _norm_terminus_tokens(ln)
        if not ln_toks or not o_toks or not d_toks:
            continue
        o_hit = len(o_toks & ln_toks) / len(o_toks)
        d_hit = len(d_toks & ln_toks) / len(d_toks)
        if o_hit >= 0.5 and d_hit >= 0.5:
            score = o_hit + d_hit
            if score > best_score:
                best_score = score
                best_id = cid
    return best_id or canonical_gtfs_id


def _parse_hk_coord(lat_raw: Any, lon_raw: Any) -> tuple[float, float] | None:
    try:
        lat = float(lat_raw)
        lon = float(lon_raw)
    except (TypeError, ValueError):
        return None
    if not (HK_LAT_MIN <= lat <= HK_LAT_MAX and HK_LON_MIN <= lon <= HK_LON_MAX):
        return None
    return lat, lon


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

    gtfs_lookup, gtfs_collisions, gtfs_candidates = load_gtfs_canonical_route_lookup(
        gtfs_en_dir, KMB_FAMILY_AGENCIES
    )
    quarantine: list[dict[str, str]] = []
    operator_route_counts: Counter[str] = Counter()
    route_uid_by_key: dict[tuple[str, str, str], str] = {}
    gtfs_miss_keys: set[tuple[str, str, str]] = set()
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

        if code in gtfs_collisions:
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{code}:{bound}:{svc_type}",
                    "reason": "gtfs_agency_collision",
                }
            )
            continue

        if code not in gtfs_lookup:
            gtfs_miss_keys.add((code, bound, svc_type))
            quarantine.append(
                {
                    "entity": "route",
                    "id": f"{code}:{bound}:{svc_type}",
                    "reason": "gtfs_lookup_miss",
                }
            )
            continue

        agency_id, canonical_gtfs_id = gtfs_lookup[code]
        gtfs_id = _match_variant_gtfs_id(
            canonical_gtfs_id,
            svc_type,
            str(r.get("orig_en", "")),
            str(r.get("dest_en", "")),
            gtfs_candidates.get(code, []),
        )
        is_joint = 1 if agency_id in JOINT_AGENCIES else 0
        # Canonical route_uid matches td_gtfs.py. svc_type != "1" creates a separate
        # route row sharing gtfs_id (GTFS calendar/frequency/first_last stay on svc_type="1").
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
        # "KMB:" prefix denotes the shared KMB-API namespace (not operator).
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
                lat,
                lon,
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

    grouped_rs: dict[str, list[tuple[Any, str]]] = defaultdict(list)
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
            reason = (
                "orphan_route_from_gtfs_miss"
                if (code, bound, svc_type) in gtfs_miss_keys
                else "orphan_route"
            )
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{code}:{bound}:{svc_type}:{stop_code}",
                    "reason": reason,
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

        grouped_rs[route_uid].append((rs.get("seq"), stop_uid))

    # Validate original seq values strictly (int, no dups, contiguous 1..N).
    # Never silently renumber via enumerate.
    # If a KMB route_stop_set is quarantined, prior GTFS route_stop rows (has_eta=0) remain as static fallback and are flagged by the T9 coverage gate.
    rs_rows: list[tuple[str, int, str, int]] = []
    for route_uid, items in grouped_rs.items():
        parsed_seqs: list[tuple[int, str]] = []
        invalid = False
        for raw_seq, stop_uid in items:
            if isinstance(raw_seq, int) and not isinstance(raw_seq, bool):
                seq_int = raw_seq
            elif isinstance(raw_seq, str) and raw_seq.strip().isascii() and raw_seq.strip().isdigit():
                seq_int = int(raw_seq.strip())
            else:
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
        expected = list(range(1, len(sorted_items) + 1))
        actual = [s for s, _ in sorted_items]
        if actual != expected:
            quarantine.append(
                {
                    "entity": "route_stop_set",
                    "id": route_uid,
                    "reason": "gap_seq",
                }
            )
            continue

        # Clear any prior GTFS route_stop rows for this route_uid so no tail rows linger.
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

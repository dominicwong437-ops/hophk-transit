"""MTRx4 static ETL parser (Heavy Rail, AEL, LRT, MTR Bus) into HopHK canonical DDL v1.

Enforces:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml for:
  mtr_lines_and_stations, mtr_lines_fares, lrt_routes_and_stops, lrt_fares,
  mtr_bus_routes, mtr_bus_stops, osm_rail_stations (ODbL 1.0 curated snapshot).
- 4 distinct operators/modes with NO cross-operator pole merging and has_eta = 1:
  * MTR (Heavy Rail): route_uid="MTR:{line}:{bound}:1", stop_uid="MTR:{sta_code}"
    (shared sta_code across MTR lines shares ONE stop), coord_source="osm_odbl".
    Direction: UT -> O, DT -> I.
  * AEL (line == "AEL"): route_uid="AEL:AEL:{bound}:1", stop_uid="AEL:{sta_code}"
    (separate pole from MTR:{sta_code}), coord_source="osm_odbl".
    Direction: UT -> O, DT -> I.
  * LRT: route_uid="LRT:{route_no}:{bound}:1", stop_uid="LRT:{stop_id}",
    coord_source="osm_odbl". Direction: 1 -> O, 2 -> I.
  * MTR_BUS (from CSV, NOT GTFS LRTFeeder dup):
    route_uid="MTR_BUS:{route_code}:{bound}:1", stop_uid="MTR_BUS:{stop_id}",
    coord_source="mtr_bus_csv". Direction: O/I.
- Coordinate matching: normalized EN+ZH name (with HK/TC variant fold) + ref against
  curated OSM rail stations snapshot (pipeline/data/osm_rail_stations.json). Unmatched,
  ambiguous/duplicate, or missing/OOB HK coords quarantine the stop and taint
  its route_stop sets (0 rows written). Reports matched/total/ratio per operator
  and flags any rail operator (MTR/AEL/LRT) below 95% coverage.
- Strict positive ASCII seq validation (accepts int > 0 and exact zero-fraction
  ASCII strings like "1.00"; rejects bool, float, '²', <=0, gaps/dups).
- Order-independent bad-bound/stop tainting; ON CONFLICT DO UPDATE preserving
  gtfs_id, bbi_scheme_id, start_date, end_date, stop.gtfs_stop_id.
- Fares into fare_matrix with operator-prefixed from/to UIDs, route_uid=NULL,
  source_id, strict finite >=0 exact cents <=100000; deletes old rows per
  source_id before insert.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import math
import re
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
DEFAULT_MTR_DIR = REPO_ROOT / "pipeline" / "fixtures" / "mtr_x4"
DEFAULT_OSM_RAIL_PATH = REPO_ROOT / "pipeline" / "data" / "osm_rail_stations.json"

REQUIRED_SOURCES = (
    "mtr_lines_and_stations",
    "mtr_lines_fares",
    "lrt_routes_and_stops",
    "lrt_fares",
    "mtr_bus_routes",
    "mtr_bus_stops",
    "osm_rail_stations",
)

MIN_RAIL_COORD_COVERAGE = 0.95
HK_LAT_MIN, HK_LAT_MAX = 22.1, 22.6
HK_LON_MIN, HK_LON_MAX = 113.8, 114.5
MAX_FARE_CENTS = 100_000

_POS_SEQ_RE = re.compile(r"^[0-9]+(?:\.0+)?$", re.ASCII)
_NON_ALNUM_RE = re.compile(r"[^a-z0-9]+")
_ZH_VARIANT_TABLE = str.maketrans({
    "臺": "台",
    "衞": "衛",
    "邨": "村",
    "峯": "峰",
    "匯": "滙",
    "啟": "啓",
    "線": "綫",
    "灣": "湾",
})

MTR_DIR_MAP = {
    "UT": ("O", "1"),
    "DT": ("I", "1"),
    "LMC-UT": ("O", "LMC"),
    "LMC-DT": ("I", "LMC"),
    "TKS-UT": ("O", "LHP"),
    "TKS-DT": ("I", "LHP"),
}
LRT_DIR_MAP = {1: "O", 2: "I"}
BUS_DIR_MAP = {"O": "O", "I": "I"}

MTR_FARE_COLS = (
    ("OCT_ADT_FARE", "oct_adult"),
    ("OCT_STD_FARE", "oct_student"),
    ("OCT_JOYYOU_SIXTY_FARE", "oct_joyyou_60"),
    ("SINGLE_ADT_FARE", "single_adult"),
    ("OCT_CON_CHILD_FARE", "oct_child"),
    ("OCT_CON_ELDERLY_FARE", "oct_elderly"),
    ("OCT_CON_PWD_FARE", "oct_pwd"),
    ("SINGLE_CON_CHILD_FARE", "single_child"),
    ("SINGLE_CON_ELDERLY_FARE", "single_elderly"),
)

LRT_FARE_COLS = (
    ("fare_octo_adult", "oct_adult"),
    ("fare_octo_child", "oct_child"),
    ("fare_octo_elderly", "oct_elderly"),
    ("fare_octo_pwd", "oct_pwd"),
    ("fare_octo_student", "oct_student"),
    ("fare_octo_joyyou_sixty", "oct_joyyou_60"),
    ("fare_single_adult", "single_adult"),
    ("fare_single_child", "single_child"),
    ("fare_single_elderly", "single_elderly"),
)


def load_tier_a_sources(register_path: Path = DEFAULT_REGISTER_PATH) -> dict[str, dict[str, Any]]:
    entries = yaml.safe_load(register_path.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list of source entries")
    return {str(e["source_id"]): e for e in entries if e.get("licence_tier") == "A"}


def require_tier_a_mtr_sources(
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
    with path.open("r", encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def _norm_en(raw: Any) -> str:
    if raw is None or isinstance(raw, bool):
        return ""
    s = str(raw).strip().lower()
    for suffix in (" station", " stop"):
        if s.endswith(suffix):
            s = s[: -len(suffix)].strip()
            break
    return _NON_ALNUM_RE.sub(" ", s).strip()


def _norm_zh(raw: Any) -> str:
    if raw is None or isinstance(raw, bool):
        return ""
    s = "".join(str(raw).split()).translate(_ZH_VARIANT_TABLE)
    if s.endswith("站"):
        s = s[:-1]
    return s


def _parse_hk_coord(lat_raw: Any, lon_raw: Any) -> tuple[float, float] | None:
    if isinstance(lat_raw, bool) or isinstance(lon_raw, bool):
        return None
    try:
        lat = float(lat_raw)
        lon = float(lon_raw)
    except (TypeError, ValueError):
        return None
    if not (math.isfinite(lat) and math.isfinite(lon)):
        return None
    if not (HK_LAT_MIN <= lat <= HK_LAT_MAX and HK_LON_MIN <= lon <= HK_LON_MAX):
        return None
    return lat, lon


def _parse_strict_pos_seq(raw: Any) -> int | None:
    if isinstance(raw, bool) or isinstance(raw, float):
        return None
    if isinstance(raw, int):
        return raw if raw > 0 else None
    if isinstance(raw, str):
        s = raw.strip()
        if not s or not _POS_SEQ_RE.fullmatch(s):
            return None
        val = int(s.split(".", 1)[0])
        return val if val > 0 else None
    return None


def _parse_cents(raw_fare: Any) -> tuple[int | None, bool]:
    """Return (cents, ok). Blank returns (None, True); invalid returns (None, False)."""
    if raw_fare is None or str(raw_fare).strip() == "":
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


def _load_osm_rail_index(path: Path) -> dict[str, dict[str, dict[Any, list[tuple[Any, Any]]]]]:
    """Load curated OSM rail stations JSON into per-mode (ref / both / zh / en) coord indices."""
    payload = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(payload, dict) or not isinstance(payload.get("stations"), list):
        raise ValueError(f"Invalid OSM rail snapshot format: {path}")
    indices: dict[str, dict[str, dict[Any, list[tuple[Any, Any]]]]] = {
        "MTR": {"ref": defaultdict(list), "both": defaultdict(list), "zh": defaultdict(list), "en": defaultdict(list)},
        "LRT": {"ref": defaultdict(list), "both": defaultdict(list), "zh": defaultdict(list), "en": defaultdict(list)},
    }
    for st in payload["stations"]:
        if not isinstance(st, dict):
            continue
        mode = str(st.get("mode") or "").strip().upper()
        if mode == "AEL":
            mode = "MTR"
        if mode not in indices:
            continue
        coord = (st.get("lat"), st.get("lon"))
        ref = str(st.get("ref") or "").strip().upper()
        nen = _norm_en(st.get("name_en"))
        nzh = _norm_zh(st.get("name_zh"))
        bucket = indices[mode]
        if ref:
            bucket["ref"][ref].append(coord)
        if nen and nzh:
            bucket["both"][(nen, nzh)].append(coord)
        if nzh:
            bucket["zh"][nzh].append(coord)
        if nen:
            bucket["en"][nen].append(coord)
    return indices


def _match_osm_coord(
    indices: dict[str, dict[str, dict[Any, list[tuple[Any, Any]]]]],
    mode: str,
    name_en: str,
    name_zh: str,
    ref: str = "",
) -> tuple[tuple[float, float] | None, str | None]:
    bucket_mode = "MTR" if mode == "AEL" else mode
    bucket = indices.get(bucket_mode)
    if not bucket:
        return None, "coord_unmatched"
    ref_u = (ref or "").strip().upper()
    nen = _norm_en(name_en)
    nzh = _norm_zh(name_zh)

    matches: list[tuple[Any, Any]] = []
    if ref_u and bucket["ref"].get(ref_u):
        matches = bucket["ref"][ref_u]
    elif nen and nzh and bucket["both"].get((nen, nzh)):
        matches = bucket["both"][(nen, nzh)]
    elif nzh and bucket["zh"].get(nzh):
        matches = bucket["zh"][nzh]
    elif nen and bucket["en"].get(nen):
        matches = bucket["en"][nen]

    if len(matches) == 0:
        return None, "coord_unmatched"
    if len(matches) > 1:
        return None, "coord_ambiguous"
    parsed = _parse_hk_coord(matches[0][0], matches[0][1])
    if parsed is None:
        return None, "invalid_or_out_of_hk_coords"
    return parsed, None


def _upsert_routes(conn: sqlite3.Connection, rows: list[tuple[Any, ...]]) -> None:
    if not rows:
        return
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
        rows,
    )


def _upsert_stops(conn: sqlite3.Connection, rows: list[tuple[Any, ...]]) -> None:
    if not rows:
        return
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
        rows,
    )


def load_mtr_x4_to_sqlite(
    conn: sqlite3.Connection,
    mtr_dir: Path = DEFAULT_MTR_DIR,
    register_path: Path = DEFAULT_REGISTER_PATH,
    ddl_path: Path = DEFAULT_DDL_PATH,
    *,
    osm_rail_path: Path | None = None,
    min_coord_coverage: float = MIN_RAIL_COORD_COVERAGE,
    enforce_coverage: bool = False,
) -> dict[str, Any]:
    """Load MTR Heavy Rail, AEL, LRT, and MTR Bus fixtures into canonical DDL tables."""
    sources = require_tier_a_mtr_sources(register_path)
    conn.executescript(ddl_path.read_text(encoding="utf-8"))

    if osm_rail_path is not None:
        resolved_osm_path = Path(osm_rail_path)
    elif (mtr_dir / "osm_rail_stations.json").exists():
        resolved_osm_path = mtr_dir / "osm_rail_stations.json"
    else:
        resolved_osm_path = DEFAULT_OSM_RAIL_PATH

    file_by_source = {
        "mtr_lines_and_stations": mtr_dir / "mtr_lines_and_stations.csv",
        "mtr_lines_fares": mtr_dir / "mtr_lines_fares.csv",
        "lrt_routes_and_stops": mtr_dir / "lrt_routes_and_stops.csv",
        "lrt_fares": mtr_dir / "lrt_fares.csv",
        "mtr_bus_routes": mtr_dir / "mtr_bus_routes.csv",
        "mtr_bus_stops": mtr_dir / "mtr_bus_stops.csv",
        "osm_rail_stations": resolved_osm_path,
    }

    fetched_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    conn.executemany(
        """
        INSERT OR REPLACE INTO source_provenance (
            source_id, operator, licence_tier, licence_url, checked_at, fetched_at, raw_sha256
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        [
            (
                sid,
                meta.get("operator", ""),
                meta.get("licence_tier", "A"),
                meta.get("licence_url", ""),
                meta.get("checked_at", ""),
                fetched_at,
                _sha256_file(file_by_source[sid]),
            )
            for sid, meta in sources.items()
        ],
    )

    osm_idx = _load_osm_rail_index(file_by_source["osm_rail_stations"])

    quarantine: list[dict[str, str]] = []
    operator_route_counts: Counter[str] = Counter()
    coord_total: Counter[str] = Counter()
    coord_matched: Counter[str] = Counter()

    route_rows: dict[str, tuple[Any, ...]] = {}
    stop_rows: dict[str, tuple[Any, ...]] = {}
    grouped_rs: dict[str, list[tuple[Any, str]]] = defaultdict(list)
    route_uids_by_key: dict[tuple[str, str], set[str]] = defaultdict(set)
    tainted_keys: set[tuple[str, str]] = set()
    tainted_routes: set[str] = set()
    route_endpoints: dict[str, dict[str, tuple[str, str]]] = defaultdict(dict)

    # Track Station ID -> {operator: stop_uid} for fare_matrix lookups
    mtr_ael_by_station_id: dict[str, dict[str, str]] = defaultdict(dict)
    lrt_by_station_id: dict[str, str] = {}

    # 1. MTR Heavy Rail + AEL
    seen_mtr_ael_stops: set[str] = set()
    for row in _read_csv(file_by_source["mtr_lines_and_stations"]):
        if not any((v or "").strip() for v in row.values()):
            continue
        line_code = (row.get("Line Code") or "").strip().upper()
        direction = (row.get("Direction") or "").strip().upper()
        sta_code = (row.get("Station Code") or "").strip().upper()
        sta_id = (row.get("Station ID") or "").strip()
        name_zh = (row.get("Chinese Name") or "").strip()
        name_en = (row.get("English Name") or "").strip()
        raw_seq = row.get("Sequence")

        if not line_code:
            quarantine.append({"entity": "route_stop", "id": sta_code, "reason": "missing_line_code"})
            continue

        operator = "AEL" if line_code == "AEL" else "MTR"
        dir_spec = MTR_DIR_MAP.get(direction)
        if dir_spec is None:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{operator}:{line_code}:{direction}:{sta_code}",
                    "reason": f"unknown_bound:{direction}",
                }
            )
            tainted_keys.add((operator, line_code))
            continue

        bound, svc_type = dir_spec
        route_uid = f"{operator}:{line_code}:{bound}:{svc_type}"
        route_uids_by_key[(operator, line_code)].add(route_uid)

        if not sta_code:
            quarantine.append({"entity": "stop", "id": f"{operator}:{line_code}", "reason": "missing_stop_code"})
            tainted_routes.add(route_uid)
            continue

        stop_uid = f"{operator}:{sta_code}"
        if stop_uid not in seen_mtr_ael_stops:
            seen_mtr_ael_stops.add(stop_uid)
            coord_total[operator] += 1
            coords, err = _match_osm_coord(osm_idx, operator, name_en, name_zh, ref=sta_code)
            if err is not None:
                quarantine.append({"entity": "stop", "id": stop_uid, "reason": err})
                tainted_routes.add(route_uid)
                continue
            assert coords is not None
            coord_matched[operator] += 1
            stop_rows[stop_uid] = (
                stop_uid,
                operator,
                operator,
                sta_code,
                name_zh,
                name_en,
                coords[0],
                coords[1],
                1,
                "mtr_lines_and_stations",
                "osm_odbl",
            )
            if sta_id:
                mtr_ael_by_station_id[sta_id][operator] = stop_uid
        elif stop_uid not in stop_rows:
            # Previously quarantined stop -> taint this route_uid too
            tainted_routes.add(route_uid)
            continue

        grouped_rs[route_uid].append((raw_seq, stop_uid))
        route_endpoints[route_uid][stop_uid] = (name_zh, name_en)
        if route_uid not in route_rows:
            operator_route_counts[operator] += 1
            route_rows[route_uid] = (
                route_uid,
                operator,
                operator,
                line_code,
                bound,
                svc_type,
                0,
                "",
                "",
                "",
                "",
                None,
                1,
                None,
                None,
                "mtr_lines_and_stations",
            )

    # 2. LRT
    seen_lrt_stops: set[str] = set()
    for row in _read_csv(file_by_source["lrt_routes_and_stops"]):
        route_no = (row.get("Line Code") or "").strip().upper()
        raw_dir = row.get("Direction")
        stop_id = (row.get("Stop ID") or "").strip()
        name_zh = (row.get("Chinese Name") or "").strip()
        name_en = (row.get("English Name") or "").strip()
        raw_seq = row.get("Sequence")

        if not route_no:
            quarantine.append({"entity": "route_stop", "id": stop_id, "reason": "missing_route_code"})
            continue

        dir_int = _parse_strict_pos_seq(raw_dir)
        bound = LRT_DIR_MAP.get(dir_int) if dir_int is not None else None
        if bound is None:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"LRT:{route_no}:{raw_dir}:{stop_id}",
                    "reason": f"unknown_bound:{raw_dir}",
                }
            )
            tainted_keys.add(("LRT", route_no))
            continue

        route_uid = f"LRT:{route_no}:{bound}:1"
        route_uids_by_key[("LRT", route_no)].add(route_uid)

        if not stop_id:
            quarantine.append({"entity": "stop", "id": f"LRT:{route_no}", "reason": "missing_stop_id"})
            tainted_routes.add(route_uid)
            continue

        stop_code = (row.get("Stop Code") or "").strip().upper()
        stop_uid = f"LRT:{stop_id}"
        if stop_uid not in seen_lrt_stops:
            seen_lrt_stops.add(stop_uid)
            coord_total["LRT"] += 1
            coords, err = _match_osm_coord(osm_idx, "LRT", name_en, name_zh, ref=stop_code)
            if err is not None:
                quarantine.append({"entity": "stop", "id": stop_uid, "reason": err})
                tainted_routes.add(route_uid)
                continue
            assert coords is not None
            coord_matched["LRT"] += 1
            stop_rows[stop_uid] = (
                stop_uid,
                "LRT",
                "LRT",
                stop_id,
                name_zh,
                name_en,
                coords[0],
                coords[1],
                1,
                "lrt_routes_and_stops",
                "osm_odbl",
            )
            lrt_by_station_id[stop_id] = stop_uid
        elif stop_uid not in stop_rows:
            tainted_routes.add(route_uid)
            continue

        grouped_rs[route_uid].append((raw_seq, stop_uid))
        route_endpoints[route_uid][stop_uid] = (name_zh, name_en)
        if route_uid not in route_rows:
            operator_route_counts["LRT"] += 1
            route_rows[route_uid] = (
                route_uid,
                "LRT",
                "LRT",
                route_no,
                bound,
                "1",
                0,
                "",
                "",
                "",
                "",
                None,
                1,
                None,
                None,
                "lrt_routes_and_stops",
            )

    # 3. MTR Bus (CSV, NOT GTFS LRTFeeder dup)
    bus_routes_meta: dict[str, dict[str, str]] = {}
    for row in _read_csv(file_by_source["mtr_bus_routes"]):
        ref_id = (row.get("REFERENCE_ID") or row.get("ROUTE_ID") or "").strip().upper()
        if not ref_id:
            quarantine.append({"entity": "route", "id": "", "reason": "missing_route_code"})
            continue
        bus_routes_meta[ref_id] = {
            "name_zh": (row.get("ROUTE_NAME_CHI") or "").strip(),
            "name_en": (row.get("ROUTE_NAME_ENG") or "").strip(),
        }

    seen_bus_stops: set[str] = set()
    for row in _read_csv(file_by_source["mtr_bus_stops"]):
        ref_id = (row.get("REFERENCE_ID") or row.get("ROUTE_ID") or "").strip().upper()
        direction = (row.get("DIRECTION") or "").strip().upper()
        stop_id = (row.get("STATION_ID") or "").strip()
        name_zh = (row.get("STATION_NAME_CHI") or "").strip()
        name_en = (row.get("STATION_NAME_ENG") or "").strip()
        raw_seq = row.get("STATION_SEQNO")

        if not ref_id or ref_id not in bus_routes_meta:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"MTR_BUS:{ref_id}:{stop_id}",
                    "reason": "orphan_route",
                }
            )
            continue

        bound = BUS_DIR_MAP.get(direction)
        if bound is None:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"MTR_BUS:{ref_id}:{direction}:{stop_id}",
                    "reason": f"unknown_bound:{direction}",
                }
            )
            tainted_keys.add(("MTR_BUS", ref_id))
            continue

        route_uid = f"MTR_BUS:{ref_id}:{bound}:1"
        route_uids_by_key[("MTR_BUS", ref_id)].add(route_uid)

        if not stop_id:
            quarantine.append({"entity": "stop", "id": f"MTR_BUS:{ref_id}", "reason": "missing_stop_id"})
            tainted_routes.add(route_uid)
            continue

        stop_uid = f"MTR_BUS:{stop_id}"
        if stop_uid not in seen_bus_stops:
            seen_bus_stops.add(stop_uid)
            coord_total["MTR_BUS"] += 1
            coords = _parse_hk_coord(row.get("STATION_LATITUDE"), row.get("STATION_LONGITUDE"))
            if coords is None:
                quarantine.append(
                    {
                        "entity": "stop",
                        "id": stop_uid,
                        "reason": "invalid_or_out_of_hk_coords",
                    }
                )
                tainted_routes.add(route_uid)
                continue
            coord_matched["MTR_BUS"] += 1
            stop_rows[stop_uid] = (
                stop_uid,
                "MTR_BUS",
                "MTR_BUS",
                stop_id,
                name_zh,
                name_en,
                coords[0],
                coords[1],
                1,
                "mtr_bus_stops",
                "mtr_bus_csv",
            )
        elif stop_uid not in stop_rows:
            tainted_routes.add(route_uid)
            continue

        grouped_rs[route_uid].append((raw_seq, stop_uid))
        route_endpoints[route_uid][stop_uid] = (name_zh, name_en)
        if route_uid not in route_rows:
            operator_route_counts["MTR_BUS"] += 1
            route_rows[route_uid] = (
                route_uid,
                "MTR_BUS",
                "MTR_BUS",
                ref_id,
                bound,
                "1",
                0,
                "",
                "",
                "",
                "",
                None,
                1,
                None,
                None,
                "mtr_bus_routes",
            )

    # Apply order-independent bad-bound tainting after all loops
    for key in tainted_keys:
        tainted_routes.update(route_uids_by_key.get(key, set()))

    # Validate route_stop sets and fill route orig/dest names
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
            seq_int = _parse_strict_pos_seq(raw_seq)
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
            quarantine.append({"entity": "route_stop_set", "id": route_uid, "reason": "dup_seq"})
            continue

        sorted_items = sorted(parsed_seqs, key=lambda x: x[0])
        if [s for s, _ in sorted_items] != list(range(1, len(sorted_items) + 1)):
            quarantine.append({"entity": "route_stop_set", "id": route_uid, "reason": "gap_seq"})
            continue

        first_uid = sorted_items[0][1]
        last_uid = sorted_items[-1][1]
        orig_zh, orig_en = route_endpoints[route_uid].get(first_uid, ("", ""))
        dest_zh, dest_en = route_endpoints[route_uid].get(last_uid, ("", ""))
        old_r = route_rows[route_uid]
        route_rows[route_uid] = (
            old_r[0],
            old_r[1],
            old_r[2],
            old_r[3],
            old_r[4],
            old_r[5],
            old_r[6],
            orig_zh,
            orig_en,
            dest_zh,
            dest_en,
            old_r[11],
            old_r[12],
            old_r[13],
            old_r[14],
            old_r[15],
        )

        conn.execute("DELETE FROM route_stop WHERE route_uid = ?", (route_uid,))
        for seq_int, stop_uid in sorted_items:
            rs_rows.append((route_uid, seq_int, stop_uid, 1))

    _upsert_routes(conn, list(route_rows.values()))
    _upsert_stops(conn, list(stop_rows.values()))
    conn.executemany(
        "INSERT OR REPLACE INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES (?, ?, ?, ?)",
        rs_rows,
    )

    # 4. Fares -> fare_matrix (delete old per source_id before insert)
    fare_rows: list[tuple[Any, ...]] = []

    conn.execute("DELETE FROM fare_matrix WHERE source_id = ?", ("mtr_lines_fares",))
    for row in _read_csv(file_by_source["mtr_lines_fares"]):
        src_id = (row.get("SRC_STATION_ID") or "").strip()
        dst_id = (row.get("DEST_STATION_ID") or "").strip()
        src_ops = mtr_ael_by_station_id.get(src_id, {})
        dst_ops = mtr_ael_by_station_id.get(dst_id, {})
        explicit_op = (row.get("OPERATOR") or "").strip().upper()
        if explicit_op:
            if explicit_op not in ("MTR", "AEL"):
                quarantine.append(
                    {"entity": "fare_matrix", "id": f"{src_id}->{dst_id}", "reason": f"unknown_operator:{explicit_op}"}
                )
                continue
            shared_ops = [explicit_op] if explicit_op in src_ops and explicit_op in dst_ops else []
        else:
            common = set(src_ops.keys()) & set(dst_ops.keys())
            if "MTR" in common and "AEL" in common:
                shared_ops = ["MTR"]
            else:
                shared_ops = sorted(common)

        if not shared_ops:
            is_racecourse = (
                (src_id == "70" and bool(dst_ops))
                or (dst_id == "70" and bool(src_ops))
                or (src_id == "70" and dst_id == "70")
            )
            reason = "excluded_racecourse_station:70" if is_racecourse else "unknown_station"
            quarantine.append(
                {"entity": "fare_matrix", "id": f"MTR/AEL:{src_id}->{dst_id}", "reason": reason}
            )
            continue

        for col, fare_type in MTR_FARE_COLS:
            cents, ok = _parse_cents(row.get(col))
            if not ok:
                quarantine.append(
                    {
                        "entity": "fare_matrix",
                        "id": f"MTR/AEL:{src_id}->{dst_id}:{fare_type}",
                        "reason": f"invalid_fare:{row.get(col)}",
                    }
                )
                continue
            if cents is None:
                continue
            for op in shared_ops:
                fare_rows.append((src_ops[op], dst_ops[op], fare_type, cents, op, None, "mtr_lines_fares"))

    conn.execute("DELETE FROM fare_matrix WHERE source_id = ?", ("lrt_fares",))
    for row in _read_csv(file_by_source["lrt_fares"]):
        src_id = (row.get("from_station_id") or "").strip()
        dst_id = (row.get("to_station_id") or "").strip()
        from_uid = lrt_by_station_id.get(src_id)
        to_uid = lrt_by_station_id.get(dst_id)
        if not from_uid or not to_uid:
            quarantine.append(
                {"entity": "fare_matrix", "id": f"LRT:{src_id}->{dst_id}", "reason": "unknown_station"}
            )
            continue

        for col, fare_type in LRT_FARE_COLS:
            cents, ok = _parse_cents(row.get(col))
            if not ok:
                quarantine.append(
                    {
                        "entity": "fare_matrix",
                        "id": f"LRT:{src_id}->{dst_id}:{fare_type}",
                        "reason": f"invalid_fare:{row.get(col)}",
                    }
                )
                continue
            if cents is None:
                continue
            fare_rows.append((from_uid, to_uid, fare_type, cents, "LRT", None, "lrt_fares"))

    conn.executemany(
        """
        INSERT OR REPLACE INTO fare_matrix (
            from_stop_uid, to_stop_uid, fare_type, cents, operator, route_uid, source_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        fare_rows,
    )

    # Populate official MTR / AEL / LRT daily operating hours into `first_last`
    # so Route Detail status dots accurately reflect daytime service vs overnight
    # closure instead of permanently falling into `noSchedule` grey (Issue #17).
    _RAIL_FIRST_LAST_BY_LINE: dict[tuple[str, str], tuple[str, str]] = {
        ("AEL", "1"): ("05:50:00", "24:48:00"),
        ("DRL", "1"): ("06:15:00", "24:45:00"),
        ("EAL", "1"): ("05:28:00", "24:28:00"),
        ("EAL", "LMC"): ("06:30:00", "22:55:00"),
        ("ISL", "1"): ("05:55:00", "24:55:00"),
        ("KTL", "1"): ("05:55:00", "24:55:00"),
        ("SIL", "1"): ("06:00:00", "24:55:00"),
        ("TCL", "1"): ("06:00:00", "24:50:00"),
        ("TKL", "1"): ("05:57:00", "24:55:00"),
        ("TKL", "LHP"): ("05:57:00", "24:50:00"),
        ("TML", "1"): ("05:45:00", "24:50:00"),
        ("TWL", "1"): ("05:55:00", "24:55:00"),
    }
    rail_fl_rows: list[tuple[str, str, str, str]] = []
    for ruid, op, rc, svc in conn.execute(
        "SELECT route_uid, operator, route_code, svc_type FROM route WHERE active = 1 AND operator IN ('MTR', 'AEL', 'LRT')"
    ).fetchall():
        if op == "LRT":
            ft, lt = ("05:30:00", "24:50:00")
        else:
            ft, lt = _RAIL_FIRST_LAST_BY_LINE.get(
                (str(rc or "").upper(), str(svc or "1").upper()),
                ("05:55:00", "24:55:00"),
            )
        rail_fl_rows.append((str(ruid), "ALL", ft, lt))
    if rail_fl_rows:
        conn.executemany(
            "INSERT OR IGNORE INTO first_last (route_uid, day_type, first_time, last_time) VALUES (?, ?, ?, ?)",
            rail_fl_rows,
        )

    conn.commit()

    table_counts = {
        tbl: conn.execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0]
        for tbl in ("route", "stop", "route_stop", "fare_matrix", "source_provenance")
    }
    coord_coverage: dict[str, dict[str, Any]] = {}
    coverage_below_threshold: list[dict[str, Any]] = []
    for op in ("MTR", "AEL", "LRT", "MTR_BUS"):
        matched = coord_matched[op]
        total = coord_total[op]
        ratio = round((matched / total) if total > 0 else 1.0, 4)
        coord_coverage[op] = {"matched": matched, "total": total, "ratio": ratio}
        if op in ("MTR", "AEL", "LRT") and total > 0 and ratio < min_coord_coverage:
            coverage_below_threshold.append({
                "operator": op,
                "matched": matched,
                "total": total,
                "ratio": ratio,
                "min_required": min_coord_coverage,
            })
    if enforce_coverage and coverage_below_threshold:
        raise ValueError(f"OSM rail coord coverage below {min_coord_coverage:.0%}: {coverage_below_threshold}")
    return {
        "operator_route_counts": dict(sorted(operator_route_counts.items())),
        "coord_coverage": coord_coverage,
        "coverage_below_threshold": coverage_below_threshold,
        "table_counts": table_counts,
        "quarantine": quarantine,
    }


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Parse MTRx4 (MTR, AEL, LRT, MTR Bus) fixtures into HopHK canonical DDL."
    )
    parser.add_argument(
        "--fixture-summary",
        action="store_true",
        help="Load MTRx4 fixtures into in-memory SQLite and print JSON counts, coverage, and quarantine list.",
    )
    args = parser.parse_args()
    if args.fixture_summary:
        conn = sqlite3.connect(":memory:")
        report = load_mtr_x4_to_sqlite(conn)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        conn.close()


if __name__ == "__main__":
    main()

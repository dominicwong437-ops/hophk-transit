"""MTRx4 static ETL parser (Heavy Rail, AEL, LRT, MTR Bus) into HopHK canonical DDL v1.

Enforces:
- Strict licence_tier == "A" gate from pipeline/source_register.yaml for:
  mtr_lines_and_stations, mtr_lines_fares, lrt_routes_and_stops, lrt_fares,
  mtr_bus_routes, mtr_bus_stops, csdi_mtr_mst, landsd_igeocom.
- 4 distinct operators/modes with NO cross-operator pole merging and has_eta = 1:
  * MTR (Heavy Rail): route_uid="MTR:{line}:{bound}:1", stop_uid="MTR:{sta_code}"
    (shared sta_code across MTR lines shares ONE stop), coord_source="csdi_mst".
    Direction: UT -> O, DT -> I.
  * AEL (line == "AEL"): route_uid="AEL:AEL:{bound}:1", stop_uid="AEL:{sta_code}"
    (separate pole from MTR:{sta_code}), coord_source="csdi_mst".
    Direction: UT -> O, DT -> I.
  * LRT: route_uid="LRT:{route_no}:{bound}:1", stop_uid="LRT:{stop_id}",
    coord_source="landsd_igeocom". Direction: 1 -> O, 2 -> I.
  * MTR_BUS (from CSV, NOT GTFS LRTFeeder dup):
    route_uid="MTR_BUS:{route_code}:{bound}:1", stop_uid="MTR_BUS:{stop_id}",
    coord_source="mtr_bus_csv". Direction: O/I.
- Coordinate matching: normalized EN+ZH name against CSDI MST polygon centroids
  (station points only, NOT exit-level) and LandsD iGeoCom points. Unmatched,
  ambiguous/duplicate, or missing/OOB HK coords quarantine the stop and taint
  its route_stop sets (0 rows written). Reports matched/total per operator.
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

REQUIRED_SOURCES = (
    "mtr_lines_and_stations",
    "mtr_lines_fares",
    "lrt_routes_and_stops",
    "lrt_fares",
    "mtr_bus_routes",
    "mtr_bus_stops",
    "csdi_mtr_mst",
    "landsd_igeocom",
)

HK_LAT_MIN, HK_LAT_MAX = 22.1, 22.6
HK_LON_MIN, HK_LON_MAX = 113.8, 114.5
MAX_FARE_CENTS = 100_000

_POS_SEQ_RE = re.compile(r"^[0-9]+(?:\.0+)?$", re.ASCII)
_NON_ALNUM_RE = re.compile(r"[^a-z0-9]+")

MTR_DIR_MAP = {"UT": "O", "DT": "I"}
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
    if s.endswith(" station"):
        s = s[:-8].strip()
    return _NON_ALNUM_RE.sub(" ", s).strip()


def _norm_zh(raw: Any) -> str:
    if raw is None or isinstance(raw, bool):
        return ""
    s = "".join(str(raw).split())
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


def _geometry_to_lat_lon(geom: dict[str, Any] | None) -> tuple[Any, Any]:
    if not isinstance(geom, dict):
        return None, None
    gtype = geom.get("type")
    coords = geom.get("coordinates")
    if gtype == "Point" and isinstance(coords, list) and len(coords) >= 2:
        return coords[1], coords[0]
    if gtype == "Polygon" and isinstance(coords, list) and coords:
        ring = coords[0]
        if isinstance(ring, list) and ring:
            pts = ring[:-1] if len(ring) > 1 and ring[0] == ring[-1] else ring
            valid_pts = [p for p in pts if isinstance(p, list) and len(p) >= 2]
            if valid_pts:
                try:
                    lon = sum(float(p[0]) for p in valid_pts) / len(valid_pts)
                    lat = sum(float(p[1]) for p in valid_pts) / len(valid_pts)
                    return lat, lon
                except (TypeError, ValueError):
                    return None, None
    return None, None


def _load_coord_index(
    path: Path,
    terminal_type_filter: str | None = None,
) -> dict[tuple[str, str], list[tuple[Any, Any]]]:
    """Load CSDI MST or LandsD iGeoCom GeoJSON/JSON/CSV into (norm_en, norm_zh) -> [(lat, lon)]."""
    idx: dict[tuple[str, str], list[tuple[Any, Any]]] = defaultdict(list)
    if path.suffix.lower() == ".csv":
        for row in _read_csv(path):
            key = (
                _norm_en(row.get("EnglishName") or row.get("name_en") or row.get("NAME_EN")),
                _norm_zh(row.get("ChineseName") or row.get("name_zh") or row.get("NAME_TC")),
            )
            if key[0] and key[1]:
                idx[key].append(
                    (
                        row.get("lat") or row.get("latitude") or row.get("LAT"),
                        row.get("lon") or row.get("longitude") or row.get("LON"),
                    )
                )
        return idx

    payload = json.loads(path.read_text(encoding="utf-8"))
    features = payload.get("features", []) if isinstance(payload, dict) else []
    for feat in features:
        if not isinstance(feat, dict):
            continue
        props = feat.get("properties") or {}
        if terminal_type_filter is not None and props.get("TerminalType") != terminal_type_filter:
            continue
        key = (
            _norm_en(props.get("EnglishName") or props.get("name_en")),
            _norm_zh(props.get("ChineseName") or props.get("name_zh")),
        )
        if not (key[0] and key[1]):
            continue
        lat, lon = _geometry_to_lat_lon(feat.get("geometry"))
        idx[key].append((lat, lon))
    return idx


def _match_coord(
    idx: dict[tuple[str, str], list[tuple[Any, Any]]],
    name_en: str,
    name_zh: str,
) -> tuple[tuple[float, float] | None, str | None]:
    key = (_norm_en(name_en), _norm_zh(name_zh))
    if not (key[0] and key[1]):
        return None, "coord_unmatched"
    matches = idx.get(key, [])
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
) -> dict[str, Any]:
    """Load MTR Heavy Rail, AEL, LRT, and MTR Bus fixtures into canonical DDL tables."""
    sources = require_tier_a_mtr_sources(register_path)
    conn.executescript(ddl_path.read_text(encoding="utf-8"))

    file_by_source = {
        "mtr_lines_and_stations": mtr_dir / "mtr_lines_and_stations.csv",
        "mtr_lines_fares": mtr_dir / "mtr_lines_fares.csv",
        "lrt_routes_and_stops": mtr_dir / "lrt_routes_and_stops.csv",
        "lrt_fares": mtr_dir / "lrt_fares.csv",
        "mtr_bus_routes": mtr_dir / "mtr_bus_routes.csv",
        "mtr_bus_stops": mtr_dir / "mtr_bus_stops.csv",
        "csdi_mtr_mst": mtr_dir / "csdi_mtr_mst.geojson",
        "landsd_igeocom": mtr_dir / "landsd_igeocom.json",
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

    csdi_idx = _load_coord_index(file_by_source["csdi_mtr_mst"], terminal_type_filter="MST")
    igeocom_idx = _load_coord_index(file_by_source["landsd_igeocom"])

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
        bound = MTR_DIR_MAP.get(direction)
        if bound is None:
            quarantine.append(
                {
                    "entity": "route_stop",
                    "id": f"{operator}:{line_code}:{direction}:{sta_code}",
                    "reason": f"unknown_bound:{direction}",
                }
            )
            tainted_keys.add((operator, line_code))
            continue

        route_uid = f"{operator}:{line_code}:{bound}:1"
        route_uids_by_key[(operator, line_code)].add(route_uid)

        if not sta_code:
            quarantine.append({"entity": "stop", "id": f"{operator}:{line_code}", "reason": "missing_stop_code"})
            tainted_routes.add(route_uid)
            continue

        stop_uid = f"{operator}:{sta_code}"
        if stop_uid not in seen_mtr_ael_stops:
            seen_mtr_ael_stops.add(stop_uid)
            coord_total[operator] += 1
            coords, err = _match_coord(csdi_idx, name_en, name_zh)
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
                "csdi_mst",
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

        stop_uid = f"LRT:{stop_id}"
        if stop_uid not in seen_lrt_stops:
            seen_lrt_stops.add(stop_uid)
            coord_total["LRT"] += 1
            coords, err = _match_coord(igeocom_idx, name_en, name_zh)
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
                "landsd_igeocom",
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
            quarantine.append(
                {"entity": "fare_matrix", "id": f"MTR/AEL:{src_id}->{dst_id}", "reason": "unknown_station"}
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
    conn.commit()

    table_counts = {
        tbl: conn.execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0]
        for tbl in ("route", "stop", "route_stop", "fare_matrix", "source_provenance")
    }
    coord_coverage = {
        op: {"matched": coord_matched[op], "total": coord_total[op]}
        for op in ("MTR", "AEL", "LRT", "MTR_BUS")
    }
    return {
        "operator_route_counts": dict(sorted(operator_route_counts.items())),
        "coord_coverage": coord_coverage,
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

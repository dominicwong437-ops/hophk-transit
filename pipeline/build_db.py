"""Offline SQLite builder, stop-group/alias builder, quality gates, and dry-run manifest.

T9 scope:
- Loads all 7 ETL modules in order from local fixtures into a single SQLite DB (DDL v2)
  via an atomic temp file.
- Builds deterministic stop groups (poles remain unmerged!) with strict normalization,
  <=100m chain-link clustering, <=300m cluster diameter cap (deterministic split), and
  optional curated cross-name overrides.
- Builds stop_alias rows (source zh/en + search-only variant fold incl. 邨/村 + curated
  overrides; NEVER folds 美/尾/督/篤).
- Rebuilds stop_rowid_map, stop_fts, stop_rtree; runs VACUUM, ANALYZE, journal_mode=DELETE;
  produces deterministic gzip copy.
- Evaluates fail-closed quality gates returning named failures; writes NO partial output
  on any gate failure.
- Emits unsigned dry-run manifest (dry_run=true, signature=null) with SHA-256 + sizes for
  both raw and gzipped DBs. Downstream prod consumers MUST fail closed on unsigned/dry-run
  manifests via validate_manifest_for_prod().
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import math
import os
import re
import sqlite3
import tempfile
import unicodedata
from collections import Counter, defaultdict
from datetime import date, datetime, timezone
from pathlib import Path
import sys
from typing import Any

import yaml

from pipeline.etl.ctb import load_ctb_to_sqlite
from pipeline.etl.bbi import BBI_EXCEPTION_TIER, load_bbi_to_sqlite
from pipeline.etl.ferry_variant import (
    DEFAULT_SEED_PATH as DEFAULT_FERRY_VARIANT_SEED,
    load_ferry_variants_to_sqlite,
)
from pipeline.etl.gmb import load_gmb_to_sqlite
from pipeline.etl.kmb_lwb import load_kmb_lwb_to_sqlite
from pipeline.etl.mtr import load_mtr_x4_to_sqlite
from pipeline.etl.nlb import load_nlb_to_sqlite
from pipeline.etl.td_gtfs import load_gtfs_to_sqlite
from pipeline.etl.td_gtfs_fares import apply_td_gtfs_fares_to_sqlite
from pipeline.etl.td_journey_time import (
    join_journey_times_to_routes,
    load_journey_times_from_dir,
)
from pipeline.etl.tram_ferry import load_tram_ferry_to_sqlite

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_REGISTER_PATH = REPO_ROOT / "pipeline" / "source_register.yaml"
DEFAULT_DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"
DEFAULT_FIXTURES_DIR = REPO_ROOT / "pipeline" / "fixtures"

EXPECTED_SCHEMA_VERSION = 4
DEFAULT_MIN_APP_VERSION = "0.1.0"

HK_LAT_MIN, HK_LAT_MAX = 22.1, 22.6
HK_LON_MIN, HK_LON_MAX = 113.8, 114.5

CHAIN_LINK_MAX_M = 100.0
CLUSTER_DIAMETER_MAX_M = 300.0

RAW_MAX_BYTES = 80 * 1024 * 1024
GZ_MAX_BYTES = 25 * 1024 * 1024

FARE_CENTS_MIN = 0
FARE_CENTS_MAX = 50000

DEFAULT_OPERATOR_FLOORS: dict[str, int] = {
    "KMB": 1,
    "LWB": 1,
    "CTB": 1,
    "NLB": 1,
    "GMB": 1,
    "TRAM": 1,
    "FERRY": 1,
    "MTR": 1,
    "AEL": 1,
    "LRT": 1,
    "MTR_BUS": 1,
}

# Live production floors (~80% of T10b-fix8 verified live run 51948946831 + local live snapshot).
# Verified live route counts: KMB=1170, LWB=150, CTB=500, NLB=66, GMB=1167, TRAM=12,
# FERRY=104, MTR=22 (incl. LMC/LHP branches), AEL=2, LRT=22, MTR_BUS=58.
LIVE_OPERATOR_ROUTE_FLOORS: dict[str, int] = {
    "KMB": 1000,
    "LWB": 120,
    "CTB": 400,
    "NLB": 50,
    "GMB": 900,
    "TRAM": 10,
    "FERRY": 80,
    "MTR": 18,
    "AEL": 2,
    "LRT": 18,
    "MTR_BUS": 45,
}

# Verified live stop counts: KMB/LWB=6767, CTB>500, NLB=332, GMB=4796, TRAM=117,
# FERRY=72, MTR=95, AEL=5, LRT=68, MTR_BUS=719.
LIVE_OPERATOR_STOP_FLOORS: dict[str, int] = {
    "KMB/LWB": 5500,
    "CTB": 500,
    "NLB": 250,
    "GMB": 4000,
    "TRAM": 90,
    "FERRY": 55,
    "MTR": 85,
    "AEL": 4,
    "LRT": 60,
    "MTR_BUS": 550,
}

# Explicit expected-exclusion allowlist for out-of-scope TD GTFS agencies.
# Anything outside these narrow structural classes is classified as unexpected.
EXPECTED_EXCLUDED_AGENCIES: frozenset[str] = frozenset({"DB", "XB", "PI", "PTRAM"})
EXPECTED_API_ONLY_MODULES: frozenset[str] = frozenset({"kmb_lwb", "ctb"})

# Narrow, expiring allowlist for verified upstream operator defects (never blind silencing).
# Keyed strictly by (module, entity, id, reason). Expired entries revert to unexpected
# automatically so the pipeline forces a live recheck after recheck_after.
EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS: dict[tuple[str, str, str, str], dict[str, str]] = {
    (
        "kmb_lwb",
        "route_stop",
        "76A:O:1:A5CCD492A487E458",
        "orphan_stop:A5CCD492A487E458",
    ): {
        "evidence": (
            "Live KMB /v1/transport/kmb/stop/A5CCD492A487E458 returns {\"data\":{}} "
            "and stop is absent from /stop (6767 stops); GTFS static fallback preserved for KMB:76A:O:1."
        ),
        "recheck_after": "2027-01-26",
    },
    (
        "kmb_lwb",
        "route_stop_set",
        "KMB:76A:O:1",
        "gap_seq",
    ): {
        "evidence": (
            "Resulting seq gap on KMB:76A:O:1 after dropping upstream-deleted stop "
            "A5CCD492A487E458 (seq 5); GTFS static fallback preserved for KMB:76A:O:1."
        ),
        "recheck_after": "2027-01-26",
    },
    (
        "kmb_lwb",
        "route_stop",
        "72X:I:1:D1476B95BBD127BA",
        "orphan_stop:D1476B95BBD127BA",
    ): {
        "evidence": (
            "Observed in GHA run 53318236665 (2027-01-02): KMB 72X:I:1 references "
            "stop D1476B95BBD127BA which is absent from /v1/transport/kmb/stop; "
            "GTFS static fallback preserved for KMB:72X:I:1."
        ),
        "recheck_after": "2027-02-02",
    },
    (
        "kmb_lwb",
        "route_stop_set",
        "KMB:72X:I:1",
        "gap_seq",
    ): {
        "evidence": (
            "Resulting seq gap on KMB:72X:I:1 after dropping upstream-missing stop "
            "D1476B95BBD127BA in GHA run 53318236665 (2027-01-02); GTFS static fallback preserved."
        ),
        "recheck_after": "2027-02-02",
    },
    # Verified live KMB /route vs /route-stop drift (GHA run 52201336226, 2026-12-28):
    # routes 270:O:2, 270:I:1, 273B:I:1 briefly mismatched between cached /route and /route-stop.
    **{
        ("kmb_lwb", "route_stop", item_id, "orphan_route"): {
            "evidence": (
                "Verified KMB /v1/transport/kmb/route/ vs /route-stop/ drift on "
                "270:O:2 / 270:I:1 / 273B:I:1 in GHA run 52201336226 (2026-12-28)."
            ),
            "recheck_after": "2027-01-27",
        }
        for item_id in (
            "270:O:2:DE9F24A5FF5A89E9",
            "270:O:2:1A900DC34DE206FD",
            "270:O:2:EE775A73D626A46E",
            "270:O:2:D417A444017171C6",
            "270:O:2:9CA76C3AEAB52DC2",
            "270:I:1:E86A26B1A389C290",
            "270:I:1:CF94083CB24CF4E5",
            "270:I:1:4A76CDB32FA69BC6",
            "270:I:1:583E102838FA4D0A",
            "270:I:1:6F11F73C749338DB",
            "270:I:1:57E8A522E2C638FD",
            "270:I:1:F118B7D39DA9A9C3",
            "270:I:1:945D74B7F76C0FAD",
            "270:I:1:DF0C4F9561000773",
            "270:I:1:11B894BF379B1BFC",
            "270:I:1:DE9F24A5FF5A89E9",
            "273B:I:1:9CA76C3AEAB52DC2",
            "273B:I:1:F19EA5A24A38C94C",
            "273B:I:1:583E102838FA4D0A",
        )
    },
}


def is_expected_exclusion(item: dict[str, Any], *, as_of: date | None = None) -> bool:
    """Return True only for strictly verified structural exclusions (never blind silencing).

    Expected classes:
    - Out-of-scope TD GTFS agencies (DB, XB, PI, PTRAM).
    - MTR fare_matrix pairs referencing Racecourse station ID 70 (race-day-only,
      absent from official mtr_lines_and_stations.csv).
    - KMB/CTB API-only special/event/cemetery/chartered/night-pass routes omitted
      from TD biweekly GTFS (`gtfs_lookup_miss`) and stops cascading strictly from
      those excluded routes (`orphan_route_from_gtfs_miss`). Genuine `orphan_route`
      remains unexpected.
    - Confirmed, time-bounded upstream defects listed verbatim in
      EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS (currently only KMB `76A:O:1` deleted stop
      `A5CCD492A487E458` and its resulting `gap_seq`, recheck after 2027-01-26). Any
      other `orphan_stop` or `gap_seq` remains strictly unexpected.
    """
    reason = str(item.get("reason") or "").strip()
    module = str(item.get("module") or "").strip()
    entity = str(item.get("entity") or "").strip()
    item_id = str(item.get("id") or "").strip()
    if reason == "excluded_agency":
        return str(item.get("agency_id") or "").strip().upper() in EXPECTED_EXCLUDED_AGENCIES
    if reason.startswith("excluded_agency:"):
        agency = reason.split(":", 1)[1].strip().upper()
        return agency in EXPECTED_EXCLUDED_AGENCIES
    if reason == "excluded_racecourse_station:70" and module == "mtr_x4" and entity == "fare_matrix":
        return True
    if reason == "gtfs_lookup_miss" and module in EXPECTED_API_ONLY_MODULES and entity == "route":
        return True
    if reason == "orphan_route_from_gtfs_miss" and module in EXPECTED_API_ONLY_MODULES and entity == "route_stop":
        return True
    defect_meta = EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS.get((module, entity, item_id, reason))
    if defect_meta is not None:
        today = as_of if as_of is not None else datetime.now(timezone.utc).date()
        return today <= date.fromisoformat(defect_meta["recheck_after"])
    return False


def _quarantine_reason_key(item: dict[str, Any]) -> str:
    reason = str(item.get("reason") or "").strip() or "unknown"
    if reason == "excluded_agency":
        agency = str(item.get("agency_id") or "").strip().upper()
        if agency:
            return f"excluded_agency:{agency}"
    return reason


def classify_quarantine(
    quarantine: list[dict[str, Any]],
    *,
    as_of: date | None = None,
) -> dict[str, Any]:
    """Split quarantine items into expected_excluded vs unexpected with module/reason counts."""
    expected_excluded: list[dict[str, Any]] = []
    unexpected: list[dict[str, Any]] = []
    exp_by_mod: Counter[str] = Counter()
    exp_by_reason: Counter[str] = Counter()
    unexp_by_mod: Counter[str] = Counter()
    unexp_by_reason: Counter[str] = Counter()

    for item in quarantine:
        mod = str(item.get("module") or "unknown")
        rkey = _quarantine_reason_key(item)
        if is_expected_exclusion(item, as_of=as_of):
            expected_excluded.append(item)
            exp_by_mod[mod] += 1
            exp_by_reason[rkey] += 1
        else:
            unexpected.append(item)
            unexp_by_mod[mod] += 1
            unexp_by_reason[rkey] += 1

    return {
        "expected_excluded": expected_excluded,
        "unexpected": unexpected,
        "expected_excluded_count": len(expected_excluded),
        "unexpected_count": len(unexpected),
        "expected_excluded_by_module": dict(sorted(exp_by_mod.items())),
        "expected_excluded_by_reason": dict(sorted(exp_by_reason.items())),
        "unexpected_by_module": dict(sorted(unexp_by_mod.items())),
        "unexpected_by_reason": dict(sorted(unexp_by_reason.items())),
    }

# Strict CJK character folds allowed for automatic stop_group matching.
# NEVER fold 美/尾 or 督/篤 (handled via curated alias/override only).
# NEVER fold 邨/村 in strict stop_group matching (search-only below).
STRICT_VARIANT_TRANS = str.maketrans({
    "巿": "市",
    "臺": "台",
})

# Search-only variant folds applied to stop_alias.alias_norm (source display preserved).
SEARCH_VARIANT_TRANS = str.maketrans({
    "巿": "市",
    "臺": "台",
    "邨": "村",
})

EN_ABBREV_MAP: dict[str, str] = {
    "rd": "road",
    "st": "street",
    "ave": "avenue",
    "blvd": "boulevard",
    "est": "estate",
    "stn": "station",
    "ctr": "centre",
}

_PUNCT_WS_RE = re.compile(r"[\s\-_/.,;:()\[\]{}'\"`~!@#$%^&*+=<>?\\|]+")
_EN_TOKEN_RE = re.compile(r"[a-z0-9]+")


_OP_PREFIX_RE = re.compile(r"^\s*\[[^\]]{1,24}\]\s*")
_DIRTY_SPLIT_RE = re.compile(r"\s*(?:\||<br\s*/?>)\s*", re.IGNORECASE)
OVERRIDE_MAX_DIST_M = 500.0


def split_dirty_stop_name(text: str | None) -> list[str]:
    """Strip leading [operator] prefix and split pipe/'<BR>' dirty stop names."""
    if not text:
        return []
    cleaned = _OP_PREFIX_RE.sub("", text).strip()
    if not cleaned:
        return []
    parts = [p.strip() for p in _DIRTY_SPLIT_RE.split(cleaned) if p.strip()]
    return parts


def normalize_strict(text: str | None) -> str:
    """Strict normalization for stop_group auto-matching: strip [op], split |/<BR>, NFKC + 巿/市 + 臺/台."""
    if not text:
        return ""
    parts = split_dirty_stop_name(text)
    head = parts[0] if parts else text
    s = unicodedata.normalize("NFKC", head).translate(STRICT_VARIANT_TRANS).lower()
    return _PUNCT_WS_RE.sub("", s)


_BAY_TAG_RE = re.compile(r"\s*[\(\[（【]\s*(?:[A-Z]{1,2}\d{1,3}|\d{1,2}\s*號?月台)\s*[\)\]）】]")
_ROAD_SUFFIX_RE = re.compile(r"[,，]\s*[^,，]+$")
_POS_SUFFIX_RE = re.compile(r"(?:巴士總站|總站|外|對面|附近|對開)$")


def normalize_stop_group_key(text: str | None) -> str:
    """Group-matching normalization stripping bay codes (e.g. (B1)) and road/position qualifiers.

    Allows same-pavement cross-operator poles such as `豐景園` (KMB) and `豐景園, 海珠路` (CTB)
    or `城門隧道轉車站 (B1)` and `城門隧道轉車站 (B2)` to group consistently for BBI and hub matching.
    """
    if not text:
        return ""
    parts = split_dirty_stop_name(text)
    head = parts[0] if parts else text
    s = unicodedata.normalize("NFKC", head).translate(STRICT_VARIANT_TRANS)
    s = _BAY_TAG_RE.sub("", s).strip()
    # Strip leading "海珠路, 豐景園外" -> "豐景園外" or trailing "豐景園, 海珠路" -> "豐景園"
    if "," in s or "，" in s:
        segs = [seg.strip() for seg in re.split(r"[,，]", s) if seg.strip()]
        if len(segs) >= 2:
            # Prefer segment that does NOT look like a bare road/street name.
            road_endings = ("路", "道", "街", "徑", "里", "坊", "走廊", "公路", "road", "street", "avenue", "lane")
            non_road = [seg for seg in segs if not seg.lower().endswith(road_endings)]
            s = non_road[0] if non_road else segs[0]
    s = re.sub(r"^近", "", s).strip()
    stripped_pos = _POS_SUFFIX_RE.sub("", s).strip()
    if len(stripped_pos) >= 2:
        s = stripped_pos
    key = _PUNCT_WS_RE.sub("", s.lower())
    return key or normalize_strict(text)



def apply_search_variants(text: str) -> str:
    """Apply NFKC + search-only CJK variants (incl. 邨/村) preserving readability."""
    return unicodedata.normalize("NFKC", text).translate(SEARCH_VARIANT_TRANS).strip()


def normalize_search(text: str | None) -> str:
    """Search normalization for stop_alias.alias_norm: NFKC + 巿/市 + 臺/台 + 邨/村 + EN abbrev."""
    if not text:
        return ""
    s = unicodedata.normalize("NFKC", text).translate(SEARCH_VARIANT_TRANS).lower()
    # Expand standalone ASCII word abbreviations before removing separators.
    parts = re.split(r"([a-z0-9]+)", s)
    expanded: list[str] = []
    for part in parts:
        if part and _EN_TOKEN_RE.fullmatch(part):
            expanded.append(EN_ABBREV_MAP.get(part, part))
        else:
            expanded.append(part)
    s = "".join(expanded)
    return _PUNCT_WS_RE.sub("", s)


def haversine_m(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    """Great-circle distance between two WGS-84 coordinates in meters."""
    r = 6371000.0
    p1 = math.radians(lat1)
    p2 = math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2.0) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2.0) ** 2
    return 2.0 * r * math.asin(min(1.0, math.sqrt(a)))


def cluster_diameter_m(members: list[dict[str, Any]]) -> float:
    """Max pairwise haversine distance among members in meters."""
    if len(members) <= 1:
        return 0.0
    best = 0.0
    for i in range(len(members)):
        mi = members[i]
        for j in range(i + 1, len(members)):
            mj = members[j]
            d = haversine_m(mi["lat"], mi["lon"], mj["lat"], mj["lon"])
            if d > best:
                best = d
    return best


def _connected_components(nodes: list[dict[str, Any]], max_edge_m: float) -> list[list[dict[str, Any]]]:
    n = len(nodes)
    visited = [False] * n
    comps: list[list[dict[str, Any]]] = []
    for start in range(n):
        if visited[start]:
            continue
        stack = [start]
        visited[start] = True
        comp: list[dict[str, Any]] = []
        while stack:
            u = stack.pop()
            comp.append(nodes[u])
            nu = nodes[u]
            for v in range(n):
                if not visited[v]:
                    nv = nodes[v]
                    if haversine_m(nu["lat"], nu["lon"], nv["lat"], nv["lon"]) <= max_edge_m:
                        visited[v] = True
                        stack.append(v)
        comp.sort(key=lambda s: s["stop_uid"])
        comps.append(comp)
    comps.sort(key=lambda c: c[0]["stop_uid"])
    return comps


def _split_component_by_diameter(
    comp: list[dict[str, Any]],
    max_edge_m: float = CHAIN_LINK_MAX_M,
    max_diam_m: float = CLUSTER_DIAMETER_MAX_M,
) -> list[list[dict[str, Any]]]:
    """Deterministically split a connected component so every sub-cluster has diameter <= max_diam_m."""
    remaining = sorted(comp, key=lambda s: s["stop_uid"])
    clusters: list[list[dict[str, Any]]] = []
    while remaining:
        seed = remaining.pop(0)
        cluster = [seed]
        changed = True
        while changed:
            changed = False
            next_remaining: list[dict[str, Any]] = []
            for cand in remaining:
                within_link = any(
                    haversine_m(cand["lat"], cand["lon"], m["lat"], m["lon"]) <= max_edge_m
                    for m in cluster
                )
                within_diam = all(
                    haversine_m(cand["lat"], cand["lon"], m["lat"], m["lon"]) <= max_diam_m
                    for m in cluster
                )
                if within_link and within_diam:
                    cluster.append(cand)
                    changed = True
                else:
                    next_remaining.append(cand)
            remaining = next_remaining
        cluster.sort(key=lambda s: s["stop_uid"])
        clusters.append(cluster)
    clusters.sort(key=lambda c: c[0]["stop_uid"])
    return clusters


def _make_group_id(group_type: str, stop_uids: list[str]) -> str:
    payload = f"{group_type}:" + ",".join(sorted(stop_uids))
    return "grp_" + hashlib.sha256(payload.encode("utf-8")).hexdigest()[:12]


def _group_disambiguator(members: list[dict[str, Any]]) -> str:
    modes = sorted({str(m["mode"]) for m in members if m.get("mode")})
    return "/".join(modes) if modes else "UNKNOWN"


def _load_tier_a_source_ids(register_path: Path) -> set[str]:
    entries = yaml.safe_load(register_path.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list")
    return {str(e["source_id"]) for e in entries if e.get("licence_tier") == "A"}


def _load_bbi_exception_source_ids(register_path: Path) -> set[str]:
    entries = yaml.safe_load(register_path.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list")
    return {str(e["source_id"]) for e in entries if e.get("licence_tier") == BBI_EXCEPTION_TIER}


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _gzip_deterministic(src_path: Path, dst_path: Path) -> None:
    with src_path.open("rb") as f_in, dst_path.open("wb") as raw_out:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw_out, mtime=0, compresslevel=9) as f_out:
            for chunk in iter(lambda: f_in.read(65536), b""):
                f_out.write(chunk)


def run_fts5_trigram_probe() -> dict[str, Any]:
    """Probe SQLite FTS5 trigram tokenizer for CJK substring support."""
    result: dict[str, Any] = {
        "sqlite_version": sqlite3.sqlite_version,
        "trigram_supported": False,
        "cjk_3char_pass": False,
        "cjk_2char_pass": False,
        "en_3char_pass": False,
        "recommendation": "Use stop_alias(alias_norm) LIKE search; do not rely on FTS5 for CJK substrings.",
    }
    probe = sqlite3.connect(":memory:")
    try:
        probe.execute("CREATE VIRTUAL TABLE _t USING fts5(x, tokenize='trigram')")
        result["trigram_supported"] = True
        probe.execute("INSERT INTO _t VALUES (?)", ("大尾督總站",))
        probe.execute("INSERT INTO _t VALUES (?)", ("Tsim Sha Tsui Pier",))
        result["cjk_3char_pass"] = len(
            probe.execute("SELECT x FROM _t WHERE _t MATCH ?", ("大尾督",)).fetchall()
        ) == 1
        result["cjk_2char_pass"] = len(
            probe.execute("SELECT x FROM _t WHERE _t MATCH ?", ("尾督",)).fetchall()
        ) == 1
        result["en_3char_pass"] = len(
            probe.execute("SELECT x FROM _t WHERE _t MATCH ?", ("Tsi",)).fetchall()
        ) == 1
        if result["cjk_3char_pass"] and result["cjk_2char_pass"]:
            result["recommendation"] = "FTS5 trigram handles both 2-char and 3-char CJK substrings."
        elif result["cjk_3char_pass"] and not result["cjk_2char_pass"]:
            result["recommendation"] = (
                "FTS5 trigram passes 3-char CJK but fails 2-char CJK; "
                "use stop_alias(alias_norm) LIKE index for portable CJK substring search."
            )
    except sqlite3.OperationalError as exc:
        result["error"] = str(exc)
    finally:
        probe.close()
    return result


def prune_orphan_stops(conn: sqlite3.Connection) -> dict[str, Any]:
    """Remove stops that are not referenced by any active route_stop (or fare_matrix).

    Eliminates thousands of leftover TD_GTFS (`gtfs:*`) and retired operator poles so
    they never pollute map dots (#1) or consume router transfer slots (#5/#7).
    """
    orphan_rows = conn.execute(
        """
        SELECT s.stop_uid, s.operator
        FROM stop s
        WHERE NOT EXISTS (
            SELECT 1
            FROM route_stop rs
            JOIN route r ON r.route_uid = rs.route_uid
            WHERE rs.stop_uid = s.stop_uid AND r.active = 1
        )
        AND NOT EXISTS (
            SELECT 1 FROM fare_matrix fm
            WHERE fm.from_stop_uid = s.stop_uid OR fm.to_stop_uid = s.stop_uid
        )
        """
    ).fetchall()
    if not orphan_rows:
        return {"pruned_total": 0, "by_operator": {}}
    orphan_uids = [r[0] for r in orphan_rows]
    by_op: Counter[str] = Counter(str(r[1] or "") for r in orphan_rows)

    # Delete in chunks to respect SQLite SQLITE_MAX_VARIABLE_NUMBER.
    optional_tables = {
        r[0]
        for r in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table'"
        ).fetchall()
    }
    chunk_size = 500
    for i in range(0, len(orphan_uids), chunk_size):
        chunk = orphan_uids[i : i + chunk_size]
        ph = ",".join("?" for _ in chunk)
        conn.execute(f"DELETE FROM physical_stop_group WHERE stop_uid IN ({ph})", chunk)
        conn.execute(f"DELETE FROM stop_alias WHERE stop_uid IN ({ph})", chunk)
        if "stop_elevation" in optional_tables:
            conn.execute(f"DELETE FROM stop_elevation WHERE stop_uid IN ({ph})", chunk)
        if "walk_penalty" in optional_tables:
            conn.execute(f"DELETE FROM walk_penalty WHERE stop_uid IN ({ph})", chunk)
        conn.execute(f"DELETE FROM stop WHERE stop_uid IN ({ph})", chunk)

    return {"pruned_total": len(orphan_uids), "by_operator": dict(sorted(by_op.items()))}


def build_stop_groups_and_aliases(
    conn: sqlite3.Connection,
    curated_overrides: dict[str, Any] | None = None,
    max_link_m: float = CHAIN_LINK_MAX_M,
    max_diam_m: float = CLUSTER_DIAMETER_MAX_M,
) -> dict[str, Any]:
    """Deterministically populate stop_group, physical_stop_group, and stop_alias.

    Physical stop poles are never merged: every active stop keeps its own stop row
    and is linked to exactly one stop_group via physical_stop_group.
    """
    rows = conn.execute(
        """
        SELECT stop_uid, operator, mode, name_zh, name_en, lat, lon, source_id
        FROM stop
        WHERE active = 1
        ORDER BY stop_uid
        """
    ).fetchall()
    stops: list[dict[str, Any]] = [
        {
            "stop_uid": r[0],
            "operator": r[1],
            "mode": r[2],
            "name_zh": r[3] or "",
            "name_en": r[4] or "",
            "lat": float(r[5]) if r[5] is not None else float("nan"),
            "lon": float(r[6]) if r[6] is not None else float("nan"),
            "source_id": r[7] or "",
        }
        for r in rows
    ]
    stops_by_uid = {s["stop_uid"]: s for s in stops}

    conn.execute("DELETE FROM physical_stop_group")
    conn.execute("DELETE FROM stop_group")
    conn.execute("DELETE FROM stop_alias")

    assigned: set[str] = set()
    groups_out: list[tuple[Any, ...]] = []
    members_out: list[tuple[str, str, str]] = []
    curated_alias_rows: list[tuple[str, str, str, str, str, str]] = []
    split_cluster_count = 0
    curated_group_count = 0

    # Step 1: Curated cross-name overrides
    override_groups = (curated_overrides or {}).get("cross_name_groups", [])
    for spec in sorted(override_groups, key=lambda g: str(g.get("group_id", ""))):
        member_uids: set[str] = set()
        for uid in spec.get("stop_uids", []):
            if uid in stops_by_uid:
                member_uids.add(uid)
        match_names = {normalize_strict(n) for n in spec.get("match_names", []) if n}
        if match_names:
            anchor_stop = next(
                (stops_by_uid[uid] for uid in sorted(member_uids) if uid in stops_by_uid),
                None,
            )
            max_override_m = float(spec.get("max_dist_m", OVERRIDE_MAX_DIST_M))
            for s in stops:
                if (
                    normalize_strict(s["name_zh"]) in match_names
                    or normalize_strict(s["name_en"]) in match_names
                ):
                    if anchor_stop is None:
                        anchor_stop = s
                    if (
                        math.isnan(anchor_stop["lat"])
                        or math.isnan(anchor_stop["lon"])
                        or math.isnan(s["lat"])
                        or math.isnan(s["lon"])
                    ):
                        continue
                    if haversine_m(anchor_stop["lat"], anchor_stop["lon"], s["lat"], s["lon"]) <= max_override_m:
                        member_uids.add(s["stop_uid"])
        member_uids -= assigned
        if not member_uids:
            continue
        members = [stops_by_uid[uid] for uid in sorted(member_uids)]
        group_id = str(spec.get("group_id") or _make_group_id("curated", sorted(member_uids)))
        src_id = str(spec.get("source_id") or "curated_override")
        c_lat = sum(m["lat"] for m in members) / len(members)
        c_lon = sum(m["lon"] for m in members) / len(members)
        disambig = _group_disambiguator(members)
        groups_out.append((
            group_id,
            "curated",
            str(spec.get("name_zh") or members[0]["name_zh"]),
            str(spec.get("name_en") or members[0]["name_en"]),
            c_lat,
            c_lon,
            "curated_override",
            1.0,
            disambig,
            disambig,
        ))
        curated_group_count += 1
        for m in members:
            assigned.add(m["stop_uid"])
            members_out.append((group_id, m["stop_uid"], src_id))
            for a in spec.get("aliases", []):
                alias_str = str(a.get("alias", "")).strip()
                if not alias_str:
                    continue
                curated_alias_rows.append((
                    m["stop_uid"],
                    alias_str,
                    normalize_search(alias_str),
                    str(a.get("lang") or "zh"),
                    "curated",
                    src_id,
                ))
            for nm, lng in ((spec.get("name_zh"), "zh"), (spec.get("name_en"), "en")):
                nm_s = str(nm or "").strip()
                if nm_s:
                    curated_alias_rows.append((
                        m["stop_uid"],
                        nm_s,
                        normalize_search(nm_s),
                        lng,
                        "curated",
                        src_id,
                    ))

    # Step 2: Strict-normalized name + <=100m chain-link + <=300m diameter cap
    buckets: dict[str, list[dict[str, Any]]] = defaultdict(list)
    unnamed_singletons: list[dict[str, Any]] = []
    for s in stops:
        if s["stop_uid"] in assigned:
            continue
        key = normalize_stop_group_key(s["name_zh"]) or normalize_stop_group_key(s["name_en"])
        if not key or math.isnan(s["lat"]) or math.isnan(s["lon"]):
            unnamed_singletons.append(s)
        else:
            buckets[key].append(s)

    final_clusters: list[tuple[str, str, float, list[dict[str, Any]]]] = []
    for s in unnamed_singletons:
        final_clusters.append(("singleton", "singleton", 1.0, [s]))

    for key in sorted(buckets.keys()):
        comps = _connected_components(buckets[key], max_link_m)
        for comp in comps:
            if len(comp) == 1:
                final_clusters.append(("singleton", "singleton", 1.0, comp))
                continue
            diam = cluster_diameter_m(comp)
            if diam <= max_diam_m:
                final_clusters.append(("cluster", "name_chain_100m", 0.9, comp))
            else:
                sub_clusters = _split_component_by_diameter(comp, max_link_m, max_diam_m)
                split_cluster_count += 1
                for sub in sub_clusters:
                    if len(sub) == 1:
                        final_clusters.append(("singleton", "name_chain_100m_split_300m", 0.75, sub))
                    else:
                        final_clusters.append(("cluster", "name_chain_100m_split_300m", 0.75, sub))

    for group_type, method, confidence, members in sorted(
        final_clusters, key=lambda item: item[3][0]["stop_uid"]
    ):
        uids = [m["stop_uid"] for m in members]
        group_id = _make_group_id(group_type, uids)
        c_lat = sum(m["lat"] for m in members) / len(members)
        c_lon = sum(m["lon"] for m in members) / len(members)
        disambig = _group_disambiguator(members)
        groups_out.append((
            group_id,
            group_type,
            members[0]["name_zh"],
            members[0]["name_en"],
            c_lat,
            c_lon,
            method,
            confidence,
            disambig,
            disambig,
        ))
        assign_src = f"grouping:{method}"
        for m in members:
            members_out.append((group_id, m["stop_uid"], assign_src))

    conn.executemany(
        """
        INSERT INTO stop_group (
            group_id, group_type, name_zh, name_en, centroid_lat, centroid_lon,
            method, confidence, disambiguator_zh, disambiguator_en
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        groups_out,
    )
    conn.executemany(
        "INSERT INTO physical_stop_group (group_id, stop_uid, source_id) VALUES (?, ?, ?)",
        members_out,
    )

    # Step 3: Populate stop_alias (source first so source wins on PK collision)
    source_alias_rows: list[tuple[str, str, str, str, str, str]] = []
    variant_alias_rows: list[tuple[str, str, str, str, str, str]] = []
    for s in stops:
        uid = s["stop_uid"]
        src_id = s["source_id"]
        if s["name_zh"].strip():
            zh = s["name_zh"].strip()
            zh_norm = normalize_search(zh)
            source_alias_rows.append((uid, zh, zh_norm, "zh", "source", src_id))
            zh_var = apply_search_variants(zh)
            if zh_var != zh:
                variant_alias_rows.append((uid, zh_var, zh_norm, "zh", "variant", src_id))
        if s["name_en"].strip():
            en = s["name_en"].strip()
            en_norm = normalize_search(en)
            source_alias_rows.append((uid, en, en_norm, "en", "source", src_id))
            en_var = apply_search_variants(en)
            if en_var != en:
                variant_alias_rows.append((uid, en_var, en_norm, "en", "variant", src_id))

    conn.executemany(
        """
        INSERT OR IGNORE INTO stop_alias (stop_uid, alias, alias_norm, lang, kind, source_id)
        VALUES (?, ?, ?, ?, ?, ?)
        """,
        source_alias_rows,
    )
    conn.executemany(
        """
        INSERT OR IGNORE INTO stop_alias (stop_uid, alias, alias_norm, lang, kind, source_id)
        VALUES (?, ?, ?, ?, ?, ?)
        """,
        variant_alias_rows,
    )
    conn.executemany(
        """
        INSERT OR IGNORE INTO stop_alias (stop_uid, alias, alias_norm, lang, kind, source_id)
        VALUES (?, ?, ?, ?, ?, ?)
        """,
        curated_alias_rows,
    )

    return {
        "stop_group_count": len(groups_out),
        "physical_stop_group_count": len(members_out),
        "curated_group_count": curated_group_count,
        "split_component_count": split_cluster_count,
        "stop_alias_count": conn.execute("SELECT COUNT(*) FROM stop_alias").fetchone()[0],
    }


def rebuild_search_and_spatial_indexes(conn: sqlite3.Connection) -> None:
    """Rebuild stop_rowid_map, stop_fts, and stop_rtree."""
    conn.execute("DELETE FROM stop_rowid_map")
    conn.execute("DELETE FROM stop_rtree")
    rows = conn.execute("SELECT rowid, stop_uid, lat, lon FROM stop ORDER BY rowid").fetchall()
    conn.executemany(
        "INSERT INTO stop_rowid_map (rowid, stop_uid) VALUES (?, ?)",
        [(r[0], r[1]) for r in rows],
    )
    rtree_rows = [
        (r[0], float(r[2]), float(r[2]), float(r[3]), float(r[3]))
        for r in rows
        if r[2] is not None and r[3] is not None
    ]
    conn.executemany(
        "INSERT INTO stop_rtree (id, min_lat, max_lat, min_lon, max_lon) VALUES (?, ?, ?, ?, ?)",
        rtree_rows,
    )
    conn.execute("INSERT INTO stop_fts(stop_fts) VALUES ('rebuild')")


def search_stops_by_alias(conn: sqlite3.Connection, query: str) -> list[tuple[str, str | None]]:
    """Portable substring search using normalized stop_alias index (no FTS5 CJK reliance)."""
    q_norm = normalize_search(query)
    if not q_norm:
        return []
    return conn.execute(
        """
        SELECT DISTINCT a.stop_uid, p.group_id
        FROM stop_alias a
        LEFT JOIN physical_stop_group p ON p.stop_uid = a.stop_uid
        WHERE a.alias_norm LIKE '%' || ? || '%'
        ORDER BY a.stop_uid
        """,
        (q_norm,),
    ).fetchall()


def _in_hk_bbox(lat: Any, lon: Any) -> bool:
    if lat is None or lon is None or isinstance(lat, bool) or isinstance(lon, bool):
        return False
    try:
        lat_f = float(lat)
        lon_f = float(lon)
    except (TypeError, ValueError):
        return False
    if math.isnan(lat_f) or math.isnan(lon_f):
        return False
    return HK_LAT_MIN <= lat_f <= HK_LAT_MAX and HK_LON_MIN <= lon_f <= HK_LON_MAX


def evaluate_gates(
    conn: sqlite3.Connection,
    quarantine: list[dict[str, Any]],
    *,
    register_path: Path = DEFAULT_REGISTER_PATH,
    raw_size_bytes: int = 0,
    gz_size_bytes: int = 0,
    operator_floors: dict[str, int] | None = None,
    operator_stop_floors: dict[str, int] | None = None,
    allow_quarantine: bool = False,
    raw_max_bytes: int = RAW_MAX_BYTES,
    gz_max_bytes: int = GZ_MAX_BYTES,
    max_cluster_diam_m: float = CLUSTER_DIAMETER_MAX_M,
    rail_coord_coverage_below_threshold: list[dict[str, Any]] | None = None,
    waypoints_gate_status: dict[str, Any] | None = None,
    fare_gate_status: dict[str, Any] | None = None,
    bbi_gate_status: dict[str, Any] | None = None,
    journey_time_gate_status: dict[str, Any] | None = None,
) -> list[dict[str, Any]]:
    """Run all fail-closed T9 quality gates and return structured results."""
    gates: list[dict[str, Any]] = []
    floors = DEFAULT_OPERATOR_FLOORS if operator_floors is None else operator_floors

    def record(name: str, passed: bool, detail: Any = None) -> None:
        gates.append({"name": name, "passed": bool(passed), "detail": detail})

    # 1. user_version
    uv = conn.execute("PRAGMA user_version;").fetchone()[0]
    record("user_version_check", uv == EXPECTED_SCHEMA_VERSION, {"user_version": uv})

    # 2. integrity_check
    ic_rows = [r[0] for r in conn.execute("PRAGMA integrity_check;").fetchall()]
    record("integrity_check", ic_rows == ["ok"], {"result": ic_rows[:5]})

    # 3. foreign_key_check
    fk_rows = conn.execute("PRAGMA foreign_key_check;").fetchall()
    record("foreign_key_check", len(fk_rows) == 0, {"violations": fk_rows[:10]})

    # 4. tier_a_only_provenance (core tables STRICT Tier-A; isolated BBI exception allowed only in source_provenance + bbi_rule)
    tier_a_ids = _load_tier_a_source_ids(register_path)
    bbi_exc_ids = _load_bbi_exception_source_ids(register_path)
    bad_prov = conn.execute(
        "SELECT source_id, licence_tier FROM source_provenance"
    ).fetchall()
    prov_violations = [
        {"source_id": sid, "licence_tier": tier}
        for sid, tier in bad_prov
        if not (
            (tier == "A" and sid in tier_a_ids)
            or (tier == BBI_EXCEPTION_TIER and sid in bbi_exc_ids)
        )
    ]
    used_source_violations: list[dict[str, str]] = []
    for tbl in ("route", "stop", "fare_stage", "fare_matrix"):
        for (sid,) in conn.execute(f"SELECT DISTINCT source_id FROM {tbl} WHERE source_id IS NOT NULL").fetchall():
            parts = [p.strip() for p in str(sid).split("+")]
            if not parts or any(p not in tier_a_ids for p in parts):
                used_source_violations.append({"table": tbl, "source_id": str(sid)})
    record(
        "tier_a_only_provenance",
        len(prov_violations) == 0 and len(used_source_violations) == 0,
        {"provenance_violations": prov_violations, "table_violations": used_source_violations},
    )

    # 4b. bbi_exception_provenance (isolated bbi_rule table may ONLY cite registered B_bbi_exception sources)
    bbi_violations: list[dict[str, str]] = []
    has_bbi_tbl = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='bbi_rule'"
    ).fetchone() is not None
    if has_bbi_tbl:
        has_bbi_meta = conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='bbi_source_meta'"
        ).fetchone() is not None
        if has_bbi_meta:
            q_src = "SELECT DISTINCT m.source_id FROM bbi_rule r JOIN bbi_source_meta m ON m.meta_id = r.meta_id"
        else:
            q_src = "SELECT DISTINCT source_id FROM bbi_rule"
        for (sid,) in conn.execute(q_src).fetchall():
            if str(sid) not in bbi_exc_ids:
                bbi_violations.append({"table": "bbi_rule", "source_id": str(sid)})
    record(
        "bbi_exception_provenance",
        len(bbi_violations) == 0,
        {"bbi_violations": bbi_violations},
    )

    # 5. operator_fixture_floors (route floors + optional live stop floors)
    op_counts = dict(
        conn.execute("SELECT operator, COUNT(*) FROM route GROUP BY operator").fetchall()
    )
    floor_failures = {
        op: {"count": op_counts.get(op, 0), "min_required": min_cnt}
        for op, min_cnt in sorted(floors.items())
        if op_counts.get(op, 0) < min_cnt
    }
    stop_floor_failures: dict[str, dict[str, int]] = {}
    if operator_stop_floors:
        stop_op_counts = dict(
            conn.execute("SELECT operator, COUNT(*) FROM stop GROUP BY operator").fetchall()
        )
        stop_floor_failures = {
            op: {"count": stop_op_counts.get(op, 0), "min_required": min_cnt}
            for op, min_cnt in sorted(operator_stop_floors.items())
            if stop_op_counts.get(op, 0) < min_cnt
        }
    record(
        "operator_fixture_floors",
        len(floor_failures) == 0 and len(stop_floor_failures) == 0,
        {"failures": floor_failures, "stop_failures": stop_floor_failures},
    )

    # 6. hk_bbox
    bad_stops = [
        r[0]
        for r in conn.execute("SELECT stop_uid, lat, lon FROM stop").fetchall()
        if not _in_hk_bbox(r[1], r[2])
    ]
    bad_groups = [
        r[0]
        for r in conn.execute("SELECT group_id, centroid_lat, centroid_lon FROM stop_group").fetchall()
        if not _in_hk_bbox(r[1], r[2])
    ]
    record(
        "hk_bbox",
        len(bad_stops) == 0 and len(bad_groups) == 0,
        {"bad_stops": bad_stops[:10], "bad_groups": bad_groups[:10]},
    )

    # 7. null_and_orphan_keys
    null_issues: dict[str, int] = {}
    null_checks = {
        "route": "route_uid IS NULL OR route_uid='' OR operator IS NULL OR operator='' OR mode IS NULL OR mode='' OR route_code IS NULL OR route_code=''",
        "stop": "stop_uid IS NULL OR stop_uid='' OR operator IS NULL OR operator='' OR mode IS NULL OR mode=''",
        "route_stop": "route_uid IS NULL OR route_uid='' OR seq IS NULL OR stop_uid IS NULL OR stop_uid=''",
        "stop_group": "group_id IS NULL OR group_id=''",
        "physical_stop_group": "group_id IS NULL OR group_id='' OR stop_uid IS NULL OR stop_uid=''",
        "stop_alias": "stop_uid IS NULL OR stop_uid='' OR alias IS NULL OR alias='' OR alias_norm IS NULL",
    }
    for tbl, cond in null_checks.items():
        cnt = conn.execute(f"SELECT COUNT(*) FROM {tbl} WHERE {cond}").fetchone()[0]
        if cnt:
            null_issues[tbl] = cnt

    orphan_checks = {
        "route_stop.route_uid": "SELECT COUNT(*) FROM route_stop rs LEFT JOIN route r ON r.route_uid=rs.route_uid WHERE r.route_uid IS NULL",
        "route_stop.stop_uid": "SELECT COUNT(*) FROM route_stop rs LEFT JOIN stop s ON s.stop_uid=rs.stop_uid WHERE s.stop_uid IS NULL",
        "fare_stage.route_uid": "SELECT COUNT(*) FROM fare_stage fs LEFT JOIN route r ON r.route_uid=fs.route_uid WHERE r.route_uid IS NULL",
        "fare_matrix.from_stop_uid": "SELECT COUNT(*) FROM fare_matrix fm LEFT JOIN stop s ON s.stop_uid=fm.from_stop_uid WHERE s.stop_uid IS NULL",
        "fare_matrix.to_stop_uid": "SELECT COUNT(*) FROM fare_matrix fm LEFT JOIN stop s ON s.stop_uid=fm.to_stop_uid WHERE s.stop_uid IS NULL",
        "physical_stop_group.group_id": "SELECT COUNT(*) FROM physical_stop_group p LEFT JOIN stop_group g ON g.group_id=p.group_id WHERE g.group_id IS NULL",
        "physical_stop_group.stop_uid": "SELECT COUNT(*) FROM physical_stop_group p LEFT JOIN stop s ON s.stop_uid=p.stop_uid WHERE s.stop_uid IS NULL",
        "stop.unreferenced_active": (
            "SELECT COUNT(*) FROM stop s WHERE s.active = 1 "
            "AND NOT EXISTS (SELECT 1 FROM route_stop rs JOIN route r ON r.route_uid=rs.route_uid WHERE rs.stop_uid=s.stop_uid AND r.active=1) "
            "AND NOT EXISTS (SELECT 1 FROM fare_matrix fm WHERE fm.from_stop_uid=s.stop_uid OR fm.to_stop_uid=s.stop_uid)"
        ),
    }
    orphan_issues: dict[str, int] = {}
    for label, sql in orphan_checks.items():
        cnt = conn.execute(sql).fetchone()[0]
        if cnt:
            orphan_issues[label] = cnt

    record(
        "null_and_orphan_keys",
        len(null_issues) == 0 and len(orphan_issues) == 0,
        {"null_issues": null_issues, "orphan_issues": orphan_issues},
    )

    # 8. route_stop_contiguous_seq
    bad_seqs: list[dict[str, Any]] = []
    for (ruid,) in conn.execute("SELECT DISTINCT route_uid FROM route_stop ORDER BY route_uid").fetchall():
        seqs = [
            r[0]
            for r in conn.execute(
                "SELECT seq FROM route_stop WHERE route_uid=? ORDER BY seq", (ruid,)
            ).fetchall()
        ]
        if seqs != list(range(1, len(seqs) + 1)):
            bad_seqs.append({"route_uid": ruid, "seqs": seqs})
    record("route_stop_contiguous_seq", len(bad_seqs) == 0, {"bad_routes": bad_seqs[:10]})

    # 9. fare_cents_sane
    bad_fare_stage = conn.execute(
        """
        SELECT COUNT(*) FROM fare_stage
        WHERE fare_full_cents IS NULL
           OR typeof(fare_full_cents) != 'integer'
           OR fare_full_cents < ? OR fare_full_cents > ?
           OR (fare_half_cents IS NOT NULL AND (typeof(fare_half_cents) != 'integer' OR fare_half_cents < ? OR fare_half_cents > ?))
        """,
        (FARE_CENTS_MIN, FARE_CENTS_MAX, FARE_CENTS_MIN, FARE_CENTS_MAX),
    ).fetchone()[0]
    bad_fare_matrix = conn.execute(
        """
        SELECT COUNT(*) FROM fare_matrix
        WHERE cents IS NULL
           OR typeof(cents) != 'integer'
           OR cents < ? OR cents > ?
        """,
        (FARE_CENTS_MIN, FARE_CENTS_MAX),
    ).fetchone()[0]
    record(
        "fare_cents_sane",
        bad_fare_stage == 0 and bad_fare_matrix == 0,
        {"bad_fare_stage": bad_fare_stage, "bad_fare_matrix": bad_fare_matrix},
    )

    # 10. gmb_svc_type_positive_int
    bad_gmb: list[dict[str, Any]] = []
    for ruid, svc_type in conn.execute(
        "SELECT route_uid, svc_type FROM route WHERE operator='GMB' ORDER BY route_uid"
    ).fetchall():
        s = str(svc_type).strip() if svc_type is not None else ""
        if not (s and s.isascii() and s.isdigit() and int(s) > 0):
            bad_gmb.append({"route_uid": ruid, "svc_type": svc_type})
    record("gmb_svc_type_positive_int", len(bad_gmb) == 0, {"bad_gmb_routes": bad_gmb})

    # 11. stop_group_coverage & diameter cap
    active_stops = {
        r[0] for r in conn.execute("SELECT stop_uid FROM stop WHERE active = 1").fetchall()
    }
    group_counts = dict(
        conn.execute(
            "SELECT stop_uid, COUNT(*) FROM physical_stop_group GROUP BY stop_uid"
        ).fetchall()
    )
    uncovered = sorted(active_stops - set(group_counts.keys()))
    multi_grouped = sorted(uid for uid in active_stops if group_counts.get(uid, 0) != 1)
    empty_groups = [
        r[0]
        for r in conn.execute(
            """
            SELECT g.group_id FROM stop_group g
            LEFT JOIN physical_stop_group p ON p.group_id = g.group_id
            WHERE p.group_id IS NULL
            """
        ).fetchall()
    ]
    oversized_clusters: list[dict[str, Any]] = []
    for (gid, gtype) in conn.execute("SELECT group_id, group_type FROM stop_group").fetchall():
        if gtype == "curated":
            continue
        m_rows = conn.execute(
            """
            SELECT s.stop_uid, s.lat, s.lon
            FROM physical_stop_group p
            JOIN stop s ON s.stop_uid = p.stop_uid
            WHERE p.group_id = ?
            """,
            (gid,),
        ).fetchall()
        members = [{"stop_uid": r[0], "lat": r[1], "lon": r[2]} for r in m_rows if r[1] is not None and r[2] is not None]
        if len(members) > 1:
            diam = cluster_diameter_m(members)
            if diam > max_cluster_diam_m:
                oversized_clusters.append({"group_id": gid, "diameter_m": round(diam, 2)})
    record(
        "stop_group_coverage",
        not uncovered and not multi_grouped and not empty_groups and not oversized_clusters,
        {
            "uncovered_count": len(uncovered),
            "uncovered_sample": uncovered[:10],
            "multi_grouped": multi_grouped[:10],
            "empty_groups": empty_groups[:10],
            "oversized_clusters": oversized_clusters[:10],
        },
    )

    # 12. quarantine_empty (expected excluded_agency* in DB/XB/PI/PTRAM pass strict; unexpected fail strict)
    q_split = classify_quarantine(quarantine)
    unexp_count = q_split["unexpected_count"]
    q_ok = unexp_count == 0 or allow_quarantine
    record(
        "quarantine_empty",
        q_ok,
        {
            "quarantine_count": len(quarantine),
            "expected_excluded_count": q_split["expected_excluded_count"],
            "expected_excluded_by_module": q_split["expected_excluded_by_module"],
            "expected_excluded_by_reason": q_split["expected_excluded_by_reason"],
            "unexpected_count": unexp_count,
            "unexpected_by_module": q_split["unexpected_by_module"],
            "unexpected_by_reason": q_split["unexpected_by_reason"],
            "overridden": bool(allow_quarantine and unexp_count > 0),
        },
    )

    # 13. size_limits
    size_ok = raw_size_bytes <= raw_max_bytes and gz_size_bytes <= gz_max_bytes
    record(
        "size_limits",
        size_ok,
        {
            "raw_size_bytes": raw_size_bytes,
            "raw_max_bytes": raw_max_bytes,
            "gz_size_bytes": gz_size_bytes,
            "gz_max_bytes": gz_max_bytes,
        },
    )

    # 14. ferry_has_eta_zero
    bad_ferry = conn.execute(
        """
        SELECT COUNT(*) FROM route_stop rs
        JOIN route r ON r.route_uid = rs.route_uid
        WHERE (r.operator = 'FERRY' OR r.mode = 'FERRY') AND rs.has_eta != 0
        """
    ).fetchone()[0]
    record("ferry_has_eta_zero", bad_ferry == 0, {"bad_ferry_route_stops": bad_ferry})

    # 15. ael_domestic_fare_guard
    mtr_pairs = {
        (r[0].split(":", 1)[1], r[1].split(":", 1)[1])
        for r in conn.execute(
            "SELECT DISTINCT from_stop_uid, to_stop_uid FROM fare_matrix WHERE operator = 'MTR'"
        ).fetchall()
        if ":" in r[0] and ":" in r[1]
    }
    ael_pairs = {
        (r[0].split(":", 1)[1], r[1].split(":", 1)[1])
        for r in conn.execute(
            "SELECT DISTINCT from_stop_uid, to_stop_uid FROM fare_matrix WHERE operator = 'AEL'"
        ).fetchall()
        if ":" in r[0] and ":" in r[1]
    }
    overlap = sorted(mtr_pairs & ael_pairs)
    record("ael_domestic_fare_guard", len(overlap) == 0, {"ael_domestic_overlap": overlap})

    # 16. osm_rail_coord_coverage (>=95% per MTR/AEL/LRT operator)
    below = rail_coord_coverage_below_threshold or []
    record(
        "osm_rail_coord_coverage",
        len(below) == 0,
        {"below_threshold": below},
    )

    # 17. waypoints_shape_integrity (DATA-4: fail-closed on missing/corrupt seed or count mismatch)
    if waypoints_gate_status is not None:
        record(
            "waypoints_shape_integrity",
            bool(waypoints_gate_status.get("passed", False)),
            waypoints_gate_status,
        )

    # 18. td_gtfs_fares_populated (DATA-4: fail-closed when inserted_rows == 0 on live-shaped input)
    if fare_gate_status is not None:
        record(
            "td_gtfs_fares_populated",
            bool(fare_gate_status.get("passed", False)),
            fare_gate_status,
        )

    # 19. bbi_rule_populated (DATA-6: fail-closed in prod when bbi_rule == 0 or BBI degraded)
    if bbi_gate_status is not None:
        record(
            "bbi_rule_populated",
            bool(bbi_gate_status.get("passed", False)),
            bbi_gate_status,
        )

    # 20. journey_time_populated (JT-4-SCHEMA-V4: fail-closed in prod when <95% or <3000 rows, or empty XML dir)
    if journey_time_gate_status is not None:
        record(
            "journey_time_populated",
            bool(journey_time_gate_status.get("passed", False)),
            journey_time_gate_status,
        )

    return gates


def validate_manifest_for_prod(manifest: dict[str, Any]) -> None:
    """Fail-closed check for downstream consumers: unsigned, dry-run, or overridden manifests are rejected."""
    if manifest.get("dry_run") is not False:
        raise ValueError("Manifest rejected: dry_run must be false for production")
    if manifest.get("allow_quarantine") is True or manifest.get("quarantine_allowed") is True:
        raise ValueError("Manifest rejected: allow_quarantine must be false for production")
    if int(manifest.get("unexpected_quarantine_count", 0) or 0) > 0:
        raise ValueError("Manifest rejected: unexpected_quarantine_count must be 0 for production")
    sig = manifest.get("signature")
    if not isinstance(sig, str) or not sig.strip():
        raise ValueError("Manifest rejected: missing signature (unsigned manifest)")
    if manifest.get("failed_gates"):
        raise ValueError(f"Manifest rejected: failed gates {manifest['failed_gates']}")


def _collect_table_counts(conn: sqlite3.Connection) -> dict[str, int]:
    tables = (
        "build_meta",
        "source_provenance",
        "route",
        "route_alias",
        "stop",
        "stop_alias",
        "stop_group",
        "physical_stop_group",
        "route_stop",
        "fare_stage",
        "fare_matrix",
        "service_calendar",
        "calendar_date",
        "frequency",
        "first_last",
        "stop_rowid_map",
        "bbi_rule",
        "ferry_variant_source",
        "ferry_variant",
    )
    return {t: conn.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0] for t in tables}


def build_database(
    out_path: Path,
    manifest_path: Path,
    *,
    data_version: str | None = None,
    min_app_version: str = DEFAULT_MIN_APP_VERSION,
    fixtures_dir: Path = DEFAULT_FIXTURES_DIR,
    register_path: Path = DEFAULT_REGISTER_PATH,
    ddl_path: Path = DEFAULT_DDL_PATH,
    curated_overrides: dict[str, Any] | None = None,
    gz_out_path: Path | None = None,
    allow_quarantine: bool = False,
    prod: bool = False,
    quarantine_report_path: Path | None = None,
    operator_floors: dict[str, int] | None = None,
    operator_stop_floors: dict[str, int] | None = None,
    raw_max_bytes: int = RAW_MAX_BYTES,
    gz_max_bytes: int = GZ_MAX_BYTES,
    route_shape_seed_path: Path | None = None,
    csdi_fb_geojson_path: Path | None = None,
    csdi_gmb_geojson_path: Path | None = None,
    waypoints_seed_path: Path | None = None,
) -> dict[str, Any]:
    """Build SQLite DB atomically, run gates, write gzip + manifest (dry-run by default; prod via prod=True)."""
    if prod and allow_quarantine:
        raise ValueError("Cannot combine prod=True (--prod) with allow_quarantine=True (--allow-quarantine)")
    eff_route_floors = (
        LIVE_OPERATOR_ROUTE_FLOORS if (prod and operator_floors is None) else operator_floors
    )
    eff_stop_floors = (
        LIVE_OPERATOR_STOP_FLOORS if (prod and operator_stop_floors is None) else operator_stop_floors
    )
    out_path = Path(out_path)
    manifest_path = Path(manifest_path)
    gz_path = Path(gz_out_path) if gz_out_path is not None else out_path.with_name(out_path.name + ".gz")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    gz_path.parent.mkdir(parents=True, exist_ok=True)

    built_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    dv = data_version or datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")

    tmp_db_fd, tmp_db_name = tempfile.mkstemp(dir=out_path.parent, prefix=".hophk_build_", suffix=".db.tmp")
    os.close(tmp_db_fd)
    tmp_db = Path(tmp_db_name)

    tmp_gz_fd, tmp_gz_name = tempfile.mkstemp(dir=gz_path.parent, prefix=".hophk_build_", suffix=".gz.tmp")
    os.close(tmp_gz_fd)
    tmp_gz = Path(tmp_gz_name)

    tmp_mf_fd, tmp_mf_name = tempfile.mkstemp(dir=manifest_path.parent, prefix=".hophk_mf_", suffix=".json.tmp")
    os.close(tmp_mf_fd)
    tmp_mf = Path(tmp_mf_name)

    conn: sqlite3.Connection | None = None
    committed = False
    try:
        conn = sqlite3.connect(str(tmp_db))
        conn.execute("PRAGMA foreign_keys = ON;")
        conn.executescript(ddl_path.read_text(encoding="utf-8"))

        # Strict load order required by T9 dispatch.
        loaders = [
            ("td_gtfs", lambda c: load_gtfs_to_sqlite(
                c,
                gtfs_en_dir=fixtures_dir / "gtfs_en",
                gtfs_tc_dir=fixtures_dir / "gtfs_tc",
                register_path=register_path,
                ddl_path=ddl_path,
            )),
            ("kmb_lwb", lambda c: load_kmb_lwb_to_sqlite(
                c,
                kmb_dir=fixtures_dir / "kmb",
                gtfs_en_dir=fixtures_dir / "gtfs_en",
                register_path=register_path,
                ddl_path=ddl_path,
            )),
            ("ctb", lambda c: load_ctb_to_sqlite(
                c,
                ctb_dir=fixtures_dir / "ctb",
                gtfs_en_dir=fixtures_dir / "gtfs_en",
                register_path=register_path,
                ddl_path=ddl_path,
            )),
            ("nlb", lambda c: load_nlb_to_sqlite(
                c,
                nlb_dir=fixtures_dir / "nlb",
                register_path=register_path,
                ddl_path=ddl_path,
            )),
            ("gmb", lambda c: load_gmb_to_sqlite(
                c,
                gmb_dir=fixtures_dir / "gmb",
                register_path=register_path,
                ddl_path=ddl_path,
            )),
            ("tram_ferry", lambda c: load_tram_ferry_to_sqlite(
                c,
                gtfs_en_dir=fixtures_dir / "gtfs_en",
                gtfs_tc_dir=fixtures_dir / "gtfs_tc",
                register_path=register_path,
                ddl_path=ddl_path,
            )),
            ("mtr_x4", lambda c: load_mtr_x4_to_sqlite(
                c,
                mtr_dir=fixtures_dir / "mtr_x4",
                register_path=register_path,
                ddl_path=ddl_path,
            )),
        ]

        quarantine: list[dict[str, Any]] = []
        quarantine_by_module: Counter[str] = Counter()
        rail_coord_coverage_below_threshold: list[dict[str, Any]] = []
        for mod_name, fn in loaders:
            rep = fn(conn)
            if mod_name == "mtr_x4":
                rail_coord_coverage_below_threshold = list(rep.get("coverage_below_threshold") or [])
            q_items = rep.get("quarantine") or []
            for item in q_items:
                entry = dict(item)
                entry["module"] = mod_name
                quarantine.append(entry)
                quarantine_by_module[mod_name] += 1
            rc = int((rep.get("table_counts") or {}).get("route", 0))
            conn.execute(
                """
                INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                VALUES (?, ?, ?, ?, 0)
                """,
                (mod_name, dv, built_at, rc),
            )

        # DATA-1-fix: Populate compact Tier-A TD GTFS boarding fares into `fare_stage`
        # for KMB/LWB/CTB/joint-op/GMB/LRTFeeder/MTR_BUS after all core route &
        # route_stop tables are finalized (never clobbers NLB/TRAM/FERRY fares).
        gtfs_en_dir = fixtures_dir / "gtfs_en"
        fare_rep = apply_td_gtfs_fares_to_sqlite(conn, gtfs_en_dir)
        fare_rows_inserted = int(fare_rep.get("inserted_rows", 0))
        fare_parse_stats = fare_rep.get("parse_stats") or {}
        fare_rules_ok = int(fare_parse_stats.get("fare_rules_ok", 0))
        fare_gate_passed = True
        fare_gate_error: str | None = None
        if (prod or fare_rules_ok > 0) and fare_rows_inserted == 0:
            fare_gate_passed = False
            fare_gate_error = "zero_inserted_on_live_shaped_input"
        fare_gate_status: dict[str, Any] = {
            "passed": fare_gate_passed,
            "inserted_rows": fare_rows_inserted,
            "fare_rules_ok": fare_rules_ok,
            "exceptions_count": sum(len(v) for v in (fare_rep.get("exceptions") or {}).values()),
            "prod": bool(prod),
            **({"error": fare_gate_error} if fare_gate_error else {}),
        }
        conn.execute(
            """
            INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
            VALUES (?, ?, ?, ?, 0)
            """,
            ("td_gtfs_fares", dv, built_at, fare_rows_inserted),
        )
        print(
            f"[build_db] td_gtfs_fares inserted_rows={fare_rows_inserted} "
            f"exceptions={fare_gate_status['exceptions_count']}",
            file=sys.stderr,
            flush=True,
        )

        # JT-4-SCHEMA-V4: Populate nullable route.journey_time_min from Tier-A
        # TD Routes & Fares XML (ROUTE_ID -> route.gtfs_id).
        jt_xml_dir = fixtures_dir / "td_routes_fares_xml"
        jt_by_gtfs_id = load_journey_times_from_dir(jt_xml_dir) if jt_xml_dir.is_dir() else {}
        jt_xml_sources = (
            ("td_route_bus_xml", "ROUTE_BUS.xml"),
            ("td_route_gmb_xml", "ROUTE_GMB.xml"),
            ("td_route_ferry_xml", "ROUTE_FERRY.xml"),
            ("td_route_tram_xml", "ROUTE_TRAM.xml"),
        )
        reg_by_id: dict[str, dict[str, Any]] = {}
        try:
            reg_entries = yaml.safe_load(Path(register_path).read_text(encoding="utf-8"))
            if isinstance(reg_entries, list):
                reg_by_id = {str(e.get("source_id")): e for e in reg_entries if isinstance(e, dict)}
        except OSError:
            reg_by_id = {}
        for sid, fname in jt_xml_sources:
            fp = jt_xml_dir / fname
            if fp.is_file():
                meta = reg_by_id.get(sid) or {}
                conn.execute(
                    """
                    INSERT OR REPLACE INTO source_provenance (
                        source_id, operator, licence_tier, licence_url, checked_at, fetched_at, raw_sha256
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        sid,
                        str(meta.get("operator", "TD")),
                        str(meta.get("licence_tier", "A")),
                        str(meta.get("licence_url", "")),
                        str(meta.get("checked_at", built_at)),
                        built_at,
                        _sha256_file(fp),
                    ),
                )

        route_rows_for_jt = conn.execute(
            "SELECT route_uid, gtfs_id, operator FROM route ORDER BY route_uid"
        ).fetchall()
        routes_with_gtfs = [
            (r[0], r[1])
            for r in route_rows_for_jt
            if r[1] is not None and str(r[1]).strip()
        ]
        jt_matched_map, jt_matched_count, jt_total_count = join_journey_times_to_routes(
            routes_with_gtfs,
            jt_by_gtfs_id,
        )
        if jt_matched_map:
            conn.executemany(
                "UPDATE route SET journey_time_min = ? WHERE route_uid = ?",
                [(mins, uid) for uid, mins in jt_matched_map.items()],
            )
        jt_by_op: dict[str, dict[str, int]] = {}
        for uid, gid, op in route_rows_for_jt:
            if gid is None or not str(gid).strip():
                continue
            op_key = str(op or "UNKNOWN")
            bucket = jt_by_op.setdefault(op_key, {"matched": 0, "total": 0})
            bucket["total"] += 1
            if uid in jt_matched_map:
                bucket["matched"] += 1
        jt_coverage_pct = (
            round(100.0 * jt_matched_count / jt_total_count, 2)
            if jt_total_count > 0
            else 0.0
        )
        journey_time_summary: dict[str, Any] = {
            "matched": jt_matched_count,
            "total": jt_total_count,
            "coverage_pct": jt_coverage_pct,
            "by_operator": dict(sorted(jt_by_op.items())),
        }
        jt_gate_passed = True
        jt_gate_error: str | None = None
        if prod:
            jt_min_rows = 3000 if operator_floors is None else 1
            if jt_total_count == 0 or jt_matched_count < jt_min_rows or (jt_matched_count / jt_total_count) < 0.95:
                jt_gate_passed = False
                jt_gate_error = "below_prod_threshold"
        elif jt_xml_dir.is_dir() and not jt_by_gtfs_id:
            jt_gate_passed = False
            jt_gate_error = "empty_xml_dir"
        journey_time_gate_status: dict[str, Any] = {
            "passed": jt_gate_passed,
            "matched": jt_matched_count,
            "total": jt_total_count,
            "coverage_pct": jt_coverage_pct,
            "xml_dir_present": jt_xml_dir.is_dir(),
            "xml_entries_loaded": len(jt_by_gtfs_id),
            "prod": bool(prod),
            **({"error": jt_gate_error} if jt_gate_error else {}),
        }
        conn.execute(
            """
            INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
            VALUES (?, ?, ?, ?, 0)
            """,
            ("td_journey_time", dv, built_at, jt_matched_count),
        )
        print(
            f"[build_db] td_journey_time matched={jt_matched_count}/{jt_total_count} "
            f"({jt_coverage_pct:.2f}%) xml_entries={len(jt_by_gtfs_id)} gate_passed={jt_gate_passed}",
            file=sys.stderr,
            flush=True,
        )

        orphan_prune_summary = prune_orphan_stops(conn)
        print(
            f"[build_db] pruned orphan_stops={orphan_prune_summary['pruned_total']} "
            f"by_operator={orphan_prune_summary['by_operator']}",
            file=sys.stderr,
            flush=True,
        )

        eff_overrides = curated_overrides
        if eff_overrides is None:
            default_ov_path = REPO_ROOT / "pipeline" / "data" / "stop_group_overrides.json"
            if default_ov_path.is_file():
                eff_overrides = json.loads(default_ov_path.read_text(encoding="utf-8"))
        group_summary = build_stop_groups_and_aliases(conn, curated_overrides=eff_overrides)
        bbi_summary: dict[str, Any] = {
            "degraded": False,
            "row_count": 0,
            "parsed_count": 0,
            "quarantine_count": 0,
            "by_operator": {},
            "audited_none_operators": [],
            "by_source": {},
        }
        bbi_dir = fixtures_dir / "bbi"
        if bbi_dir.is_dir():
            try:
                bbi_summary = load_bbi_to_sqlite(
                    conn,
                    bbi_dir=bbi_dir,
                    register_path=register_path,
                    fetched_at=built_at,
                )
            except Exception as exc:
                bbi_summary = {
                    "degraded": True,
                    "error": str(exc)[:200],
                    "row_count": 0,
                    "parsed_count": 0,
                    "quarantine_count": 0,
                    "by_operator": {},
                    "audited_none_operators": [],
                    "by_source": {},
                }
            conn.execute(
                """
                INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                VALUES (?, ?, ?, ?, 0)
                """,
                ("bbi", dv, built_at, int(bbi_summary.get("row_count", 0))),
            )
            print(
                f"[build_db] bbi row_count={int(bbi_summary.get('row_count', 0))} "
                f"quarantine_count={int(bbi_summary.get('quarantine_count', 0))} "
                f"degraded={bool(bbi_summary.get('degraded'))}",
                file=sys.stderr,
                flush=True,
            )
        elif prod:
            bbi_summary = {
                **bbi_summary,
                "degraded": True,
                "error": f"missing_bbi_dir:{bbi_dir}",
            }
            conn.execute(
                """
                INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                VALUES (?, ?, ?, ?, 0)
                """,
                ("bbi", dv, built_at, 0),
            )
        bbi_row_count = int(bbi_summary.get("row_count", 0))
        bbi_degraded = bool(bbi_summary.get("degraded"))
        bbi_gate_status: dict[str, Any] = {
            "passed": (not prod) or (bbi_row_count > 0 and not bbi_degraded),
            "prod": bool(prod),
            "row_count": bbi_row_count,
            "quarantine_count": int(bbi_summary.get("quarantine_count", 0)),
            "degraded": bbi_degraded,
            **({"error": bbi_summary["error"]} if bbi_summary.get("error") else {}),
        }
        if DEFAULT_FERRY_VARIANT_SEED.is_file():
            try:
                fv_summary = load_ferry_variants_to_sqlite(
                    conn,
                    seed_path=DEFAULT_FERRY_VARIANT_SEED,
                    ddl_path=ddl_path,
                )
            except Exception as exc:
                err_msg = str(exc)[:200]
                print(
                    f"[build_db] WARNING: ferry_variant supplement degraded: {err_msg}",
                    file=sys.stderr,
                )
                fv_summary = {"degraded": True, "error": err_msg, "variant_count": 0}
            conn.execute(
                """
                INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                VALUES (?, ?, ?, ?, 0)
                """,
                (
                    "ferry_variant_degraded" if fv_summary.get("degraded") else "ferry_variant",
                    dv,
                    built_at,
                    int(fv_summary.get("variant_count", 0)),
                ),
            )
        mtr_exits_seed = Path(__file__).resolve().parent / "data" / "mtr_exits_csdi.json"
        if mtr_exits_seed.is_file():
            try:
                mtr_payload = json.loads(mtr_exits_seed.read_text(encoding="utf-8"))
                exits_rows = mtr_payload.get("exits", [])
                inserted = 0
                quarantined = 0
                covered_stations: set[str] = set()
                seen_keys: set[tuple[str, str]] = set()
                for row in exits_rows:
                    scode = str(row.get("station_code") or "").strip().upper()
                    ecode = str(row.get("exit_code") or "").strip().upper()
                    try:
                        lat = float(row["lat"])
                        lon = float(row["lon"])
                    except (KeyError, TypeError, ValueError):
                        quarantined += 1
                        continue
                    if (
                        not scode
                        or not ecode
                        or not (22.1 <= lat <= 22.6 and 113.8 <= lon <= 114.5)
                        or (scode, ecode) in seen_keys
                    ):
                        quarantined += 1
                        continue
                    seen_keys.add((scode, ecode))
                    floor = row.get("floor")
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO mtr_exit (station_code, exit_code, lat, lon, floor)
                        VALUES (?, ?, ?, ?, ?)
                        """,
                        (scode, ecode, lat, lon, str(floor) if floor else None),
                    )
                    inserted += 1
                    covered_stations.add(scode)
                conn.execute(
                    """
                    INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                    VALUES (?, ?, ?, ?, 0)
                    """,
                    ("mtr_exit", dv, built_at, inserted),
                )
            except Exception as exc:
                err_msg = str(exc)[:200]
                print(
                    f"[build_db] WARNING: mtr_exit supplement degraded: {err_msg}",
                    file=sys.stderr,
                )
                conn.execute(
                    """
                    INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                    VALUES (?, ?, ?, ?, 0)
                    """,
                    ("mtr_exit_degraded", dv, built_at, 0),
                )
        from pipeline.etl.pedestrian_penalty import (
            DEFAULT_WALK_PENALTY_SEED,
            load_walk_penalty_to_sqlite,
        )
        if DEFAULT_WALK_PENALTY_SEED.is_file():
            try:
                wp_summary = load_walk_penalty_to_sqlite(conn, DEFAULT_WALK_PENALTY_SEED)
                conn.execute(
                    """
                    INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                    VALUES (?, ?, ?, ?, 0)
                    """,
                    ("walk_penalty", dv, built_at, int(wp_summary.get("row_count", 0))),
                )
            except Exception as exc:
                err_msg = str(exc)[:200]
                print(
                    f"[build_db] WARNING: walk_penalty supplement degraded: {err_msg}",
                    file=sys.stderr,
                )
                conn.execute(
                    """
                    INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                    VALUES (?, ?, ?, ?, 0)
                    """,
                    ("walk_penalty_degraded", dv, built_at, 0),
                )
        from pipeline.etl.stop_elevation import (
            DEFAULT_STOP_ELEVATION_SEED,
            load_stop_elevation_to_sqlite,
        )
        if DEFAULT_STOP_ELEVATION_SEED.is_file():
            try:
                se_summary = load_stop_elevation_to_sqlite(conn, DEFAULT_STOP_ELEVATION_SEED)
                conn.execute(
                    """
                    INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                    VALUES (?, ?, ?, ?, 0)
                    """,
                    ("stop_elevation", dv, built_at, int(se_summary.get("row_count", 0))),
                )
            except Exception as exc:
                err_msg = str(exc)[:200]
                print(
                    f"[build_db] WARNING: stop_elevation supplement degraded: {err_msg}",
                    file=sys.stderr,
                )
                conn.execute(
                    """
                    INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                    VALUES (?, ?, ?, ?, 0)
                    """,
                    ("stop_elevation_degraded", dv, built_at, 0),
                )
        from pipeline.etl.route_shape import (
            DEFAULT_ROUTE_SHAPE_SEED,
            DEFAULT_SIMPLIFY_TOLERANCE_M,
            build_route_shapes,
            load_route_shape_to_sqlite,
        )
        fb_p = Path(csdi_fb_geojson_path) if csdi_fb_geojson_path is not None else None
        gmb_p = Path(csdi_gmb_geojson_path) if csdi_gmb_geojson_path is not None else None
        rs_seed_p = Path(route_shape_seed_path) if route_shape_seed_path is not None else None

        rs_loaded = False
        route_shape_summary: dict[str, Any] = {
            "source": "none",
            "row_count": 0,
            "csdi_count": 0,
            "schematic_count": 0,
            "fit_gate_max_median_m": 60.0,
            "fit_gate_max_p95_m": 250.0,
            "fit_gate_demoted_count": 0,
            "fit_gate_demoted_reasons": {},
            "fit_gate_demoted_by_operator": {},
        }
        if fb_p is not None and gmb_p is not None and fb_p.is_file() and gmb_p.is_file():
            try:
                fb_features = json.loads(fb_p.read_text(encoding="utf-8")).get("features") or []
                gmb_features = json.loads(gmb_p.read_text(encoding="utf-8")).get("features") or []
                db_routes = [
                    {
                        "route_uid": r[0],
                        "operator": r[1],
                        "route_code": r[2],
                        "bound": r[3],
                        "gtfs_id": r[4],
                    }
                    for r in conn.execute(
                        "SELECT route_uid, operator, route_code, bound, gtfs_id "
                        "FROM route ORDER BY route_uid"
                    ).fetchall()
                ]
                stops_by_route: dict[str, list[tuple[float, float]]] = defaultdict(list)
                for uid, lat, lon in conn.execute(
                    """
                    SELECT rs.route_uid, s.lat, s.lon
                    FROM route_stop rs
                    JOIN stop s ON s.stop_uid = rs.stop_uid
                    ORDER BY rs.route_uid, rs.seq
                    """
                ).fetchall():
                    if lat is not None and lon is not None:
                        stops_by_route[uid].append((float(lat), float(lon)))
                rows, stats = build_route_shapes(
                    routes=db_routes,
                    stops_by_route=stops_by_route,
                    fb_features=fb_features,
                    gmb_features=gmb_features,
                    tolerance_m=DEFAULT_SIMPLIFY_TOLERANCE_M,
                )
                stats.pop("_row_offsets", None)
                with tempfile.NamedTemporaryFile(
                    mode="w",
                    encoding="utf-8",
                    suffix=".json",
                    dir=out_path.parent,
                    delete=False,
                ) as tmp_rs:
                    tmp_rs_path = Path(tmp_rs.name)
                    json.dump({"schema_version": 3, "rows": rows}, tmp_rs, ensure_ascii=False)
                try:
                    rs_summary = load_route_shape_to_sqlite(conn, tmp_rs_path)
                finally:
                    tmp_rs_path.unlink(missing_ok=True)
                rc = int(rs_summary.get("row_count", 0))
                route_shape_summary = {
                    "source": "csdi_live_refresh",
                    "row_count": rc,
                    "csdi_count": int(stats.get("csdi_count", 0)),
                    "schematic_count": int(stats.get("schematic_count", 0)),
                    "fit_gate_max_median_m": float(stats.get("fit_gate_max_median_m", 60.0)),
                    "fit_gate_max_p95_m": float(stats.get("fit_gate_max_p95_m", 250.0)),
                    "fit_gate_demoted_count": int(stats.get("fit_gate_demoted_count", 0)),
                    "fit_gate_demoted_reasons": stats.get("fit_gate_demoted_reasons") or {},
                    "fit_gate_demoted_by_operator": stats.get("fit_gate_demoted_by_operator") or {},
                }
                print(
                    f"[build_db] route_shape source=csdi_live_refresh rows={rc} "
                    f"csdi={stats.get('csdi_count', 0)} schematic={stats.get('schematic_count', 0)} "
                    f"fit_gate_demoted={stats.get('fit_gate_demoted_count', 0)}",
                    file=sys.stderr,
                )
                conn.execute(
                    """
                    INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                    VALUES (?, ?, ?, ?, 0)
                    """,
                    ("route_shape", dv, built_at, rc),
                )
                rs_loaded = True
            except Exception as exc:
                err_msg = str(exc)[:200]
                print(
                    f"[build_db] WARNING: csdi_live_refresh route_shape failed ({err_msg}); falling back to seed.",
                    file=sys.stderr,
                )

        if not rs_loaded:
            eff_rs_seed = rs_seed_p if (rs_seed_p is not None and rs_seed_p.is_file()) else DEFAULT_ROUTE_SHAPE_SEED
            rs_source_label = (
                "custom_seed"
                if (rs_seed_p is not None and eff_rs_seed == rs_seed_p)
                else "repo_seed"
            )
            if eff_rs_seed.is_file():
                try:
                    rs_summary = load_route_shape_to_sqlite(conn, eff_rs_seed)
                    rc = int(rs_summary.get("row_count", 0))
                    route_shape_summary = {
                        "source": rs_source_label,
                        "row_count": rc,
                        "csdi_count": int(rs_summary.get("csdi_count", 0)),
                        "schematic_count": int(rs_summary.get("schematic_count", 0)),
                        "fit_gate_max_median_m": 60.0,
                        "fit_gate_max_p95_m": 250.0,
                        "fit_gate_demoted_count": 0,
                        "fit_gate_demoted_reasons": {},
                        "fit_gate_demoted_by_operator": {},
                    }
                    print(
                        f"[build_db] route_shape source={rs_source_label} path={eff_rs_seed} rows={rc}",
                        file=sys.stderr,
                    )
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                        VALUES (?, ?, ?, ?, 0)
                        """,
                        ("route_shape", dv, built_at, rc),
                    )
                except Exception as exc:
                    err_msg = str(exc)[:200]
                    print(
                        f"[build_db] WARNING: route_shape supplement degraded: {err_msg}",
                        file=sys.stderr,
                    )
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                        VALUES (?, ?, ?, ?, 0)
                        """,
                        ("route_shape_degraded", dv, built_at, 0),
                    )

        # DATA-3/DATA-4: Overlay fit-guarded hkbus/route-waypoints seed
        # (Doll GPL-2.0 exception 2026-12-29) onto schematic/missing rows ONLY;
        # never overrides genuine CSDI polylines. FAIL-CLOSED build gate!
        wp_seed_path = (
            Path(waypoints_seed_path)
            if waypoints_seed_path is not None
            else (REPO_ROOT / "pipeline" / "data" / "waypoints_shape_seed.json")
        )
        waypoints_gate_status: dict[str, Any] = {
            "passed": False,
            "path": str(wp_seed_path),
            "expected_active": 0,
            "applied": 0,
        }
        if not wp_seed_path.is_file():
            waypoints_gate_status["error"] = "missing_seed"
        else:
            try:
                wp_payload = json.loads(wp_seed_path.read_text(encoding="utf-8"))
                if not isinstance(wp_payload, dict) or not isinstance(wp_payload.get("rows"), list):
                    raise ValueError("corrupt_seed_structure")
                wp_rows = wp_payload["rows"]
                active_uids = {
                    row[0] for row in conn.execute("SELECT route_uid FROM route WHERE active = 1").fetchall()
                }
                expected_active = 0
                wp_applied = 0
                for item in wp_rows:
                    if not isinstance(item, dict):
                        raise ValueError("corrupt_seed_row")
                    uid = item.get("route_uid")
                    if not uid or uid not in active_uids:
                        continue
                    cur_st = conn.execute(
                        "SELECT source_type FROM route_shape WHERE route_uid = ?",
                        (uid,),
                    ).fetchone()
                    if cur_st is not None and cur_st[0] == "csdi":
                        continue
                    expected_active += 1
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO route_shape (route_uid, polyline, source_type, point_count, length_m)
                        VALUES (?, ?, 'waypoints', ?, ?)
                        """,
                        (
                            uid,
                            item["polyline"],
                            int(item["point_count"]),
                            float(item["length_m"]) if item.get("length_m") is not None else None,
                        ),
                    )
                    wp_applied += 1
                conn.execute(
                    """
                    INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                    VALUES (?, ?, ?, ?, 0)
                    """,
                    ("waypoints_shape", dv, built_at, wp_applied),
                )
                waypoints_gate_status.update({
                    "passed": wp_applied == expected_active,
                    "expected_active": expected_active,
                    "applied": wp_applied,
                })
                if wp_applied != expected_active:
                    waypoints_gate_status["error"] = "applied_count_mismatch"
                print(
                    f"[build_db] waypoints_shape source=hkbus/route-waypoints applied={wp_applied} expected={expected_active}",
                    file=sys.stderr,
                )
            except Exception as exc:
                waypoints_gate_status["error"] = f"corrupt_seed:{str(exc)[:200]}"
                print(
                    f"[build_db] ERROR: waypoints_shape gate failed: {waypoints_gate_status['error']}",
                    file=sys.stderr,
                )

        # Isolated OSM (ODbL 1.0) route_shape supplement (Issue #3):
        # overlays ONLY remaining schematic/missing rows (never overwrites csdi/waypoints).
        osm_shape_seed = REPO_ROOT / "pipeline" / "data" / "osm_route_shape_seed.json"
        if osm_shape_seed.is_file():
            try:
                osm_payload = json.loads(osm_shape_seed.read_text(encoding="utf-8"))
                osm_rows = osm_payload.get("rows") if isinstance(osm_payload, dict) else None
                if isinstance(osm_rows, list):
                    active_uids = {
                        row[0] for row in conn.execute("SELECT route_uid FROM route WHERE active = 1").fetchall()
                    }
                    osm_applied = 0
                    for item in osm_rows:
                        if not isinstance(item, dict):
                            continue
                        uid = item.get("route_uid")
                        if not uid or uid not in active_uids:
                            continue
                        cur_st = conn.execute(
                            "SELECT source_type FROM route_shape WHERE route_uid = ?",
                            (uid,),
                        ).fetchone()
                        if cur_st is not None and cur_st[0] in ("csdi", "waypoints"):
                            continue
                        conn.execute(
                            """
                            INSERT OR REPLACE INTO route_shape (route_uid, polyline, source_type, point_count, length_m)
                            VALUES (?, ?, 'osm', ?, ?)
                            """,
                            (
                                uid,
                                item["polyline"],
                                int(item["point_count"]),
                                float(item["length_m"]) if item.get("length_m") is not None else None,
                            ),
                        )
                        osm_applied += 1
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                        VALUES (?, ?, ?, ?, 0)
                        """,
                        ("osm_route_shape", dv, built_at, osm_applied),
                    )
            except Exception as exc:
                print(
                    f"[build_db] WARNING: osm_route_shape supplement degraded: {exc}",
                    file=sys.stderr,
                )

        # Isolated OSM (ODbL 1.0) multi-entrance venue supplement (Issue #18):
        # universities, major estates, and shopping malls.
        osm_venue_seed = REPO_ROOT / "pipeline" / "data" / "osm_venue_entrances_seed.json"
        if osm_venue_seed.is_file():
            try:
                v_payload = json.loads(osm_venue_seed.read_text(encoding="utf-8"))
                v_rows = v_payload.get("venues") if isinstance(v_payload, dict) else None
                if isinstance(v_rows, list):
                    ve_tuples: list[tuple[Any, ...]] = []
                    for venue in v_rows:
                        if not isinstance(venue, dict):
                            continue
                        vkey = str(venue.get("venue_key") or "").strip()
                        n_zh = str(venue.get("name_zh") or "").strip()
                        n_en = str(venue.get("name_en") or "").strip()
                        cat = str(venue.get("category") or "venue").strip()
                        ents = venue.get("entrances") or []
                        if not vkey or not n_zh or not isinstance(ents, list):
                            continue
                        for ent in ents:
                            if not isinstance(ent, dict):
                                continue
                            eid = str(ent.get("entrance_id") or "").strip()
                            lbl = str(ent.get("label_zh") or "").strip() or None
                            try:
                                lat = float(ent["lat"])
                                lon = float(ent["lon"])
                            except (KeyError, TypeError, ValueError):
                                continue
                            if eid and 22.10 <= lat <= 22.62 and 113.78 <= lon <= 114.50:
                                ve_tuples.append(
                                    (vkey, n_zh, n_en, cat, eid, lbl, lat, lon, "osm_venue_entrances")
                                )
                    if ve_tuples:
                        conn.executemany(
                            """
                            INSERT OR REPLACE INTO venue_entrance (
                                venue_key, name_zh, name_en, category,
                                entrance_id, label_zh, lat, lon, source_id
                            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            ve_tuples,
                        )
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                        VALUES (?, ?, ?, ?, 0)
                        """,
                        ("venue_entrance", dv, built_at, len(ve_tuples)),
                    )
            except Exception as exc:
                print(
                    f"[build_db] WARNING: venue_entrance supplement degraded: {exc}",
                    file=sys.stderr,
                )

        # Tier-A CSDI / LandsD offline HK building & estate label index (#13 Option B).
        bldg_seed_gz = REPO_ROOT / "pipeline" / "data" / "hk_building_labels_seed.json.gz"
        bldg_seed_json = REPO_ROOT / "pipeline" / "data" / "hk_building_labels_seed.json"
        bldg_seed_path = bldg_seed_gz if bldg_seed_gz.is_file() else (bldg_seed_json if bldg_seed_json.is_file() else None)
        if bldg_seed_path is not None:
            try:
                if bldg_seed_path.suffix == ".gz":
                    with gzip.open(bldg_seed_path, "rt", encoding="utf-8") as gf:
                        b_payload = json.load(gf)
                else:
                    b_payload = json.loads(bldg_seed_path.read_text(encoding="utf-8"))
                b_rows = b_payload.get("labels") if isinstance(b_payload, dict) else (b_payload if isinstance(b_payload, list) else None)
                if isinstance(b_rows, list):
                    b_tuples: list[tuple[Any, ...]] = []
                    rtree_tuples: list[tuple[int, float, float, float, float]] = []
                    lid = 0
                    for item in b_rows:
                        if not isinstance(item, dict):
                            continue
                        n_zh = str(item.get("name_zh") or "").strip()
                        n_en = str(item.get("name_en") or "").strip() or None
                        if not n_zh:
                            continue
                        try:
                            lat = float(item["lat"])
                            lon = float(item["lon"])
                        except (KeyError, TypeError, ValueError):
                            continue
                        if not (22.10 <= lat <= 22.62 and 113.78 <= lon <= 114.50):
                            continue
                        cat = str(item.get("category") or "building").strip()
                        prio = int(item.get("priority") or 1)
                        src = str(item.get("source_id") or "csdi_building_label").strip()
                        lid += 1
                        b_tuples.append((lid, n_zh, n_en, lat, lon, cat, prio, src))
                        rtree_tuples.append((lid, lat, lat, lon, lon))
                    conn.execute("DELETE FROM building_label_rtree")
                    conn.execute("DELETE FROM building_label")
                    if b_tuples:
                        conn.executemany(
                            """
                            INSERT INTO building_label (
                                label_id, name_zh, name_en, lat, lon, category, priority, source_id
                            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            b_tuples,
                        )
                        conn.executemany(
                            """
                            INSERT INTO building_label_rtree (id, min_lat, max_lat, min_lon, max_lon)
                            VALUES (?, ?, ?, ?, ?)
                            """,
                            rtree_tuples,
                        )
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO build_meta (module, build_id, fetched_at, row_count, is_lkg)
                        VALUES (?, ?, ?, ?, 0)
                        """,
                        ("building_label", dv, built_at, len(b_tuples)),
                    )
            except Exception as exc:
                print(
                    f"[build_db] WARNING: building_label supplement degraded: {exc}",
                    file=sys.stderr,
                )

        rebuild_search_and_spatial_indexes(conn)
        conn.execute("PRAGMA journal_mode = DELETE;")
        conn.commit()
        conn.execute("VACUUM;")
        conn.execute("ANALYZE;")
        conn.commit()
        conn.close()
        conn = None

        raw_size_bytes = tmp_db.stat().st_size
        raw_sha256 = _sha256_file(tmp_db)
        _gzip_deterministic(tmp_db, tmp_gz)
        gz_size_bytes = tmp_gz.stat().st_size
        gz_sha256 = _sha256_file(tmp_gz)

        # Re-open read-only to evaluate gates on final vacuumed artifact.
        check_conn = sqlite3.connect(f"file:{tmp_db}?mode=ro", uri=True)
        try:
            gates = evaluate_gates(
                check_conn,
                quarantine,
                register_path=register_path,
                raw_size_bytes=raw_size_bytes,
                gz_size_bytes=gz_size_bytes,
                operator_floors=eff_route_floors,
                operator_stop_floors=eff_stop_floors,
                allow_quarantine=allow_quarantine,
                raw_max_bytes=raw_max_bytes,
                gz_max_bytes=gz_max_bytes,
                rail_coord_coverage_below_threshold=rail_coord_coverage_below_threshold,
                waypoints_gate_status=waypoints_gate_status,
                fare_gate_status=fare_gate_status,
                bbi_gate_status=bbi_gate_status,
                journey_time_gate_status=journey_time_gate_status,
            )
            table_counts = _collect_table_counts(check_conn)
            op_route_counts = dict(
                check_conn.execute(
                    "SELECT operator, COUNT(*) FROM route GROUP BY operator ORDER BY operator"
                ).fetchall()
            )
            op_stop_counts = dict(
                check_conn.execute(
                    "SELECT operator, COUNT(*) FROM stop GROUP BY operator ORDER BY operator"
                ).fetchall()
            )
        finally:
            check_conn.close()

        fts5_probe = run_fts5_trigram_probe()
        q_split = classify_quarantine(quarantine)
        failed_gates = [g["name"] for g in gates if not g["passed"]]
        is_prod_clean = bool(
            prod
            and not failed_gates
            and not allow_quarantine
            and q_split["unexpected_count"] == 0
        )

        if quarantine_report_path is not None:
            qr_path = Path(quarantine_report_path)
            qr_path.parent.mkdir(parents=True, exist_ok=True)
            qr_payload = {
                "data_version": dv,
                "prod": bool(prod),
                "failed_gates": failed_gates,
                "quarantine_count": len(quarantine),
                "expected_excluded_count": q_split["expected_excluded_count"],
                "expected_excluded_by_module": q_split["expected_excluded_by_module"],
                "expected_excluded_by_reason": q_split["expected_excluded_by_reason"],
                "unexpected_quarantine_count": q_split["unexpected_count"],
                "unexpected_by_module": q_split["unexpected_by_module"],
                "unexpected_by_reason": q_split["unexpected_by_reason"],
                "unexpected_sample": q_split["unexpected"][:50],
            }
            qr_path.write_text(json.dumps(qr_payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

        manifest: dict[str, Any] = {
            "schema_version": EXPECTED_SCHEMA_VERSION,
            "min_app_version": min_app_version,
            "data_version": dv,
            "dry_run": not is_prod_clean,
            "signature": None,
            "raw_sha256": raw_sha256,
            "raw_size_bytes": raw_size_bytes,
            "gz_sha256": gz_sha256,
            "gz_size_bytes": gz_size_bytes,
            "table_counts": table_counts,
            "operator_route_counts": op_route_counts,
            "operator_stop_counts": op_stop_counts,
            "group_summary": group_summary,
            "bbi_summary": bbi_summary,
            "route_shape_summary": route_shape_summary,
            "journey_time_summary": journey_time_summary,
            "quarantine_count": len(quarantine),
            "quarantine_by_module": dict(sorted(quarantine_by_module.items())),
            "allow_quarantine": bool(allow_quarantine),
            "quarantine_allowed": bool(allow_quarantine),
            "expected_excluded_count": q_split["expected_excluded_count"],
            "expected_excluded_by_module": q_split["expected_excluded_by_module"],
            "expected_excluded_by_reason": q_split["expected_excluded_by_reason"],
            "unexpected_quarantine_count": q_split["unexpected_count"],
            "unexpected_by_module": q_split["unexpected_by_module"],
            "unexpected_by_reason": q_split["unexpected_by_reason"],
            "fts5_trigram_check": fts5_probe,
            "gates": gates,
            "failed_gates": failed_gates,
        }

        if failed_gates:
            return manifest

        tmp_mf.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        os.replace(tmp_db, out_path)
        os.replace(tmp_gz, gz_path)
        os.replace(tmp_mf, manifest_path)
        committed = True
        return manifest
    finally:
        if conn is not None:
            conn.close()
        if not committed:
            for p in (tmp_db, tmp_gz, tmp_mf):
                try:
                    if p.exists():
                        p.unlink()
                except OSError:
                    pass


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build offline HopHK SQLite DB with gates and manifest.")
    parser.add_argument("--out", required=True, type=Path, help="Output SQLite DB path.")
    parser.add_argument("--manifest", required=True, type=Path, help="Output manifest JSON path.")
    parser.add_argument("--gz-out", type=Path, default=None, help="Optional output gzip path (default: <out>.gz).")
    parser.add_argument("--data-version", default=None, help="Explicit data_version string.")
    parser.add_argument("--min-app-version", default=DEFAULT_MIN_APP_VERSION, help="Minimum app version.")
    parser.add_argument(
        "--fixtures-dir",
        "--snapshot-dir",
        dest="fixtures_dir",
        type=Path,
        default=DEFAULT_FIXTURES_DIR,
        help="Input fixtures or live snapshots root directory.",
    )
    parser.add_argument("--curated-overrides", type=Path, default=None, help="Optional curated override JSON file.")
    parser.add_argument(
        "--quarantine-report",
        type=Path,
        default=None,
        help="Optional path to always emit split quarantine/reason inspection JSON (even on failure).",
    )
    parser.add_argument(
        "--prod",
        action="store_true",
        help="Production build: live operator floors, dry_run=false only when all strict gates pass. Incompatible with --allow-quarantine.",
    )
    parser.add_argument(
        "--allow-quarantine",
        action="store_true",
        help="Dry-run only: override unexpected quarantine items (expected excluded_agency rows always pass strict).",
    )
    parser.add_argument(
        "--route-shape-seed",
        type=Path,
        default=None,
        help="Optional route_shape seed JSON path (falls back to repo pipeline/data/route_shape_seed.json).",
    )
    parser.add_argument(
        "--csdi-fb-geojson",
        type=Path,
        default=None,
        help="Optional freshly fetched CSDI FB bus GeoJSON path (td_rcd_1638844988873_41214).",
    )
    parser.add_argument(
        "--csdi-gmb-geojson",
        type=Path,
        default=None,
        help="Optional freshly fetched CSDI GMB GeoJSON path (td_rcd_1697082463580_57453).",
    )
    args = parser.parse_args(argv)

    if args.prod and args.allow_quarantine:
        print(json.dumps({"error": "Cannot combine --prod with --allow-quarantine"}))
        return 2

    overrides = None
    if args.curated_overrides is not None:
        overrides = json.loads(args.curated_overrides.read_text(encoding="utf-8"))

    manifest = build_database(
        args.out,
        args.manifest,
        data_version=args.data_version,
        min_app_version=args.min_app_version,
        fixtures_dir=args.fixtures_dir,
        curated_overrides=overrides,
        gz_out_path=args.gz_out,
        allow_quarantine=args.allow_quarantine,
        prod=args.prod,
        quarantine_report_path=args.quarantine_report,
        route_shape_seed_path=args.route_shape_seed,
        csdi_fb_geojson_path=args.csdi_fb_geojson,
        csdi_gmb_geojson_path=args.csdi_gmb_geojson,
    )
    summary = {
        "schema_version": manifest["schema_version"],
        "data_version": manifest["data_version"],
        "dry_run": manifest["dry_run"],
        "signature": manifest["signature"],
        "allow_quarantine": manifest["allow_quarantine"],
        "raw_size_bytes": manifest["raw_size_bytes"],
        "gz_size_bytes": manifest["gz_size_bytes"],
        "raw_sha256": manifest["raw_sha256"],
        "gz_sha256": manifest["gz_sha256"],
        "table_counts": manifest["table_counts"],
        "operator_route_counts": manifest["operator_route_counts"],
        "quarantine_count": manifest["quarantine_count"],
        "quarantine_by_module": manifest["quarantine_by_module"],
        "expected_excluded_count": manifest["expected_excluded_count"],
        "expected_excluded_by_module": manifest["expected_excluded_by_module"],
        "expected_excluded_by_reason": manifest["expected_excluded_by_reason"],
        "unexpected_quarantine_count": manifest["unexpected_quarantine_count"],
        "unexpected_by_module": manifest["unexpected_by_module"],
        "unexpected_by_reason": manifest["unexpected_by_reason"],
        "fts5_trigram_check": manifest["fts5_trigram_check"],
        "failed_gates": manifest["failed_gates"],
    }
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0 if not manifest["failed_gates"] else 1


if __name__ == "__main__":
    raise SystemExit(main())

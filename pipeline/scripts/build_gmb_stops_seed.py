"""Bootstrap compact Tier-A GMB stops seed (`pipeline/data/gmb_stops_seed.json.gz` + `.meta.json`).

Design (T10b-fix7):
- Strict Tier-A gate from `pipeline/source_register.yaml` (`td_gtfs_en`, `td_gtfs_tc`, `gmb_stop`).
- Extracts all `agency_id == "GMB"` stops from official Transport Department GTFS EN+TC
  (4,796 stops with exact 8-digit GMB stop_ids, bilingual names, and WGS-84 coordinates).
- Spot-verifies a sample of stops directly against `https://data.etagmb.gov.hk/stop/{stop_id}`
  via `LiveFetcher` (0.5s pacing, adaptive 403 slowdown, 5/15/30/60s cooldown) to prove
  coordinate parity against live GMB API.
- Validates every stop (positive numeric stop_id, finite HK bounds 22.1..22.6 / 113.8..114.5,
  non-empty bilingual name); quarantines invalid rows explicitly (never silent drop).
- Emits deterministic compact gzip `pipeline/data/gmb_stops_seed.json.gz` + provenance/SHA-256
  sidecar `pipeline/data/gmb_stops_seed.meta.json`.
"""

from __future__ import annotations

import argparse
import csv
import gzip
import hashlib
import io
import json
import math
import tempfile
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from pipeline.fetch_live import (
    DEFAULT_REGISTER_PATH,
    LiveFetcher,
    _write_bytes_atomic,
    _write_json_atomic,
    require_tier_a_source,
    safe_unzip_gtfs,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_SEED_OUT = REPO_ROOT / "pipeline" / "data" / "gmb_stops_seed.json.gz"
DEFAULT_META_OUT = REPO_ROOT / "pipeline" / "data" / "gmb_stops_seed.meta.json"

HK_LAT_MIN, HK_LAT_MAX = 22.1, 22.6
HK_LON_MIN, HK_LON_MAX = 113.8, 114.5
GMB_SEED_SCHEMA_VERSION = 1
GMB_SEED_TTL_DAYS = 30
MAX_SPOTCHECK_DRIFT_M = 50.0


def _haversine_m(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2.0) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2.0) ** 2
    return 2.0 * r * math.asin(min(1.0, math.sqrt(a)))


def _gzip_deterministic_bytes(raw: bytes) -> bytes:
    buf = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=buf, mtime=0, compresslevel=9) as gf:
        gf.write(raw)
    return buf.getvalue()


def _validate_stop_record(
    stop_id_raw: Any,
    name_tc_raw: Any,
    name_en_raw: Any,
    lat_raw: Any,
    lon_raw: Any,
    fetched_at: str,
) -> tuple[dict[str, Any] | None, str | None]:
    sid = str(stop_id_raw or "").strip()
    if not sid or not sid.isascii() or not sid.isdigit() or int(sid) <= 0:
        return None, "invalid_stop_id"
    if isinstance(lat_raw, bool) or isinstance(lon_raw, bool):
        return None, "invalid_coords_bool"
    try:
        lat = float(lat_raw)
        lon = float(lon_raw)
    except (TypeError, ValueError):
        return None, "invalid_coords_parse"
    if not (math.isfinite(lat) and math.isfinite(lon)):
        return None, "invalid_coords_nonfinite"
    if not (HK_LAT_MIN <= lat <= HK_LAT_MAX and HK_LON_MIN <= lon <= HK_LON_MAX):
        return None, "coords_out_of_hk_bounds"
    name_tc = str(name_tc_raw or "").strip()
    name_en = str(name_en_raw or "").strip()
    if not name_tc and not name_en:
        return None, "empty_stop_names"
    return {
        "name_tc": name_tc,
        "name_en": name_en,
        "lat": round(lat, 6),
        "lon": round(lon, 6),
        "fetched_at": fetched_at,
    }, None


def _load_csv_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def build_seed(
    *,
    seed_out: Path = DEFAULT_SEED_OUT,
    meta_out: Path = DEFAULT_META_OUT,
    register_path: Path = DEFAULT_REGISTER_PATH,
    verify_sample: int = 10,
    work_dir: Path | None = None,
) -> dict[str, Any]:
    gtfs_en_meta = require_tier_a_source("td_gtfs_en", register_path)
    gtfs_tc_meta = require_tier_a_source("td_gtfs_tc", register_path)
    gmb_stop_meta = require_tier_a_source("gmb_stop", register_path)

    tmp_ctx = tempfile.TemporaryDirectory(prefix="hophk_gmb_seed_") if work_dir is None else None
    root = Path(tmp_ctx.name) if tmp_ctx is not None else Path(work_dir)
    try:
        fetcher = LiveFetcher(root, register_path=register_path)
        rec_en = fetcher.fetch_one("td_gtfs_en", "raw/td_gtfs_en.zip", use_cache=True)
        rec_tc = fetcher.fetch_one("td_gtfs_tc", "raw/td_gtfs_tc.zip", use_cache=True)

        en_dir = root / "gtfs_en"
        tc_dir = root / "gtfs_tc"
        safe_unzip_gtfs((root / rec_en["file"]).read_bytes(), en_dir)
        safe_unzip_gtfs((root / rec_tc["file"]).read_bytes(), tc_dir)

        gmb_route_ids = {
            r["route_id"].strip()
            for r in _load_csv_rows(en_dir / "routes.txt")
            if r.get("agency_id", "").strip() == "GMB" and r.get("route_id", "").strip()
        }
        gmb_trip_ids = {
            t["trip_id"].strip()
            for t in _load_csv_rows(en_dir / "trips.txt")
            if t.get("route_id", "").strip() in gmb_route_ids and t.get("trip_id", "").strip()
        }
        gmb_stop_ids: set[str] = set()
        with (en_dir / "stop_times.txt").open("r", encoding="utf-8-sig", newline="") as f:
            for row in csv.DictReader(f):
                if row.get("trip_id", "").strip() in gmb_trip_ids:
                    sid = row.get("stop_id", "").strip()
                    if sid:
                        gmb_stop_ids.add(sid)

        stops_en = {r["stop_id"].strip(): r for r in _load_csv_rows(en_dir / "stops.txt") if r.get("stop_id")}
        stops_tc = {r["stop_id"].strip(): r for r in _load_csv_rows(tc_dir / "stops.txt") if r.get("stop_id")}

        generated_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        stops_out: dict[str, dict[str, Any]] = {}
        quarantined: list[dict[str, Any]] = []
        q_reasons: Counter[str] = Counter()

        for sid in sorted(gmb_stop_ids):
            se = stops_en.get(sid)
            st = stops_tc.get(sid)
            if se is None:
                quarantined.append({"stop_id": sid, "reason": "missing_in_stops_txt"})
                q_reasons["missing_in_stops_txt"] += 1
                continue
            rec, err = _validate_stop_record(
                sid,
                (st or {}).get("stop_name", ""),
                se.get("stop_name", ""),
                se.get("stop_lat"),
                se.get("stop_lon"),
                generated_at,
            )
            if err is not None or rec is None:
                quarantined.append({"stop_id": sid, "reason": err or "invalid"})
                q_reasons[err or "invalid"] += 1
                continue
            stops_out[sid] = rec

        if not stops_out:
            raise RuntimeError("No valid GMB stops extracted from TD GTFS")

        # Optional live spot-check against data.etagmb.gov.hk/stop/{stop_id} with pacing & retry.
        spot_checked: list[str] = []
        max_drift_m = 0.0
        if verify_sample > 0:
            all_ids = sorted(stops_out.keys())
            step = max(1, len(all_ids) // verify_sample)
            sample_ids = [all_ids[i] for i in range(0, len(all_ids), step)][:verify_sample]
            for sid in sample_ids:
                srec = fetcher.fetch_one(
                    "gmb_stop",
                    f"raw/gmb_spot/{sid}.json",
                    url_override=f"https://data.etagmb.gov.hk/stop/{sid}",
                    cache_key=f"gmb_stop:{sid}",
                    use_cache=True,
                )
                payload = json.loads((root / srec["file"]).read_text(encoding="utf-8")).get("data", {})
                wgs = (payload.get("coordinates") or {}).get("wgs84") or {}
                api_lat = float(wgs["latitude"])
                api_lon = float(wgs["longitude"])
                seed_entry = stops_out[sid]
                drift = _haversine_m(seed_entry["lat"], seed_entry["lon"], api_lat, api_lon)
                if drift > MAX_SPOTCHECK_DRIFT_M:
                    raise RuntimeError(
                        f"Spot-check drift exceeded {MAX_SPOTCHECK_DRIFT_M}m for stop {sid}: {drift:.2f}m"
                    )
                # Refresh verified stop with full-precision live coords.
                seed_entry["lat"] = round(api_lat, 6)
                seed_entry["lon"] = round(api_lon, 6)
                seed_entry["fetched_at"] = srec["fetched_at"]
                max_drift_m = max(max_drift_m, drift)
                spot_checked.append(sid)

        seed_payload = {
            "schema_version": GMB_SEED_SCHEMA_VERSION,
            "generated_at": generated_at,
            "stops": stops_out,
        }
        raw_bytes = json.dumps(
            seed_payload,
            sort_keys=True,
            separators=(",", ":"),
            ensure_ascii=False,
        ).encode("utf-8")
        gz_bytes = _gzip_deterministic_bytes(raw_bytes)

        raw_sha256 = hashlib.sha256(raw_bytes).hexdigest()
        gz_sha256 = hashlib.sha256(gz_bytes).hexdigest()

        meta_payload = {
            "schema_version": GMB_SEED_SCHEMA_VERSION,
            "seed_file": seed_out.name,
            "generated_at": generated_at,
            "ttl_days": GMB_SEED_TTL_DAYS,
            "stop_count": len(stops_out),
            "quarantined_count": len(quarantined),
            "quarantined_by_reason": dict(sorted(q_reasons.items())),
            "quarantined_sample": quarantined[:50],
            "raw_size_bytes": len(raw_bytes),
            "raw_sha256": raw_sha256,
            "gz_size_bytes": len(gz_bytes),
            "gz_sha256": gz_sha256,
            "provenance": {
                "td_gtfs_en": {
                    "licence_tier": gtfs_en_meta["licence_tier"],
                    "url": gtfs_en_meta["url"],
                    "fetched_at": rec_en["fetched_at"],
                    "raw_sha256": rec_en["sha256"],
                },
                "td_gtfs_tc": {
                    "licence_tier": gtfs_tc_meta["licence_tier"],
                    "url": gtfs_tc_meta["url"],
                    "fetched_at": rec_tc["fetched_at"],
                    "raw_sha256": rec_tc["sha256"],
                },
                "gmb_stop_spotcheck": {
                    "licence_tier": gmb_stop_meta["licence_tier"],
                    "url_template": gmb_stop_meta["url"],
                    "checked_count": len(spot_checked),
                    "max_drift_m": round(max_drift_m, 2),
                    "sample_stop_ids": spot_checked,
                },
            },
        }

        _write_bytes_atomic(seed_out, gz_bytes)
        _write_json_atomic(meta_out, meta_payload)
        return meta_payload
    finally:
        if tmp_ctx is not None:
            tmp_ctx.cleanup()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build compact Tier-A GMB stops seed and provenance sidecar.")
    parser.add_argument("--out", type=Path, default=DEFAULT_SEED_OUT)
    parser.add_argument("--meta", type=Path, default=DEFAULT_META_OUT)
    parser.add_argument("--verify-sample", type=int, default=10)
    args = parser.parse_args(argv)
    meta = build_seed(seed_out=args.out, meta_out=args.meta, verify_sample=args.verify_sample)
    print(json.dumps(meta, ensure_ascii=False, indent=2), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

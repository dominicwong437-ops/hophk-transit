"""Reproducible generator for pipeline/data/walk_penalty_seed.json (T32c, Option A).

Downloads the canonical live SQLite DB from GitHub Pages `latest.json` and bulk-pages
both CSDI downloadable datasets via ArcGIS FeatureServer (NO LandsD Map API calls):
  - Outdoor 3D Pedestrian Network: landsd_rcd_1637222018065_52265
  - Indoor  3D Indoor Network:     landsd_rcd_1742809197336_78665

Licence: CSDI Terms and Conditions of Use, cl. 3 (Tier A with attribution:
  "Source: Government of HKSAR / CSDI Portal / Lands Department").

Supports checkpoint/resume per page under `--cache-dir` (default: `/tmp/csdi_wp_cache`).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import gzip
import hashlib
import json
import sqlite3
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

# Ensure repo root is importable when invoked as a script.
REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from pipeline.etl.pedestrian_penalty import (  # noqa: E402
    CAP_MAX,
    DEFAULT_WALK_PENALTY_SEED,
    PENALTY_FIELDS,
    RADIUS_M,
    accumulate_feature_into_grid,
    build_profiles_from_accumulators,
    build_stop_grid,
)

LATEST_JSON_URL = "https://dominicwong437-ops.github.io/hophk-transit/v1/latest.json"
DATASETS: tuple[tuple[str, str], ...] = (
    ("outdoor", "landsd_rcd_1637222018065_52265"),
    ("indoor", "landsd_rcd_1742809197336_78665"),
)
DEFAULT_STEP = 3000
DEFAULT_WORKERS = 6


def _fetch_bytes(url: str, retries: int = 3, timeout: int = 45) -> bytes:
    for attempt in range(retries):
        try:
            req = urllib.request.Request(
                url, headers={"User-Agent": "HopHK-Transit/1.0 (open-data ETL)"}
            )
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read()
        except Exception:
            if attempt + 1 == retries:
                raise
            time.sleep(1.5 * (attempt + 1))
    raise RuntimeError(f"Unreachable retry loop for {url}")


def download_live_db(cache_dir: Path, latest_url: str = LATEST_JSON_URL) -> tuple[Path, dict[str, Any]]:
    """Download latest.json -> db_url (hophk.db.gz) and decompress to cache_dir/hophk.db."""
    cache_dir.mkdir(parents=True, exist_ok=True)
    latest = json.loads(_fetch_bytes(latest_url, timeout=30))
    data_version = str(latest["data_version"])
    db_url = str(latest["db_url"])

    gz_path = cache_dir / "hophk.db.gz"
    raw_path = cache_dir / "hophk.db"
    if not gz_path.is_file():
        gz_path.write_bytes(_fetch_bytes(db_url, timeout=90))
    gz_bytes = gz_path.read_bytes()

    if not raw_path.is_file():
        raw_path.write_bytes(gzip.decompress(gz_bytes))
    raw_bytes = raw_path.read_bytes()

    meta = {
        "data_version": data_version,
        "gz_bytes": len(gz_bytes),
        "gz_sha256": hashlib.sha256(gz_bytes).hexdigest(),
        "raw_bytes": len(raw_bytes),
        "raw_sha256": hashlib.sha256(raw_bytes).hexdigest(),
    }
    return raw_path, meta


def _fetch_or_load_page(
    base_url: str,
    label: str,
    offset: int,
    step: int,
    cache_dir: Path,
) -> tuple[int, bytes]:
    page_file = cache_dir / f"{label}_off_{offset}.json"
    if page_file.is_file():
        return offset, page_file.read_bytes()
    params = urllib.parse.urlencode(
        {
            "where": "1=1",
            "outFields": "FeatureType,WeatherProof,Shape__Length",
            "outSR": "4326",
            "resultRecordCount": str(step),
            "resultOffset": str(offset),
            "f": "json",
        }
    )
    raw = _fetch_bytes(f"{base_url}?{params}")
    tmp = page_file.with_suffix(".json.tmp")
    tmp.write_bytes(raw)
    tmp.replace(page_file)
    return offset, raw


def generate_seed(
    out_path: Path = DEFAULT_WALK_PENALTY_SEED,
    cache_dir: Path = Path("/tmp/csdi_wp_cache"),
    db_path: Path | None = None,
    step: int = DEFAULT_STEP,
    workers: int = DEFAULT_WORKERS,
    radius_m: float = RADIUS_M,
) -> dict[str, Any]:
    """Build walk_penalty_seed.json across all stop_uid rows in the canonical live DB."""
    cache_dir.mkdir(parents=True, exist_ok=True)
    if db_path is None:
        raw_db_path, live_db_meta = download_live_db(cache_dir)
    else:
        raw_db_path = db_path
        raw_bytes = raw_db_path.read_bytes()
        gz_path = raw_db_path.with_suffix(raw_db_path.suffix + ".gz")
        gz_bytes = gz_path.read_bytes() if gz_path.is_file() else gzip.compress(raw_bytes)
        live_db_meta = {
            "data_version": "local",
            "gz_bytes": len(gz_bytes),
            "gz_sha256": hashlib.sha256(gz_bytes).hexdigest(),
            "raw_bytes": len(raw_bytes),
            "raw_sha256": hashlib.sha256(raw_bytes).hexdigest(),
        }

    conn = sqlite3.connect(str(raw_db_path))
    stops: list[tuple[str, str, float, float]] = conn.execute(
        "SELECT stop_uid, operator, lat, lon FROM stop ORDER BY stop_uid"
    ).fetchall()
    conn.close()

    grid, op_totals, stop_ops = build_stop_grid(stops)
    counts: dict[str, list[int]] = {uid: [0] * len(PENALTY_FIELDS) for uid, _, _, _ in stops}
    cov_len: dict[str, float] = {uid: 0.0 for uid, _, _, _ in stops}
    tot_len: dict[str, float] = {uid: 0.0 for uid, _, _, _ in stops}

    sources_meta: dict[str, Any] = {}
    for label, dsid in DATASETS:
        base = f"https://portal.csdi.gov.hk/server/rest/services/common/{dsid}/FeatureServer/0/query"
        cnt_raw = _fetch_bytes(f"{base}?where=1%3D1&returnCountOnly=true&f=json")
        total = int(json.loads(cnt_raw)["count"])
        offsets = list(range(0, total, step))

        raw_bytes_sum = 0
        sha = hashlib.sha256()
        seen_feats = 0

        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
            futs = [
                ex.submit(_fetch_or_load_page, base, label, off, step, cache_dir)
                for off in offsets
            ]
            for fut in concurrent.futures.as_completed(futs):
                _off, raw = fut.result()
                raw_bytes_sum += len(raw)
                sha.update(raw)
                feats = json.loads(raw).get("features", [])
                seen_feats += len(feats)
                for feat in feats:
                    accumulate_feature_into_grid(
                        feat, grid, counts, cov_len, tot_len, radius_m=radius_m
                    )

        sources_meta[label] = {
            "dataset_id": dsid,
            "fetch_method": "featureserver_paged",
            "feature_count": seen_feats,
            "pages": len(offsets),
            "raw_bytes": raw_bytes_sum,
            "sha256": sha.hexdigest(),
        }

    profiles, op_covered = build_profiles_from_accumulators(
        (uid for uid, _, _, _ in stops), stop_ops, counts, cov_len, tot_len
    )

    payload: dict[str, Any] = {
        "source_ids": [dsid for _, dsid in DATASETS],
        "sources": sources_meta,
        "live_db": live_db_meta,
        "licence": "CSDI Terms and Conditions of Use, cl. 3",
        "licence_url": "https://portal.csdi.gov.hk/csdi-webpage/doc/TNC",
        "attribution": "Source: Government of HKSAR / CSDI Portal / Lands Department",
        "fetched_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "stats": {
            "stops_total": len(stops),
            "profiles_emitted": len(profiles),
            "radius_m": int(radius_m),
            "cap_max": CAP_MAX,
            "coverage_by_operator": {
                op: {"covered": op_covered.get(op, 0), "total": op_totals[op]}
                for op in sorted(op_totals.keys())
            },
        },
        "profiles": profiles,
    }

    raw_out = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    out_path.write_bytes(raw_out)
    gz_out = gzip.compress(raw_out)
    assert len(gz_out) < 500_000, f"gz size {len(gz_out)} exceeds 0.5 MB cap"
    return {
        "raw_bytes": len(raw_out),
        "gz_bytes": len(gz_out),
        "sha256": hashlib.sha256(raw_out).hexdigest(),
        "stats": payload["stats"],
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build HopHK walk_penalty_seed.json from CSDI open data.")
    parser.add_argument("--out", type=Path, default=DEFAULT_WALK_PENALTY_SEED)
    parser.add_argument("--cache-dir", type=Path, default=Path("/tmp/csdi_wp_cache"))
    parser.add_argument("--db-path", type=Path, default=None)
    parser.add_argument("--step", type=int, default=DEFAULT_STEP)
    parser.add_argument("--workers", type=int, default=DEFAULT_WORKERS)
    parser.add_argument("--radius-m", type=float, default=RADIUS_M)
    args = parser.parse_args(argv)

    summary = generate_seed(
        out_path=args.out,
        cache_dir=args.cache_dir,
        db_path=args.db_path,
        step=args.step,
        workers=args.workers,
        radius_m=args.radius_m,
    )
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

"""Tests for T10b-fix7: compact GMB stops seed, missing-only fetch, rotating refresh,
30-day TTL stale handling, decoupled cache, and fail-closed corrupt-seed guard."""

from __future__ import annotations

import gzip
import hashlib
import io
import json
import zipfile
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

import pytest
import yaml

from pipeline.tests.bbi_fixture_transport import mock_bbi_fixture_response
from pipeline.fetch_live import (
    DEFAULT_GMB_SEED_META_PATH,
    DEFAULT_GMB_SEED_PATH,
    FetchError,
    LiveFetcher,
    fetch_all_tier_a_snapshots,
    load_gmb_stop_cache,
    load_gmb_stops_seed,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURES_DIR = REPO_ROOT / "pipeline" / "fixtures"
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "publish_data.yml"


def _make_gtfs_zip(gtfs_dir: Path) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for txt in sorted(gtfs_dir.glob("*.txt")):
            zf.write(txt, arcname=txt.name)
    return buf.getvalue()


def _write_test_seed(
    root: Path,
    stops: dict[str, dict[str, Any]],
    *,
    generated_at: str = "2026-12-01T00:00:00Z",
    override_gz_sha: str | None = None,
    override_raw_sha: str | None = None,
    override_stop_count: int | None = None,
    corrupt_gz_bytes: bytes | None = None,
) -> tuple[Path, Path]:
    root.mkdir(parents=True, exist_ok=True)
    seed_path = root / "gmb_stops_seed.json.gz"
    meta_path = root / "gmb_stops_seed.meta.json"
    payload = {
        "schema_version": 1,
        "generated_at": generated_at,
        "stops": stops,
    }
    raw_bytes = json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    buf = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=buf, mtime=0) as gf:
        gf.write(raw_bytes)
    gz_bytes = corrupt_gz_bytes if corrupt_gz_bytes is not None else buf.getvalue()
    seed_path.write_bytes(gz_bytes)

    meta = {
        "schema_version": 1,
        "seed_file": seed_path.name,
        "generated_at": generated_at,
        "ttl_days": 30,
        "stop_count": override_stop_count if override_stop_count is not None else len(stops),
        "quarantined_count": 0,
        "raw_size_bytes": len(raw_bytes),
        "raw_sha256": override_raw_sha or hashlib.sha256(raw_bytes).hexdigest(),
        "gz_size_bytes": len(gz_bytes),
        "gz_sha256": override_gz_sha or hashlib.sha256(gz_bytes).hexdigest(),
    }
    meta_path.write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    return seed_path, meta_path


def _build_fixture_transport(
    *,
    gmb_stop_fail_ids: set[str] | None = None,
    gmb_stop_coords_only: bool = False,
    seen_gmb_stops: list[str] | None = None,
    all_seen_urls: list[str] | None = None,
):
    gtfs_en_zip = _make_gtfs_zip(FIXTURES_DIR / "gtfs_en")
    gtfs_tc_zip = _make_gtfs_zip(FIXTURES_DIR / "gtfs_tc")
    ctb_routes = json.loads((FIXTURES_DIR / "ctb" / "routes.json").read_text(encoding="utf-8"))
    ctb_rs = json.loads((FIXTURES_DIR / "ctb" / "route_stops.json").read_text(encoding="utf-8"))
    ctb_stops = json.loads((FIXTURES_DIR / "ctb" / "stops.json").read_text(encoding="utf-8"))
    nlb_routes = json.loads((FIXTURES_DIR / "nlb" / "routes.json").read_text(encoding="utf-8"))
    nlb_stops = json.loads((FIXTURES_DIR / "nlb" / "stops.json").read_text(encoding="utf-8"))
    gmb_routes = json.loads((FIXTURES_DIR / "gmb" / "routes.json").read_text(encoding="utf-8"))
    gmb_details = json.loads((FIXTURES_DIR / "gmb" / "route_details.json").read_text(encoding="utf-8"))
    gmb_rs = json.loads((FIXTURES_DIR / "gmb" / "route_stops.json").read_text(encoding="utf-8"))
    gmb_stops = json.loads((FIXTURES_DIR / "gmb" / "stops.json").read_text(encoding="utf-8"))

    routes_map: dict[str, bytes] = {
        "https://static.data.gov.hk/td/pt-headway-en/gtfs.zip": gtfs_en_zip,
        "https://static.data.gov.hk/td/pt-headway-tc/gtfs.zip": gtfs_tc_zip,
        "https://data.etabus.gov.hk/v1/transport/kmb/route/": (FIXTURES_DIR / "kmb" / "routes.json").read_bytes(),
        "https://data.etabus.gov.hk/v1/transport/kmb/stop": (FIXTURES_DIR / "kmb" / "stops.json").read_bytes(),
        "https://data.etabus.gov.hk/v1/transport/kmb/route-stop": (FIXTURES_DIR / "kmb" / "route_stops.json").read_bytes(),
        "https://rt.data.gov.hk/v2/transport/citybus/route/CTB": json.dumps(ctb_routes).encode("utf-8"),
        "https://rt.data.gov.hk/v2/transport/nlb/route.php?action=list": json.dumps(nlb_routes).encode("utf-8"),
        "https://data.etagmb.gov.hk/route": json.dumps(gmb_routes).encode("utf-8"),
        "https://opendata.mtr.com.hk/data/mtr_lines_and_stations.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_and_stations.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_lines_fares.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_lines_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_routes_and_stops.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_routes_and_stops.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/light_rail_fares.csv": (FIXTURES_DIR / "mtr_x4" / "lrt_fares.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_routes.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_routes.csv").read_bytes(),
        "https://opendata.mtr.com.hk/data/mtr_bus_stops.csv": (FIXTURES_DIR / "mtr_x4" / "mtr_bus_stops.csv").read_bytes(),
    }

    fail_set = gmb_stop_fail_ids or set()

    def transport(url: str, _method: str, _body: bytes | None, _timeout: float):
        if all_seen_urls is not None:
            all_seen_urls.append(url)
        if url in routes_map:
            return 200, routes_map[url], {}
        if "/citybus/route-stop/CTB/" in url:
            parts = url.rstrip("/").split("/")
            rcode, direction = parts[-2], parts[-1]
            dcode = "O" if direction == "outbound" else "I"
            rows = [r for r in ctb_rs["data"] if r["route"] == rcode and r["dir"] == dcode]
            return 200, json.dumps({"data": rows}).encode("utf-8"), {}
        if "/citybus/stop/" in url:
            sid = url.rstrip("/").split("/")[-1]
            hit = next((s for s in ctb_stops["data"] if s["stop"] == sid), {})
            return 200, json.dumps({"data": hit}).encode("utf-8"), {}
        if "nlb/stop.php?action=list&routeId=" in url:
            rid = url.split("routeId=")[1]
            return 200, json.dumps({"stops": nlb_stops["routeStops"].get(rid, [])}).encode("utf-8"), {}
        if url.startswith("https://data.etagmb.gov.hk/route/"):
            parts = url.rstrip("/").split("/")
            reg, code = parts[-2], parts[-1]
            rows = [d for d in gmb_details["data"] if d["region"] == reg and d["route_code"] == code]
            return 200, json.dumps({"data": rows}).encode("utf-8"), {}
        if url.startswith("https://data.etagmb.gov.hk/route-stop/"):
            parts = url.rstrip("/").split("/")
            rid, rseq = int(parts[-2]), int(parts[-1])
            rows = [r for r in gmb_rs["data"] if r["route_id"] == rid and r["route_seq"] == rseq]
            return 200, json.dumps({"data": {"route_stops": rows}}).encode("utf-8"), {}
        if url.startswith("https://data.etagmb.gov.hk/stop/"):
            sid_s = url.rstrip("/").split("/")[-1]
            if seen_gmb_stops is not None:
                seen_gmb_stops.append(sid_s)
            if sid_s in fail_set:
                return 403, b"blocked", {"server": "CloudFront"}
            sid = int(sid_s)
            hit = next((s for s in gmb_stops["data"] if s["stop_id"] == sid), {})
            if gmb_stop_coords_only and hit:
                body = {
                    "data": {
                        "coordinates": {
                            "wgs84": {"latitude": hit["lat"], "longitude": hit["lon"]}
                        },
                        "enabled": True,
                    }
                }
                return 200, json.dumps(body).encode("utf-8"), {}
            return 200, json.dumps({"data": hit}).encode("utf-8"), {}
        if (bbi_resp := mock_bbi_fixture_response(url)) is not None:
            return bbi_resp
        return 404, b"not found", {}

    return transport


def test_repo_gmb_stops_seed_integrity_and_provenance():
    assert DEFAULT_GMB_SEED_PATH.exists()
    assert DEFAULT_GMB_SEED_META_PATH.exists()
    stops, meta = load_gmb_stops_seed(DEFAULT_GMB_SEED_PATH, DEFAULT_GMB_SEED_META_PATH)
    assert len(stops) == 4796
    assert meta["stop_count"] == 4796
    assert meta["quarantined_count"] == 0
    assert meta["gz_size_bytes"] < 500_000
    assert meta["provenance"]["td_gtfs_en"]["licence_tier"] == "A"
    assert meta["provenance"]["td_gtfs_tc"]["licence_tier"] == "A"
    assert meta["provenance"]["gmb_stop_spotcheck"]["licence_tier"] == "A"
    assert meta["provenance"]["gmb_stop_spotcheck"]["checked_count"] >= 5


def test_gmb_seed_fetches_only_missing_stop_ids_and_fails_closed_on_missing_error(tmp_path: Path):
    base_wall = datetime(2026, 12, 26, 12, 0, 0, tzinfo=timezone.utc)
    ts = "2026-12-25T00:00:00Z"
    seed_stops = {
        "20000001": {"name_tc": "香港站", "name_en": "HK Station", "lat": 22.2849, "lon": 114.1583, "fetched_at": ts},
        "20000002": {"name_tc": "山頂廣場", "name_en": "Peak Galleria", "lat": 22.2712, "lon": 114.1499, "fetched_at": ts},
        "20000003": {"name_tc": "西貢碼頭", "name_en": "Sai Kung Pier", "lat": 22.3812, "lon": 114.2734, "fetched_at": ts},
    }
    seed_path, meta_path = _write_test_seed(tmp_path / "seed", seed_stops)
    cache_dir = tmp_path / "gmb_cache"

    # Run 1: 20000004 is missing -> ONLY 20000004 fetched live when gmb_refresh_limit=0.
    seen1: list[str] = []
    now = [0.0]
    f1 = LiveFetcher(
        tmp_path / "run1",
        min_interval_sec=0.0,
        host_min_intervals={},
        transport=_build_fixture_transport(seen_gmb_stops=seen1),
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
        wall_clock=lambda: base_wall,
    )
    mf1 = fetch_all_tier_a_snapshots(
        f1,
        gmb_seed_path=seed_path,
        gmb_seed_meta_path=meta_path,
        gmb_stop_cache_dir=cache_dir,
        gmb_refresh_limit=0,
    )
    assert seen1 == ["20000004"]
    assert mf1["gmb_stop_sync"]["missing_fetched_count"] == 1
    assert mf1["gmb_stop_sync"]["present_hit_count"] == 3
    assert mf1["gmb_stop_sync"]["stale_used_count"] == 0
    assert "20000004" in load_gmb_stop_cache(cache_dir)

    # Run 2 (fresh dynamic dir, same decoupled GMB stop cache): ZERO gmb_stop HTTP requests!
    seen2: list[str] = []
    f2 = LiveFetcher(
        tmp_path / "run2",
        min_interval_sec=0.0,
        host_min_intervals={},
        transport=_build_fixture_transport(seen_gmb_stops=seen2),
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
        wall_clock=lambda: base_wall + timedelta(days=2),
    )
    mf2 = fetch_all_tier_a_snapshots(
        f2,
        gmb_seed_path=seed_path,
        gmb_seed_meta_path=meta_path,
        gmb_stop_cache_dir=cache_dir,
        gmb_refresh_limit=0,
    )
    assert seen2 == []
    assert mf2["gmb_stop_sync"]["missing_fetched_count"] == 0
    assert mf2["gmb_stop_sync"]["present_hit_count"] == 4

    # Missing stop fetch failure MUST fail closed.
    f3 = LiveFetcher(
        tmp_path / "run3",
        min_interval_sec=0.0,
        host_min_intervals={},
        max_retries=0,
        transport=_build_fixture_transport(gmb_stop_fail_ids={"20000004"}),
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
        wall_clock=lambda: base_wall,
    )
    with pytest.raises(FetchError):
        fetch_all_tier_a_snapshots(
            f3,
            gmb_seed_path=seed_path,
            gmb_seed_meta_path=meta_path,
            gmb_stop_cache_dir=tmp_path / "empty_cache",
            gmb_refresh_limit=0,
        )
    assert not (tmp_path / "run3" / "raw_manifest.json").exists()


def test_gmb_rotating_refresh_prioritizes_oldest_and_preserves_names(tmp_path: Path):
    base_wall = datetime(2026, 12, 26, 12, 0, 0, tzinfo=timezone.utc)
    seed_stops = {
        "20000001": {"name_tc": "香港站", "name_en": "HK Station", "lat": 22.2849, "lon": 114.1583, "fetched_at": "2026-12-20T00:00:00Z"},
        "20000002": {"name_tc": "山頂廣場", "name_en": "Peak Galleria", "lat": 22.2712, "lon": 114.1499, "fetched_at": "2026-12-21T00:00:00Z"},
        "20000003": {"name_tc": "西貢碼頭", "name_en": "Sai Kung Pier", "lat": 22.3812, "lon": 114.2734, "fetched_at": "2026-12-24T00:00:00Z"},
        "20000004": {"name_tc": "德福花園", "name_en": "Telford Gardens", "lat": 22.3232, "lon": 114.2138, "fetched_at": "2026-12-25T00:00:00Z"},
    }
    seed_path, meta_path = _write_test_seed(tmp_path / "seed", seed_stops)
    cache_dir = tmp_path / "gmb_cache"
    now = [0.0]

    # Run 1 with gmb_refresh_limit=2 -> refreshes 2 oldest (20000001, 20000002), coords-only API preserves names!
    seen1: list[str] = []
    f1 = LiveFetcher(
        tmp_path / "rot1",
        min_interval_sec=0.0,
        host_min_intervals={},
        transport=_build_fixture_transport(seen_gmb_stops=seen1, gmb_stop_coords_only=True),
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
        wall_clock=lambda: base_wall,
    )
    mf1 = fetch_all_tier_a_snapshots(
        f1,
        gmb_seed_path=seed_path,
        gmb_seed_meta_path=meta_path,
        gmb_stop_cache_dir=cache_dir,
        gmb_refresh_limit=2,
    )
    assert seen1 == ["20000001", "20000002"]
    assert mf1["gmb_stop_sync"]["refresh_succeeded_count"] == 2
    stops_snap = json.loads((tmp_path / "rot1" / "snapshots" / "gmb" / "stops.json").read_text(encoding="utf-8"))["data"]
    s1 = next(s for s in stops_snap if s["stop_id"] == 20000001)
    assert s1["name_tc"] == "香港站" and s1["name_en"] == "HK Station"

    # Run 2 -> rotates to the next 2 oldest (20000003, 20000004)!
    seen2: list[str] = []
    f2 = LiveFetcher(
        tmp_path / "rot2",
        min_interval_sec=0.0,
        host_min_intervals={},
        transport=_build_fixture_transport(seen_gmb_stops=seen2, gmb_stop_coords_only=True),
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
        wall_clock=lambda: base_wall + timedelta(hours=1),
    )
    mf2 = fetch_all_tier_a_snapshots(
        f2,
        gmb_seed_path=seed_path,
        gmb_seed_meta_path=meta_path,
        gmb_stop_cache_dir=cache_dir,
        gmb_refresh_limit=2,
    )
    assert seen2 == ["20000003", "20000004"]
    assert mf2["gmb_stop_sync"]["refresh_succeeded_count"] == 2


def test_gmb_stale_seed_entries_queued_and_usable_when_refresh_fails(tmp_path: Path):
    old_ts = "2026-11-01T00:00:00Z"  # > 30d old relative to 2026-12-26
    base_wall = datetime(2026, 12, 26, 12, 0, 0, tzinfo=timezone.utc)
    seed_stops = {
        "20000001": {"name_tc": "香港站", "name_en": "HK Station", "lat": 22.2849, "lon": 114.1583, "fetched_at": old_ts},
        "20000002": {"name_tc": "山頂廣場", "name_en": "Peak Galleria", "lat": 22.2712, "lon": 114.1499, "fetched_at": old_ts},
        "20000003": {"name_tc": "西貢碼頭", "name_en": "Sai Kung Pier", "lat": 22.3812, "lon": 114.2734, "fetched_at": old_ts},
        "20000004": {"name_tc": "德福花園", "name_en": "Telford Gardens", "lat": 22.3232, "lon": 114.2138, "fetched_at": old_ts},
    }
    seed_path, meta_path = _write_test_seed(tmp_path / "seed", seed_stops)
    logs: list[str] = []
    seen: list[str] = []
    now = [0.0]

    # Limit refresh to 2, fail 20000001 -> 20000002 refreshes fresh, 3 remain stale-but-usable and logged!
    fetcher = LiveFetcher(
        tmp_path / "stale_run",
        min_interval_sec=0.0,
        host_min_intervals={},
        max_retries=0,
        transport=_build_fixture_transport(gmb_stop_fail_ids={"20000001"}, seen_gmb_stops=seen),
        clock=lambda: now[0],
        sleeper=lambda s: now.__setitem__(0, now[0] + s),
        wall_clock=lambda: base_wall,
    )
    mf = fetch_all_tier_a_snapshots(
        fetcher,
        gmb_seed_path=seed_path,
        gmb_seed_meta_path=meta_path,
        gmb_stop_cache_dir=tmp_path / "cache",
        gmb_refresh_limit=2,
        log_fn=logs.append,
    )
    assert seen == ["20000001", "20000002"]
    sync = mf["gmb_stop_sync"]
    assert sync["refresh_attempted_count"] == 2
    assert sync["refresh_succeeded_count"] == 1
    assert sync["refresh_failed_count"] == 1
    assert sync["stale_used_count"] == 3
    assert any("stale_used=3" in line for line in logs)
    assert any("refresh_failed stop_id=20000001" in line for line in logs)


def test_corrupt_gmb_seed_fails_closed_without_refetch_hammering(tmp_path: Path):
    base_wall = datetime(2026, 12, 26, 12, 0, 0, tzinfo=timezone.utc)
    valid_stops = {
        "20000001": {"name_tc": "香港站", "name_en": "HK Station", "lat": 22.2849, "lon": 114.1583, "fetched_at": "2026-12-25T00:00:00Z"},
    }

    cases: list[tuple[str, Path, Path | None]] = []

    # 1. Wrong gz_sha256
    sp1, mp1 = _write_test_seed(tmp_path / "bad_gz_sha", valid_stops, override_gz_sha="0" * 64)
    cases.append(("gz_sha256", sp1, mp1))

    # 2. Invalid gzip bytes (with matching gz_sha256 to exercise gzip decode guard)
    bad_bytes = b"not-a-gzip-stream"
    sp2, mp2 = _write_test_seed(
        tmp_path / "bad_gzip",
        valid_stops,
        corrupt_gz_bytes=bad_bytes,
        override_gz_sha=hashlib.sha256(bad_bytes).hexdigest(),
    )
    cases.append(("invalid_gzip", sp2, mp2))

    # 3. Out-of-bounds HK coord inside seed
    oob_stops = {
        "20000001": {"name_tc": "Bad", "name_en": "Bad", "lat": 99.0, "lon": 114.1, "fetched_at": "2026-12-25T00:00:00Z"},
    }
    sp3, mp3 = _write_test_seed(tmp_path / "oob_seed", oob_stops)
    cases.append(("coords_out_of_hk_bounds", sp3, mp3))

    # 4. Missing sidecar meta
    sp4, mp4 = _write_test_seed(tmp_path / "missing_meta", valid_stops)
    mp4.unlink()
    cases.append(("missing_meta", sp4, None))

    for label, sp, mp in cases:
        seen_urls: list[str] = []
        now = [0.0]
        fetcher = LiveFetcher(
            tmp_path / f"fail_{label}",
            min_interval_sec=0.0,
            host_min_intervals={},
            transport=_build_fixture_transport(all_seen_urls=seen_urls),
            clock=lambda: now[0],
            sleeper=lambda s: now.__setitem__(0, now[0] + s),
            wall_clock=lambda: base_wall,
        )
        with pytest.raises(FetchError):
            fetch_all_tier_a_snapshots(fetcher, gmb_seed_path=sp, gmb_seed_meta_path=mp)
        assert seen_urls == [], f"{label} should fail closed BEFORE any network traffic"


def test_publish_workflow_has_decoupled_gmb_stop_cache():
    wf = yaml.safe_load(WORKFLOW_PATH.read_text(encoding="utf-8"))
    steps = wf["jobs"]["publish_live"]["steps"]
    gmb_restore = [
        s for s in steps
        if str(s.get("uses", "")).startswith("actions/cache/restore@")
        and (s.get("with") or {}).get("path") == "/tmp/t10_gmb_stops_cache"
    ]
    gmb_save = [
        s for s in steps
        if str(s.get("uses", "")).startswith("actions/cache/save@")
        and (s.get("with") or {}).get("path") == "/tmp/t10_gmb_stops_cache"
    ]
    assert len(gmb_restore) == 1 and len(gmb_save) == 1
    assert gmb_save[0].get("if") == "always()"
    # Decoupled from cache_date and fetch_live.py hash!
    rkey = gmb_restore[0]["with"]["key"]
    assert "cache_date" not in rkey
    assert "fetch_live.py" not in rkey
    assert "gmb_stops_seed.meta.json" in rkey

    fetch_step = next(s for s in steps if "pipeline.fetch_live" in s.get("run", ""))
    assert "--gmb-stop-cache-dir /tmp/t10_gmb_stops_cache" in fetch_step["run"]
    assert "--gmb-refresh-limit 100" in fetch_step["run"]

"""Offline unit tests for T27b offline map pack builder & .gitignore guards."""

from __future__ import annotations

import hashlib
import json
import struct
from pathlib import Path

import pytest

from pipeline.map.build_pmtiles import (
    ATTRIBUTION,
    HK_BBOX,
    HK_LANDMARKS,
    build_manifest,
    lonlat_to_tile,
    parse_pmtiles_header,
    run_pmtiles_extract_with_cap,
)

REPO_ROOT = Path(__file__).resolve().parents[2]


def test_gitignore_excludes_pmtiles_and_map_artifacts():
    gi = (REPO_ROOT / ".gitignore").read_text(encoding="utf-8")
    lines = {line.strip() for line in gi.splitlines() if line.strip() and not line.strip().startswith("#")}
    assert "*.pmtiles" in lines
    assert "*.pmtiles.tmp" in lines
    assert "build/" in lines or "out/map/" in lines


def test_build_manifest_schema_sha256_and_attribution(tmp_path: Path):
    fake_pack = tmp_path / "hk_z10_z14.pmtiles"
    payload = b"PMTiles\x03" + b"test-vector-tile-bytes"
    fake_pack.write_bytes(payload)

    manifest = build_manifest(
        pmtiles_path=fake_pack,
        version="20261226",
        max_zoom=14,
        min_zoom=10,
        bbox=HK_BBOX,
        source_version="4.15.2",
        source_build_date="20261226",
    )
    assert manifest["schema_version"] == 1
    assert manifest["pack_id"] == "hk-protomaps-v1"
    assert manifest["bytes"] == len(payload)
    assert manifest["sha256"] == hashlib.sha256(payload).hexdigest()
    assert manifest["bbox"] == list(HK_BBOX)
    assert manifest["min_zoom"] == 10
    assert manifest["max_zoom"] == 14
    assert manifest["zoom_range"] == "z10-z14"
    assert manifest["schema"] == "protomaps-v4"
    assert manifest["attribution"] == ATTRIBUTION
    assert "OpenStreetMap" in manifest["attribution"]
    assert "Protomaps" in manifest["attribution"]
    assert manifest["url"].endswith("/hk_z10_z14.pmtiles")


def test_cap_logic_keeps_z15_when_under_40mb(tmp_path: Path):
    calls: list[int] = []

    def fake_extract(max_z: int, dest: Path) -> int:
        calls.append(max_z)
        dest.write_bytes(b"x" * 100)
        return 35_000_000

    res = run_pmtiles_extract_with_cap(
        extract_fn=fake_extract,
        out_dir=tmp_path,
        preferred_max_zoom=15,
        fallback_max_zoom=14,
        max_bytes=40_000_000,
    )
    assert calls == [15]
    assert res["capped"] is False
    assert res["selected_max_zoom"] == 15
    assert res["sizes_bytes"] == {"z15": 35_000_000}


def test_cap_logic_falls_back_to_z14_when_over_40mb(tmp_path: Path):
    calls: list[int] = []

    def fake_extract(max_z: int, dest: Path) -> int:
        calls.append(max_z)
        size = 52_000_000 if max_z == 15 else 24_000_000
        dest.write_bytes(b"x" * 100)
        return size

    res = run_pmtiles_extract_with_cap(
        extract_fn=fake_extract,
        out_dir=tmp_path,
        preferred_max_zoom=15,
        fallback_max_zoom=14,
        max_bytes=40_000_000,
    )
    assert calls == [15, 14]
    assert res["capped"] is True
    assert res["selected_max_zoom"] == 14
    assert res["selected_bytes"] == 24_000_000
    assert res["sizes_bytes"] == {"z15": 52_000_000, "z14": 24_000_000}


def test_lonlat_to_tile_and_header_validation(tmp_path: Path):
    # Central at z14 must be a deterministic slippy tile inside HK range
    for _, lon, lat in HK_LANDMARKS:
        x, y = lonlat_to_tile(lon, lat, 14)
        assert 13300 <= x <= 13450
        assert 7100 <= y <= 7200

    bad = tmp_path / "bad.pmtiles"
    bad.write_bytes(b"NOT_PMTILES" * 20)
    with pytest.raises(ValueError, match="Invalid PMTiles magic"):
        parse_pmtiles_header(bad)

    good = tmp_path / "good.pmtiles"
    hdr = bytearray(127)
    hdr[:8] = b"PMTiles\x03"
    struct.pack_into("<11Q", hdr, 8, 127, 10, 137, 20, 157, 0, 157, 50, 5, 5, 5)
    hdr[96] = 1
    hdr[97] = 2
    hdr[98] = 2
    hdr[99] = 1
    hdr[100] = 10
    hdr[101] = 14
    struct.pack_into("<4i", hdr, 102, 1138200000, 221400000, 1144500000, 225800000)
    good.write_bytes(bytes(hdr))
    parsed = parse_pmtiles_header(good)
    assert parsed["spec_version"] == 3
    assert parsed["min_zoom"] == 10
    assert parsed["max_zoom"] == 14
    assert parsed["addressed_tiles_count"] == 5
    assert parsed["bbox"] == [113.82, 22.14, 114.45, 22.58]


def test_publish_pmtiles_workflow_schedule_and_hygiene():
    repo_root = Path(__file__).resolve().parents[2]
    wf_text = (repo_root / ".github" / "workflows" / "publish_pmtiles.yml").read_text(
        encoding="utf-8"
    )
    assert 'cron: "0 20 1 * *"' in wf_text
    assert "cancel-in-progress: false" in wf_text
    assert "map-latest" in wf_text
    assert "gh release upload map-latest" in wf_text
    assert "gh release create map-latest" in wf_text
    assert '.tagName != "map-latest"' in wf_text
    assert ".[2:]" in wf_text
    assert "gh release delete" in wf_text
    assert "git push" not in wf_text
    assert "git commit" not in wf_text
    assert not list(repo_root.rglob("*.pmtiles"))


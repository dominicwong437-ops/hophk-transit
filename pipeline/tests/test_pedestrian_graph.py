"""Tests for offline HK pedestrian graph builder (HPED v1) and publish workflow."""

from __future__ import annotations

import gzip
import json
from pathlib import Path

import pytest

from pipeline.map.build_pedestrian_graph import (
    ATTRIBUTION,
    CSDI_INDOOR_DATASET,
    CSDI_OUTDOOR_DATASET,
    DEFAULT_MAX_BYTES,
    HPED_EDGE_STRUCT,
    HPED_HEADER_STRUCT,
    HPED_MAGIC,
    HPED_NODE_STRUCT,
    HPED_VERSION,
    LICENCE,
    PACK_FILENAME,
    build_pedestrian_graph_pack,
    verify_hped_gz,
)


def _write_geojson(path: Path, features: list[dict]) -> Path:
    path.write_text(
        json.dumps({"type": "FeatureCollection", "features": features}),
        encoding="utf-8",
    )
    return path


def test_build_and_verify_synthetic_hped_pack(tmp_path: Path) -> None:
    outdoor = _write_geojson(
        tmp_path / "outdoor.geojson",
        [
            {
                "type": "Feature",
                "properties": {"PedestrianFeature": "Footpath"},
                "geometry": {
                    "type": "LineString",
                    "coordinates": [
                        [114.1580, 22.2810],
                        [114.1585, 22.2810],  # straight intermediate node -> simplified
                        [114.1590, 22.2810],  # corner
                        [114.1590, 22.2820],
                    ],
                },
            },
            {
                "type": "Feature",
                "properties": {"PedestrianFeature": "Footbridge"},
                "geometry": {
                    "type": "LineString",
                    "coordinates": [
                        [114.1590, 22.2820],
                        [114.1595, 22.2825],
                    ],
                },
            },
        ],
    )
    indoor = _write_geojson(
        tmp_path / "indoor.geojson",
        [
            {
                "type": "Feature",
                "properties": {"FacilityType": "Indoor Link"},
                "geometry": {
                    "type": "LineString",
                    "coordinates": [
                        [114.1595, 22.2825],  # shared vertex snaps to footbridge end
                        [114.1600, 22.2825],
                    ],
                },
            }
        ],
    )

    out_dir = tmp_path / "out"
    manifest = build_pedestrian_graph_pack(
        outdoor_geojson=outdoor,
        indoor_geojson=indoor,
        out_dir=out_dir,
        release_tag="ped-v1",
        max_bytes=DEFAULT_MAX_BYTES,
    )

    gz_path = out_dir / PACK_FILENAME
    assert gz_path.is_file()
    assert manifest["pack_id"] == "hk_pedestrian_graph"
    assert manifest["version"] == "ped-v1"
    assert manifest["attribution"] == ATTRIBUTION
    assert manifest["licence"] == LICENCE
    assert manifest["sources"] == [CSDI_OUTDOOR_DATASET, CSDI_INDOOR_DATASET]
    assert 0 < manifest["bytes"] < DEFAULT_MAX_BYTES

    check = verify_hped_gz(gz_path, max_bytes=DEFAULT_MAX_BYTES)
    assert check["bytes"] == manifest["bytes"]
    assert check["sha256"] == manifest["sha256"]
    assert check["node_count"] == manifest["node_count"]
    assert check["edge_count"] == manifest["edge_count"]

    raw = gzip.decompress(gz_path.read_bytes())
    magic, version, reserved, nc, ec = HPED_HEADER_STRUCT.unpack_from(raw, 0)
    assert magic == HPED_MAGIC
    assert version == HPED_VERSION
    assert reserved == 0
    # 6 input nodes minus 1 simplified straight intermediate node = 5 nodes, 4 edges
    # (corner + Footpath/Footbridge flag boundary + Footbridge/Indoor flag boundary kept)
    assert nc == 5
    assert ec == 4
    assert len(raw) == HPED_HEADER_STRUCT.size + nc * HPED_NODE_STRUCT.size + ec * HPED_EDGE_STRUCT.size


def test_build_enforces_hard_size_cap(tmp_path: Path) -> None:
    outdoor = _write_geojson(
        tmp_path / "outdoor.geojson",
        [
            {
                "type": "Feature",
                "properties": {},
                "geometry": {
                    "type": "LineString",
                    "coordinates": [[114.1580, 22.2810], [114.1590, 22.2810]],
                },
            }
        ],
    )
    indoor = _write_geojson(tmp_path / "indoor.geojson", [])
    with pytest.raises(ValueError, match="hard cap"):
        build_pedestrian_graph_pack(
            outdoor_geojson=outdoor,
            indoor_geojson=indoor,
            out_dir=tmp_path / "out",
            max_bytes=16,
        )


def test_publish_ped_graph_workflow_hygiene() -> None:
    wf_path = Path(__file__).resolve().parents[2] / ".github" / "workflows" / "publish_ped_graph.yml"
    wf = wf_path.read_text(encoding="utf-8")

    # Monthly cron + concurrency + release tag pattern
    assert 'cron: "0 21 1 * *"' in wf
    assert "ped-$(date -u +%Y%m)" in wf
    assert "group: hophk-ped-graph-publish" in wf
    assert "cancel-in-progress: false" in wf

    # Build into /tmp with < 15 MB cap
    assert "/tmp/hophk_ped_build" in wf
    assert "15000000" in wf
    assert "verify_hped_gz" in wf

    # Immutable release + ped-latest pointer release + pruning keeping 2 newest + ped-latest
    assert "ped-latest" in wf
    assert "--clobber" in wf
    assert '.tagName != "ped-latest"' in wf
    assert ".[2:]" in wf

    # Zero git commit / push back to repo
    assert "git commit" not in wf
    assert "git push" not in wf


def test_fetch_csdi_ped_geojson_fails_closed_on_error_json(tmp_path: Path, monkeypatch) -> None:
    import io
    import urllib.request
    from pipeline.map.build_pedestrian_graph import fetch_csdi_ped_geojson

    seen_urls: list[str] = []

    class _FakeResp:
        def __init__(self, payload: dict) -> None:
            self._buf = io.BytesIO(json.dumps(payload).encode("utf-8"))

        def read(self) -> bytes:
            return self._buf.read()

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

    def fake_urlopen(req, timeout=60):
        seen_urls.append(req.full_url)
        return _FakeResp({"error": {"code": 400, "message": "Invalid URL"}})

    monkeypatch.setattr(urllib.request, "urlopen", fake_urlopen)
    with pytest.raises(RuntimeError, match="ArcGIS error"):
        fetch_csdi_ped_geojson(CSDI_OUTDOOR_DATASET, tmp_path / "out.geojson")

    assert seen_urls
    assert "_rcd_0" not in seen_urls[0]
    assert f"/{CSDI_OUTDOOR_DATASET}/FeatureServer/0/query" in seen_urls[0]
    assert "orderByFields=OBJECTID" in seen_urls[0]

    def fake_urlopen_missing(req, timeout=60):
        return _FakeResp({"type": "FeatureCollection"})

    monkeypatch.setattr(urllib.request, "urlopen", fake_urlopen_missing)
    with pytest.raises(RuntimeError, match="missing 'features'"):
        fetch_csdi_ped_geojson(CSDI_INDOOR_DATASET, tmp_path / "in.geojson")


"""Build & verify opt-in Hong Kong Protomaps v4 `.pmtiles` pack (T27b dry-run).

Strict guardrails:
- Outputs build artifacts to `--out-dir` (default `/tmp/hophk_map_build`).
- Never commits `.pmtiles` binaries to git, never publishes/releases.
- Keeps ODbL basemap strictly separate from core Tier-A transit SQLite DB.
- If `z10–z15` exceeds `--max-bytes` (default `40_000_000` bytes = 40 MB),
  automatically falls back to `z10–z14` and reports both sizes.
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import math
import shutil
import struct
import subprocess
import sys
import time
import urllib.request
from pathlib import Path
from typing import Any, Callable

HK_BBOX: tuple[float, float, float, float] = (113.82, 22.14, 114.45, 22.58)
MIN_ZOOM = 10
DEFAULT_MAX_ZOOM = 15
FALLBACK_MAX_ZOOM = 14
MAX_BYTES_DEFAULT = 40_000_000  # 40 MB cap per T27a/Doll gate

PROTOMAPS_BUILDS_METADATA_URL = "https://build-metadata.protomaps.dev/builds.json"
PROTOMAPS_ARCHIVE_BASE_URL = "https://build.protomaps.com"
ATTRIBUTION = "© OpenStreetMap contributors · Basemap © Protomaps"
LICENCE = "ODbL 1.0 (OpenStreetMap data); BSD-3-Clause (Protomaps schema/tooling)"
DEFAULT_RELEASE_BASE_URL = (
    "https://github.com/dominicwong437-ops/hophk-transit/releases/download/map-v1"
)

# Representative HK landmarks incl. outlying islands for readback verification.
HK_LANDMARKS: list[tuple[str, float, float]] = [
    ("Central", 114.1580, 22.2819),
    ("Tsim Sha Tsui", 114.1722, 22.2988),
    ("Sha Tin", 114.1879, 22.3820),
    ("Tung Chung (Lantau)", 113.9410, 22.2890),
    ("Cheung Chau (Outlying)", 114.0285, 22.2089),
]


def lonlat_to_tile(lon: float, lat: float, zoom: int) -> tuple[int, int]:
    """Convert WGS84 (lon, lat) to Slippy tile (x, y) at zoom."""
    lat_rad = math.radians(max(-85.0511, min(85.0511, lat)))
    n = 1 << zoom
    x = int((lon + 180.0) / 360.0 * n)
    y = int((1.0 - math.asinh(math.tan(lat_rad)) / math.pi) / 2.0 * n)
    x = max(0, min(n - 1, x))
    y = max(0, min(n - 1, y))
    return x, y


def sha256_file(path: Path, chunk_size: int = 1024 * 1024) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(chunk_size)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def parse_pmtiles_header(path: Path) -> dict[str, Any]:
    """Validate & parse the 127-byte PMTiles v3 header."""
    with path.open("rb") as f:
        hdr = f.read(127)
    if len(hdr) < 127 or hdr[:7] != b"PMTiles":
        raise ValueError(f"Invalid PMTiles magic header in {path}")
    version = hdr[7]
    if version != 3:
        raise ValueError(f"Unsupported PMTiles spec version: {version}")
    (
        root_dir_offset,
        root_dir_length,
        metadata_offset,
        metadata_length,
        leaf_dir_offset,
        leaf_dir_length,
        tile_data_offset,
        tile_data_length,
        addressed_tiles_count,
        tile_entries_count,
        tile_contents_count,
    ) = struct.unpack_from("<11Q", hdr, 8)
    clustered = hdr[96] == 1
    internal_compression = hdr[97]
    tile_compression = hdr[98]
    tile_type = hdr[99]
    min_zoom = hdr[100]
    max_zoom = hdr[101]
    min_lon_e7, min_lat_e7, max_lon_e7, max_lat_e7 = struct.unpack_from("<4i", hdr, 102)
    return {
        "spec_version": version,
        "root_dir_offset": root_dir_offset,
        "root_dir_length": root_dir_length,
        "metadata_offset": metadata_offset,
        "metadata_length": metadata_length,
        "leaf_dir_offset": leaf_dir_offset,
        "leaf_dir_length": leaf_dir_length,
        "tile_data_offset": tile_data_offset,
        "tile_data_length": tile_data_length,
        "addressed_tiles_count": addressed_tiles_count,
        "tile_entries_count": tile_entries_count,
        "tile_contents_count": tile_contents_count,
        "clustered": clustered,
        "internal_compression": internal_compression,
        "tile_compression": tile_compression,
        "tile_type": tile_type,
        "min_zoom": min_zoom,
        "max_zoom": max_zoom,
        "bbox": [
            min_lon_e7 / 1e7,
            min_lat_e7 / 1e7,
            max_lon_e7 / 1e7,
            max_lat_e7 / 1e7,
        ],
    }


def _read_varint(buf: bytes, pos: int) -> tuple[int, int]:
    val = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        if (b & 0x80) == 0:
            return val, pos
        shift += 7


def _decompress_internal(raw: bytes, compression: int) -> bytes:
    if compression == 1:  # none
        return raw
    if compression == 2:  # gzip
        return gzip.decompress(raw)
    raise ValueError(f"Unsupported PMTiles internal compression code: {compression}")


def _decode_directory(raw: bytes) -> list[tuple[int, int, int, int]]:
    """Return list of (tile_id, offset, length, run_length)."""
    pos = 0
    n, pos = _read_varint(raw, pos)
    tile_ids: list[int] = []
    last_id = 0
    for _ in range(n):
        delta, pos = _read_varint(raw, pos)
        last_id += delta
        tile_ids.append(last_id)
    run_lengths: list[int] = []
    for _ in range(n):
        rl, pos = _read_varint(raw, pos)
        run_lengths.append(rl)
    lengths: list[int] = []
    for _ in range(n):
        ln, pos = _read_varint(raw, pos)
        lengths.append(ln)
    offsets: list[int] = []
    for i in range(n):
        off, pos = _read_varint(raw, pos)
        if off == 0 and i > 0:
            offsets.append(offsets[i - 1] + lengths[i - 1])
        else:
            offsets.append(off - 1)
    return list(zip(tile_ids, offsets, lengths, run_lengths))


def _tile_id_to_zoom(tile_id: int) -> int:
    z = 0
    acc = 0
    while True:
        count = 1 << (2 * z)
        if tile_id < acc + count:
            return z
        acc += count
        z += 1


def count_tiles_by_zoom(path: Path, header: dict[str, Any] | None = None) -> dict[str, int]:
    """Walk PMTiles root (+ leaf) directories and count addressed tiles per zoom."""
    hdr = header or parse_pmtiles_header(path)
    counts: dict[int, int] = {}
    with path.open("rb") as f:
        def walk_dir(offset: int, length: int) -> None:
            f.seek(offset)
            raw = _decompress_internal(f.read(length), hdr["internal_compression"])
            for tile_id, e_off, e_len, run_len in _decode_directory(raw):
                if run_len == 0:
                    walk_dir(hdr["leaf_dir_offset"] + e_off, e_len)
                else:
                    for tid in range(tile_id, tile_id + run_len):
                        z = _tile_id_to_zoom(tid)
                        counts[z] = counts.get(z, 0) + 1

        walk_dir(hdr["root_dir_offset"], hdr["root_dir_length"])
    return {str(z): counts[z] for z in sorted(counts)}


def read_pmtiles_metadata(path: Path, header: dict[str, Any] | None = None) -> dict[str, Any]:
    hdr = header or parse_pmtiles_header(path)
    with path.open("rb") as f:
        f.seek(hdr["metadata_offset"])
        raw = _decompress_internal(f.read(hdr["metadata_length"]), hdr["internal_compression"])
    return json.loads(raw.decode("utf-8"))


def fetch_latest_protomaps_build(
    metadata_url: str = PROTOMAPS_BUILDS_METADATA_URL,
) -> dict[str, Any]:
    req = urllib.request.Request(metadata_url, headers={"User-Agent": "hophk-transit-map-builder/1.0"})
    with urllib.request.urlopen(req, timeout=20) as resp:
        builds = json.loads(resp.read().decode("utf-8"))
    if not builds:
        raise RuntimeError("Empty Protomaps builds.json response")
    latest = builds[-1]
    key = latest["key"]
    build_date = key.replace(".pmtiles", "")
    return {
        "key": key,
        "build_date": build_date,
        "source_version": str(latest.get("version", "unknown")),
        "source_url": f"{PROTOMAPS_ARCHIVE_BASE_URL}/{key}",
    }


def build_manifest(
    *,
    pmtiles_path: Path,
    version: str,
    max_zoom: int,
    min_zoom: int = MIN_ZOOM,
    bbox: tuple[float, float, float, float] = HK_BBOX,
    source_version: str = "unknown",
    source_build_date: str = "unknown",
    release_base_url: str = DEFAULT_RELEASE_BASE_URL,
    pack_id: str = "hk-protomaps-v1",
    attribution: str = ATTRIBUTION,
    licence: str = LICENCE,
) -> dict[str, Any]:
    size_bytes = pmtiles_path.stat().st_size
    digest = sha256_file(pmtiles_path)
    filename = pmtiles_path.name
    return {
        "schema_version": 1,
        "pack_id": pack_id,
        "version": version,
        "url": f"{release_base_url.rstrip('/')}/{filename}",
        "bytes": size_bytes,
        "sha256": digest,
        "bbox": list(bbox),
        "min_zoom": min_zoom,
        "max_zoom": max_zoom,
        "zoom_range": f"z{min_zoom}-z{max_zoom}",
        "schema": f"protomaps-v{source_version.split('.')[0]}" if source_version != "unknown" else "protomaps-v4",
        "source_version": source_version,
        "source_build_date": source_build_date,
        "attribution": attribution,
        "licence": licence,
    }


def run_pmtiles_extract_with_cap(
    *,
    extract_fn: Callable[[int, Path], int],
    out_dir: Path,
    min_zoom: int = MIN_ZOOM,
    preferred_max_zoom: int = DEFAULT_MAX_ZOOM,
    fallback_max_zoom: int = FALLBACK_MAX_ZOOM,
    max_bytes: int = MAX_BYTES_DEFAULT,
) -> dict[str, Any]:
    """Run extract at preferred_max_zoom; if > max_bytes, also extract at fallback_max_zoom.

    Returns dict describing selected pack path, selected max_zoom, and measured sizes for both.
    """
    out_dir.mkdir(parents=True, exist_ok=True)
    z_hi_path = out_dir / f"hk_z{min_zoom}_z{preferred_max_zoom}.pmtiles"
    z_hi_bytes = extract_fn(preferred_max_zoom, z_hi_path)
    sizes: dict[str, int] = {f"z{preferred_max_zoom}": z_hi_bytes}

    if z_hi_bytes <= max_bytes or fallback_max_zoom >= preferred_max_zoom:
        return {
            "selected_path": z_hi_path,
            "selected_max_zoom": preferred_max_zoom,
            "selected_bytes": z_hi_bytes,
            "capped": False,
            "sizes_bytes": sizes,
        }

    z_lo_path = out_dir / f"hk_z{min_zoom}_z{fallback_max_zoom}.pmtiles"
    z_lo_bytes = extract_fn(fallback_max_zoom, z_lo_path)
    sizes[f"z{fallback_max_zoom}"] = z_lo_bytes
    return {
        "selected_path": z_lo_path,
        "selected_max_zoom": fallback_max_zoom,
        "selected_bytes": z_lo_bytes,
        "capped": True,
        "sizes_bytes": sizes,
    }


def verify_landmark_tiles(
    pmtiles_bin: str,
    pmtiles_path: Path,
    zoom: int,
    landmarks: list[tuple[str, float, float]] = HK_LANDMARKS,
) -> list[dict[str, Any]]:
    results: list[dict[str, Any]] = []
    for name, lon, lat in landmarks:
        x, y = lonlat_to_tile(lon, lat, zoom)
        proc = subprocess.run(
            [pmtiles_bin, "tile", str(pmtiles_path), str(zoom), str(x), str(y)],
            capture_output=True,
            timeout=30,
        )
        ok = proc.returncode == 0 and len(proc.stdout) > 0
        results.append(
            {
                "name": name,
                "z": zoom,
                "x": x,
                "y": y,
                "bytes": len(proc.stdout) if ok else 0,
                "ok": ok,
            }
        )
    return results


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build HK Protomaps v4 .pmtiles dry-run pack (T27b)")
    parser.add_argument("--pmtiles-bin", default=shutil.which("pmtiles") or "/tmp/pmtiles_bin/pmtiles")
    parser.add_argument("--out-dir", default="/tmp/hophk_map_build")
    parser.add_argument("--source-url", default=None, help="Override Protomaps archive URL")
    parser.add_argument("--source-version", default=None)
    parser.add_argument("--source-build-date", default=None)
    parser.add_argument("--min-zoom", type=int, default=MIN_ZOOM)
    parser.add_argument("--max-zoom", type=int, default=DEFAULT_MAX_ZOOM)
    parser.add_argument("--fallback-max-zoom", type=int, default=FALLBACK_MAX_ZOOM)
    parser.add_argument("--max-bytes", type=int, default=MAX_BYTES_DEFAULT)
    parser.add_argument("--release-tag", default="map-v1", help="GitHub Release tag used in manifest url")
    parser.add_argument("--download-threads", type=int, default=4)
    args = parser.parse_args(argv)

    pmtiles_bin = str(args.pmtiles_bin)
    if not Path(pmtiles_bin).is_file():
        print(f"ERROR: pmtiles CLI not found at {pmtiles_bin}", file=sys.stderr)
        return 2

    t0 = time.monotonic()
    if args.source_url:
        src = {
            "source_url": args.source_url,
            "source_version": args.source_version or "unknown",
            "build_date": args.source_build_date or "unknown",
        }
    else:
        src = fetch_latest_protomaps_build()
    print(f"Source: {src['source_url']} (Protomaps v{src['source_version']}, date {src['build_date']})")

    out_dir = Path(args.out_dir)
    bbox_str = ",".join(str(v) for v in HK_BBOX)

    def _extract(max_z: int, dest: Path) -> int:
        if dest.exists():
            dest.unlink()
        cmd = [
            pmtiles_bin,
            "extract",
            src["source_url"],
            str(dest),
            f"--bbox={bbox_str}",
            f"--minzoom={args.min_zoom}",
            f"--maxzoom={max_z}",
            f"--download-threads={args.download_threads}",
        ]
        print(f"Running: {' '.join(cmd)}")
        t_ext = time.monotonic()
        subprocess.run(cmd, check=True)
        size = dest.stat().st_size
        print(f"Extracted z{args.min_zoom}-z{max_z}: {size:,} bytes in {time.monotonic()-t_ext:.1f}s")
        return size

    cap_res = run_pmtiles_extract_with_cap(
        extract_fn=_extract,
        out_dir=out_dir,
        min_zoom=args.min_zoom,
        preferred_max_zoom=args.max_zoom,
        fallback_max_zoom=args.fallback_max_zoom,
        max_bytes=args.max_bytes,
    )
    selected_path: Path = cap_res["selected_path"]
    selected_max_z: int = cap_res["selected_max_zoom"]

    header = parse_pmtiles_header(selected_path)
    meta = read_pmtiles_metadata(selected_path, header)
    tiles_per_zoom = count_tiles_by_zoom(selected_path, header)
    landmark_checks = verify_landmark_tiles(pmtiles_bin, selected_path, selected_max_z)

    release_base_url = (
        f"https://github.com/dominicwong437-ops/hophk-transit/releases/download/{args.release_tag}"
    )
    manifest = build_manifest(
        pmtiles_path=selected_path,
        version=src["build_date"],
        max_zoom=selected_max_z,
        min_zoom=args.min_zoom,
        source_version=src["source_version"],
        source_build_date=src["build_date"],
        release_base_url=release_base_url,
    )
    manifest_path = out_dir / "offline_map_manifest.json"
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    elapsed = round(time.monotonic() - t0, 2)
    report = {
        "selected_file": str(selected_path),
        "selected_max_zoom": selected_max_z,
        "capped": cap_res["capped"],
        "sizes_bytes": cap_res["sizes_bytes"],
        "max_bytes_limit": args.max_bytes,
        "build_time_sec": elapsed,
        "tiles_per_zoom": tiles_per_zoom,
        "header_addressed_tiles": header["addressed_tiles_count"],
        "header_bbox": header["bbox"],
        "metadata_name": meta.get("name"),
        "metadata_format": meta.get("format"),
        "landmark_checks": landmark_checks,
        "manifest": manifest,
    }
    report_path = out_dir / "dry_run_report.json"
    report_path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, ensure_ascii=False, indent=2))
    all_ok = all(r["ok"] for r in landmark_checks)
    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())

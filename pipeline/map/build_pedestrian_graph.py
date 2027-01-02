"""Build compact offline HK pedestrian footpath graph (`HPED` v1) from CSDI GeoJSONs.

Official Tier-A CSDI sources (CSDI Terms of Use):
  - Outdoor: landsd_rcd_1637222018065_52265 (3D Pedestrian Network)
  - Indoor:  landsd_rcd_1742809197336_78665 (3D Indoor Network)

Binary format (`hk_pedestrian_graph.bin.gz`, gzipped little-endian):
  Header (16 bytes):
    - 0..3:   ASCII magic b"HPED"
    - 4..5:   uint16 version (= 1)
    - 6..7:   uint16 reserved (= 0)
    - 8..11:  uint32 node_count
    - 12..15: uint32 edge_count
  Nodes (node_count * 8 bytes):
    - int32 lat_e6 = round(lat * 1e6)
    - int32 lon_e6 = round(lon * 1e6)
  Edges (edge_count * 11 bytes):
    - uint32 u
    - uint32 v
    - uint16 length_m (clamped 1..65535)
    - uint8  flags (bit0=indoor, bit1=footbridge, bit2=subway, bit3=stairs)

ZERO code/geometry copied from hk-commute-src. ZERO binaries committed to git.
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import math
import struct
import urllib.parse
import urllib.request
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

CSDI_OUTDOOR_DATASET = "landsd_rcd_1637222018065_52265"
CSDI_INDOOR_DATASET = "landsd_rcd_1742809197336_78665"

HPED_MAGIC = b"HPED"
HPED_VERSION = 1
HPED_VERSION_V2 = 2
HPED_UNKNOWN_ELEV_DM = -32768
HPED_HEADER_STRUCT = struct.Struct("<4sHHII")
HPED_NODE_STRUCT = struct.Struct("<ii")
HPED_NODE_V2_STRUCT = struct.Struct("<iih")
HPED_EDGE_STRUCT = struct.Struct("<IIHB")

FLAG_INDOOR = 1 << 0
FLAG_FOOTBRIDGE = 1 << 1
FLAG_SUBWAY = 1 << 2
FLAG_STAIRS = 1 << 3

DEFAULT_MAX_BYTES = 15_000_000  # 15 MB hard cap
DEFAULT_SNAP_E6 = 10  # ~1.1m snap grid in micro-degrees
DEFAULT_SIMPLIFY_TOLERANCE_M = 3.0
DEFAULT_GITHUB_REPO = "dominicwong437-ops/hophk-transit"
PACK_FILENAME = "hk_pedestrian_graph.bin.gz"
PACK_V2_FILENAME = "hk_pedestrian_graph_v2.bin.gz"
MANIFEST_FILENAME = "offline_ped_graph_manifest.json"
MANIFEST_V2_FILENAME = "offline_ped_graph_v2_manifest.json"
ATTRIBUTION = "© HKSAR Lands Department (CSDI)"
LICENCE = "CSDI Terms of Use"


def haversine_m(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    r = 6_371_000.0
    p1 = math.radians(lat1)
    p2 = math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = (
        math.sin(dp / 2.0) ** 2
        + math.cos(p1) * math.cos(p2) * math.sin(dl / 2.0) ** 2
    )
    return 2.0 * r * math.asin(min(1.0, math.sqrt(a)))


def _point_to_segment_dist_m(
    p: tuple[int, int],
    a: tuple[int, int],
    b: tuple[int, int],
) -> float:
    plat, plon = p[0] / 1e6, p[1] / 1e6
    alat, alon = a[0] / 1e6, a[1] / 1e6
    blat, blon = b[0] / 1e6, b[1] / 1e6
    m_per_lat = 111_320.0
    m_per_lon = 111_320.0 * math.cos(math.radians(plat))
    ax = (alon - plon) * m_per_lon
    ay = (alat - plat) * m_per_lat
    bx = (blon - plon) * m_per_lon
    by = (blat - plat) * m_per_lat
    dx = bx - ax
    dy = by - ay
    seg_sq = dx * dx + dy * dy
    if seg_sq == 0.0:
        return math.hypot(ax, ay)
    t = max(0.0, min(1.0, (-ax * dx - ay * dy) / seg_sq))
    return math.hypot(ax + t * dx, ay + t * dy)


def _iter_feature_lines(feature: dict[str, Any]):
    geom = feature.get("geometry") or {}
    gtype = geom.get("type")
    coords = geom.get("coordinates") or []
    if gtype == "LineString" and len(coords) >= 2:
        yield coords
    elif gtype == "MultiLineString":
        for line in coords:
            if isinstance(line, list) and len(line) >= 2:
                yield line


def _feature_flags(props: dict[str, Any], *, is_indoor: bool) -> int:
    flags = FLAG_INDOOR if is_indoor else 0
    raw = " ".join(
        str(props.get(k) or "")
        for k in ("PedestrianFeature", "FacilityType", "FeatureType", "LinkType", "TYPE")
    ).lower()
    if "footbridge" in raw or "bridge" in raw:
        flags |= FLAG_FOOTBRIDGE
    if "subway" in raw or "underpass" in raw:
        flags |= FLAG_SUBWAY
    if "stair" in raw or "step" in raw:
        flags |= FLAG_STAIRS
    return flags


def fetch_csdi_ped_geojson(
    dataset_id: str,
    out_path: Path,
    *,
    page_size: int = 3000,
    fields: str = "OBJECTID,FeatureType",
    return_z: bool = True,
) -> Path:
    """Download a CSDI ArcGIS FeatureServer dataset as GeoJSON via pagination.

    Fails closed immediately if an ArcGIS JSON response contains ``"error"`` or
    lacks a ``"features"`` list.
    """
    base_url = (
        f"https://portal.csdi.gov.hk/server/rest/services/common/"
        f"{dataset_id}/FeatureServer/0/query"
    )
    features: list[dict[str, Any]] = []
    offset = 0
    while True:
        params = urllib.parse.urlencode(
            {
                "where": "1=1",
                "outFields": fields,
                "f": "geojson",
                "outSR": "4326",
                "returnZ": "true" if return_z else "false",
                "orderByFields": "OBJECTID",
                "resultRecordCount": str(page_size),
                "resultOffset": str(offset),
            }
        )
        url = f"{base_url}?{params}"
        req = urllib.request.Request(url, headers={"User-Agent": "hophk-transit-pipeline/1.0"})
        with urllib.request.urlopen(req, timeout=60) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        if not isinstance(data, dict):
            raise RuntimeError(f"CSDI {dataset_id} returned non-object JSON at offset={offset}")
        if "error" in data and data["error"]:
            raise RuntimeError(f"CSDI {dataset_id} ArcGIS error at offset={offset}: {data['error']}")
        if "features" not in data or not isinstance(data["features"], list):
            raise RuntimeError(f"CSDI {dataset_id} response missing 'features' list at offset={offset}")
        batch = data["features"]
        if not batch:
            break
        features.extend(batch)
        if len(batch) < page_size:
            break
        offset += len(batch)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(
        json.dumps({"type": "FeatureCollection", "features": features}, separators=(",", ":")),
        encoding="utf-8",
    )
    print(f"[build_pedestrian_graph] Fetched {dataset_id}: {len(features)} features", flush=True)
    return out_path


def _snap_key(lat: float, lon: float, snap_e6: int) -> tuple[int, int]:
    lat_e6 = int(round(lat * 1e6))
    lon_e6 = int(round(lon * 1e6))
    if snap_e6 > 1:
        lat_e6 = int(round(lat_e6 / snap_e6) * snap_e6)
        lon_e6 = int(round(lon_e6 / snap_e6) * snap_e6)
    return lat_e6, lon_e6


def _quantize_elev_dm(z: float | None) -> int:
    if z is None or not math.isfinite(z):
        return HPED_UNKNOWN_ELEV_DM
    # HK elevations lie in roughly [-50m, +1000m].
    if z < -100.0 or z > 1500.0:
        return HPED_UNKNOWN_ELEV_DM
    return max(-32767, min(32767, int(round(z * 10.0))))


def build_graph_from_features_with_elev(
    outdoor_features: list[dict[str, Any]],
    indoor_features: list[dict[str, Any]],
    *,
    snap_e6: int = DEFAULT_SNAP_E6,
    simplify_tolerance_m: float = DEFAULT_SIMPLIFY_TOLERANCE_M,
) -> tuple[list[tuple[int, int]], list[int], list[tuple[int, int, int, int]]]:
    """Build snapped, simplified undirected graph `(nodes, node_elev_dm, edges)`."""
    node_index: dict[tuple[int, int], int] = {}
    nodes: list[tuple[int, int]] = []
    node_elev_sum: list[float] = []
    node_elev_cnt: list[int] = []
    edge_flags: dict[tuple[int, int], int] = {}

    def get_or_add(lat: float, lon: float, z: float | None) -> int:
        key = _snap_key(lat, lon, snap_e6)
        idx = node_index.get(key)
        if idx is None:
            idx = len(nodes)
            node_index[key] = idx
            nodes.append(key)
            node_elev_sum.append(0.0)
            node_elev_cnt.append(0)
        if z is not None and math.isfinite(z) and -100.0 <= z <= 1500.0:
            node_elev_sum[idx] += z
            node_elev_cnt[idx] += 1
        return idx

    def ingest(features: list[dict[str, Any]], *, is_indoor: bool) -> None:
        for feat in features:
            if not isinstance(feat, dict):
                continue
            props = feat.get("properties") or {}
            flags = _feature_flags(props, is_indoor=is_indoor)
            for line in _iter_feature_lines(feat):
                prev_idx: int | None = None
                for coord in line:
                    if not isinstance(coord, (list, tuple)) or len(coord) < 2:
                        continue
                    try:
                        lon = float(coord[0])
                        lat = float(coord[1])
                        z = float(coord[2]) if len(coord) >= 3 and coord[2] is not None else None
                    except (TypeError, ValueError):
                        continue
                    if not (math.isfinite(lat) and math.isfinite(lon)):
                        continue
                    if not (22.10 <= lat <= 22.62 and 113.78 <= lon <= 114.50):
                        prev_idx = None
                        continue
                    cur_idx = get_or_add(lat, lon, z)
                    if prev_idx is not None and prev_idx != cur_idx:
                        u, v = (prev_idx, cur_idx) if prev_idx < cur_idx else (cur_idx, prev_idx)
                        edge_flags[(u, v)] = edge_flags.get((u, v), 0) | flags
                    prev_idx = cur_idx

    ingest(outdoor_features, is_indoor=False)
    ingest(indoor_features, is_indoor=True)

    # Simplify straight degree-2 chains within `simplify_tolerance_m`, preserving elevation crests.
    if simplify_tolerance_m > 0 and edge_flags:
        adj: dict[int, set[int]] = defaultdict(set)
        for u, v in edge_flags:
            adj[u].add(v)
            adj[v].add(u)

        removed: set[int] = set()
        for n in list(adj.keys()):
            if n in removed:
                continue
            nbrs = adj[n]
            if len(nbrs) != 2:
                continue
            a, b = tuple(nbrs)
            if a == b or a in removed or b in removed:
                continue
            ea = (a, n) if a < n else (n, a)
            eb = (b, n) if b < n else (n, b)
            fa = edge_flags.get(ea)
            fb = edge_flags.get(eb)
            if fa is None or fb is None or fa != fb:
                continue
            # Keep vertical crest/valley nodes whose elevation deviates >1.5m from chord midpoint.
            if node_elev_cnt[n] > 0 and node_elev_cnt[a] > 0 and node_elev_cnt[b] > 0:
                zn = node_elev_sum[n] / node_elev_cnt[n]
                za = node_elev_sum[a] / node_elev_cnt[a]
                zb = node_elev_sum[b] / node_elev_cnt[b]
                if abs(zn - 0.5 * (za + zb)) > 1.5:
                    continue
            if _point_to_segment_dist_m(nodes[n], nodes[a], nodes[b]) <= simplify_tolerance_m:
                edge_flags.pop(ea, None)
                edge_flags.pop(eb, None)
                ab = (a, b) if a < b else (b, a)
                edge_flags[ab] = fa
                adj[a].discard(n)
                adj[b].discard(n)
                adj[a].add(b)
                adj[b].add(a)
                adj[n].clear()
                removed.add(n)

    used_nodes = sorted({u for u, _ in edge_flags} | {v for _, v in edge_flags})
    remap = {old: new for new, old in enumerate(used_nodes)}
    compact_nodes = [nodes[old] for old in used_nodes]
    compact_elev_dm = [
        _quantize_elev_dm(node_elev_sum[old] / node_elev_cnt[old]) if node_elev_cnt[old] > 0 else HPED_UNKNOWN_ELEV_DM
        for old in used_nodes
    ]
    compact_edges: list[tuple[int, int, int, int]] = []
    for (old_u, old_v), flags in sorted(edge_flags.items()):
        u = remap[old_u]
        v = remap[old_v]
        if u == v:
            continue
        if u > v:
            u, v = v, u
        n_u = compact_nodes[u]
        n_v = compact_nodes[v]
        dist = int(round(haversine_m(n_u[0] / 1e6, n_u[1] / 1e6, n_v[0] / 1e6, n_v[1] / 1e6)))
        length_m = max(1, min(65535, dist))
        compact_edges.append((u, v, length_m, flags & 0xFF))

    return compact_nodes, compact_elev_dm, compact_edges


def build_graph_from_features(
    outdoor_features: list[dict[str, Any]],
    indoor_features: list[dict[str, Any]],
    *,
    snap_e6: int = DEFAULT_SNAP_E6,
    simplify_tolerance_m: float = DEFAULT_SIMPLIFY_TOLERANCE_M,
) -> tuple[list[tuple[int, int]], list[tuple[int, int, int, int]]]:
    """Backward-compatible wrapper returning `(nodes, edges)`."""
    nodes, _elev, edges = build_graph_from_features_with_elev(
        outdoor_features,
        indoor_features,
        snap_e6=snap_e6,
        simplify_tolerance_m=simplify_tolerance_m,
    )
    return nodes, edges


def encode_hped_bytes(
    nodes: list[tuple[int, int]],
    edges: list[tuple[int, int, int, int]],
    *,
    version: int = HPED_VERSION,
    node_elev_dm: list[int] | None = None,
) -> bytes:
    buf = bytearray()
    buf.extend(HPED_HEADER_STRUCT.pack(HPED_MAGIC, version, 0, len(nodes), len(edges)))
    if version == HPED_VERSION_V2:
        elevs = node_elev_dm if node_elev_dm is not None and len(node_elev_dm) == len(nodes) else [HPED_UNKNOWN_ELEV_DM] * len(nodes)
        for (lat_e6, lon_e6), z_dm in zip(nodes, elevs):
            buf.extend(HPED_NODE_V2_STRUCT.pack(lat_e6, lon_e6, z_dm))
    elif version == HPED_VERSION:
        for lat_e6, lon_e6 in nodes:
            buf.extend(HPED_NODE_STRUCT.pack(lat_e6, lon_e6))
    else:
        raise ValueError(f"Unsupported HPED version: {version}")
    for u, v, length_m, flags in edges:
        buf.extend(HPED_EDGE_STRUCT.pack(u, v, length_m, flags))
    return bytes(buf)


def verify_hped_gz(gz_path: Path, *, max_bytes: int = DEFAULT_MAX_BYTES) -> dict[str, Any]:
    size = gz_path.stat().st_size
    if size <= 0 or size >= max_bytes:
        raise ValueError(f"Pack size {size} B violates hard cap (< {max_bytes} B)")
    gz_bytes = gz_path.read_bytes()
    sha256 = hashlib.sha256(gz_bytes).hexdigest()
    raw = gzip.decompress(gz_bytes)
    if len(raw) < HPED_HEADER_STRUCT.size:
        raise ValueError("HPED file truncated: shorter than header")
    magic, version, reserved, node_count, edge_count = HPED_HEADER_STRUCT.unpack_from(raw, 0)
    if magic != HPED_MAGIC:
        raise ValueError(f"Invalid magic: {magic!r}")
    if version == HPED_VERSION:
        node_size = HPED_NODE_STRUCT.size
    elif version == HPED_VERSION_V2:
        node_size = HPED_NODE_V2_STRUCT.size
    else:
        raise ValueError(f"Unsupported version: {version}")
    expected_len = (
        HPED_HEADER_STRUCT.size
        + node_count * node_size
        + edge_count * HPED_EDGE_STRUCT.size
    )
    if len(raw) != expected_len:
        raise ValueError(f"HPED byte length mismatch: {len(raw)} != {expected_len}")
    if node_count < 2 or edge_count < 1:
        raise ValueError(f"HPED graph too small: nodes={node_count}, edges={edge_count}")
    return {
        "version": version,
        "bytes": size,
        "raw_bytes": len(raw),
        "sha256": sha256,
        "node_count": node_count,
        "edge_count": edge_count,
        "reserved": reserved,
    }


def build_pedestrian_graph_pack(
    *,
    outdoor_geojson: Path,
    indoor_geojson: Path,
    out_dir: Path,
    release_tag: str = "ped-v1",
    github_repository: str = DEFAULT_GITHUB_REPO,
    max_bytes: int = DEFAULT_MAX_BYTES,
    snap_e6: int = DEFAULT_SNAP_E6,
    simplify_tolerance_m: float = DEFAULT_SIMPLIFY_TOLERANCE_M,
    hped_version: int = HPED_VERSION,
) -> dict[str, Any]:
    outdoor_data = json.loads(outdoor_geojson.read_text(encoding="utf-8"))
    indoor_data = json.loads(indoor_geojson.read_text(encoding="utf-8"))
    nodes, elev_dm, edges = build_graph_from_features_with_elev(
        outdoor_data.get("features") or [],
        indoor_data.get("features") or [],
        snap_e6=snap_e6,
        simplify_tolerance_m=simplify_tolerance_m,
    )
    raw = encode_hped_bytes(nodes, edges, version=hped_version, node_elev_dm=elev_dm)
    out_dir.mkdir(parents=True, exist_ok=True)
    pack_name = PACK_V2_FILENAME if hped_version == HPED_VERSION_V2 else PACK_FILENAME
    manifest_name = MANIFEST_V2_FILENAME if hped_version == HPED_VERSION_V2 else MANIFEST_FILENAME
    gz_path = out_dir / pack_name
    gz_bytes = gzip.compress(raw, compresslevel=9, mtime=0)
    if len(gz_bytes) >= max_bytes:
        raise ValueError(
            f"Compressed graph size {len(gz_bytes)} B exceeds hard cap (< {max_bytes} B)"
        )
    gz_path.write_bytes(gz_bytes)
    check = verify_hped_gz(gz_path, max_bytes=max_bytes)

    manifest = {
        "schema_version": 1,
        "hped_version": hped_version,
        "pack_id": "hk_pedestrian_graph",
        "version": release_tag,
        "built_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "bytes": check["bytes"],
        "sha256": check["sha256"],
        "node_count": check["node_count"],
        "edge_count": check["edge_count"],
        "url": f"https://github.com/{github_repository}/releases/download/{release_tag}/{pack_name}",
        "attribution": ATTRIBUTION,
        "licence": LICENCE,
        "sources": [CSDI_OUTDOOR_DATASET, CSDI_INDOOR_DATASET],
    }
    manifest_path = out_dir / manifest_name
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return manifest


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build offline HK pedestrian graph (HPED v1/v2).")
    parser.add_argument("--outdoor-geojson", type=Path, default=None, help="Local outdoor CSDI GeoJSON.")
    parser.add_argument("--indoor-geojson", type=Path, default=None, help="Local indoor CSDI GeoJSON.")
    parser.add_argument("--out-dir", type=Path, required=True, help="Output directory.")
    parser.add_argument("--release-tag", default="ped-v2", help="Release tag for manifest URL.")
    parser.add_argument("--github-repository", default=DEFAULT_GITHUB_REPO)
    parser.add_argument("--max-bytes", type=int, default=DEFAULT_MAX_BYTES)
    parser.add_argument("--snap-e6", type=int, default=DEFAULT_SNAP_E6)
    parser.add_argument("--simplify-tolerance-m", type=float, default=DEFAULT_SIMPLIFY_TOLERANCE_M)
    parser.add_argument("--hped-version", type=int, choices=(1, 2), default=HPED_VERSION)
    args = parser.parse_args(argv)

    args.out_dir.mkdir(parents=True, exist_ok=True)
    outdoor_path = args.outdoor_geojson
    indoor_path = args.indoor_geojson
    if outdoor_path is None:
        outdoor_path = args.out_dir / "csdi_outdoor_ped.geojson"
        fetch_csdi_ped_geojson(CSDI_OUTDOOR_DATASET, outdoor_path, return_z=(args.hped_version == 2))
    if indoor_path is None:
        indoor_path = args.out_dir / "csdi_indoor_ped.geojson"
        fetch_csdi_ped_geojson(CSDI_INDOOR_DATASET, indoor_path, return_z=(args.hped_version == 2))

    manifest = build_pedestrian_graph_pack(
        outdoor_geojson=outdoor_path,
        indoor_geojson=indoor_path,
        out_dir=args.out_dir,
        release_tag=args.release_tag,
        github_repository=args.github_repository,
        max_bytes=args.max_bytes,
        snap_e6=args.snap_e6,
        simplify_tolerance_m=args.simplify_tolerance_m,
        hped_version=args.hped_version,
    )
    print(json.dumps(manifest, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())


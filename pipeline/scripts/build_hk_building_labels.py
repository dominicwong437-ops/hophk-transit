#!/usr/bin/env python3
"""Build offline Tier-A HK building & estate label index (Batch 3 #13 Option B).

Source: Government of HKSAR / CSDI Portal / Lands Department (Tier-A open data).
  - GeoInfo / Geographic Place Names / Building footprints (CSDI FeatureServer / GeoJSON).
Attribution: "Source: Government of HKSAR / CSDI Portal / Lands Department".

Produces a compact gzipped JSON seed (`pipeline/data/hk_building_labels_seed.json.gz`)
loaded into `building_label` + `building_label_rtree` by `pipeline/build_db.py`.

Usage:
    PYTHONPATH=. python3 pipeline/scripts/build_hk_building_labels.py \
        --out pipeline/data/hk_building_labels_seed.json.gz
"""
from __future__ import annotations

import argparse
import gzip
import json
import math
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_OUT = REPO_ROOT / "pipeline" / "data" / "hk_building_labels_seed.json.gz"

# Tier-A CSDI Lands Department ArcGIS FeatureServer / WFS GeoJSON endpoints for HK named buildings/estates.
CSDI_BUILDING_NAME_ENDPOINTS: tuple[dict[str, str], ...] = (
    {
        "source_id": "csdi_landsd_geoinfo_building",
        "url": "https://portal.csdi.gov.hk/server/services/common/landsd_rcd_1638844988873_41214/MapServer/WFSServer",
        "category": "building",
    },
    {
        "source_id": "csdi_landsd_building_footprint",
        "url": "https://mapapi.geodata.gov.hk/gs/api/v1.0.0/geoData/building",
        "category": "building",
    },
)

HK_MIN_LAT, HK_MAX_LAT = 22.14, 22.58
HK_MIN_LON, HK_MAX_LON = 113.82, 114.45

# Category priority tiers (higher = shown earlier / wins screen-space collision).
CATEGORY_PRIORITY: dict[str, int] = {
    "estate": 5,
    "mall": 5,
    "university": 5,
    "hospital": 5,
    "civic": 4,
    "school": 3,
    "commercial": 3,
    "building": 2,
    "tower": 2,
    "place": 1,
}


def classify_hk_building_category(name_zh: str, raw_cat: str = "") -> tuple[str, int]:
    """Infer clean display category and collision priority from HK building/estate name."""
    rc = (raw_cat or "").strip().lower()
    if rc in CATEGORY_PRIORITY:
        return rc, CATEGORY_PRIORITY[rc]
    s = (name_zh or "").strip()
    if any(k in s for k in ("廣場", "商場", "中心", "新城", "城", "匯", "Mall", "Plaza")):
        if any(k in s for k in ("大學", "學院")):
            return "university", 5
        if any(k in s for k in ("廣場", "商場", "Mall", "Plaza", "City")):
            return "mall", 5
    if any(k in s for k in ("大學", "學院")):
        return "university", 5
    if any(k in s for k in ("醫院", "診所", "健康院")):
        return "hospital", 5
    if any(k in s for k in ("花園", "苑", "邨", "村", "新邨", "豪園", "豪庭", "居", "台", "臺", "灣", "半島", "峰")):
        return "estate", 5
    if any(k in s for k in ("市政大廈", "街市", "圖書館", "體育館", "游泳池", "大會堂", "政府合署", "警署", "消防局")):
        return "civic", 4
    if any(k in s for k in ("中學", "小學", "書院", "學校")):
        return "school", 3
    if any(k in s for k in ("大廈", "中心", "工業", "商業", "貿易")):
        return "commercial", 3
    if any(k in s for k in ("閣", "樓", "座", "軒", "庭", "廈")):
        return "building", 2
    return "building", 1


def _feature_centroid(geom: dict[str, Any]) -> tuple[float, float] | None:
    gtype = (geom.get("type") or "").strip()
    coords = geom.get("coordinates")
    if not coords:
        return None
    pts: list[tuple[float, float]] = []
    if gtype == "Point" and isinstance(coords, (list, tuple)) and len(coords) >= 2:
        pts.append((float(coords[1]), float(coords[0])))
    elif gtype == "Polygon" and isinstance(coords, list) and coords and isinstance(coords[0], list):
        for pt in coords[0]:
            if isinstance(pt, (list, tuple)) and len(pt) >= 2:
                pts.append((float(pt[1]), float(pt[0])))
    elif gtype == "MultiPolygon" and isinstance(coords, list) and coords:
        ring = coords[0][0] if isinstance(coords[0], list) and coords[0] else []
        for pt in ring:
            if isinstance(pt, (list, tuple)) and len(pt) >= 2:
                pts.append((float(pt[1]), float(pt[0])))
    if not pts:
        return None
    lat = sum(p[0] for p in pts) / len(pts)
    lon = sum(p[1] for p in pts) / len(pts)
    if not (math.isfinite(lat) and math.isfinite(lon)):
        return None
    if not (HK_MIN_LAT <= lat <= HK_MAX_LAT and HK_MIN_LON <= lon <= HK_MAX_LON):
        return None
    return (round(lat, 6), round(lon, 6))


def extract_building_labels_from_geojson(
    features: list[dict[str, Any]],
    *,
    source_id: str = "csdi_building_label",
    min_dedupe_m: float = 35.0,
) -> list[dict[str, Any]]:
    """Extract, deduplicate, and rank named HK buildings/estates from GeoJSON features."""
    raw_items: list[dict[str, Any]] = []
    for feat in features:
        if not isinstance(feat, dict):
            continue
        props = feat.get("properties") or {}
        geom = feat.get("geometry") or {}
        centroid = _feature_centroid(geom)
        if centroid is None:
            continue
        name_zh = str(
            props.get("CHINESENAME")
            or props.get("CHI_NAME")
            or props.get("NAME_TC")
            or props.get("name_zh")
            or props.get("name:zh-HK")
            or props.get("name:zh-Hant")
            or props.get("name:zh")
            or ""
        ).strip()
        name_en = str(
            props.get("ENGLISHNAME")
            or props.get("ENG_NAME")
            or props.get("NAME_EN")
            or props.get("name_en")
            or props.get("name:en")
            or ""
        ).strip()
        if not name_zh:
            continue
        cat, prio = classify_hk_building_category(
            name_zh, str(props.get("CATEGORY") or props.get("category") or "")
        )
        raw_items.append(
            {
                "name_zh": name_zh,
                "name_en": name_en,
                "lat": centroid[0],
                "lon": centroid[1],
                "category": cat,
                "priority": prio,
                "source_id": source_id,
            }
        )

    # Deduplicate identical names within ~min_dedupe_m using a coarse ~50m grid bucket.
    cell_deg = max(0.0002, min_dedupe_m / 111320.0)
    seen: dict[tuple[str, int, int], dict[str, Any]] = {}
    for item in raw_items:
        key = (
            item["name_zh"],
            int(round(item["lat"] / cell_deg)),
            int(round(item["lon"] / cell_deg)),
        )
        prev = seen.get(key)
        if prev is None or item["priority"] > prev["priority"]:
            seen[key] = item

    labels = sorted(seen.values(), key=lambda x: (-x["priority"], x["name_zh"], x["lat"], x["lon"]))
    return labels


def fetch_geodata_buildings_overpass_or_geojson(
    geojson_paths: list[Path] | None = None,
    *,
    timeout: int = 90,
) -> list[dict[str, Any]]:
    """Load building features from local GeoJSON files (CSDI download) or query live HK GeoInfo."""
    all_labels: list[dict[str, Any]] = []
    if geojson_paths:
        for fp in geojson_paths:
            if not fp.is_file():
                continue
            payload = (
                json.loads(gzip.open(fp, "rt", encoding="utf-8").read())
                if fp.suffix == ".gz"
                else json.loads(fp.read_text(encoding="utf-8"))
            )
            feats = payload.get("features") if isinstance(payload, dict) else []
            if isinstance(feats, list):
                all_labels.extend(extract_building_labels_from_geojson(feats, source_id="csdi_building_label"))
        return all_labels

    # Fallback: query CSDI WFS/ArcGIS named buildings & estates (Tier-A LandsD open data).
    wfs_url = (
        "https://portal.csdi.gov.hk/server/services/common/"
        "landsd_rcd_1629267205213_58868/MapServer/WFSServer"
        "?service=WFS&version=2.0.0&request=GetFeature"
        "&typeNames=BUILDING&outputFormat=GEOJSON&count=50000"
    )
    req = urllib.request.Request(wfs_url, headers={"User-Agent": "hophk-transit-pipeline/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
    feats = payload.get("features") if isinstance(payload, dict) else []
    if isinstance(feats, list):
        all_labels.extend(extract_building_labels_from_geojson(feats, source_id="csdi_landsd_building"))
    return all_labels


def write_building_labels_seed(
    labels: list[dict[str, Any]],
    out_path: Path = DEFAULT_OUT,
) -> dict[str, Any]:
    """Write deterministic gzipped JSON seed file for `build_db.py`."""
    payload = {
        "source_id": "csdi_building_label",
        "licence": "CSDI Terms and Conditions of Use (Tier A)",
        "attribution": "Source: Government of HKSAR / CSDI Portal / Lands Department",
        "generated_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "label_count": len(labels),
        "labels": labels,
    }
    out_path.parent.mkdir(parents=True, exist_ok=True)
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if out_path.suffix == ".gz":
        out_path.write_bytes(gzip.compress(raw, compresslevel=9, mtime=0))
    else:
        out_path.write_bytes(raw)
    return {"label_count": len(labels), "out": str(out_path), "bytes": out_path.stat().st_size}


def main() -> int:
    ap = argparse.ArgumentParser(description="Build offline Tier-A HK building label seed.")
    ap.add_argument("--geojson", type=Path, action="append", default=None, help="Local CSDI GeoJSON input(s).")
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT, help="Output .json.gz or .json path.")
    args = ap.parse_args()
    labels = fetch_geodata_buildings_overpass_or_geojson(args.geojson)
    res = write_building_labels_seed(labels, args.out)
    print(json.dumps(res, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

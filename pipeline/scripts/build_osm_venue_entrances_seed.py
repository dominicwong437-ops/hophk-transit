#!/usr/bin/env python3
"""Build isolated OSM (ODbL 1.0) multi-entrance venue seed for HK universities, malls, and estates.

Attribution: © OpenStreetMap contributors (ODbL 1.0).
Usage:
    PYTHONPATH=. python3 pipeline/scripts/build_osm_venue_entrances_seed.py \
        --out pipeline/data/osm_venue_entrances_seed.json
"""
from __future__ import annotations

import argparse
import json
import math
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_OUT = REPO_ROOT / "pipeline" / "data" / "osm_venue_entrances_seed.json"
OVERPASS_URLS = (
    "https://overpass-api.de/api/interpreter",
    "https://overpass.openstreetmap.fr/api/interpreter",
)
HK_BBOX = "22.14,113.82,22.58,114.45"

# Curated baseline HK multi-entrance venues (verified OSM ODbL coordinates) ensuring key
# HK universities, major malls, and large residential estates always have accurate multi-entrance
# routing even when Overpass queries are offline or partial.
CURATED_OSM_VENUES: list[dict[str, Any]] = [
    {
        "venue_key": "univ:cuhk",
        "name_zh": "香港中文大學",
        "name_en": "The Chinese University of Hong Kong",
        "category": "university",
        "entrances": [
            {"entrance_id": "osm_ent:cuhk_main", "label_zh": "正門（大埔公路）", "lat": 22.41625, "lon": 114.20893},
            {"entrance_id": "osm_ent:cuhk_mtr", "label_zh": "大學站入口", "lat": 22.41335, "lon": 114.21020},
            {"entrance_id": "osm_ent:cuhk_chungchi", "label_zh": "崇基門", "lat": 22.41488, "lon": 114.20931},
            {"entrance_id": "osm_ent:cuhk_east", "label_zh": "東門（科學園路）", "lat": 22.42340, "lon": 114.21210},
        ],
    },
    {
        "venue_key": "univ:hku",
        "name_zh": "香港大學",
        "name_en": "The University of Hong Kong",
        "category": "university",
        "entrances": [
            {"entrance_id": "osm_ent:hku_east", "label_zh": "東閘（般咸道）", "lat": 22.28397, "lon": 114.13972},
            {"entrance_id": "osm_ent:hku_west", "label_zh": "西閘（薄扶林道）", "lat": 22.28311, "lon": 114.13370},
            {"entrance_id": "osm_ent:hku_mtr_a", "label_zh": "香港大學站A出口", "lat": 22.28390, "lon": 114.13560},
            {"entrance_id": "osm_ent:hku_mtr_c", "label_zh": "香港大學站C出口", "lat": 22.28365, "lon": 114.13310},
        ],
    },
    {
        "venue_key": "univ:hkust",
        "name_zh": "香港科技大學",
        "name_en": "The Hong Kong University of Science and Technology",
        "category": "university",
        "entrances": [
            {"entrance_id": "osm_ent:hkust_north", "label_zh": "北閘（清水灣道）", "lat": 22.33790, "lon": 114.26270},
            {"entrance_id": "osm_ent:hkust_south", "label_zh": "南閘（大學道）", "lat": 22.33350, "lon": 114.26400},
        ],
    },
    {
        "venue_key": "univ:polyu",
        "name_zh": "香港理工大學",
        "name_en": "The Hong Kong Polytechnic University",
        "category": "university",
        "entrances": [
            {"entrance_id": "osm_ent:polyu_a", "label_zh": "紅磡站A出口天橋", "lat": 22.30375, "lon": 114.18160},
            {"entrance_id": "osm_ent:polyu_chatham", "label_zh": "漆咸道南入口", "lat": 22.30420, "lon": 114.17820},
            {"entrance_id": "osm_ent:polyu_cheongwan", "label_zh": "暢運道正門", "lat": 22.30320, "lon": 114.17950},
        ],
    },
    {
        "venue_key": "univ:cityu",
        "name_zh": "香港城市大學",
        "name_en": "City University of Hong Kong",
        "category": "university",
        "entrances": [
            {"entrance_id": "osm_ent:cityu_tatchee", "label_zh": "達之路入口", "lat": 22.33700, "lon": 114.17260},
            {"entrance_id": "osm_ent:cityu_namshan", "label_zh": "南山邨道入口", "lat": 22.33460, "lon": 114.17220},
            {"entrance_id": "osm_ent:cityu_cornwall", "label_zh": "歌和老街入口", "lat": 22.33880, "lon": 114.17150},
        ],
    },
    {
        "venue_key": "univ:hkbu",
        "name_zh": "香港浸會大學",
        "name_en": "Hong Kong Baptist University",
        "category": "university",
        "entrances": [
            {"entrance_id": "osm_ent:hkbu_waterloo", "label_zh": "窩打老道（善衡校園）", "lat": 22.34080, "lon": 114.17980},
            {"entrance_id": "osm_ent:hkbu_renfrew", "label_zh": "聯福道（逸夫校園）", "lat": 22.33830, "lon": 114.18190},
            {"entrance_id": "osm_ent:hkbu_baptist", "label_zh": "浸會大學道校園", "lat": 22.34130, "lon": 114.18160},
        ],
    },
    {
        "venue_key": "mall:new_town_plaza",
        "name_zh": "新城市廣場",
        "name_en": "New Town Plaza",
        "category": "mall",
        "entrances": [
            {"entrance_id": "osm_ent:ntp_mtr", "label_zh": "沙田站A出口", "lat": 22.38262, "lon": 114.18795},
            {"entrance_id": "osm_ent:ntp_pti", "label_zh": "沙田市中心巴士總站", "lat": 22.38182, "lon": 114.18815},
            {"entrance_id": "osm_ent:ntp_p3", "label_zh": "第三期（沙田正街）", "lat": 22.38025, "lon": 114.18785},
            {"entrance_id": "osm_ent:ntp_pak_hok", "label_zh": "白鶴汀街入口", "lat": 22.38060, "lon": 114.18890},
        ],
    },
    {
        "venue_key": "mall:tmtp",
        "name_zh": "屯門市廣場",
        "name_en": "Tuen Mun Town Plaza",
        "category": "mall",
        "entrances": [
            {"entrance_id": "osm_ent:tmtp_pti", "label_zh": "屯門市中心總站入口", "lat": 22.39145, "lon": 113.97595},
            {"entrance_id": "osm_ent:tmtp_tunsing", "label_zh": "屯盛街入口", "lat": 22.39290, "lon": 113.97650},
            {"entrance_id": "osm_ent:tmtp_tsh", "label_zh": "杯渡路天橋（屯門站）", "lat": 22.39350, "lon": 113.97460},
        ],
    },
    {
        "venue_key": "mall:harbour_city",
        "name_zh": "海港城",
        "name_en": "Harbour City",
        "category": "mall",
        "entrances": [
            {"entrance_id": "osm_ent:hc_starferry", "label_zh": "天星碼頭／海運大廈", "lat": 22.29430, "lon": 114.16840},
            {"entrance_id": "osm_ent:hc_canton_mid", "label_zh": "廣東道（港威商場）", "lat": 22.29740, "lon": 114.16870},
            {"entrance_id": "osm_ent:hc_north", "label_zh": "海港城北翼（中港城）", "lat": 22.30010, "lon": 114.16800},
        ],
    },
    {
        "venue_key": "estate:tai_hing_gardens",
        "name_zh": "大興花園",
        "name_en": "Tai Hing Gardens",
        "category": "estate",
        "entrances": [
            {"entrance_id": "osm_ent:thg_p1_chinhoi", "label_zh": "第一期（震寰路）", "lat": 22.40415, "lon": 113.97185},
            {"entrance_id": "osm_ent:thg_p2_hoching", "label_zh": "第二期（河興街／大興總站）", "lat": 22.40265, "lon": 113.97150},
            {"entrance_id": "osm_ent:thg_lrt", "label_zh": "輕鐵蔡意橋／大興北入口", "lat": 22.40520, "lon": 113.97350},
        ],
    },
    {
        "venue_key": "estate:sui_wo_court",
        "name_zh": "穗禾苑",
        "name_en": "Sui Wo Court",
        "category": "estate",
        "entrances": [
            {"entrance_id": "osm_ent:swc_bus", "label_zh": "穗禾苑巴士總站", "lat": 22.39350, "lon": 114.19120},
            {"entrance_id": "osm_ent:swc_plaza", "label_zh": "穗禾商場（穗禾路）", "lat": 22.39410, "lon": 114.19240},
            {"entrance_id": "osm_ent:swc_lower", "label_zh": "穗禾路下行樓梯（往火炭）", "lat": 22.39240, "lon": 114.19390},
        ],
    },
    {
        "venue_key": "estate:allway_gardens",
        "name_zh": "荃景花園",
        "name_en": "Tsuen King Garden",
        "category": "estate",
        "entrances": [
            {"entrance_id": "osm_ent:tkg_p1", "label_zh": "第一期（荃景圍）", "lat": 22.37780, "lon": 114.10860},
            {"entrance_id": "osm_ent:tkg_p2", "label_zh": "第二期（荃景圍天橋）", "lat": 22.37610, "lon": 114.10885},
            {"entrance_id": "osm_ent:tkg_center", "label_zh": "荃景花園商場（安逸街）", "lat": 22.37920, "lon": 114.10950},
        ],
    },
    {
        "venue_key": "estate:taikoo_shing",
        "name_zh": "太古城",
        "name_en": "Taikoo Shing",
        "category": "estate",
        "entrances": [
            {"entrance_id": "osm_ent:tks_mtr", "label_zh": "太古站D／E出口", "lat": 22.28480, "lon": 114.21650},
            {"entrance_id": "osm_ent:tks_west", "label_zh": "太古城西（英皇道）", "lat": 22.28560, "lon": 114.21430},
            {"entrance_id": "osm_ent:tks_east", "label_zh": "太古城東（太茂路）", "lat": 22.28690, "lon": 114.21930},
        ],
    },
    {
        "venue_key": "estate:meifoo",
        "name_zh": "美孚新邨",
        "name_en": "Mei Foo Sun Chuen",
        "category": "estate",
        "entrances": [
            {"entrance_id": "osm_ent:mf_mtr_a", "label_zh": "美孚站A／B出口", "lat": 22.33790, "lon": 114.13760},
            {"entrance_id": "osm_ent:mf_pti", "label_zh": "美孚巴士總站", "lat": 22.33680, "lon": 114.13940},
            {"entrance_id": "osm_ent:mf_west", "label_zh": "第八期（百老匯街西）", "lat": 22.33880, "lon": 114.13550},
        ],
    },
    {
        "venue_key": "estate:city_one",
        "name_zh": "沙田第一城",
        "name_en": "City One Shatin",
        "category": "estate",
        "entrances": [
            {"entrance_id": "osm_ent:co_mtr", "label_zh": "第一城站C出口", "lat": 22.38300, "lon": 114.20390},
            {"entrance_id": "osm_ent:co_pti", "label_zh": "沙田第一城總站（銀城街）", "lat": 22.38790, "lon": 114.20220},
            {"entrance_id": "osm_ent:co_plaza", "label_zh": "置富第一城（大涌橋路）", "lat": 22.38710, "lon": 114.20410},
        ],
    },
]


def _haversine_m(a: tuple[float, float], b: tuple[float, float]) -> float:
    r = 6_371_000.0
    p1, p2 = math.radians(a[0]), math.radians(b[0])
    dp, dl = math.radians(b[0] - a[0]), math.radians(b[1] - a[1])
    x = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(min(1.0, math.sqrt(x)))


def _fetch_overpass_venues(timeout: int = 60) -> list[dict[str, Any]]:
    """Fetch OSM HK universities/malls/estates that have >=2 tagged entrances >=50m apart."""
    ql = f"""
    [out:json][timeout:60];
    (
      way["amenity"="university"]["name:zh"]({HK_BBOX});
      relation["amenity"="university"]["name:zh"]({HK_BBOX});
      way["shop"="mall"]["name:zh"]({HK_BBOX});
      relation["shop"="mall"]["name:zh"]({HK_BBOX});
    )->.venues;
    .venues out center tags;
    node(w.venues)["entrance"];
    out;
    """
    data = urllib.parse.urlencode({"data": ql}).encode("utf-8")
    for url in OVERPASS_URLS:
        try:
            req = urllib.request.Request(
                url, data=data, headers={"User-Agent": "hophk-transit-pipeline/1.0"}
            )
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
                return payload.get("elements") or []
        except Exception:
            continue
    return []


def build_osm_venue_entrances_seed(
    out_path: Path = DEFAULT_OUT,
    *,
    fetch_live: bool = True,
) -> dict[str, Any]:
    venues_by_zh: dict[str, dict[str, Any]] = {
        v["name_zh"]: dict(v) for v in CURATED_OSM_VENUES
    }
    live_added = 0
    if fetch_live:
        elems = _fetch_overpass_venues()
        nodes = {
            e["id"]: (float(e["lat"]), float(e["lon"]), e.get("tags") or {})
            for e in elems
            if e.get("type") == "node" and "lat" in e and "lon" in e
        }
        for e in elems:
            if e.get("type") != "way":
                continue
            tags = e.get("tags") or {}
            n_zh = (tags.get("name:zh") or tags.get("name") or "").strip()
            n_en = (tags.get("name:en") or "").strip()
            if not n_zh or n_zh in venues_by_zh:
                continue
            ent_pts: list[dict[str, Any]] = []
            for nid in e.get("nodes") or []:
                if nid not in nodes:
                    continue
                la, lo, ntags = nodes[nid]
                if any(_haversine_m((la, lo), (p["lat"], p["lon"])) < 50.0 for p in ent_pts):
                    continue
                lbl = (ntags.get("name:zh") or ntags.get("ref") or "").strip()
                ent_pts.append(
                    {
                        "entrance_id": f"osm_ent:node_{nid}",
                        "label_zh": lbl or f"入口 {len(ent_pts) + 1}",
                        "lat": round(la, 6),
                        "lon": round(lo, 6),
                    }
                )
            if len(ent_pts) >= 2:
                cat = "university" if tags.get("amenity") == "university" else "mall"
                venues_by_zh[n_zh] = {
                    "venue_key": f"osm:{e['id']}",
                    "name_zh": n_zh,
                    "name_en": n_en or n_zh,
                    "category": cat,
                    "entrances": ent_pts[:8],
                }
                live_added += 1

    venues_sorted = sorted(venues_by_zh.values(), key=lambda v: v["venue_key"])
    out_obj = {
        "source_id": "osm_venue_entrances",
        "licence": "ODbL 1.0",
        "attribution": "© OpenStreetMap contributors (ODbL 1.0)",
        "generated_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "venue_count": len(venues_sorted),
        "entrance_count": sum(len(v["entrances"]) for v in venues_sorted),
        "venues": venues_sorted,
    }
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(out_obj, ensure_ascii=False, indent=2), encoding="utf-8")
    return {
        "venue_count": out_obj["venue_count"],
        "entrance_count": out_obj["entrance_count"],
        "live_added": live_added,
        "out": str(out_path),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(DEFAULT_OUT))
    ap.add_argument("--no-live", action="store_true")
    args = ap.parse_args()
    res = build_osm_venue_entrances_seed(Path(args.out), fetch_live=not args.no_live)
    print(json.dumps(res, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

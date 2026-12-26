"""Optional local refresh script for pipeline/data/osm_rail_stations.json.

NOT executed by CI / publish_data.yml (Overpass API can be flaky/503 on GHA runners).
Run manually on a developer machine to refresh the curated HK MTR/AEL + LRT station
coordinate snapshot with mirror retry/fallback.
"""

from __future__ import annotations

import argparse
import csv
import io
import json
import re
import time
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_OUT = REPO_ROOT / "pipeline" / "data" / "osm_rail_stations.json"

MTR_LINES_URL = "https://opendata.mtr.com.hk/data/mtr_lines_and_stations.csv"
LRT_STOPS_URL = "https://opendata.mtr.com.hk/data/light_rail_routes_and_stops.csv"
OVERPASS_MIRRORS = (
    "https://overpass-api.de/api/interpreter",
    "https://overpass.kumi.systems/api/interpreter",
    "https://overpass.openstreetmap.fr/api/interpreter",
    "https://lz4.overpass-api.de/api/interpreter",
    "https://z.overpass-api.de/api/interpreter",
)
HK_BBOX = (22.15, 113.83, 22.56, 114.45)
USER_AGENT = "HopHK-Pipeline/1.0 (+https://github.com/dominicwong437-ops/hophk-transit)"

_NON_ALNUM_RE = re.compile(r"[^a-z0-9]+")


def _norm_en(raw: Any) -> str:
    s = str(raw or "").strip().lower()
    if s.endswith(" station"):
        s = s[:-8].strip()
    elif s.endswith(" stop"):
        s = s[:-5].strip()
    return _NON_ALNUM_RE.sub(" ", s).strip()


def _norm_zh(raw: Any) -> str:
    s = "".join(str(raw or "").split())
    if s.endswith("站"):
        s = s[:-1]
    return s


def _fetch_overpass(query: str, timeout: int = 45, max_rounds: int = 3) -> tuple[str, dict[str, Any]]:
    data = urllib.parse.urlencode({"data": query}).encode("utf-8")
    last_err: Exception | None = None
    for round_idx in range(max_rounds):
        for mirror in OVERPASS_MIRRORS:
            try:
                req = urllib.request.Request(mirror, data=data, headers={"User-Agent": USER_AGENT})
                with urllib.request.urlopen(req, timeout=timeout) as resp:
                    return mirror, json.loads(resp.read().decode("utf-8"))
            except Exception as exc:
                last_err = exc
                print(f"[round {round_idx + 1}] {mirror} failed: {exc}", flush=True)
        time.sleep(2 * (round_idx + 1))
    raise RuntimeError(f"All Overpass mirrors failed: {last_err}")


def _fetch_csv(url: str) -> list[dict[str, str]]:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=30) as resp:
        text = resp.read().decode("utf-8-sig")
    return list(csv.DictReader(io.StringIO(text)))


def _score_mtr(e: dict[str, Any]) -> int:
    s = 0
    if e["osm_type"] == "node":
        s += 10
    elif e["osm_type"] == "way":
        s += 5
    if e["railway"] == "station":
        s += 20
    elif e["railway"] == "halt":
        s += 10
    net = (e["network"] + " " + e["operator"]).lower()
    if "mtr" in net or "港鐵" in net or "mass transit" in net:
        s += 30
    if "shenzhen" in net or "深圳" in net:
        s -= 50
    if "light rail" in net or "輕鐵" in net:
        s -= 25
    if e["railway"] == "tram_stop":
        s -= 40
    if e["station"] == "subway":
        s += 5
    return s


def _score_lrt(e: dict[str, Any]) -> int:
    s = 0
    if e["osm_type"] == "node":
        s += 10
    if e["railway"] == "tram_stop":
        s += 25
    elif e["railway"] == "stop":
        s += 15
    elif e["railway"] in ("station", "halt"):
        s += 5
    net = (e["network"] + " " + e["operator"]).lower()
    if "light rail" in net or "輕鐵" in net:
        s += 35
    elif "mtr" in net or "港鐵" in net:
        s += 10
    if "hong kong tramways" in net or "電車" in net:
        s -= 50
    if e["station"] == "subway":
        s -= 25
    return s


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Refresh curated OSM HK rail stations snapshot.")
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT)
    args = parser.parse_args(argv)

    s_lat, w_lon, n_lat, e_lon = HK_BBOX
    query = (
        f"[out:json][timeout:45];\n"
        f"(\n"
        f'  node["railway"~"^(station|halt|tram_stop)$"]({s_lat},{w_lon},{n_lat},{e_lon});\n'
        f'  node["railway"="stop"]["network"~"MTR|Light Rail|港鐵|輕鐵",i]({s_lat},{w_lon},{n_lat},{e_lon});\n'
        f'  way["railway"~"^(station|halt)$"]({s_lat},{w_lon},{n_lat},{e_lon});\n'
        f'  relation["railway"~"^(station|halt)$"]({s_lat},{w_lon},{n_lat},{e_lon});\n'
        f");\nout center tags;"
    )
    mirror, osm = _fetch_overpass(query)
    elems: list[dict[str, Any]] = []
    for el in osm.get("elements", []):
        t = el.get("tags") or {}
        lat = el.get("lat") if el.get("lat") is not None else (el.get("center") or {}).get("lat")
        lon = el.get("lon") if el.get("lon") is not None else (el.get("center") or {}).get("lon")
        if lat is None or lon is None:
            continue
        if not (22.1 <= float(lat) <= 22.6 and 113.8 <= float(lon) <= 114.5):
            continue
        name_en = (t.get("name:en") or t.get("name:en-HK") or "").strip()
        name_zh = (t.get("name:zh-Hant") or t.get("name:zh-HK") or t.get("name:zh") or t.get("name") or "").strip()
        elems.append({
            "osm_type": el["type"],
            "osm_id": el["id"],
            "railway": t.get("railway", ""),
            "station": t.get("station", ""),
            "network": t.get("network", ""),
            "operator": t.get("operator", ""),
            "ref": (t.get("ref") or "").strip().upper(),
            "nen": _norm_en(name_en),
            "nzh": _norm_zh(name_zh),
            "lat": round(float(lat), 6),
            "lon": round(float(lon), 6),
        })

    def pick_best(rows: list[tuple[str, str, str, str]], mode: str) -> list[dict[str, Any]]:
        scorer = _score_mtr if mode == "MTR" else _score_lrt
        out: list[dict[str, Any]] = []
        for code, en, zh, ref in rows:
            nen, nzh = _norm_en(en), _norm_zh(zh)
            cands = [e for e in elems if (e["nen"] == nen and e["nzh"] == nzh) or (ref and e["ref"] == ref and e["nen"] == nen)]
            if not cands:
                cands = [e for e in elems if nzh and e["nzh"] == nzh]
            if not cands:
                cands = [e for e in elems if nen and e["nen"] == nen]
            if not cands:
                continue
            cands.sort(key=lambda e: (-scorer(e), e["osm_id"]))
            best = cands[0]
            top_score = scorer(best)
            top = [c for c in cands if scorer(c) == top_score]
            lat = round(sum(c["lat"] for c in top) / len(top), 6)
            lon = round(sum(c["lon"] for c in top) / len(top), 6)
            out.append({
                "mode": mode,
                "ref": ref or code,
                "name_en": en,
                "name_zh": zh,
                "lat": lat,
                "lon": lon,
                "osm_ref": f"{best['osm_type']}/{best['osm_id']}",
            })
        return out

    mtr_uniq: dict[str, tuple[str, str, str, str]] = {}
    for r in _fetch_csv(MTR_LINES_URL):
        sc = (r.get("Station Code") or "").strip().upper()
        if sc and sc not in mtr_uniq:
            mtr_uniq[sc] = (sc, (r.get("English Name") or "").strip(), (r.get("Chinese Name") or "").strip(), sc)

    lrt_uniq: dict[str, tuple[str, str, str, str]] = {}
    for r in _fetch_csv(LRT_STOPS_URL):
        sid = (r.get("Stop ID") or "").strip()
        if sid and sid not in lrt_uniq:
            lrt_uniq[sid] = (sid, (r.get("English Name") or "").strip(), (r.get("Chinese Name") or "").strip(), (r.get("Stop Code") or "").strip().upper())

    stations = pick_best(sorted(mtr_uniq.values()), "MTR") + pick_best(sorted(lrt_uniq.values()), "LRT")
    snapshot = {
        "source_id": "osm_rail_stations",
        "licence": "ODbL-1.0",
        "licence_url": "https://opendatacommons.org/licenses/odbl/1-0/",
        "attribution": "© OpenStreetMap contributors (ODbL 1.0)",
        "fetched_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "mirror": mirror,
        "bbox": list(HK_BBOX),
        "stations": stations,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(snapshot, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {len(stations)} stations to {args.out} ({args.out.stat().st_size} bytes) via {mirror}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

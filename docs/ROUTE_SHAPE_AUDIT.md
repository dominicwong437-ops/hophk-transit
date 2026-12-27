# HopHK Transit — Route-Shape Audit (`T33`)

- **Date:** 2026-12-27
- **Status:** **AUDIT ONLY** (`T33 IN REVIEW`) — **NO ETL, NO UI, NO schema change, NO publish, NO LandsD Map API, NO geometry copied into repo** pending licence gate + Doll approval.
- **Canonical live DB:** `data_version = 20261226T131102Z` (`25,048` stops, **`3,516` routes**).

## 1. `hkbus/route-waypoints` Provenance & Licence Verdict
Inspected `main` branch (`README.md`, `LICENSE`, `waypoints.py`) and `gh-pages` Git tree (no files copied into HopHK repo).

| Layer | Upstream Source | Licence | Verdict |
| --- | --- | --- | --- |
| **Repo code** (`waypoints.py`, workflows) | `hkbus/route-waypoints` | **GPL-2.0** | **Do NOT copy code into HopHK.** |
| **Bus route geometries** (`*-O.json` / `*-I.json`) | **CSDI Portal FGDB `td_rcd_1638844988873_41214`** (`巴士路線`, fetched directly by `waypoints.py`) | **CSDI Terms and Conditions of Use, cl. 3** (Tier A, commercial/non-commercial redistribution with attribution) | **Direct upstream fetch is cleaner** — avoids GPL-2.0 repo & `data.hkbus.app/routeFareList.json` direction-matching dependency. |
| **GMB route geometries** (`*-O.json` / `*-I.json`) | **CSDI Portal FGDB `td_rcd_1697082463580_57453`** (`專線小巴路線`, fetched directly by `waypoints.py`) | **CSDI Terms and Conditions of Use, cl. 3** (Tier A) | **Direct upstream fetch is cleaner.** |
| **MTR / LRT / Ferry static JSONs** (`./mtr/*.json`, `./lrt/*.json`, `./ferry/*.json`) | Committed static files in `hkbus/route-waypoints` (NOT fetched from CSDI by `waypoints.py`) | No CSDI provenance in `waypoints.py`; repo licence is **GPL-2.0** | **BLOCKED for HopHK copy** without separate provenance verification or Doll decision; use schematic/OSM/official alternative. |

- **README citation request:** `HK Bus Crawling@2021, https://github.com/hkbus/route-waypoints` (only applies if redistributing `hkbus/route-waypoints` artifacts; direct CSDI fetch requires `Source: Government of HKSAR / CSDI Portal / Transport Department`).

## 2. `gh-pages` Size & Exact Coverage vs Live DB (`3,516` routes)
- **`gh-pages` Git tree (excl. `0versions.json`):** **`3,498` JSON blobs**, **`737,930,599 B` (~703.7 MiB) raw** (unsimplified 5dp GeoJSON `MultiLineString`s):
  - `GTFS-dir-style` (`ID-O/I.json`): `3,448` files, `737,721,482 B`
  - `LRT-style` (`NUM_O/I.json`): `18` files, `107,300 B`
  - `UPPER.json` (ferry codes): `15` files, `15,261 B`
  - `Other` (incl. lowercase MTR/AEL `ael/drl/eal/isl/ktl/sil/tcl/tkl/tml/twl.json`): `17` files, `86,556 B`

### Exact `route_uid` Match Rate by Operator & Mode
| Operator | Mode | Matched / Total | Match % | Key Used |
| --- | --- | ---: | ---: | --- |
| `AEL` | `AEL` | `2 / 2` | **`100.0%`** | lowercase `{route_code}.json` (`ael.json`) |
| `MTR` | `MTR` | `22 / 22` | **`100.0%`** | lowercase `{route_code}.json` (9 lines) |
| `LWB+CTB` | `BUS` | `4 / 4` | **`100.0%`** | `{gtfs_id}-{bound}.json` |
| `GMB` | `GMB` | `1,164 / 1,167` | **`99.7%`** | `{gtfs_id}-{bound}.json` |
| `KMB` | `BUS` | `1,040 / 1,179` | **`88.2%`** | `{gtfs_id}-{bound}.json` |
| `LWB` | `BUS` | `131 / 150` | **`87.3%`** | `{gtfs_id}-{bound}.json` |
| `NLB` | `BUS` | `57 / 66` | **`86.4%`** | `{gtfs_id}-{bound}.json` |
| `KMB+CTB` | `BUS` | `161 / 187` | **`86.1%`** | `{gtfs_id}-{bound}.json` |
| `CTB` | `BUS` | `427 / 508` | **`84.1%`** | `{gtfs_id}-{bound}.json` |
| `LRT` | `LRT` | `18 / 22` | **`81.8%`** | `{route_code}_{bound}.json` |
| `FERRY` | `FERRY` | `25 / 104` | **`24.0%`** | `{gtfs_id}-{bound}.json` |
| `LRTFeeder` | `BUS` | `0 / 35` | **`0.0%`** | missing |
| `MTR_BUS` | `MTR_BUS` | `0 / 58` | **`0.0%`** | missing (`gtfs_id` null) |
| `TRAM` | `TRAM` | `0 / 12` | **`0.0%`** | missing (`4007-I.json` HTTP 404) |
| **TOTAL** | — | **`3,051 / 3,516`** | **`86.8%`** | (`3,027` GTFS/LRT/Ferry + `24` lowercase MTR/AEL) |

## 3. Golden Route Spot-Check (5 Modes vs Live DB Stop Sequence)
| Mode / Golden | `route_uid` -> File | Raw / gz Bytes | Pts / Stops | Start / End Off | Max / Med Stop Off | Direction Note |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| **MTR ISL** | `MTR:ISL:O:1` -> `isl.json` | `4,918` / `1,392 B` | `226 / 17` | `11,315m / 11,428m` | `118m / 44m` | **Reversed** (undirected single line; must orient by start/end stop) |
| **KMB trunk 1** | `KMB:1:O:1` -> `1001-O.json` | `8,768` / `2,254 B` | `391 / 25` | `24m / 27m` | `57m / 13m` | Correct (`rev_start_off=6,201m`) |
| **GMB 49S** | `GMB:49S:I:2004033` -> `2004033-I.json` | `36,188` / `8,963 B` | `1,697 / 14` | `5m / 0m` | `31m / 14m` | Correct (`rev_start_off=25,005m`) |
| **TRAM** | `TRAM:4007:I:1` -> `4007-I.json` | HTTP `404` | — | — | — | Missing in `hkbus/route-waypoints` |
| **FERRY** | `FERRY:7000004:I:1` -> `7000004-I.json` | `2,435` / `715 B` | `111 / 3` | `37m / 18m` | `37m / 18m` | Correct |

## 4. Alternatives Comparison
1. **TD GTFS `shapes.txt`:** **Not present** in HopHK repo/fixtures/ETL (`rg shapes.txt pipeline/ docs/` = 0 hits). Must be treated as unavailable unless a future live TD GTFS zip check adds it.
2. **OSM route relations (`route=bus/tram/ferry/subway/light_rail`):** Good coverage for TRAM/MTR/ferry channels, but **ODbL 1.0** requires strict derived-database isolation (like `.pmtiles`) and attribution `© OpenStreetMap contributors`.
3. **CSDI road-network conflation:** High engineering cost (map-matching 25k stops onto road centreline graph) — unnecessary given direct CSDI bus/GMB route FGDBs already exist (`td_rcd_1638844988873_41214`, `td_rcd_1697082463580_57453`).
4. **Ferry / tram / missing fallback:** Station-to-station **schematic** dashed polyline, explicitly labelled `schematic` (never presented as real road/channel geometry).

## 5. Simplification, Size Budget & Schema Sketch
- Raw `gh-pages` GeoJSON (`~703.7 MiB`) is **far too large** for mobile offline DB.
- **Recommended pipeline:**
  1. Fetch **directly** from CSDI FGDBs (`td_rcd_1638844988873_41214` bus + `td_rcd_1697082463580_57453` GMB, TNC cl. 3).
  2. Douglas-Peucker simplify at **~10–15 m** tolerance (`~50–150` vertices/route average).
  3. Store as **Google Encoded Polyline (5dp)** `TEXT` per `route_uid` (~`250–600 B`/route raw, ~`1.0–2.5 MB` raw / **`~0.4–1.0 MB` gz** for ~3,000 routes).
- **Schema sketch (deferred until Doll approval):**
  ```sql
  CREATE TABLE IF NOT EXISTS route_shape (
      route_uid TEXT PRIMARY KEY,
      encoded_polyline TEXT NOT NULL,
      point_count INTEGER NOT NULL,
      source_id TEXT NOT NULL,
      quality TEXT NOT NULL CHECK (quality IN ('official_csdi', 'osm_odbl', 'schematic'))
  );
  ```
- **Recommended source per mode:**
  - `KMB`/`LWB`/`CTB`/`NLB`/`KMB+CTB`/`LWB+CTB`/`GMB`: **Direct CSDI FGDBs** (`td_rcd_1638844988873_41214`, `td_rcd_1697082463580_57453`, Tier A, TNC cl. 3).
  - `MTR`/`AEL`/`LRT`/`TRAM`/`FERRY`/`MTR_BUS`/`LRTFeeder`: **Schematic** fallback in v1, or isolated **OSM ODbL** pack in v2 (do **not** copy GPL-2.0 static JSONs from `hkbus/route-waypoints`).
- **Attribution wording (CSDI):** `Route geometry: Government of HKSAR / CSDI Portal / Transport Department`.

## 6. Risks & Gaps
- `hkbus/route-waypoints` MTR/LRT/Ferry static JSONs lack upstream CSDI provenance in `waypoints.py`.
- `MTR_BUS` (`0/58`), `LRTFeeder` (`0/35`), `TRAM` (`0/12`), and `79/104` `FERRY` routes have zero coverage in `hkbus/route-waypoints`.
- Undirected rail lines (e.g. `isl.json`) require explicit start/end orientation against `route_stop` sequence.
- Exact `td_rcd_*` FGDB file sizes and live `TD GTFS shapes.txt` zip header were **not downloaded** in this audit-only pass (documented under `NOT DONE`).

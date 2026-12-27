# HopHK Transit — Pedestrian Facility Penalty Audit (`T32`)

- **Date:** 2026-12-27
- **Status:** Audit-first (`T32 AUDIT IN REVIEW`) — **NO ETL / UI / schema / publish changes**.
- **Product rule:** Time-realism **ONLY**. **NO barrier-free mode / accessibility routing preference**.

## 1. Source Verification — CSDI 3D Indoor Network
- **Dataset ID:** `landsd_rcd_1742809197336_78665` (LandsD / CSDI Portal, **NO Map API calls**).
- **Licence:** [CSDI Terms and Conditions of Use, cl. 3](https://portal.csdi.gov.hk/csdi-webpage/doc/TNC) (Tier A: free commercial & non-commercial redistribution with attribution `Source: Government of HKSAR / CSDI Portal / Lands Department`).
- **`file-api` URL:** `https://portal.csdi.gov.hk/csdi-webpage/file-api?dataset_id=landsd_rcd_1742809197336_78665&format=geojson`
  - Returned table `AccessTimeDetails`: **`792,987 B` raw** / **`30,639 B` gz**, SHA-256 `1a50aead0e7c1ffe13118fc82550b78eb35cd98f1ac0746c53cf03d97a5b70df`.
- **FeatureServer Layer 0 (`PedestrianRoute`):** `https://portal.csdi.gov.hk/server/rest/services/common/landsd_rcd_1742809197336_78665/FeatureServer/0`
  - Related tables: `1000 PedRouteRelTerminalPoly`, `1001 PedRouteRelSitePoly`, `1002 PedRouteRelFloorPoly`, `1003 PedRouteRelBldgPoly`, `1004 PedRouteRelDistancePost`, `1005 AccessTime`, `1006 AccessTimeDetails`.

## 2. Measured Counts (`PedestrianRoute`, Live Query)
- **Total features:** `55,542`
- **Geometry:** `esriGeometryPolyline`, `hasZ: true` (HK1980 Grid, `EPSG:2326`)
- **Extent (`EPSG:2326`):** `xmin=801891.36, ymin=801995.73, xmax=863457.25, ymax=846086.59`
- **Estimated graph size (if built as full indoor graph):** ~55.5k edges / ~40k–50k nodes (raw JSON est. ~18–25 MB; gzipped est. ~4–6 MB).

### By `FeatureType` (`dPedFeatureType`)
| Code | Facility | Count | Share |
| ---: | --- | ---: | ---: |
| `1` | Footway | `45,819` | `82.5%` |
| `8` | Escalator | `3,489` | `6.3%` |
| `12` | Staircase | `3,281` | `5.9%` |
| `10` | Lift | `1,740` | `3.1%` |
| `11` | Ramp | `1,059` | `1.9%` |
| `9` | Travelator | `82` | `0.1%` |
| `13` | Stairlift | `72` | `0.1%` |
| `2` | Footbridge | `0` | `0.0%` |
| `4` | Subway | `0` | `0.0%` |
| `30` | Crossing - Signalized | `0` | `0.0%` |
| `31` | Crossing - Zebra | `0` | `0.0%` |

### Field Presence % (`PedestrianRoute`)
| Field | Non-Null / Total | % |
| --- | ---: | ---: |
| `WeatherProof` | `55,542 / 55,542` | `100.00%` |
| `Gradient` | `55,542 / 55,542` | `100.00%` |
| `Direction` | `55,542 / 55,542` | `100.00%` |
| `AccessTimeID` | `0 / 55,542` | `0.00%` |

> **Key finding:** `3D Indoor Network` excels for indoor MTR/building features (`Escalator`, `Staircase`, `Lift`, `Ramp`, `Travelator`, `WeatherProof`, `Gradient`, `Direction`), but has **`0`** outdoor `Footbridge`, `Subway`, `Crossing - Signalized`, or `Crossing - Zebra` segments, and **`0%`** `AccessTimeID` linkage on `PedestrianRoute`.

## 3. OSM Comparison & Primary Source Recommendation
- **OSM tags (`crossing=traffic_signals`/`zebra`, `highway=steps`, `bridge=yes`, `tunnel=yes`, `conveying=yes`, `highway=elevator`):**
  - High outdoor crossing/footbridge/subway coverage across urban HK, **variable** indoor escalator/lift completeness.
  - **Licence cost:** **ODbL 1.0** — requires strict derived-database isolation (like `.pmtiles`), share-alike review before mixing into core Tier-A SQLite tables.
- **Recommendation:** Use **CSDI downloadable datasets (`TNC cl. 3`, Tier A)** as the **primary source** — specifically `3D Indoor Network` (`landsd_rcd_1742809197336_78665`) for indoor escalators/lifts/stairs/ramps/weatherproof/gradient/direction, plus a follow-up check of CSDI's separate **3D Pedestrian Network** (outdoor) dataset for `Footbridge`/`Subway`/`Crossing-Signalized`/`Crossing-Zebra`. Keep OSM strictly as an isolated optional fallback if CSDI outdoor lacks crossing coverage.

## 4. Penalty Table Proposal (Time-Realism Only)
| Facility | Proposed Penalty | Type | Scaling | Label | Calibration Method |
| --- | --- | --- | --- | --- | --- |
| Signalized crossing (single-stage) | `+30s` wait | Fixed | Not speed-scaled | `assumed` | Field timing sample (avg ~half cycle 25–35s) |
| Signalized crossing (multi-stage/median) | `+55s` wait | Fixed | Not speed-scaled | `assumed` | Field timing sample (two-phase wait) |
| Zebra / unsignalized crossing | `+8s` pause | Fixed | Not speed-scaled | `assumed` | Field sample |
| Staircase (per floor / ~3m rise) | `+12s` up / `+6s` down | Fixed+vertical | Partial | `assumed` | Compare vs standard 1.2 m/s flat walk |
| Escalator (with `Direction`) | `+0s` penalty, `0.65 m/s` effective | Fixed speed | Not speed-scaled | `assumed` | Nominal HK escalator speed; reversed-direction excluded |
| Public lift / elevator | `+35s` wait + `15s` ride | Fixed | Not speed-scaled | `assumed` | Peak/off-peak avg wait + door cycle |
| Footbridge / subway | Detour length × existing `WalkModel` | Distance | Speed-scaled | `measured` (length) / `assumed` (stairs) | Network geometry vs crow-fly detour |
| Slope / ramp | Existing `WalkModel.slopeFactor` hook | Multiplier | Direction-aware | `measured` (`Gradient` rad) | Tobler/Naismith hiking function calibration |
| Covered walkway vs HKO bad weather | Exclude sheltered fraction from `1.35x` | Multiplier | Conditional | `measured` (`WeatherProof`) | Split segment length by `WeatherProof=Covered` |
| Time-gated shortcuts | **Excluded** unless `AccessTimeID` linked | Gate | N/A | `measured` (`0%` linked) | Do not invent opening hours |

## 5. Offline Graph vs Heuristic Options
| Option | Size Budget (MB) | Routing Cost | Recommendation |
| --- | --- | --- | --- |
| **A. Heuristic corridor penalty** (precomputed station/stop transfer & crossing penalties) | `< 0.5 MB` | `O(1)` lookup | **Best v1 step** — zero graph bloat |
| **B. Full 3D Indoor graph** (55.5k edges in SQLite) | `4–6 MB` gz (`18–25 MB` raw) | A* / Dijkstra per query (~15–40 ms) | Defer until Doll approves DB budget & outdoor 3DPN pairing |
| **C. Hybrid** (indoor hub graphs for major interchanges only) | `1–2 MB` gz | Fast local A* | Strong v2 candidate |

## 6. Golden Routes (5 Known Crossings / Bridges)
1. **Central `CEN` ↔ Hong Kong `HKG`:** paid/unpaid tunnel + travelator (`FeatureType=9`) + covered walkway.
2. **Admiralty `ADM` ↔ Tamar / Pacific Place:** multi-level escalators (`FeatureType=8`), lifts (`FeatureType=10`), deep-exit vertical climb.
3. **Tsim Sha Tsui `TST` ↔ East Tsim Sha Tsui `ETS`:** underground subway + escalators/travelators.
4. **Causeway Bay `CAB` (Yee Wo St / Hennessy Rd):** multi-stage signalized crossing vs footbridge detour.
5. **Mong Kok `MOK` (Argyle St / Nathan Rd):** high-density signalized crossing + footbridge network.

## 7. Explicit Drop List (Lacking Verified Data in `3D Indoor Network`)
- **Time-gated mall/park shortcuts:** dropped (`AccessTimeID` is `0 / 55,542` = `0.00%` linked).
- **Mid-Levels / time-of-day escalator reversal schedules:** dropped (no schedule attribute in `PedestrianRoute`).
- **Outdoor signalized / zebra crossings & footbridges:** deferred pending separate CSDI `3D Pedestrian Network` audit (`0` rows in `3D Indoor Network`).

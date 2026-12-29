# HopHK Transit — Batch K Read-Only Audits (Items 5 & 6)

- **Base commit:** `7a6f38b`
- **Live DB audited:** `data-20261228T013334Z` (`schema_version=3`, `raw_size_bytes=53,571,584`, `gz_size_bytes=14,224,766`, `3,516` active routes, `25,048` stops, `65,717` `route_stop` rows)
- **Scope:** Read-only audit & pipeline fix plan ONLY. **ZERO fake/interpolated geometry**, **ZERO planner routing changes**.

---

## Item 5 — Widespread Schematic Dashed Shapes Audit (All 3,516 Active Routes)

### 5.1 Live DB `csdi` vs `schematic` Counts by Operator

| Operator | `csdi` | `schematic` | Missing | Total Active | `csdi` % |
|---|---:|---:|---:|---:|---:|
| `AEL` | 0 | 2 | 0 | 2 | 0.0% |
| `CTB` | 470 | 38 | 0 | 508 | 92.5% |
| `FERRY` | 0 | 104 | 0 | 104 | 0.0% |
| `GMB` | 1,164 | 3 | 0 | 1,167 | 99.7% |
| `KMB` | 1,120 | 59 | 0 | 1,179 | 95.0% |
| `KMB+CTB` | 175 | 12 | 0 | 187 | 93.6% |
| `LRT` | 0 | 22 | 0 | 22 | 0.0% |
| `LRTFeeder` | 0 | 35 | 0 | 35 | 0.0% |
| `LWB` | 142 | 8 | 0 | 150 | 94.7% |
| `LWB+CTB` | 4 | 0 | 0 | 4 | 100.0% |
| `MTR` | 0 | 22 | 0 | 22 | 0.0% |
| `MTR_BUS` | 0 | 58 | 0 | 58 | 0.0% |
| `NLB` | 57 | 9 | 0 | 66 | 86.4% |
| `TRAM` | 0 | 12 | 0 | 12 | 0.0% |
| **TOTAL** | **3,132** | **384** | **0** | **3,516** | **89.1%** |

### 5.2 Mutually Exclusive Categorization of the 384 `schematic` Routes

| Category | Count | Root Cause |
|---|---:|---|
| **(a1) Bus/GMB same-bound CSDI sibling (`svc_type`/variant mismatch)** | **29** | Same `(operator, route_code, bound)` already has a `csdi` row (`CTB`/`KMB`/`KMB+CTB`/`LWB`/`NLB`/`GMB`), but `route_shape.py` matches strictly by `(gtfs_id, ROUTE_SEQ)` |
| **(a2) Bus/GMB opposite-bound CSDI sibling only** | **90** | Opposite `bound` has a `csdi` row (`alt_seq` fallback in `route_shape.py` rejects when `endpoint_sum > 400m` or `gtfs_id` is NULL for `NLB`) |
| **(a3) `LRTFeeder` excluded by operator allowlist** | **35** | All 35 active `LRTFeeder` routes have `gtfs_id` (e.g. `LRTFeeder:K58:O:1` `gtfs_id=1875`), but `BUS_GMB_OPERATORS` in `pipeline/etl/route_shape.py:34` omits `'LRTFeeder'` |
| **(a4) `MTR_BUS` excluded by operator allowlist & missing `gtfs_id`** | **58** | `BUS_GMB_OPERATORS` omits `'MTR_BUS'` and `gtfs_id` is NULL (6 match cross-operator `route_code` on existing CSDI rows, e.g. `K58`) |
| **(b1) Bus/GMB with no CSDI sibling** | **10** | `CTB:20R:O:1` (`1000400`), `GMB:509:{I,O}:2011886` (`NT-509`), `KMB:71K:{I,O}:1` (`1306`), `KMB:71S:O:1` (`1307`), `NLB:34S:O:1` (NULL), `NLB:7S:{I,O}:1` (NULL), `NLB:NB2:O:1` (NULL) — either absent from CSDI snapshot or missing `gtfs_id` |
| **(b2) Non-CSDI rail/ferry/tram modes** | **162** | `FERRY` (`104`), `MTR` (`22`), `LRT` (`22`), `TRAM` (`12`), `AEL` (`2`) — not published in CSDI `FB_ROUTE_LINE` or `GMB_ROUTE_LINE` FeatureServers |
| **TOTAL** | **384** | Exact partition (`29 + 90 + 35 + 58 + 10 + 162 = 384`) |

### 5.3 Concrete Pipeline Fix Plan (Zero Fake Geometry)

1. **Expand `BUS_GMB_OPERATORS` (Stage 1, highest ROI):**
   - Check `LRTFeeder` `gtfs_id` and `MTR_BUS` route-code cross-joins against CSDI `FB_ROUTE_LINE` (`td_rcd_1638844988873_41214`) in a dry-run script.
   - Add `'LRTFeeder'` (and `'MTR_BUS'` where mapped to a verified `gtfs_id`) only when median stop-to-polyline distance passes a strict guard (e.g. `median_m <= 60m`).
2. **Same-bound / `NLB` `gtfs_id`-less fallback (Stage 2):**
   - For the `29` same-bound sibling mismatches (`svc_type` variants) and `9` `NLB` routes with `gtfs_id IS NULL`, allow matching by `(operator, route_code, bound)` against existing CSDI features ONLY when start/end and median stop-to-polyline distances verify the same physical alignment (`endpoint_sum <= 400m` and `median_m <= 60m`).
3. **Opposite-bound reverse guard (Stage 3):**
   - Review the `90` opposite-bound-only bus/GMB routes; permit reversing the opposite-bound CSDI polyline ONLY for truly symmetric bidirectional corridors passing strict stop-proximity verification (do NOT reverse one-way loops or divergent corridors).
4. **Truly missing non-CSDI modes (`162` routes) & `10` unmatched bus/GMB routes:**
   - Keep honestly tagged `source_type = 'schematic'` (dashed line + `示意路線 · Schematic` badge) unless an official Tier-A CSDI / DATA.GOV.HK geometry dataset is verified and registered. **Never fabricate or interpolate road geometry.**

---

## Item 6 — Planner Completeness Audit (Audit ONLY — Fixes Deferred to P2/P3)

### 6.1 Routing Code Hard Caps & Filters (`app/lib/routing/`)

| Parameter / Filter | Current Value | Location | Effect |
|---|---|---|---|
| `maxLegs` | `4` | `routing_models.dart:121`, `journey_router.dart:407,1031` | Drops any itinerary requiring `> 4` transit legs |
| `maxResults` (`top-N`) | `5` | `routing_models.dart:122`, `journey_router.dart:1223,1229` | Caps both primary Pareto results and `fallbackItineraries` at `5` each |
| `_maxStatesPerStopPerRound` | `4` | `journey_router.dart:66` | Prunes dominated/excess intermediate states per stop per round |
| `_maxTotalExpandedPerRound` | `2500` | `journey_router.dart:67` | Bounds total expanded frontier states per round |
| `maxAccessWalkMeters` / `maxEgressWalkMeters` | `1000.0 m` | `routing_models.dart:129-130` | Excludes stops farther than `1000m` from origin/destination |
| `maxTransferWalkMeters` | `500.0 m` | `routing_models.dart:131` | Excludes inter-stop walking transfers `> 500m` |
| `maxWaitSec` / `defaultWaitSec` | `900s` / `600s` | `routing_models.dart:137-138` | Caps assumed `headway/2` wait at `15 min`; default fallback wait `10 min` |
| `kExplicitBusMaxWaitSec` | `10800s` (180m) | `routing_models.dart:83` | Ceiling for explicit timetable/headway wait validation |
| `maxBacktrackMeters` / `maxBacktrackRatio` | `1200.0m` / `1.35` | `routing_models.dart:139-140` | Prunes backtracking detours |
| `maxCorridorCurveMeters` / `backtrackCosineThreshold` | `3500.0m` / `-0.25` | `routing_models.dart:141-142` | Curve-aware backtracking guard |
| `dominantTimeRatio` | `1.25` | `routing_models.dart:146` | Dominance pruning ratio |
| `shortWalkDominanceMeters` / `shortWalkMinSavingsSec` | `800.0m` / `240s` | `routing_models.dart:154-155` | Suppresses transit legs that barely beat short walks |
| `lowFrequencyHeadwayThresholdSec` | `1200s` (20m) | `routing_models.dart:156` | Low-frequency transfer risk penalty trigger |
| `excludedAgencies` | `{'DB', 'XB', 'PI', 'PTRAM'}` | `routing_models.dart:6`, `routing_graph.dart:39,60,122,147` | Hard-excludes routes, stops, fare matrix & BBI rules from these agencies |
| `isolateAelToAirportTrips` | `false` | `routing_models.dart:145` | AEL domestic isolation toggle (currently `false` default) |

### 6.2 Live DB Quarantine & Exclusion Counts (`data-20261228T013334Z` `manifest.json`)

- **Total `quarantine_count`:** `2,097`
- **`expected_excluded_count`:** `2,097`
- **`unexpected_quarantine_count`:** `0`

**By ETL module:**
| Module | Excluded Count |
|---|---:|
| `kmb_lwb` | 1,361 |
| `ctb` | 475 |
| `mtr_x4` | 191 |
| `td_gtfs` | 35 |
| `tram_ferry` | 35 |

**By reason:**
| Reason | Count |
|---|---:|
| `orphan_route_from_gtfs_miss` | 1,695 |
| `excluded_racecourse_station:70` | 191 |
| `gtfs_lookup_miss` | 122 |
| `excluded_agency:XB` | 32 |
| `orphan_route` | 19 |
| `excluded_agency:DB` | 18 |
| `excluded_agency:PI` | 18 |
| `excluded_agency:PTRAM` | 2 |

### 6.3 Live DB Data Completeness Gaps Affecting Planner Coverage

- **`bbi_rule` rows:** `0` (all BBI discount logic currently dormant on live DB).
- **Routes with `0` stops:** `1` (`KMB:273B:O:2`).
- **Routes with `0` `frequency` AND `0` `first_last`:** `KMB: 242`, `CTB: 59`, `MTR_BUS: 58`, `LWB: 45`, `KMB+CTB: 43`, `MTR: 22`, `LRT: 22`, `NLB: 9`, `AEL: 2`, `LWB+CTB: 2` (`504` active routes total; planner falls back to default wait/speed assumptions).
- **`fare_stage` coverage:** `FERRY` (`240` rows, `103/104` routes), `NLB` (`2,922` rows, `66/66` routes), `TRAM` (`7,848` rows, `12/12` routes). Zero `fare_stage` rows for `KMB`, `LWB`, `CTB`, `KMB+CTB`, `LWB+CTB`, `GMB`, `LRTFeeder`, `MTR_BUS`, `AEL`.
- **`fare_matrix` coverage:** `MTR` (`81,225` rows), `LRT` (`41,616` rows).
- **Active `excludedAgencies` rows in live DB:** `0` routes, `0` stops (filtered at ETL time).

---

*Note: All numbers above are read-only measurements against `data-20261228T013334Z` and commit `7a6f38b`. No routing logic or route geometry was altered in Batch K.*

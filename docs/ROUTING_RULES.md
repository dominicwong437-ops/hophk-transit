# HopHK Transit — Routing Rules (P1b / T13)

Status: **Locked for T13 router core** (Room `66YxwAI1DENA` `seq 34`–`38`, Doll spot-checked).
Applies to the pure-Dart offline journey router in `app/lib/routing/`. No UI changes in T13 (UI & live-ETA top-K enrichment land in T14).

---

## 1. Scope, Modes & Exclusions

- **Tier-A operators only** (`licence_tier == "A"` in `pipeline/source_register.yaml`):
  - Bus: `KMB`, `LWB`, `CTB`, `NLB`, `GMB`, `MTR_BUS`, `LRTFeeder`, joint-op `KMB+CTB`, `LWB+CTB`
  - Rail: `MTR`, `AEL`, `LRT`
  - Tram / Ferry: `TRAM`, `FERRY` (static-only, `has_eta = 0`)
- **Hard exclusions** (MUST be dropped on graph load and never appear in any itinerary): `DB`, `XB`, `PI`, `PTRAM`.
- **No live ETA in router core:** Routing runs purely offline against DDL v2 static data (`route`, `stop`, `route_stop`, `stop_group`, `physical_stop_group`, `fare_stage`, `fare_matrix`, `service_calendar`, `calendar_date`, `frequency`, `first_last`). All offline duration totals are labelled `estimated`. Live ETA enrichment runs post-routing on the top-K itineraries (T14).
- **Maximum legs:** `maxLegs = 4` (at most **3 transfers**) by default; Pareto ranking penalizes extra transfers.

---

## 2. Walking, Poles & Transfers

### 2.1 Walk Distance & Speed
- Base straight-line distance: Haversine (metres).
- **Detour factor** (configurable via `RoutingConfig`):
  - Urban default: `1.30`
  - Flat / waterfront / open path: `1.15`
- **Walk speed:** `1.2 m/s` default (configurable for user preference).
- **Slope / gradient penalty hook:** configurable `slopeFactor` (default `1.0`). Documented gap until DEM/elevation data lands in a later phase.
- **Bad-weather walk penalty toggle:** configurable `badWeather` flag applying `badWeatherWalkFactor` (default `1.35`) to outdoor walk time.
- **Verified vs estimated label:** every `WalkLeg` records `distanceSource` (`verified` | `estimated`). P1b emits `estimated` until OSM/exit walk graph data lands.
- **Direction-aware walk cache:** walk estimates are cached by `(fromId, toId, urbanFlag, badWeather, slopeBucket)` — never symmetric `(a, b) == (b, a)` — so future asymmetric uphill/downhill penalties never collide.

### 2.2 Distance Caps
- **Max access / egress walk:** `1000 m` (effective walk distance).
- **Max transfer walk:** `500 m` (effective walk distance).

### 2.3 Pole Identity & Same-`stop_group` Transfers
- **Same-name poles are NEVER merged.** Transfers always reference exact `from_stop_uid` → `to_stop_uid`.
- **Same `stop_group` transfer:** uses real pole-to-pole walk distance (never `0 m` / `0 s`), with a minimum transfer penalty of **`60 s`** (configurable).

### 2.4 MTR Interchange Pair Table, Station-Line-Pair & Deep-Exit Penalties
Until full station exit/concourse coordinates land, MTR interchanges use explicit station-pair and `(station, fromLine-toLine)` penalty tables (configurable; all values in seconds). Derived from old-app lessons (`hk-commute-src` `59c2b58` + `hk_transit_app` `f5df2cd`; no code copied, no Tier-B imported):

| Interchange pair / `(station, line-pair)` | Penalty | Notes |
|---|---:|---|
| Hong Kong ↔ Central (`HOK↔CEN`) | `480 s` (8 min) | Paid-area / subway link (**ride-only**, never emitted as walk-only journey) |
| Tsim Sha Tsui ↔ East Tsim Sha Tsui (`TST↔ETS`) | `600 s` (10 min) | Pedestrian subway tunnel (**ride-only**, never emitted as walk-only journey) |
| Admiralty `EAL-ISL` (`ADM|EAL-ISL`) | `300 s` (5 min) | Deep multi-level station-line-pair transfer |
| Mei Foo (`MEF`, `TWL-TML`) | `300 s` (5 min) | Long corridor between TWL & TML |
| Diamond Hill (`DIH`, `KTL-TML`) | `240 s` (4 min) | Deep concourse transfer between KTL & TML |
| Admiralty other line pairs (`ADM`) | `240 s` (4 min) | Multi-level deep station interchange |
| Other MTR / AEL interchanges | `180 s` (3 min) | Centroid-only fallback (documented gap) |

**Deep-exit platform↔exit penalties** (applied on MTR access/egress walk legs): `ADM` `+150 s` (2.5m), `HKU` `+180 s` (3.0m), `SYP` `+180 s` (3.0m), `HOM` `+150 s` (2.5m). `EntrancePoint` and `WalkLeg` carry a `hardSlope` flag hook (default `false`) until DEM elevation data lands.

---

## 3. Multi-Entrance Venue Abstraction

- Origins and destinations are modelled as `VenueAnchor` objects holding zero or more `EntrancePoint` coordinates (malls, MTR stations, universities, piers).
- **Sprawling-station pre-filter:** spatial candidate lookup adds a **`+550 m`** rough radius buffer before applying exact-exit/access walk caps so sprawling MTR stations (`HKU`, `SYP`, etc.) are never missed.
- The router computes real access/egress walks from every eligible entrance to nearby transit poles and chooses the best real entrance — **never treating a single centroid as an exit** when entrance coordinates exist.
- When only a centroid is available (P1b default before exit coords land), the anchor sets `isCentroidFallback = true` so callers/UI can surface the gap transparently.

---

## 4. Schedule, Wait & Calendar Model

- Supports arbitrary query `DateTime` plus explicit public holiday flag (`isPublicHoliday`).
- **Active service check:** evaluates `service_calendar` (`mon`..`sun`, `ph`, `start_date`..`end_date`) combined with `calendar_date` exceptions (`exception_type = 1` added, `2` removed). If a route has no calendar rows in a minimal fixture/dataset, it is treated as `unknown_schedule` (configurable strictness; defaults to allowed only when `service_calendar` table has no rows for that route).
- **`first_last` hard gate:** transit legs departing outside `[first_time, last_time]` are pruned. Times ≥ `24:00:00` are supported for overnight/post-midnight services.
- **Expected wait time:** `min(headway_sec / 2, 900 s)` (capped at **15 minutes**). Explicit timetable/headway wait validation uses **`kExplicitBusMaxWaitSec = 10800 s` (180 min)**. When no matching `frequency` window covers the departure time, a fallback default wait (`600 s`) is used and marked estimated.
- **Transfer feasibility buffer:** `minTransferBufferSec(headwaySec) = round(0.15 * headwaySec).clamp(120, 300)` (**2–5 minutes**).
- **All offline durations carry `timeLabel = "estimated"`.**

---

## 5. Pruning, No-Backtracking & Dominance

### 5.1 Loop, Circular Routes & No-Backtracking Guard
- Never re-board an already-used `route_uid` or revisit a previously visited `stop_uid` in the same itinerary.
- **Circular routes (循環線, e.g. `296A`/`98A`):** auto-detected via `isCircular`, repeated first/last terminus, or `Circular`/`循環` label. Router wraps modulo `loopLen` (deduplicating the terminus copy) without assuming `boardSeq < alightSeq` and selects the shortest valid loop segment without duplicate-stop loops.
- **Backtracking false-positive guard:** legitimate curved corridors (Tsing Ma Bridge, Cross-Harbour Tunnel, TKO Tunnel) may briefly arc outward within `maxCorridorCurveMeters = 3500 m`. Router breaks mid-leg only on true backward heading reversal (`cos < -0.25` beyond `maxBacktrackMeters = 1200 m` and `detourRatio > 1.35`) or extreme overshoot beyond the curve allowance, and prunes **backward transfer reversals** before queueing the next round.
- **Paid-area tunnel rule:** `CEN↔HOK` (8 min) and `TST↔ETS` (10 min) are **ride-only** interchanges — never emitted as walk-only journeys.
- **AEL / premium handling (no blanket hard ban):** separate-fare `AEL` and cross-harbour/airport/border services are evaluated through fare-accurate Pareto ranking and demoted to `isHigherFareFallback` (isolated in `RoutingResult.fallbackItineraries`) when a comparable non-premium local option exists. Optional `isolateAelToAirportTrips` defaults to `false`.

### 5.2 Fare Rules, One-Way vs Two-Way Section Fares, Elderly Exclusion List & BBI
- **Adult fares only** (elderly, JoyYou $2, child, student, and PWD concessionary fares are excluded by default).
- **2026-04-03 elderly-concession exclusion list** (explicit helper `isElderlyConcessionExcluded`): Airport `A*`/`NA*`, Racecourse `848/868/869/872/872X/887/888/889/891/893`, Express `P960/P968`, Tourist `H1/H2/H3/H4/HK1`.
- **One-way vs two-way section fares (`RoutingFareStage.isTwoWaySection`):**
  - Default `false` (**one-way**, standard HK rule): boarding mid-route lowers fare (`st.fromSeq <= fromSeq`), while alighting early on cross-harbour/long routes **still charges full fare** from the boarding point (`st.toSeq >= routeMaxSeq`).
  - Explicit `true` (**two-way**): allows a lower short-span fare when `st.fromSeq <= fromSeq && st.toSeq >= toSeq` (alighting early lowers fare).
- Resolution priority per transit leg:
  1. `fare_matrix` matching `(from_stop_uid, to_stop_uid, "oct_adult")` (fallback `"single_adult"`).
  2. `fare_stage` section fare matching the applicable `day_type` (holiday/Sunday vs weekday; fallback `"ALL"`), using `fare_full_cents`. Wrapped circular segments (`toSeq < fromSeq`) use the boarding-point stage covering `[fromSeq, routeMaxSeq]`.
  3. Otherwise **`fareCents = null` (`FareStatus.unknown`) — NEVER `0`**.
- **Explicit BBI only:** inter-route transfer discounts apply **only** when explicit `bbi_scheme_id` / `bbi_group` data matches across consecutive legs. Never guess discounts.

### 5.3 Mode / Fare Dominance & Fallback Isolation Flags
- Routes classified as **premium / special-purpose**:
  - Cross-harbour buses (route code matching `1xx`/`6xx`/`9xx`/`3xx`/`N1xx`/`N6xx`/`N9xx` joint/harbour patterns when origin and destination are on the same side of Victoria Harbour)
  - Airport / express airport routes (`AEL`, `LWB` `A*`/`E*`/`NA*`, `CTB` `A*`/`E*`/`NA*`)
  - Border / Lok Ma Chau routes (`B*`, `svc_type = "LMC"`)
- When both endpoints are **same-side** (e.g. both Kowloon/NT or both HK Island) and straight-line distance is short/medium, or when a non-premium itinerary already achieves comparable time (`<= 1.25×` slower) at a materially lower fare, premium/overpriced itineraries (e.g. cross-harbour bus for **Tsuen Wan → Elements**, or domestic `AEL` vs `TCL`) are demoted to `isHigherFareFallback = true` and moved into `RoutingResult.fallbackItineraries`.
- **Fallback isolation flags** on `JourneyItinerary`: `isHigherFareFallback`, `isWalkRadiusFallback`, and `backtrackPenaltySec`. Overpriced / over-radius fallback itineraries MUST remain isolated and never mix into the primary Pareto set.

---

## 6. Pareto Ranking & Branch / Joint-Op Deduplication

- **Canonical dedup key:** `${mode}:${routeCode}:${fromStopUid}->${toStopUid}` collapses MTR trunk branches (`EAL` `LMC`/`LOW`, `TKL` `POA`/`LHP`) and joint-op duplicates (`KMB+CTB`/`LWB+CTB` vs single-op entries) on the exact same corridor segment so they never waste multiple Pareto slots.
- Retain the **non-dominated Pareto frontier** over `(totalTimeSec, comparableFare, transfers)`, capped at **top 5** primary (non-fallback) itineraries.
- **Unknown-fare safety:** unknown fare is **never** coerced to `0`. An unknown-fare itinerary cannot dominate a known-fare itinerary on fare alone; a known-fare itinerary only dominates an unknown-fare itinerary when it is at least as fast and uses no more transfers.
- **Deterministic tie-breakers:** fewest transfers → least total walk distance → lexicographical itinerary key.

### 6.1 Generalized Ranking Score, Peak Congestion, Risk & DisruptionOverlay (T14)
Displayed `totalTimeSec` remains the honest physical wall-clock estimate (never inflated by inconvenience penalties). Primary ordering uses `rankingScoreSec` (`generalizedCostSec`):
- **Boarding & transfer inconvenience:** boarding `+210 s` (3.5 min) vs direct walk; same-system transfer `+180 s` (3 min); cross-mode transfer `+300 s` (5 min).
- **Short walk dominance (`<= 800 m`):** transit itineraries failing to save `>= 240 s` (4 min) vs direct walk are demoted to `isShortWalkDominated` (`fallbackItineraries`) unless `badWeather` or `hardSlope` is enabled.
- **Peak-hour road congestion (road modes only — bus/GMB; never rail/ferry/tram):** weekday non-holiday AM `07:30–09:30` / PM `17:30–19:30` across known HK bottlenecks (`CHT +300 s`, `EHT +240 s`, `Lion Rock +300 s`, `Tate's Cairn +240 s`, `Tuen Mun Rd +300 s`, `Aberdeen Tunnel +240 s`, `Kwun Tong Bypass +240 s`) with visible `"Peak traffic est."` badge.
- **Non-terminus boarding-full risk (never hides sole route):** 19-seat `GMB` at `seq > 1` (`+240 s` peak / `+120 s` off-peak + `"Full risk (GMB)"` badge); peak mid-route bus at `seq > 1` (`+60 s` + `"Peak mid-route"` badge).
- **Low-frequency transfer miss-risk:** transferring onto `headway >= 1200 s` (20 min) bus/ferry adds `+240 s` + `"Low-freq xfer risk"` badge.
- **Last-service safety margin:** `< 300 s` (5 min) remaining before `first_last.lastTime` adds `+300 s` + `"Near last service"` badge.
- **`DisruptionOverlay` hook (`RoutingQuery.disruptionOverlay`, empty default in P1b):** direction-aware (`bound`), strict auto-expiry TTL (**MTR status `15 min`, road incident `90 min`**), clears on `cleared = true` or `now >= expiresAt` (zero penalty/exclusion when stale/offline). `suspended` excludes from primary Pareto into `fallbackItineraries` with `"Service Suspended"`; `delayed`/road adds `delayPenaltySec` + warning badge (never hard-bans).

---

## 7. Known Gaps (Documented for Later Phases)

- MTR station exit coordinates (centroid-only fallback + explicit interchange pair table).
- Real pedestrian network & DEM/elevation gradient data (`estimated` Haversine × detour + `slopeFactor` hook).
- Complete operator BBI discount tables (`bbi_scheme_id`/`bbi_group` populated incrementally).
- Place/POI search & traffic/MTR disruption feeds (deferred to P2).

---

## 8. Golden HK Test Queries (19 Corridors)

Fixtures in `app/test/routing_golden_test.dart` verify mode/leg sanity, no-backtracking, excluded-agency rejection, fare transparency, and anti-overpriced dominance (not exact transient timetables):

| # | Origin → Destination | Key assertion |
|---:|---|---|
| 1 | Central → Tsim Sha Tsui | Direct harbour crossing (`MTR` or `FERRY`); no absurd multi-transfer loop |
| 2 | HKU → CUHK | Rail path via MTR interchange (`Admiralty`/`Central-HK` penalty applied) |
| 3 | Tuen Mun → Airport | `LWB`/`MTR`+`AEL` airport link accepted (genuine airport trip) |
| 4 | Tai Mei Tuk → Tai Po Market | Direct `KMB` bus/minibus corridor, same-side non-premium |
| 5 | Sheung Shui → Central | `MTR` East Rail Line direct/1-transfer corridor |
| 6 | Tseung Kwan O → Wan Chai | Cross-harbour `MTR` or `CTB`/`KMB+CTB` corridor |
| 7 | Mui Wo → Central | Tier-A `FERRY` (`DB` excluded; NOT Discovery Bay) |
| 8 | Cheung Chau → Mong Kok | `FERRY` → `MTR`/bus transfer via Central |
| 9 | Yuen Long → Tuen Mun | `LRT` corridor (≤1 transfer) |
| 10 | Kennedy Town → Chai Wan | `MTR` Island Line with `TRAM` alternative in Pareto set |
| 11 | Sha Tin → Tsuen Wan | Direct bus/rail, no HK Island detour |
| 12 | Kwun Tong → Airport | Rail/airport bus corridor accepted (genuine airport trip) |
| 13 | Tai O → Tung Chung | `NLB` corridor |
| 14 | Ma On Shan → Hung Hom | `MTR` Tuen Ma Line direct corridor |
| 15 | Wong Tai Sin → Ocean Park | `MTR` interchange via Admiralty/Diamond Hill (`>=240s` penalty) |
| 16 | Tsing Yi → Disneyland | `MTR` transfer corridor |
| 17 | Fanling → HKU | `MTR` cross-harbour via Admiralty |
| 18 | Aberdeen → Causeway Bay | Same-side HK Island bus/GMB; no cross-harbour bus |
| 19 | Tsuen Wan → Elements | Same-side `MTR`/bus; **MUST NOT** pick overpriced cross-harbour bus |

## Itinerary filters (BATCH 1A — `app/lib/routing/itinerary_filters.dart`, `itinerary_selector.dart`)

General predicates over evaluated itineraries; no route/OD names. Wired into `JourneyRouter` in Batch 1B.

- **Route-sequence dedupe:** key = transit legs' `(operator, routeCode, direction)*`; keep lowest generalized cost. Options differing only in board/alight stop are one option.
- **Marginal transfer:** drop a k-leg option A if an option B with fewer transit legs has `B.time <= A.time + max(300 s, 15% of A.time)` and `B.fare <= A.fare + HK$1` (both fares known; unknown fare never justifies a drop).
- **Short walk (hard rule):** direct walk `<= 10 min` (user walk speed) → walk-only stays first, all `>= 2`-leg options dropped, a 1-leg option survives only within 45° of the origin→destination bearing and without backtrack (`dist(alight,dest) < dist(board,dest)`); legs with unlocatable stops are kept.
- **Detour guard:** `threshold = min(1.8 × best, best + 30 min)`; if `>= 3` options are within it drop the rest, otherwise keep and tag `detour`.
- **Premium fare (AEL / cross-harbour / border):** tag `higherFare` when a non-premium alternative exists and (same-side harbour trip using a cross-harbour leg and (non-premium within `dominantTimeRatio` or strictly cheaper)) or (strictly cheaper and within `dominantTimeRatio`).
- **Disrupted:** itineraries using a suspended service are tagged `disrupted` and ordered after all healthy ones.
- **Selection:** Pareto frontier on `(generalizedCost, fare, transfers)`; if fewer than `minResults`, fill by unseen first/last `(operator, routeCode)` families; final order = disrupted last → generalized cost → total time → fare (single comparator); cap `maxResults`.
- **Invariants (`ItineraryEvaluator`):** total time = Σ(walk+wait+ride) = final clock − departure; Σ leg fare = total fare; Σ leg BBI = undiscounted − final; every leg starts where the previous ended; transit `fromSeq < toSeq`. Debug: assert; release: candidate dropped.

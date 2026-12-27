# HopHK Transit — Ferry Variants & NLB Day-Type Fare Audit (`T25a`)

- **Date:** 2026-12-26
- **Status:** Audit doc only (NO ETL, DDL, router, UI, `.pmtiles`, or publish changes).
- **Goal:** Audit ferry fast vs. ordinary trip durations, fare classes (`普通船` / `快船` / `豪華位`), JoyYou ($2) eligibility, T20 live ETA vessel-type fields, and Ferry + NLB day-type fare preservation (`Mon–Sat` vs. `Sun/PH`) to design `T25b` inside **existing DDL v3** (avoiding an unnecessary DDL v4 bump).

## 1. Ferry Fast vs. Ordinary Duration & Trip Clustering

- **Current ETL (`pipeline/etl/tram_ferry.py:309–318`):** Keeps **only `first_trip_for_route`** per `route_uid` when building `route_stop` rows, discarding all other trips sharing the same TD GTFS `route_id`.
- **Current router (`app/lib/routing/`):** Models ferry legs using a single uniform speed assumption (`~5.8 m/s`) rather than per-variant trip duration.
- **Finding:** On outlying-island routes operated with both Ordinary (`普通船`, ~55–60 min) and Fast (`快船`, ~35–40 min) sailings (notably Sun Ferry Central–Cheung Chau / Mui Wo and HKKF Central–Peng Chau / Yung Shue Wan / Sok Kwu Wan), collapsing to the first trip loses the bimodal duration split and mis-ranks fastest vs. cheapest itineraries.
- **Recommendation for `T25b`:** Cluster TD GTFS trip-level `stop_times` durations per directed `route_id` (e.g., bimodal threshold or k=2 gap `>= 10 min`) to emit distinct `svc_type` variants (`ORD` vs. `FAST`) inside the existing `route` table primary key (`operator:route_code:bound:svc_type`).

## 2. Ferry Fare & Class (`普通船` / `快船` / `豪華位`) + JoyYou ($2) Rules

- **Current ETL (`pipeline/etl/tram_ferry.py`):** Does **not** currently write `fare_stage` or `first_last` rows (zero matches for `fare_stage`, `day_type`, or `first_last` in `tram_ferry.py`).
- **TD GTFS & Tier-A operator sources:**
  - Sun Ferry / HKKF publish official Tier-A timetables and fare tables via DATA.GOV.HK / TD GTFS; Fortune Ferry (Cloudflare 403) and Sun Ferry inter-island (spec PDF 404) remain honest `gap`s (see `docs/TRAM_FERRY_ETA_AUDIT.md`).
  - Star Ferry and kaito routes remain static-only (`audited-none` for live ETA).
- **JoyYou ($2 / 20%) eligibility:**
  - Under the HK Government's revised Public Transport Fare Concession Scheme (`兩蚊兩折`, effective 2026-04-03), **ordinary** and **fast** standard-class sailings on eligible outlying-island franchised/licensed ferry routes are eligible (`$2` if adult fare `<= $10`, `20%` otherwise).
  - **Deluxe class (`豪華位`)** surcharges/upgrades are **excluded** from the JoyYou concession (same exclusion principle as MTR First Class and AEL) and should be surfaced as optional class metadata rather than duplicated as a separate `route` row.

## 3. T20 Live ETA Vessel-Type Check

- **Sun Ferry (`app/lib/eta/adapters/sun_ferry_eta_adapter.dart`):** Reads operator remarks into `remarkEn` / `remarkZh` (e.g. vessel/sailing remarks joined with `·`). Live ETA JSON does not enforce a normalized machine-readable `vessel_type` enum field across all routes.
- **HKKF (`app/lib/eta/adapters/hkkf_eta_adapter.dart`):** Maps `session` string into `remarkEn`; current adapter preserves raw remark text but does not bind an ETA entry to a specific `ORD` vs. `FAST` `route_uid`.
- **Implication for `T25b`:** When a ferry route is split into `ORD` and `FAST` `svc_type` variants, live ETA binding should match on remark keywords (`Fast`/`高速船` vs. `Ordinary`/`普通船`) when explicitly present, and gracefully show the ETA as **untyped** (never mis-binding a fast ETA to an ordinary fare or vice versa) when the feed omits vessel type.

## 4. Ferry + NLB Day-Type Fare Split (`Mon–Sat` vs. `Sun/PH`) & `first_last`

- **NLB (`pipeline/etl/nlb.py:365–390`):** **Preserves** both weekday and holiday fares in `fare_stage`, writing:
  - `day_type = "weekday"` (from `fare`)
  - `day_type = "holiday"` (from `fareHoliday`)
- **Critical bug found (`app/lib/routing/schedule_and_fare.dart:117–125`):**
  - `_dayTypePriority` for Sunday / Public Holiday is `['PH', 'SUN_PH', 'SUNDAY', 'SUN', 'WK_SUN', 'HOL', 'ALL']`.
  - It **does NOT include `'HOLIDAY'`**! As a result, NLB's `day_type = "holiday"` rows stored by `nlb.py` fail to match the Sunday/PH priority list and fall back instead of selecting the real holiday fare.
- **Ferry:** Currently writes **no** `fare_stage` rows at all in `tram_ferry.py`, so `Mon–Sat` vs. `Sun/PH` ferry fares are not yet populated in the static DB.
- **`first_last` gap:** Static `first_last` rows are currently predominantly `ALL`-only in practice (which also affects `T22` `lastSailingTime` differentiation between Mon–Sat and Sun/PH).

## 5. DDL v3 Feasibility Recommendation & `T25b` Plan

**No DDL v4 bump is required.** Existing DDL v3 can model all of the above cleanly:
1. **Fast vs. Ordinary:** Use `route.svc_type` (`ORD`, `FAST`, or default `1` when single-class) so each variant has its own `route_uid`, duration, and `fare_stage` rows.
2. **Deluxe (`豪華位`) surcharge:** Store optional fare-class metadata in `fare_stage` (or keep standard class as the primary routable fare and note deluxe surcharge as non-JoyYou metadata) rather than duplicating every route with a third `route_uid`.
3. **Day-type matching fix (immediate, zero schema change):** Add `'HOLIDAY'` to Sunday/PH `_dayTypePriority` in `app/lib/routing/schedule_and_fare.dart` (so NLB `day_type = "holiday"` matches immediately!) with a discriminating unit test.
4. **Proposed `T25b` scope:**
   - Add `'HOLIDAY'` to `_dayTypePriority` + discriminating NLB weekday vs. holiday fare test.
   - Cluster TD GTFS ferry trip durations into `ORD` vs. `FAST` `svc_type` variants in `pipeline/etl/tram_ferry.py` where bimodal split exists, populating `fare_stage` (`Mon–Sat` vs. `Sun/PH`) and `first_last` (`day_type`-tagged) from verified Tier-A data.
   - Add keyword-safe vessel-type matching (untyped fallback if absent) in `SunFerryEtaAdapter` / `HkkfEtaAdapter`.
   - Add golden test for **Central ↔ Cheung Chau** verifying fastest (`FAST`) vs. cheapest (`ORD`) split and JoyYou ($2) standard-class vs. deluxe-excluded metadata.

# HopHK Transit — Ferry Variants & NLB Day-Type Fare Audit (`T25a` + `T25b` Data Spike)

- **Date:** 2026-12-26
- **Status:** `T25a` PASS/CLOSED (`7174cc6`); **`T25b` STOP & REPORT GATE triggered** after live TD GTFS data spike (NLB day-type fare fix shipped; **NO** invented ferry `ORD`/`FAST` variants or unverified fares committed).
- **Live TD GTFS source measured:** `https://static.data.gov.hk/td/pt-headway-en/gtfs.zip` (`13,814,559 B`, 2,467 routes, 58 ferry routes, 2,400 ferry trips, 883,757 `fare_attributes`, 883,730 `fare_rules`, **252 ferry `fare_rules`**).

## 1. Real TD GTFS Ferry Duration Spike (STOP-GATE Finding)

**Measured result: `0 / 58` ferry routes have a trip duration spread `>= 10 min` in live TD GTFS `stop_times.txt`.**

| `route_id` | Route Name | Measured `stop_times` Durations (min) | Separable Fast vs. Ordinary? |
|---|---|---:|---|
| `7005` | CENTRAL - CHEUNG CHAU | `[60]` | **NO** (single duration) |
| `7006` | CENTRAL - MUI WO | `[55]` | **NO** (single duration) |
| `7007` | CENTRAL - PENG CHAU | `[40]` | **NO** (single duration) |
| `7008` | CENTRAL - SOK KWU WAN | `[40]` | **NO** (single duration) |
| `7009` | CENTRAL - YUNG SHUE WAN | `[27]` | **NO** (single duration) |
| `7000008` | PENG CHAU - CHEUNG CHAU (VIA MUI WO) | `[55]` | **NO** (single duration) |
| `7000009` | MUI WO - CHEUNG CHAU | `[35]` | **NO** (single duration) |
| `7000010` | PENG CHAU - MUI WO | `[20]` | **NO** (single duration) |
| `7000013` | PENG CHAU - DISCOVERY BAY | `[10]` | **NO** (single duration) |
| `7000016` | DISCOVERY BAY - MUI WO (VIA PENG CHAU) | `[20]` | **NO** (single duration) |
| `7003` | ABERDEEN - SOK KWU WAN (VIA MO TAT) | `[30]` | **NO** (single duration) |
| `7004` | ABERDEEN - YUNG SHUE WAN (VIA PAK KOK TSUEN) | `[35]` | **NO** (single duration) |
| `7015` | PENG CHAU - CHEUNG CHAU (VIA MUI WO & CHI MA WAN) | `[55]` | **NO** (single duration) |
| `7032` | PENG CHAU - DISCOVERY BAY (VIA TRAPPIST MONASTERY) | `[15]` | **NO** (single duration) |
| `7041` | DISCOVERY BAY - MUI WO | `[20]` | **NO** (single duration) |

**Conclusion:** TD GTFS `stop_times.txt` does **not** separate fast vs. ordinary sailings for any of the 58 ferry routes. Per `T25b` stop-and-report gate, we MUST NOT invent `ORD`/`FAST` variants or durations from guesswork.

## 2. TD GTFS Ferry Fare Coverage (`fare_attributes` / `fare_rules`)

- `fare_rules.txt` contains **252 rows** referencing the 58 ferry `route_id`s (out of 883,730 total rows).
- `pipeline/etl/tram_ferry.py` currently emits **zero** `fare_stage` or `first_last` rows (it keeps only `first_trip_for_route` for `route_stop`).
- **T20 live ETA vessel type:** `SunFerryEtaAdapter` and `HkkfEtaAdapter` preserve raw remark/`session` strings, with no normalized machine-readable `vessel_type` enum.
- **Official JoyYou ($2 / 20%) reference:** Governed by the HKSAR Government Public Transport Fare Concession Scheme (`兩蚊兩折`, eff. 2026-04-03; standard franchised/licensed ferry classes eligible; deluxe/upgrade surcharges excluded).

## 3. NLB Day-Type Fare Bug — FIXED in `T25b`

- `pipeline/etl/nlb.py:365–390` stores `fare` as `day_type = "weekday"` and `fareHoliday` as `day_type = "holiday"`.
- Prior `app/lib/routing/schedule_and_fare.dart:117–125`:
  - Sunday/PH priority omitted **`'HOLIDAY'`** → NLB holiday fares never matched.
  - Saturday priority omitted **`'WEEKDAY'`/`'WK'`** fallback → NLB Mon–Sat `weekday` fares did not cleanly beat `holiday` on Saturdays.
- **Fixed in `T25b`:**
  - Sunday/PH: `['PH', 'SUN_PH', 'HOLIDAY', 'SUNDAY', 'SUN', 'WK_SUN', 'HOL', 'ALL']`
  - Saturday: `['SAT', 'SATURDAY', 'WK_SAT', 'WEEKDAY', 'WK', 'ALL']`
  - Added discriminating unit test covering Mon–Fri, Saturday, Sunday, and Public Holiday.

## 4. Concrete Options After STOP GATE (for Muse + Gemini + Doll)

1. **Option A (Recommended near-term):** Populate **single-variant** ferry `fare_stage` (from the **252** verified Tier-A TD GTFS `fare_rules` rows) + `first_last` in `tram_ferry.py` without inventing `ORD`/`FAST` variants; honestly label fast/deluxe fares as unavailable until an official Tier-A source provides them.
2. **Option B (Curated operator supplement):** Audit official Sun Ferry / HKKF PDF/web fare & timetable sheets for a separate, explicitly-sourced fast/ordinary supplement (keeping TD GTFS core tables pure Tier-A).
3. **Option C (Proceed to `.pmtiles` T24 Option 1):** Defer ferry fast/ordinary splitting and move directly to implementing Doll-approved `.pmtiles` opt-in offline vector map pack (`T24` Option 1).

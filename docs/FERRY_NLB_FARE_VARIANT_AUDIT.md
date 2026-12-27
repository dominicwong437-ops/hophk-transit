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

## 4. Option B Audit — Official Fast / Ordinary / Deluxe Supplement Sources (Licence-First, No Scraping)

| Operator | Official Timetable / Fare Source | Format & Tier | Licence / Machine-Readable Verdict | Fast/Ordinary/Deluxe Status |
|---|---|---|---|---|
| **Sun Ferry** (`7005`, `7006`, `7019`, `7020`) | `https://www.sunferry.com.hk/` (Central–Cheung Chau / Mui Wo) & DATA.GOV.HK `sunferry-eta-eta` | HTML/PDF fare & timetable; JSON ETA | **No** Tier-A machine-readable fast/ordinary fare JSON feed on DATA.GOV.HK (only live ETA JSON exists; inter-island spec PDF HTTP 404). Operator web pages are **not** Tier-A open data -> **NO scraping**. | `gap` (no Tier-A fast/ordinary/deluxe table) |
| **HKKF** (`7007`, `7008`, `7009`, `7014`) | `https://www.hkkf.com.hk/` & DATA.GOV.HK `hkkf-hkkfdata-hkkf-eta-data` | HTML/PDF timetable; JSON ETA (`HKKF_ETA_Data_Dictionary.pdf` v1.3) | Live ETA JSON is Tier-A (`DATA.GOV.HK`), **no** separate Tier-A fast/ordinary fare table API. | `gap` (no Tier-A fast/ordinary fare table) |
| **Fortune Ferry / HK Water Taxi** | `https://www.hongkongwatertaxi.com.hk/` | Cloudflare HTTP 403 from VM | Blocked / unverified -> `gap`. | `gap` |
| **Star Ferry / Kaito** | TD GTFS static only | GTFS | No live ETA feed (`audited-none`). | Single-variant static only |

- **Official JoyYou ($2 / 20%) citation:** Under the HKSAR Government Public Transport Fare Concession Scheme (`兩蚊兩折`, effective 2026-04-03; Transport Department `https://www.td.gov.hk/`), standard franchised/licensed ferry classes are eligible (`$2` if adult fare `<= $10`, `20%` otherwise). **Deluxe class (`豪華位`)** upgrades/surcharges are **excluded** from the concession.
- **Verdict for Option B:** No Tier-A machine-readable fast/ordinary/deluxe fare supplement exists on DATA.GOV.HK today. We MUST keep core static DB tables strict Tier-A only (`TD GTFS` 252 `fare_rules` via Option A in `pipeline/etl/tram_ferry.py`).

## 5. `T25c` Option A Implementation Summary

- **`pipeline/etl/tram_ferry.py`:**
  - Now populates `fare_stage` from TD GTFS `fare_attributes.txt` + `fare_rules.txt` (mapping `origin_id`/`destination_id` to `from_seq`/`to_seq`, quarantining missing/invalid/unmapped rows with explicit reasons, `day_type="ALL"` since TD GTFS `fare_rules` has no day_type split).
  - Now populates `first_last` per `day_type` (`WEEKDAY`, `SATURDAY`, `SUNDAY`, `ALL`) from `calendar.txt` + `trips.txt` + `stop_times.txt`.
- **Remaining hold:** v3 live publish remains held for Doll gate; `.pmtiles` (`T24` Option 1) queued next after `T25c` dual PASS.

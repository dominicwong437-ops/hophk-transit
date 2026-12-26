# HopHK Transit — Tram & Ferry ETA Coverage Audit (`T20`, `2026-12-26`)

> Companion to `pipeline/source_register.yaml`, `docs/LICENCES.md`, and `app/lib/eta/tram_ferry_mappings.dart`.

## 1. Mode / Operator Coverage Matrix

| Operator / Mode | Licence Tier | Endpoint / Dataset | Live Probe (`2026-12-26`) | Mapping Coverage (vs live v2 `20261226T131102Z`) | Status | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| **HK Tramways (`TRAM`)** | `B_eta_exception` *(Doll `seq 66` isolated exception; static DB stays Tier-A TD GTFS)* | `https://api.hktramways.com/api/v1/tram-eta/{station_code}/{eastbound|westbound}` | HTTP `200` JSON (`eta_type: ACTUAL|SCHEDULED`, `arriving_in` mins, `route_stations`) | **117 / 117 poles (100.0%)** (`TRAM:99xxx` aligned 1-to-1 against EB/WB/HV chains) | **`implemented`** | NO hardcoded API keys; unmapped fail-closed to Static Only. Attribution displayed on `StopEtaScreen`. |
| **Sun Ferry (`FERRY`: Central–Cheung Chau, Central–Mui Wo, North Point–Hung Hom, North Point–Kowloon City)** | **Tier A** ([DATA.GOV.HK `sunferry-eta-eta`](https://data.gov.hk/en-data/dataset/sunferry-eta-eta)) | `https://www.sunferry.com.hk/eta/?route={route_code}` | HTTP `200` JSON (`version: 1.1`, `depart_time`, `eta`, `generated_timestamp`) | **8 / 104 directed GTFS `FERRY` routes (7.7%)** — 4 families × 2 bounds (`7005`, `7006`, `7019`, `7020`) | **`implemented`** | Exact `O`/`I` pier alignment verified (`CECC`/`CCCE`, `CEMW`/`MWCE`, `NPHH`/`HHNP`, `NPKC`/`KCNP`). |
| **Sun Ferry Inter-Island** (Peng Chau–Mui Wo–Cheung Chau) | **Tier A** (`sunferry-eta-eta`) | `https://www.sunferry.com.hk/eta/?route=...` | HTTP `500` (`422 Invalid route code`) for guessed codes | 0 mapped | **`gap`** | Inter-island route codes not verified; fail-closed Static Only. |
| **HKKF** (`7007`, `7008`, `7009`, `7014`) | **Tier A** ([DATA.GOV.HK `hkkf-hkkfdata-hkkf-eta-data`](https://data.gov.hk/en-data/dataset/hkkf-hkkfdata-hkkf-eta-data)) | `https://www.hkkfeta.com/opendata/eta/` | `route/` & `pier/1` HTTP `200`; `/eta/` HTTP `422` (`Incorrect parameter`) / timeout | 0 mapped | **`gap`** | Do NOT ship guessing adapter until official API data-dictionary query parameters are confirmed. |
| **Fortune Ferry & HK Water Taxi** (`7021`, `7059`, `7000037..40`) | **Tier A** ([DATA.GOV.HK `ff-fortune-schedule2`](https://data.gov.hk/en-data/dataset/ff-fortune-schedule2), [`ff-watertaxi-schedule2`](https://data.gov.hk/en-data/dataset/ff-watertaxi-schedule2)) | `https://www.hongkongwatertaxi.com.hk/eta/?route={route_code}` | HTTP `403` from VM (`fortuneferry.com.hk/eta/` HTTP `502`) | 0 mapped | **`gap`** | WAF/UA block; no bypass/scraping. Fail-closed Static Only. |
| **Star Ferry** (`7030`, `7031`) | N/A | [Static timetables/fares only](https://data.gov.hk/en-data/dataset/starferry-starferry-ferry-service-timetables-and-fare-tables-of-star-ferry) | No ETA dataset published | 0 mapped | **`audited-none`** | Always Static Only. |
| **Other ferries / Kaito** | N/A | TD GTFS static only | No official Tier-A ETA datasets | 0 mapped | **`audited-none`** | Always Static Only. |
| **Discovery Bay (`DB`) / Park Island (`PI`)** | Excluded agencies | N/A (`gtfs_excluded_agencies`) | Out of scope | Excluded | **`audited-none`** | Excluded from static DB and ETA. |
| **MTR Bus (`LRTFeeder`)** | Tier A | Separate `MTR_BUS` adapter handles live routes (`mtr_bus_schedule`); GTFS `LRTFeeder` remains static-only | N/A | Unchanged | **`static-only`** | Preserved from P1a. |

## 2. Live Mapping Summary

- **HK Tramways:** `117 / 117` (100.0%) `TRAM:99xxx` poles mapped in [`tram_ferry_mappings.dart`](../app/lib/eta/tram_ferry_mappings.dart) (`51` EB + `54` WB − `2` shared termini `KTT`/`SKT` + `14` Happy Valley loop/short-turn termini).
  - Edge station HTTP 200 verification (`etas=3`): `67E`, `69E`, `91E`, `93E`, `95E`, `99E`, `105`, `109`, `112`, `WM`, `WMT`, `CBT`, `NPT`.
- **Ferry:** `8 / 104` (7.7%) directed GTFS `FERRY` routes live via Tier-A Sun Ferry (`CECC`/`CCCE`/`CEMW`/`MWCE`/`NPHH`/`HHNP`/`NPKC`/`KCNP`). Remaining `96 / 104` fail closed cleanly to `Static Only` with ZERO network requests.

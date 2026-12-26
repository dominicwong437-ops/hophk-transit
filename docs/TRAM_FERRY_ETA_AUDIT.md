# HopHK Transit — Tram & Ferry ETA Coverage Audit (`T20` + `T20-fix1`, `2026-12-26`)

> Companion to `pipeline/source_register.yaml`, `docs/LICENCES.md`, and `app/lib/eta/tram_ferry_mappings.dart`.

## 1. Mode / Operator Coverage Matrix

| Operator / Mode | Licence Tier | Endpoint / Dataset | Live Probe (`2026-12-26`) | Mapping Coverage (vs live v2 `20261226T131102Z`) | Status | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| **HK Tramways (`TRAM`)** | `B_eta_exception` *(Doll `seq 66` isolated exception; static DB stays Tier-A TD GTFS)* | `https://api.hktramways.com/api/v1/tram-eta/{station_code}/{eastbound|westbound}` | HTTP `200` JSON (`eta_type: ACTUAL|SCHEDULED`, `arriving_in` mins, `route_stations`) | **117 / 117 poles (100.0%)** (`TRAM:99xxx` aligned 1-to-1 against EB/WB/HV chains) | **`implemented`** | NO hardcoded API keys; unmapped fail-closed to Static Only. Attribution displayed on `StopEtaScreen`. |
| **Sun Ferry (`FERRY`: Central–Cheung Chau, Central–Mui Wo, North Point–Hung Hom, North Point–Kowloon City)** | **Tier A** ([DATA.GOV.HK `sunferry-eta-eta`](https://data.gov.hk/en-data/dataset/sunferry-eta-eta)) | `https://www.sunferry.com.hk/eta/?route={route_code}` | HTTP `200` JSON (`version: 1.1`, `depart_time`, `eta`, `generated_timestamp`) | **8 / 104 directed GTFS `FERRY` routes (7.7%)** — 4 families × 2 bounds (`7005`, `7006`, `7019`, `7020`) | **`implemented`** | Exact `O`/`I` pier alignment verified (`CECC`/`CCCE`, `CEMW`/`MWCE`, `NPHH`/`HHNP`, `NPKC`/`KCNP`). |
| **Sun Ferry Inter-Island** (Peng Chau–Mui Wo–Chi Ma Wan–Cheung Chau) | **Tier A** (`sunferry-eta-eta`) | `https://www.sunferry.com.hk/eta/?route=...` | CKAN `data_dictionary` PDF (`SunFerry_ETA_API_Specification_and_Data_Dictionary.pdf`) returns **HTTP `404`**; timetable CSV HTTP `200`; 25+ probed codes (`CCMW/MWCC/CCPC/PCCC/MWPC/PCMW/CCCM/CMCC/CMMW/MWCM/CMPG/PGCM/PGMW/MWPG/CCPG/PGCC/IIPC/IICC/IIMW/IICMW/INTISLAND/SFII`) return HTTP `500` (`422 Invalid route code`) | 0 mapped | **`gap`** | Official inter-island route codes unavailable (404 spec PDF); no guessing; fail-closed Static Only. |
| **HKKF** (`7007`, `7008`, `7009`, `7014`) | **Tier A** ([DATA.GOV.HK `hkkf-hkkfdata-hkkf-eta-data`](https://data.gov.hk/en-data/dataset/hkkf-hkkfdata-hkkf-eta-data)) | `https://www.hkkfeta.com/opendata/eta/{route_id}/{outbound|inbound}` | HTTP `200` JSON on routes `1..4` (`outbound`/`inbound`; `data: []` at ~06:12–06:16 HKT before first 07:20 Sunday sailing). Verified `HKKF_ETA_Data_Dictionary.pdf` v1.3 (2026-03-23) §2.4 | **8 / 104 directed GTFS `FERRY` routes (7.7%)** — `7008` (`1`), `7009` (`2`), `7007` (`3`), `7014` (`4`, pier-guarded to `101109`/`101324`) | **`implemented`** | `HkkfEtaAdapter` parses uppercase `ETA` (defensive `eta` fallback), ISO-8601 `+08:00`, `session_time`, 45s cache, empty `data: []` -> `noService`. `7014:O` fails closed at Central Pier 6 (`101108`). |
| **Fortune Ferry & HK Water Taxi** (`7021`, `7059`, `7000037..40`) | **Tier A** ([DATA.GOV.HK `ff-fortune-schedule2`](https://data.gov.hk/en-data/dataset/ff-fortune-schedule2), [`ff-watertaxi-schedule2`](https://data.gov.hk/en-data/dataset/ff-watertaxi-schedule2)) | `https://www.hongkongwatertaxi.com.hk/eta/?route={route_code}` | **Cloudflare HTTP `403`** (`server: cloudflare`, `cf-ray: a7037407cd4934fc-CMH`) on both `/eta/?route=CEHH` and official PDF (`Watertaxi_FortuneFerry_ETA_API_Specification_and_Data_Dictionary.pdf`) from VM; legacy `fortuneferry.com.hk/eta/` HTTP `502` | 0 mapped | **`gap`** | Cloudflare WAF blocks server/VM access to both endpoint and data dictionary; no bypass/scraping. Fail-closed Static Only. |
| **Star Ferry** (`7030`, `7031`) | N/A | [Static timetables/fares only](https://data.gov.hk/en-data/dataset/starferry-starferry-ferry-service-timetables-and-fare-tables-of-star-ferry) | No ETA dataset published | 0 mapped | **`audited-none`** | Always Static Only. |
| **Other ferries / Kaito** | N/A | TD GTFS static only | No official Tier-A ETA datasets | 0 mapped | **`audited-none`** | Always Static Only. |
| **Discovery Bay (`DB`) / Park Island (`PI`)** | Excluded agencies | N/A (`gtfs_excluded_agencies`) | Out of scope | Excluded | **`audited-none`** | Excluded from static DB and ETA. |
| **MTR Bus (`LRTFeeder`)** | Tier A | Separate `MTR_BUS` adapter handles live routes (`mtr_bus_schedule`); GTFS `LRTFeeder` remains static-only | N/A | Unchanged | **`static-only`** | Preserved from P1a. |

## 2. Live Mapping Summary

- **HK Tramways:** `117 / 117` (100.0%) `TRAM:99xxx` poles mapped in [`tram_ferry_mappings.dart`](../app/lib/eta/tram_ferry_mappings.dart) (`51` EB + `54` WB − `2` shared termini `KTT`/`SKT` + `14` Happy Valley loop/short-turn termini).
  - Edge station HTTP 200 verification (`etas=3`): `67E`, `69E`, `91E`, `93E`, `95E`, `99E`, `105`, `109`, `112`, `WM`, `WMT`, `CBT`, `NPT`.
- **Ferry:** **`16 / 104` (15.4%)** directed GTFS `FERRY` routes live via Tier-A operators:
  - **Sun Ferry (8):** `7005:O/I` (`CECC`/`CCCE`), `7006:O/I` (`CEMW`/`MWCE`), `7019:O/I` (`NPHH`/`HHNP`), `7020:O/I` (`NPKC`/`KCNP`).
  - **HKKF (8):** `7008:O/I` (`route_id=1`), `7009:O/I` (`route_id=2`), `7007:O/I` (`route_id=3`), `7014:O/I` (`route_id=4`, pier-guarded to `101109` Peng Chau outbound and `101324` Hei Ling Chau inbound).
  - Remaining `88 / 104` fail closed cleanly to `Static Only` with ZERO network requests.
- **Official Data Dictionaries Audited (`T20-fix1`):**
  - HKKF: `https://www.hkkfeta.com/datagovhk/HKKF_ETA_Data_Dictionary.pdf` — HTTP `200`, 361,053 B, v1.3 (`2026-03-23`).
  - Sun Ferry: `https://www.sunferry.com.hk/eta/SunFerry_ETA_API_Specification_and_Data_Dictionary.pdf` — HTTP `404`.
  - Fortune Ferry / HK Water Taxi: `https://www.hongkongwatertaxi.com.hk/csv/Watertaxi_FortuneFerry_ETA_API_Specification_and_Data_Dictionary.pdf` — Cloudflare HTTP `403`.

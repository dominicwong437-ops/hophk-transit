# P3 / T18a — Tier-A BBI & Interchange-Discount Source Audit

- **Audit date:** 2026-12-26 (read-only audit; **zero** sources registered, **zero** code/schema/ETL changes)
- **Room / dispatch:** `UtflIiO0IsYI`, `seq 31` (`T18a`)
- **Bottom-line verdict:** **ZERO (0) Tier-A machine-readable BBI / interchange-discount sources exist** across DATA.GOV.HK CKAN, TD GTFS, TD XML/MDB/GeoJSON/KML, TD/HKeMobility APIs, KMB/LWB, CTB, NLB, MTR/LRT/MTR Bus, or GMB open-data portals.

> Note: Existing open-data feeds carry *route/stop/single-leg fare* data (already Tier-A registered) and physical stop names containing `"Bus-Bus Interchange"`, but **none** carry interchange-discount rule tables. Do **not** scrape operator web widgets/PDFs or bump DDL v2 → v3 until Doll selects an option below.

---

## 1. Required BBI Rule Model (Target Expressiveness)

To accurately compute HK Bus-Bus Interchange (BBI) and intermodal discounts without guessing, a source must express:

1. `from_route` (+ operator) and `to_route` (+ operator)
2. `bound` / direction (outbound/inbound or terminus pair)
3. `interchange_stop_or_group` (exact stop/station or designated corridor/interchange zone)
4. `window_min` (time limit between taps, e.g. 90 / 120 / 150 min)
5. `discount_type` (`fixed_off` | `free` | `second_cap` | `total_cap` | `pay_difference`)
6. `amount` (HKD/cents)
7. `adult_octopus_only` / eligible fare medium (Octopus vs e-payment / card class)
8. `effective_dates` (start/end dates or active flag)

**Expressiveness score:** Every audited machine-readable Tier-A source below scores **0 / 8** on BBI rule expressiveness.

---

## 2. DATA.GOV.HK CKAN Exhaustive Search Evidence

Queried `https://data.gov.hk/en-data/api/3/action/package_search?rows=50&q=...` on `2026-12-26`:

| Query | Total hits | Relevant BBI/interchange-discount datasets |
|---|---:|---|
| `BBI` | 0 | None |
| `interchange discount` | 0 | None |
| `轉乘` | 0 | None |
| `轉乘優惠` | 0 | None |
| `GMB interchange` | 0 | None |
| `bus-bus interchange` | 2 | `hk-dh-dh_taco-taco-dataset-1` (no-smoking zones, unrelated) |
| `interchange` | 2 | No BBI tariff dataset |
| `concession` | 2 | `hk-bd-opendata-gfa` (Buildings Dept GFA), `hk-swd-elderly-senior-citizen-card-office` (unrelated) |
| `tunnel interchange` | 1 | Unrelated |
| `MTR interchange` | 1 | Unrelated |
| `fare` | 16 | Single-leg fare tables only (TD GTFS/XML/MDB/GeoJSON/KML, MTR CSVs, ferry CSVs) |
| `HKeMobility` | 25 | TDAS road traffic speed/journey time & unrelated PPR research CSVs |
| `citybus` / `KMB` / `NLB` | 2 / 1 / 3 | Static route/stop + realtime ETA APIs only |
| `fq=organization:hk-td` | 61 | Audited all 61 TD dataset IDs & titles — zero BBI/interchange-discount datasets |

*(50 unique packages inspected across keyword searches; all 61 `hk-td` packages enumerated. Google search confirmed TD's Annual Transport Digest 2026 cites 565 BBI schemes implemented by end-2025, but no corresponding machine-readable dataset is published on DATA.GOV.HK.)*

*(Note: `hk-td-tis_2-traffic-snapshot-images` includes CCTV images labeled e.g. "Tuen Mun Road Bus-Bus Interchange" — road camera snapshots only, not BBI rules.)*

---

## 3. Candidate Source Evidence Table

| # | Candidate source | URL | Licence / terms (verbatim summary) | Approval / key? | Format & live schema sample fields | Coverage (ops / schemes / pairs) | Update cadence | Rule model fit (8 fields) | Verdict & reason |
|---|---|---|---|---|---|---|---|---|---|
| 1 | **TD GTFS (EN/TC/SC)** (`hk-td-tis_11-pt-headway-en`) | `https://static.data.gov.hk/td/pt-headway-en/gtfs.zip` | **DATA.GOV.HK Terms:** free commercial & non-commercial browse, download, distribute, reproduce with attribution & compliance (`https://data.gov.hk/en/terms-and-conditions`). | No | ZIP (13,814,559 B). Files present: `agency.txt`, `calendar.txt`, `calendar_dates.txt`, `fare_attributes.txt`, `fare_rules.txt`, `frequencies.txt`, `routes.txt`, `stops.txt`, `stop_times.txt`, `trips.txt`. **`transfers.txt`: ABSENT. `feed_info.txt`: ABSENT.** `fare_attributes.txt` cols: `fare_id, price, currency_type, payment_method, transfers, agency_id`. **883,757 / 883,757 rows have `transfers=0`** and `payment_method=0`. `fare_rules.txt` cols: `fare_id, route_id, origin_id, destination_id`. | KMB, LWB, CTB, KMB+CTB, LWB+CTB, NLB, LRTFeeder, GMB, FERRY, TRAM (+ excluded XB, DB, PI, PTRAM). No MTR heavy/AEL/LRT-rail. **0 BBI rules.** | Biweekly (`DATA_LAST_UPDATED_DATE.csv`: `2026-12-21`) | **0 / 8** (single-leg stop-pair fares only; no `transfer_duration` or cross-route rules) | **Reject for BBI** (already Tier-A for static schedule/single-leg fares; lacks BBI data entirely) |
| 2 | **TD Routes & Fares XML** (`hk-td-tis_14-routes-fares-xml`) | `https://static.data.gov.hk/td/routes-fares-xml/` (42 resources) | **DATA.GOV.HK Terms** (commercial & non-commercial w/ attribution). | No | XML + delta CSVs (`COMPANY_CODE`, `ROUTE_*`, `RSTOP_*`, `STOP_*`, `FARE_*` for BUS/GMB/FERRY/PTRAM/TRAM). No BBI/interchange file. `ROUTE_BUS.xml` tags: `ROUTE_ID, COMPANY_CODE, ROUTE_NAME*, ROUTE_TYPE, SERVICE_MODE, SPECIAL_TYPE, JOURNEY_TIME, LOC_START_NAME*, LOC_END_NAME*, HYPERLINK_*, FULL_FARE, LAST_UPDATE_DATE`. `FARE_BUS.xml` / `FARE_GMB.xml` tags: `ROUTE_ID, ROUTE_SEQ, ON_SEQ, OFF_SEQ, PRICE, LAST_UPDATE_DATE`. `RSTOP_BUS.xml` tags: `ROUTE_ID, ROUTE_SEQ, STOP_SEQ, STOP_ID, STOP_PICK_DROP, STOP_NAME*, LAST_UPDATE_DATE`. `STOP_BUS.xml` tags: `STOP_ID, STOP_TYPE, X, Y, LAST_UPDATE_DATE`. | Franchised bus, GMB, ferry, tram, peak tram. **0 BBI rules.** | Periodic (`DATA_LAST_UPDATED_DATE.csv`: `2026-12-21`; CKAN `metadata_modified`: `2025-09-25`) | **0 / 8** (`HYPERLINK_*` points to operator web pages only) | **Reject for BBI** (Tier-A dataset, zero BBI fields) |
| 3 | **TD Routes & Fares MDB / GeoJSON / KML** (`tis_3`, `tis_23`, `tis_24`) | `https://static.data.gov.hk/td/routes-and-fares/`, `.../routes-fares-geojson/`, `.../routes-fares-kml/` | **DATA.GOV.HK Terms** (commercial & non-commercial w/ attribution). | No | Mirror exports of `tis_14` (42 MDB/CSV, 12 GeoJSON/CSDI API, 6 KML ZIP/CSV). `JSON_BUS.json` properties mirror `ROUTE_BUS.xml` (`routeId, companyCode, routeName*, journeyTime, locStartName*, ...`). No BBI/interchange table or field. | Same as #2. **0 BBI rules.** | Periodic | **0 / 8** | **Reject for BBI** (Tier-A mirror, zero BBI fields) |
| 4 | **TD Summary of Bus-Bus Interchange Schemes PDF** | `https://www.td.gov.hk/filemanager/en/content_274/20230701_Bus-bus%20Interchange%20Schemes.pdf` | **TD Important Notices (NOT DATA.GOV.HK):** `"Any reproduction, adaptation, distribution, dissemination or making available of such copyright materials to the public is strictly prohibited unless prior written authorisation is obtained from TD."` | **Yes** (prior written authorisation from TD) | Static PDF (HTTP 200, `40,013` bytes, `Last-Modified: Fri, 30 Jun 2023 16:04:05 GMT`). Not machine-readable. | High-level summary as of July 2023 (3.5 years stale vs 565 schemes in 2026 ATD). | Static / unmaintained (last modified Jun 2023) | **N/A** (summary PDF, not per-route rules) | **Reject** (non-Tier-A restrictive copyright + non-machine-readable + stale 2023 PDF) |
| 5 | **TD / HKeMobility APIs** (`hk-td-tis_28-traffic-data-tdas` + HKeMobility site) | `https://tdas-api.hkemobility.gov.hk/tdas/specification/TD_TDAS_API_Specifications.pdf` | DATA.GOV.HK Terms for TDAS traffic speed API (`"open data for free re-use for both commercial and non-commercial..."`). No open public API found for HKeMobility journey/BBI planner. | No (for TDAS); N/A (no public BBI API) | TDAS returns road forecast average traffic speed & driving journey time only. | Road traffic segments only; **0 public-transit BBI endpoints**. | Real-time (TDAS) | **0 / 8** | **Reject for BBI** (no BBI/fare API published) |
| 6 | **KMB / LWB Open API** (`hk-td-tis_21-etakmb`) | `https://data.etabus.gov.hk/v1/transport/kmb/...` (9 resources) | **DATA.GOV.HK Terms** (owner KMB/LWB, disseminated by TD). | No | JSON (`route`, `route-stop`, `stop`, `eta`, `stop-eta`, `route-eta`). Live `route/1/outbound/1` keys: `route, bound, service_type, orig_en/tc/sc, dest_en/tc/sc`. Zero fare or BBI endpoints. | KMB/LWB routes, stops, ETAs only. **0 BBI rules.** | Daily (~05:00 HKT) / real-time ETA | **0 / 8** | **Reject for BBI** (already Tier-A for static/ETA; no BBI endpoint) |
| 7 | **KMB Web BBI Tool & PDFs / GMB Scheme HTML** | `https://www.kmb.hk/interchange_bbi.html`, `https://kmb.hk/storage/en.scheme_greenminibus.html`, `https://www.kmb.hk/storage/files/Annex%20-%20Routes%20covered%20by%20new%20BBI%20networks2.pdf` | **Proprietary website** (`kmb.hk/disclaimer.html` disclaimer/no-warranty; no open-data licence granting commercial redistribution or automated scraping). | **Yes** (no open reuse licence) | Interactive HTML JS search widget / prose HTML / PDF annexes; not a documented open API. | KMB/LWB internal BBI + selected KMB↔GMB (e.g. routes 507, 621, 623, AMS HKI routes). | Unspecified | Human-readable descriptions (varies per PDF/page) | **Reject / Tier-B-unverified** (do NOT scrape; no open-data licence; requires permission/official feed) |
| 8 | **CTB Open API** (`ctb-eta-transport-realtime-eta`) | `https://rt.data.gov.hk/v2/transport/citybus/...` (5 resources) | **DATA.GOV.HK Terms** (owner Citybus Limited). | No | JSON (`company`, `route`, `stop`, `route-stop`, `eta`). Live `route/CTB/10` keys: `co, route, orig_tc/en/sc, dest_tc/en/sc, data_timestamp`. Zero fare or BBI endpoints. | CTB routes, stops, ETAs only. **0 BBI rules.** | Real-time / dynamic | **0 / 8** | **Reject for BBI** (already Tier-A for static/ETA; no BBI endpoint) |
| 9 | **CTB Customer Notices & Web App** | `https://mobile.citybus.com.hk/pdf/...`, `https://mobile.citybus.com.hk/nwp3/...` | **Proprietary operator website / app** (no open-data licence). | **Yes** (no open reuse licence) | Individual ad-hoc PDF customer notices (e.g. route-pair announcements) & mobile web route fare pages. | Ad-hoc announcements, not a consolidated machine-readable dataset. | Ad-hoc | Unstructured PDF | **Reject** (do NOT scrape; no open-data licence; non-machine-readable) |
| 10 | **NLB Open API** (`nlb-bus-nlb-bus-service-v2`) | `https://rt.data.gov.hk/v2/transport/nlb/...` (3 resources) | **DATA.GOV.HK Terms** (owner NLB). | No | JSON (`route.php?action=list`, `stop.php?action=list`, `estimatedArrivals`). Live route keys: `routeId, routeNo, routeName_c/s/e, overnightRoute, specialRoute`. Zero fare or BBI endpoints. | NLB routes, stops, ETAs only. **0 BBI rules.** | Real-time / dynamic | **0 / 8** | **Reject for BBI** (already Tier-A for static/ETA; no BBI endpoint) |
| 11 | **NLB Website** | `https://www.nlb.com.hk/bus-interchange` | Could not verify directly from VM (`SSL: CERTIFICATE_VERIFY_FAILED`); no open-data dataset on CKAN. | Unknown (no open-data licence verified) | Web page (not open API). | Unverified. | Unverified | N/A | **Reject** (unverified licence, no open-data feed, TLS chain issue in VM) |
| 12 | **MTR / AEL / LRT / MTR Bus Open CSVs** (`mtr-data-routes-fares-barrier-free-facilities`) | `https://opendata.mtr.com.hk/data/*.csv` (11 resources) | Listed on DATA.GOV.HK (open-data dissemination). *Caveat:* companion PDF doc `MTR_BUS_DataDictionary_v1.13.pdf` carries `"All rights reserved. Reproduction... not permitted without prior written consent"` notice on the PDF doc itself. | No (for CSVs on DATA.GOV.HK) | CSV headers inspected verbatim: `mtr_lines_fares.csv` (`SRC_STATION_*, DEST_STATION_*, OCT_*, SINGLE_*`), `light_rail_fares.csv` (`from_station_id, to_station_id, fare_octo_*, fare_single_*`), `airport_express_fares.csv` (`ST_FROM*, ST_TO*, OCT_*, SINGLE_*`), `mtr_bus_fares.csv` (`ROUTE_ID, FARE_OCTO_*, FARE_SINGLE_*, REFERENCE_ID`). **No interchange/concession CSV exists** among all 11 resources. | MTR heavy rail, AEL, LRT, MTR Bus single-mode fares only. **0 intermodal/BBI rules.** | Periodic (CKAN `metadata_modified`: `2026-12-18`) | **0 / 8** | **Reject for BBI** (already Tier-A for single-mode fares; zero interchange-discount files) |
| 13 | **MTR Interchange Discount Webpage & Leaflet** | `https://www.mtr.com.hk/en/customer/tickets/intermodal.html`, `https://www.mtr.com.hk/digitalleaflet/data/upload/ch/article/pdf/mtr-interchange-discount-leaflet.pdf` | **Proprietary operator website / leaflet** (not published on DATA.GOV.HK; no open-data reuse licence). Note: MTR website important notice page returned `"MTR Website Temporarily Not Available"` during check. | **Yes** (no open reuse licence) | HTML + PDF leaflet (describes HK$0.5 GMB↔MTR 90-min Octopus rule + designated bus/kaito routes). Not machine-readable. | MTR ↔ all GMB (flat HK$0.5) + designated franchised bus / kaito routes. | Ad-hoc / leaflet updates | Partial prose (station/route/discount/90-min window, not machine-readable) | **Reject / Tier-B-unverified** (do NOT scrape; no open-data licence) |
| 14 | **GMB Open API** (`hk-td-sm_7-real-time-arrival-data-of-gmb`) | `https://data.etagmb.gov.hk/...` (9 resources) | **DATA.GOV.HK Terms** (owner TD). | No | JSON (`route/{region}`, `route/{region}/{route_code}`, `stop/{stop_id}`, `route-stop/...`, `stop-route/...`, `eta/...`, `last-update/`). Live `route/HKI/1` keys: `route_id, region, route_code, description_tc/sc/en, directions, data_timestamp`. Zero fare or BBI fields. | GMB routes, stops, ETAs only. **0 BBI rules.** | Real-time / dynamic | **0 / 8** | **Reject for BBI** (already Tier-A for static/ETA; no BBI endpoint) |
| 15 | **Ferry Fare CSVs** (Sun Ferry, Star Ferry, HKKF [Tier B], Fortune [excluded], Tsui Wah, Chuen Kee, Peng Chau Kai To, TD licensed ferry CSV/XLSX) | Various URLs via CKAN `q=fare` | DATA.GOV.HK listings (HKKF remains Tier B deferred; Fortune excluded). | Varies | Point-to-point ferry fare tables only (CSV/XLSX). No BBI/interchange-discount tables. | Single ferry routes only. | Periodic | **0 / 8** | **Reject for BBI** (no interchange discounts published) |

---

## 4. What Exists vs What Is Missing

- **Already wired in repo (dormant hooks):**
  - DDL v2 (`pipeline/schema/ddl.sql`): `route.bbi_scheme_id`, `fare_stage.bbi_group` (preserved across ETL upserts; empty in live builds).
  - App router (`app/lib/routing/`): `RoutingGraph.lookupExplicitBbiDiscount` in-memory pair map + `ResolvedFare.bbiGroup` (not populated from SQLite; zero discounts guessed).
- **Verified gap:** HK operators run **565+ BBI schemes** (per TD Annual Transport Digest 2026) plus MTR↔GMB/bus intermodal discounts, **all** documented only via proprietary interactive web widgets, ad-hoc customer notice PDFs, or TD's stale July 2023 summary PDF — **zero** machine-readable Tier-A open datasets exist.

---

## 5. Options Analysis (STOP — Requires Doll Decision Before Any T18b)

Per T18a dispatch, **do NOT scrape, guess, or bump DDL v2 → v3** while zero Tier-A sources exist. Options for Doll:

| Option | Approach | Pros | Cons / Risks | Next Step if Chosen |
|---|---|---|---|---|
| **A (Recommended default)** | **Defer automated BBI discounts**; keep DDL v2 & dormant hooks intact | 100% Tier-A strict compliance; zero legal/scraping risk; zero maintenance burden; zero misleading stale fare quotes | Users see sum of single-leg adult fares (conservatively *upper-bound*) | Small optional UI/copy polish: ensure planner fare breakdown clearly states `"Excludes Octopus/BBI interchange discounts"` — then move directly to next roadmap phase |
| **B** | **Manually curated official-tariff subset** with strict provenance, expiry & manual refresh | Can cover high-impact commuter rules (e.g. MTR↔GMB HK$0.5 / 90m, major tunnel BBIs) | **Requires Doll legal/policy exception** (not pure Tier-A automated feed); high ongoing maintenance drift (fares/schemes change regularly); **strict rule:** per-row `source_url`, `effective_from`, `recheck_after` (e.g. 90d fail-closed expiry → no discount) + explicit `docs/LICENCES.md` amendment | Doll approves scope & exception → design T18b (DDL v3 `bbi_rule` table + validator + fail-closed expiry + router integration) |
| **C** | **Request open data / written approval** (DATA.GOV.HK / TD / KMB / CTB / MTR) | Long-term clean Tier-A solution if government publishes a machine-readable BBI feed (similar to GTFS/STN) | Slow external turnaround (months+); uncertain outcome | Doll submits open-data request citing TD ATD 2026 (565 schemes); pair with Option A in the meantime |

---

## 6. Verification Notes

- All checks performed read-only on `2026-12-26` (no scraping of BBI rule tables; only HTTP metadata/API key inspection/copyright notice checks).
- No files in `pipeline/source_register.yaml`, `pipeline/schema/ddl.sql`, `pipeline/etl/`, or `app/` were modified.

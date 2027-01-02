# Old-App / External Candidate Sources Audit (#28)

- **Audit date:** `2027-01-01`
- **Live DB reference:** `20261230T010258Z` (`schema_version=4`, `3,518` active routes)
- **Policy:** Strict licence-first classification. **Zero Tier-B ingestion performed in Batch 4.** Items marked `B` require explicit Doll sign-off before any ETL/runtime adoption.
- **Evidence docs:** [TRAM_FERRY_ETA_AUDIT.md](../../docs/TRAM_FERRY_ETA_AUDIT.md), [BBI_SOURCE_AUDIT.md](../../docs/BBI_SOURCE_AUDIT.md), [ROUTE_SHAPE_AUDIT.md](../../docs/ROUTE_SHAPE_AUDIT.md), [FERRY_NLB_FARE_VARIANT_AUDIT.md](../../docs/FERRY_NLB_FARE_VARIANT_AUDIT.md), [LICENCES.md](../../docs/LICENCES.md).

| Gap | Candidate Source | Licence Tier (A=implement / B=Doll decision) | Coverage |
|---|---|---|---|
| Bus & GMB route shapes | CSDI Portal downloadable FGDBs (`td_rcd_1638844988873_41214`, `td_rcd_1697082463580_57453`) | **A** (CSDI TNC cl. 3; attribution required) | `2,975 / 3,518` routes currently `csdi` in `20261230T010258Z` (`82` routes `>100m` error flagged for audit) |
| Rail, LRT & Ferry route shapes | `hkbus/route-waypoints` static JSONs (`mtr`, `lrt`, `ferry`) | **B** (GPL-2.0 repo, no CSDI provenance; Doll previously granted isolated DATA-3 exception for `72` rows) | `72 / 3,518` rows (`MTR 22/22`, `AEL 2/2`, `LRT 22/22`, `FERRY 26/104`); `TRAM`/`LRTFeeder`/`MTR_BUS` absent |
| Tram, missing Ferry & fallback route shapes | OpenStreetMap route relations (`route=tram/ferry/bus`) | **B** (ODbL 1.0 share-alike; must stay isolated from core SQLite) | Candidate coverage for `TRAM 12/12`, remaining `FERRY 78/104`, `MTR_BUS 58/58`, `LRTFeeder 35/35` |
| Ferry live ETA (Sun Ferry main & HKKF) | DATA.GOV.HK `sunferry-eta-eta`, `hkkf-hkkfdata-hkkf-eta-data` | **A** (DATA.GOV.HK Terms) | `16 / 104` directed `FERRY` routes (`Sun Ferry 8` + `HKKF 8` pier-guarded) |
| Ferry live ETA (Fortune Ferry & HK Water Taxi) | DATA.GOV.HK `ff-fortune-schedule2`, `ff-watertaxi-schedule2` | **A** (listed Tier A, currently blocked: Cloudflare HTTP `403` / legacy `502`; no WAF bypass) | `0 / 15` directed routes (`gap_cloudflare_403_fortune_watertaxi`) |
| Ferry live ETA (Sun Ferry inter-island) | DATA.GOV.HK `sunferry-eta-eta` (missing route codes; spec PDF HTTP `404`) | **A** (spec gap; no guessing) | `0 / 6` inter-island directed routes (`7000008`, `7000009`, `7000010`, `7015`) |
| Ferry live ETA (Star Ferry & kaito) | None published on DATA.GOV.HK (`starferry` has static tables only) | **B / None** (`audited-none`; no open API) | `0 / 67` remaining directed routes (`4` Star Ferry + `63` other/kaito; fail-closed Static Only) |
| Ferry variant fares (`ORD`/`FAST`/`DELUXE`/`UPPER`/`LOWER`) | Operator official pages (`sunferry.com.hk`, `hkkf.com.hk`, `starferry.com.hk`, TD `service_details`) | **A / Isolated supplement** (T25d `ferry_variant` table only; core tables untouched) | `16 / 104` directed routes (`66` rows active; `12` Star Ferry `7030` rows gated for `2027-01-25`) |
| Ferry variant gaps (unseeded kaito / licensed routes) | `hkferry.fandom.com` MediaWiki API | **B** (CC BY-SA 3.0; requires `rev_id` + isolated table + Doll decision for expansion) | Gap-filler only; not expanded in Batch 4 |
| BBI interchange discounts | KMB/CTB web JSONs (`BBI_route*.js`, `concessionApi`) + `hkbus.fandom` / `hkrail.fandom` | **B** (`B_bbi_exception`, isolated `bbi_rule` table only; `0` Tier-A feeds exist on DATA.GOV.HK) | `90,597` rows in live v4 DB (`20261230T010258Z`); NLB internal / Ferry / kaito / non-AMS GMB excluded |
| Single-bound GTFS fare exceptions | `data.hkbus.app/routeFareList.json` (community aggregator) | **B** (no open government licence; do NOT ingest without Doll decision) | Potential match for `256` single-bound routes & `no_rule` routes (`td_gtfs_fares` stays fail-closed) |
| HK Tramways live ETA | `api.hktramways.com/api/v1/tram-eta/...` | **B** (`B_eta_exception` isolated under Doll `seq 66`; no hardcoded keys) | `117 / 117` poles (`100%`) |
| MTR / LRT / AEL / MTR_BUS headway / frequency | MTR Open Data (`opendata.mtr.com.hk`) vs operator web/PDF timetables | **A** (open CSVs currently lack frequency tables) / **B** (scraping web/PDF prohibited) | `0 / 22` MTR, `0 / 22` LRT, `0 / 2` AEL, `0 / 58` MTR_BUS in DB `frequency`; layered wait uses fallback table |
| Pedestrian network & stop elevation | CSDI 3D Pedestrian Network / 3D Indoor (`landsd_rcd_1637222018065_52265`, `1742809197336_78665`) + LandsD DTM | **A** (CSDI TNC cl. 3; no Map API calls) | `24,009` `walk_penalty`, `24,865` `stop_elevation`, `687` `mtr_exit` rows in v4 |

# HopHK — Data Sources & Licences

> **Status:** Initial register (T1). Verify any updated terms before public release.

| Source / Dataset | Licence / Terms | Attribution Required | Share-Alike / Notes |
| --- | --- | --- | --- |
| **DATA.GOV.HK** (TD GTFS, KMB/LWB, CTB, GMB, MTR/AEL/LRT/MTR Bus) | [Terms and Conditions of Use (DATA.GOV.HK)](https://data.gov.hk/en/terms-and-conditions) | Yes — acknowledge Government of the Hong Kong Special Administrative Region / DATA.GOV.HK and respective operators where applicable. | Tier `A` (open government data, no approval key required). Non-exclusive, royalty-free use for commercial and non-commercial purposes. |
| **OpenStreetMap** (future basemap / walking graph) | [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/) | Yes — `© OpenStreetMap contributors`. | Share-alike applies to **Derived Databases** (keep OSM-derived layers separate or release derived database under ODbL). |
| **CC BY-SA** (if any third-party reference dataset is introduced) | [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) | Yes — credit author, link licence, indicate changes. | Share-alike applies to adapted material; do not mix into non-compatible bundles without explicit review. |
| **CSDI Portal / LandsD** (3D Indoor Network WFS `PedRouteRelTerminalPoly`, iGeoCom, Location Search API `www.map.gov.hk/gs/api/v1.0.0/locationSearch`) | [CSDI Terms and Conditions](https://portal.csdi.gov.hk/csdi-webpage/doc/TNC) / [DATA.GOV.HK Terms](https://data.gov.hk/en/terms-and-conditions) | Yes — acknowledge Government of the HKSAR and the CSDI Portal / Lands Department. | Tier `A` (commercial and non-commercial use with attribution; WFS GeoJSON coords and Location Search JSON require no Map API tile logo). Do not invoke Location Search with large volume in a short period. `PedRouteRelTerminalPoly` centroids are station points only, not exit-level. |
| **DPO Address Lookup Service (ALS)** (`www.als.gov.hk/lookup`, dataset `hk-dpo-als_01-als`) | [DATA.GOV.HK Terms and Conditions of Use](https://data.gov.hk/en/terms-and-conditions) | Yes — Address Lookup Service, Digital Policy Office (DATA.GOV.HK). | Tier `A` (no API key or individual approval). Native WGS84 + HK1980 Grid + bilingual structured address. Debounced, cached client queries only; query text only leaves device. |
| **TD Special Traffic News (2nd Gen)** (`www.td.gov.hk/{en,tc}/special_news/trafficnews.xml`, dataset `hk-td-tis_19-special-traffic-news-v2`) | [DATA.GOV.HK Terms and Conditions of Use](https://data.gov.hk/en/terms-and-conditions) | Yes — Transport Department (DATA.GOV.HK). | Tier `A` (no API key or approval). Bilingual XML; 2-min cache, fetch on planner open/plan only. No separate official Tier-A MTR status feed exists on DATA.GOV.HK; rail notices come strictly from TD STN + existing `mtr_next_train` `isdelay`/`status`. |
| **TD GTFS Ferry (Option A)** (`agency_id=FERRY`, 58 routes) | [DATA.GOV.HK Terms](https://data.gov.hk/en/terms-and-conditions) | Yes — HKSARG / Transport Department. | Approved static-only (`has_eta=0`) under Tier `A` TD GTFS licence. NO HKKF or Fortune Ferry API/ETA adapters. |
| **HKKF Open Data** (`hkkfeta.com/opendata/`) | Verify HKKF terms before enabling in production | Pending T1 verification. | Tier `B` — ETA adapter excluded in P1a. |
| **Fortune Ferry** | Unverified / excluded | N/A | API/ETA excluded in P1a. |
| **HK Tramways ETA** | Not open / requires approval | N/A | Static schedule via TD GTFS only (`has_eta=0`); ETA marked `B` / excluded. |

## Policy
- Only Tier `A` sources may be included in automated P1a builds.
- Tier `B` (approval/key required) and `excluded` sources are blocked by validation gates.
- `source_provenance` rows in the published SQLite database record `licence_tier`, `licence_url`, `checked_at`, `fetched_at`, and `raw_sha256`.

# HopHK — Data Sources & Licences

> **Status:** Initial register (T1). Verify any updated terms before public release.

| Source / Dataset | Licence / Terms | Attribution Required | Share-Alike / Notes |
| --- | --- | --- | --- |
| **DATA.GOV.HK** (TD GTFS, KMB/LWB, CTB, GMB, MTR/AEL/LRT/MTR Bus) | [Terms and Conditions of Use (DATA.GOV.HK)](https://data.gov.hk/en/terms-and-conditions) | Yes — acknowledge Government of the Hong Kong Special Administrative Region / DATA.GOV.HK and respective operators where applicable. | Tier `A` (open government data, no approval key required). Non-exclusive, royalty-free use for commercial and non-commercial purposes. |
| **OpenStreetMap** (future basemap / walking graph) | [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/) | Yes — `© OpenStreetMap contributors`. | Share-alike applies to **Derived Databases** (keep OSM-derived layers separate or release derived database under ODbL). |
| **CC BY-SA** (if any third-party reference dataset is introduced) | [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) | Yes — credit author, link licence, indicate changes. | Share-alike applies to adapted material; do not mix into non-compatible bundles without explicit review. |
| **HKKF Open Data** (`hkkfeta.com/opendata/`) | Verify HKKF terms before enabling in production | Pending T1 verification. | Classified in `pipeline/source_register.yaml` as `A` only if open terms require no approval; otherwise `B`. |
| **Fortune Ferry** | Unverified / excluded | N/A | Marked `excluded` in P1a. |
| **HK Tramways ETA** | Not open / requires approval | N/A | Static schedule via TD GTFS only (if coverage verified); ETA marked `B` / excluded. |

## Policy
- Only Tier `A` sources may be included in automated P1a builds.
- Tier `B` (approval/key required) and `excluded` sources are blocked by validation gates.
- `source_provenance` rows in the published SQLite database record `licence_tier`, `licence_url`, `checked_at`, `fetched_at`, and `raw_sha256`.

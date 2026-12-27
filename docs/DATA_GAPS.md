# HopHK Transit — Data-Gap Maintenance Tracker (Item 10)

- **Audit date:** `2026-12-27`
- **Live DB audited:** `20261227T111112Z` (`schema_version=3`)
- **Policy:** Strict Tier A only (`licence_tier == "A"`) for core tables. No scraping, no WAF bypass, no LandsD Map API, and **no early application of future-dated changes**.

---

## 1. Ferry ETA Coverage Matrix (`104` directed routes / `58` unique `route_code`s)

In live DB `20261227T111112Z`, all `104` directed `FERRY` routes store `route_stop.has_eta = 0` (static TD GTFS core). Live ETA is overlaid client-side by verified Tier-A adapters in `app/lib/eta/tram_ferry_mappings.dart`.

| Operator / Group | Directed Routes | Route Codes | Live ETA Source | Status (`2026-12-27`) |
|---|---:|---|---|---|
| **Sun Ferry (Main & Harbour)** | `8 / 104` | `7005:O/I`, `7006:O/I`, `7019:O/I`, `7020:O/I` | `sunferry-eta-eta` (Tier A JSON) | **Covered** (`CECC`/`CCCE`, `CEMW`/`MWCE`, `NPHH`/`HHNP`, `NPKC`/`KCNP`) |
| **HKKF (Outlying Islands)** | `8 / 104` | `7007:O/I`, `7008:O/I`, `7009:O/I`, `7014:O/I` (pier-guarded) | `hkkf-hkkfdata-hkkf-eta-data` (Tier A JSON) | **Covered** (routes `1..4`; `7014` restricted to Peng Chau ↔ Hei Ling Chau) |
| **Fortune Ferry & HK Water Taxi** | subset of remaining `88` | `7019`/`7020` excluded (Sun Ferry); e.g. `7021`, `7022`, `7023`, `7056`, `7059`, `7000037`–`7000040`, etc. | `ff-fortune-schedule2`, `ff-watertaxi-schedule2` (listed on DATA.GOV.HK) | **`gap` (blocked)** — re-checked `2026-12-27`: `hongkongwatertaxi.com.hk/eta/?route=NTCL` returns **HTTP 403 Forbidden** (Cloudflare); legacy `fortuneferry.com.hk/eta/` returns **HTTP 502 Bad Gateway**. No WAF bypass / scraping. |
| **Sun Ferry Inter-Island** | `6 / 104` | `7000008:O/I`, `7000009:O`, `7000010:O`, `7015:O/I` | `sunferry-eta-eta` (inter-island codes missing from spec) | **`gap`** — CKAN `package_show?id=sunferry-eta-eta` still exposes only the generic `?route=<routecode>` JSON template without inter-island codes. |
| **Star Ferry** | `4 / 104` | `7030:O/I`, `7031:O/I` | `starferry-starferry-ferry-service-timetables-and-fare-tables-of-star-ferry` | **`audited-none`** — re-checked `2026-12-27` via CKAN: static timetables and fare tables only; no live ETA dataset exists. |
| **Other licensed / DB / Park Island / Kaito routes** | remaining | `7000003`–`7000006`, `7000013`, `7000014`, `7000016`, `7000020`, `7000023`, `7000025`, `7000027`–`7000031`, `7000036`, `7001`, `7003`, `7004`, `7010`, `7016`–`7018`, `7025`–`7027`, `7032`, `7035`, `7036`, `7041`, `7051`–`7053`, `7055`, `7057`, `7058` | TD GTFS static only | **`audited-none`** — no open Tier-A live ETA dataset on DATA.GOV.HK (`package_search?q=ferry+eta` returned 6 packages total, covering only Fortune, Water Taxi, Sun Ferry, and HKKF). |

**Summary:** `16 / 104` directed routes covered by verified Tier-A live ETA; `88 / 104` remain static-only (`gap` or `audited-none`).

---

## 2. BBI Gaps & Live v3 DB Finding

- **Live v3 DB (`20261227T111112Z`) observation:**
  - `bbi_source_meta`: `0` rows
  - `bbi_text`: `0` rows
  - `bbi_rule`: `0` rows
  - Zero `bbi` entries in `build_meta` and zero `B_bbi_exception` entries in `source_provenance`.
  - Root cause: `B_bbi_exception` sources are isolated and never allowed to block core Tier-A publishing; the live `publish_data.yml` run `52099573489` published without populated BBI rows.
- **Documented unresolved BBI gaps** (per `docs/BBI_SOURCE_AUDIT.md`, `docs/STATE.md`):
  - **No official Tier-A machine-readable BBI feed** exists on DATA.GOV.HK.
  - **Excluded / blocked schemes (fail-closed):** NLB internal, non-AMS GMB, MTR↔bus/AEL, kaito, Ferry.
  - **Unresolved dry-run rows (`T19c`):** `262` unresolved stop names and `447` ambiguous KMB legacy codes remain fail-closed rather than guessed.
- **Fixes applied in Item 10:** **None.** No new verified Tier-A open BBI source exists.

---

## 3. Dated / Scheduled Items (NOT Applied Early)

| Item | Target Date | Current State (`2026-12-27`) | Verification |
|---|---|---|---|
| **Star Ferry fare increase (`7030`)** | `2027-01-25` | **`SCHEDULED (not applied before 2027-01-25)`** | Verified in `pipeline/data/ferry_variant_seed.json` (`gaps` + `notes`): active fares remain eff. `2023-04-03` (`UPPER $5.0/$6.5`, `LOWER $4.0/$5.6`). Approved `2027-01-25` fares (`UPPER $6.0/$8.3`, `LOWER $4.8/$7.2`) are flagged as text notes only with no auto-switch. |
| **KMB `76A:O:1` allowlist expiry review** | `2027-01-26` | **`SCHEDULED (review on/after 2027-01-26)`** | Verified in `pipeline/tests/test_t10b_fix9_kmb_allowlist.py`: expiring allowlist covers only deleted stop `A5CCD492A487E458` + resulting `gap_seq`, with `recheck_after == "2027-01-26"`; automatically reverts to unexpected after that date to force a live recheck. |

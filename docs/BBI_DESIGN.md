# HopHK Transit — BBI Automation Design (`T19a` / DDL v3)

- **Status:** Design locked for `T19a` (`seq 45`, Doll Option 2 policy exception `seq 41/42`).
- **Scope boundary:** Core tables (`route`, `stop`, `route_stop`, `fare_stage`, `fare_matrix`, schedules, ETAs, place search, disruptions) stay **strict Tier-A only**. Non-Tier-A BBI exceptions (`licence_tier: B_bbi_exception`) are isolated **strictly** to the `bbi_rule` table.
- **Forbidden:** NO Puppeteer/headless browser scraping, NO hardcoded mobile-app keys (e.g. `m4.kmb.hk`), NO third-party `hkbus.app` scrapes.

---

## 1. Live-Verified Source Schemas (`2026-12-26`)

| Source ID | Endpoint | Status & Size | Format & Exact Schema Fields | Notes / Live Quirks |
|---|---|---|---|---|
| `kmb_bbi_f1` | `https://www.kmb.hk/storage/BBI_routeF1.js` | HTTP `200`, `14.28 MB`, 762 routes, 47,642 records (`Last-Modified: Fri, 25 Dec 2026 19:00:05 GMT`) | Pure JSON dict keyed by `route_code`: `{Result, Message, bus_arr:[{dest}], Records:[{sec_routeno, sec_dest, xchange, validity, detail, discount_max, success_cnt, spec_remark_eng, spec_remark_chi}]}` | Forward/outbound (`bound = 'O'`). `discount_max` 100% matched 4 patterns: `減 $N` (42,393), `免費` (3,250), `兩程合共 $N` (1,465), `付 $N` (534). `validity`: `^=30m`, `#=60m`, `*=90m`, `@=120m`, `''=150m`. `success_cnt`: `'1'|'2'|'3'`. `xchange`: stop code `(YT562)` (18,364), `任何能接駁第二程路線的巴士站` (27,091), or name-only (2,187). |
| `kmb_bbi_b1` | `https://www.kmb.hk/storage/BBI_routeB1.js` | HTTP `200`, `18.18 MB`, 762 routes (`Last-Modified: Fri, 25 Dec 2026 19:00:06 GMT`) | Identical schema to `kmb_bbi_f1` | Backward/inbound (`bound = 'I'`). |
| `ctb_bbi_en` / `ctb_bbi_tc` | `https://www.citybus.com.hk/concessionApi/public/bbi/api/v1/scheme/{en,tc}/{scheme_id}` | HTTP `200` on scheme IDs `2, 3, 4, 10, 20` (JSON array; `/scheme/en/` list endpoint returns `404`; ID `1` returns `[]`) | Array of `{sort_seq, second_sort_seq, packageDesc, firstProvider, firstRoute, firstBound ('F'|'B'), firstDirection, secondProvider, secondRoute, secondBound ('F'|'B'), secondDirection, stopName, discount, discountAmount:{adult,child,senior}, totalFare:{adult,child,senior}, timeLimit, remark, ...}` | **Live quirk:** Citybus aggressively resets connections (`Errno 104: Connection reset by peer`) after rapid sequential requests. Live fetcher **must** throttle (≥1.0s delay + exponential backoff + max retries) and degrade gracefully without blocking core Tier-A publish. Discount codes: `FF`→`free`, `L2`→`free`, `L1`→`pay_difference`, `FR`→`fixed_off` (`discountAmount.adult`), `TF`→`combined_cap` (`totalFare.adult`). Unknown code → quarantine. |
| `hkbus_fandom_bbi` | `https://hkbus.fandom.com/api.php` | HTTP `200`, `siteinfo.rightsinfo.text = "CC-BY-SA"` (`香港巴士大典`, `https://www.fandom.com/licensing`) | MediaWiki API `action=query&prop=revisions&rvprop=ids|timestamp|content&rvslots=main`. Gap pages: `八達通轉乘優惠列表/{港島,九龍,新界}` + templates (`模板:九巴與香港電車轉乘優惠計劃` `revid=2625507`, `模板:九巴與進智公交轉乘優惠計劃` `revid=2625504`). Note: `港鐵轉乘優惠` and `八達通轉乘優惠列表/大嶼山` do **not** exist on `hkbus.fandom.com`. | Pages carry explicit red warning banner `"以下轉乘優惠資料尚未完成更新"`. Secondary gap-filler only; CC BY-SA attribution + `rev_id` + 90d fail-closed `recheck_after`. Unparseable/template-only/rowspan-ambiguous rows quarantined cleanly. |
| `hkrail_fandom_bbi` | `https://hkrail.fandom.com/api.php` | HTTP `200`, `siteinfo.rightsinfo.text = "CC-BY-SA"` (`香港鐵路大典`, `https://www.fandom.com/licensing`) | MediaWiki API `action=query&prop=revisions&rvprop=ids|timestamp|content&rvslots=main`. Verified pages: `港鐵轉乘優惠` (`revid=194130`, `2026-09-07T12:48:42Z`, 5,258 chars), `輕鐵轉車票` (`revid=142913`, `2022-06-06T14:41:44Z`, 2,080 chars). Confirms MTR↔GMB `$0.5` (`2023-11-05` to `2028-06`, JoyYou eligible), excludes `LRT`/`AEL` stations. | Secondary gap-filler only; CC BY-SA attribution + `rev_id` + 90d fail-closed `recheck_after`. Cross-operator MTR↔bus wiki rows without explicit sponsor/`discount_order` are **quarantined** (`unknown_discount_order`). |

---

## 1b. All-Operator BBI Coverage Matrix (Doll Amendment `seq 46`, Audit Date `2026-12-26`)

> Status values: `implemented` (parser + fixture/loader wired & tested in `pipeline/etl/bbi.py`), `gap` (scheme exists officially but machine-readable parser/feed not yet wired — tracked explicitly, never faked), `audited-none` (audited official sites & wikis; no general interchange discount scheme exists).

| Operator / Cross-Op Pair | Scheme Exists? | Primary Official Source (Reference URL) | Secondary Fandom Source (URL + `revid`) | `discount_order` | Status | Audit Date & Notes |
| --- | --- | --- | --- | --- | --- | --- |
| **KMB** (internal + LWB) | Yes | [`BBI_routeF1.js`](https://www.kmb.hk/storage/BBI_routeF1.js) / [`BBI_routeB1.js`](https://www.kmb.hk/storage/BBI_routeB1.js) (`kmb_bbi_f1`/`b1`) | `hkbus.fandom.com` `八達通轉乘優惠列表/{九龍,新界}` | `before_concession` | `implemented` | `2026-12-26`: HTTP 200 pure JSON (`14.28 MB` / `18.18 MB`, 762 routes, 47,642 F1 recs). Primary `operator_web` overrides wiki. |
| **LWB** (internal + KMB) | Yes | [`BBI_routeF1.js`](https://www.kmb.hk/storage/BBI_routeF1.js) / [`BBI_routeB1.js`](https://www.kmb.hk/storage/BBI_routeB1.js) (`_infer_kmb_operator`) | `hkbus.fandom.com` `八達通轉乘優惠列表/新界` | `before_concession` | `implemented` | `2026-12-26`: `A`/`E`/`NA`/`R`/`S` (excl. `S1`) tagged `LWB` inside KMB JSON. |
| **CTB** (internal + NWFB merged) | Yes | [`concessionApi/.../scheme/{en,tc}/{id}`](https://www.citybus.com.hk/concessionApi/public/bbi/api/v1/scheme/en/20) (`ctb_bbi_en`/`tc`) | `hkbus.fandom.com` `八達通轉乘優惠列表/港島` | `before_concession` | `implemented` | `2026-12-26`: IDs `2,3,4,10,20` HTTP 200; live `Errno 104` resets require throttle + backoff + non-blocking degrade. |
| **NLB** (internal, e.g. Lantau South `total_cap`) | Yes | [`nlb.com.hk/.../octopus-interchange-discount`](https://www.nlb.com.hk/tc/passenger-information/octopus-interchange-discount), news `/tc/news/616` | None (`八達通轉乘優惠列表/大嶼山` missing on `hkbus.fandom.com`) | `before_concession` | `gap` | `2026-12-26`: Official HTML only (no CKAN/JSON API; VM hit `SSL: CERTIFICATE_VERIFY_FAILED`). Reference-only, not actively scraped. |
| **NLB ↔ LWB / CTB** (e.g. `E31..E43 ↔ 3M/11/23`, `B6 ↔ 3M/11/23/34`) | Yes | [`nlb.com.hk/.../octopus-interchange-discount`](https://www.nlb.com.hk/tc/passenger-information/octopus-interchange-discount) | `hkrail_fandom_bbi` fixture sample / `hkbus.fandom.com` gaps | `before_concession` | `implemented` *(sample fixture; live HTML `gap`)* | `2026-12-26`: Parser + sample fixture covers `NLB↔LWB`; live NLB HTML scraper deferred (SSL/HTML fragility). |
| **NLB ↔ MTR** (Tung Chung `37/37H/37M/38/38X/N38 ↔ MTR`, `$1.0`) | Yes | [`mtr.com.hk/.../intermodal.html`](https://www.mtr.com.hk/en/customer/tickets/intermodal.html) & `nlb.com.hk` | `hkrail.fandom.com` `港鐵轉乘優惠` (`revid=194130`) | `after_concession` (MTR-offered) / `unknown` if sponsor unverified | `gap` | `2026-12-26`: Unverified sponsor rows from wiki quarantined as `unknown_discount_order`. |
| **MTR ↔ GMB** (all GMB, `$0.5`, 90m, `2023-11-05`–`2028-06`) | Yes | [`mtr.com.hk/.../intermodal.html`](https://www.mtr.com.hk/en/customer/tickets/intermodal.html) (leaflet PDF) | `hkrail.fandom.com` `港鐵轉乘優惠` (`revid=194130`, `2026-09-07`) | `after_concession` | `implemented` *(wiki sample + ETL)* | `2026-12-26`: Live wiki confirms JoyYou (`樂悠咭`) eligible for `$0.5`; excludes `LRT`/`AEL` stations. |
| **MTR ↔ KMB / CTB** (designated franchised bus) | Yes | [`mtr.com.hk/.../intermodal.html`](https://www.mtr.com.hk/en/customer/tickets/intermodal.html) | `hkrail.fandom.com` `港鐵轉乘優惠` (`revid=194130`) | `after_concession` *(if MTR-offered)* / `before_concession` *(if bus-offered)*; else **quarantine** | `gap` | `2026-12-26`: Rows lacking explicit sponsor/`discount_order` fail-closed as `unknown_discount_order`. |
| **MTR ↔ LRT** (Tuen Ma Line ↔ Light Rail free interchange) | Yes | [`mtr.com.hk/.../lt_bus_index.html`](https://www.mtr.com.hk/en/customer/services/lt_bus_index.html), [`2021may_lr_leaflet.pdf`](https://www.mtr.com.hk/archive/ch/pdf/2021may_lr_leaflet.pdf) | `hkrail.fandom.com` `輕鐵轉車票` (`revid=142913`) | `after_concession` | `implemented` *(wiki sample + ETL)* | `2026-12-26`: MTR-operated feeder/rail interchange (`free`); live HTML/PDF not scraped. |
| **MTR ↔ MTR_BUS** (`LRTFeeder`, free interchange) | Yes | [`mtr.com.hk/.../lt_bus_index.html`](https://www.mtr.com.hk/en/customer/services/lt_bus_index.html) | `hkrail.fandom.com` `港鐵轉乘優惠` (`revid=194130`) / `輕鐵轉車票` (`revid=142913`) | `after_concession` | `implemented` *(wiki sample + ETL)* | `2026-12-26`: MTR Bus (`LRTFeeder`) free interchange with Tuen Ma Line & Light Rail. |
| **LRT ↔ MTR_BUS** (`LRTFeeder`, free interchange) | Yes | [`mtr.com.hk/.../lt_bus_index.html`](https://www.mtr.com.hk/en/customer/services/lt_bus_index.html) | `hkrail.fandom.com` `輕鐵轉車票` (`revid=142913`) | `after_concession` | `implemented` *(wiki sample + ETL)* | `2026-12-26`: Free Octopus feeder transfer (no paper ticket). |
| **AEL ↔ MTR** (free MTR connecting journey on Octopus) | Yes | [`mtr.com.hk/.../complom_connections.html`](https://www.mtr.com.hk/en/customer/services/complom_connections.html) (`ael-joyyou.html`) | `hkrail.fandom.com` `港鐵轉乘優惠` (`revid=194130`) | `after_concession` *(note: AEL excluded from JoyYou)* | `gap` | `2026-12-26`: Same Octopus, ≤9 non-transit txns; AEL itself is excluded from JoyYou `$2/20%` (`T18b`). |
| **GMB** (internal / `data.etagmb.gov.hk`) | No *(API has zero BBI fields)* | [`data.etagmb.gov.hk`](https://data.etagmb.gov.hk/route) (static/ETA only) | Covered via cross-op `MTR↔GMB` & `KMB/LWB↔GMB` | N/A | `gap` | `2026-12-26`: Some operator-specific GMB↔GMB schemes exist offline, no open feed verified. |
| **KMB/LWB ↔ GMB** (designated schemes) | Yes | [`kmb.hk/storage/en.scheme_greenminibus.html`](https://www.kmb.hk/storage/en.scheme_greenminibus.html) | `hkbus.fandom.com` `模板:九巴與進智公交轉乘優惠計劃` (`revid=2625504`, `2026-11-03`) | `before_concession` | `gap` | `2026-12-26`: HTML/template reference verified; not scraped live in `T19a`. |
| **KMB ↔ TRAM** (designated cross-harbour ↔ HK Tramways, free tram) | Yes | [`hktramways.com/.../service-updates-detail/105`](https://www.hktramways.com/en/service-updates-detail/105) & [Press Release PDF](https://www.hktramways.com/media/files/press-releases/KMB%20Tram%20Interchange%20Scheme%20Press%20Release%20-%20Chi.pdf) | `hkbus.fandom.com` `模板:九巴與香港電車轉乘優惠計劃` (`revid=2625507`, `2026-11-03`) | `before_concession` *(adult Octopus only; **NOT eligible for JoyYou $2/20%**)* | `implemented` *(wiki sample + ETL)* | `2026-12-26`: 180m KMB→Tram, 60m Tram→KMB; tram fare waived (`free`). JoyYou exclusion flagged in `raw_discount_text`. |
| **TRAM** (internal Tram ↔ Tram) | No | [`hktramways.com`](https://www.hktramways.com/) | None | N/A | `audited-none` | `2026-12-26`: No internal tram-to-tram interchange discount exists. |
| **FERRY** (TD GTFS major ferries: Sun Ferry, Star Ferry, etc.) & **FERRY ↔ BUS/MTR/GMB** | No *(major GTFS ferries)* | [`sunferry.com.hk`](https://www.sunferry.com.hk/), [`starferry.com.hk`](https://www.starferry.com.hk/) | None | N/A | `audited-none` *(kaito caveat: `gap`)* | `2026-12-26`: Major TD GTFS ferries offer only passes/group tickets & JoyYou `$2/20%` fare table — zero BBI interchange discounts. Caveat: MTR↔designated kaito (`Aberdeen–Ap Lei Chau`, `$0.5`) appears on `intermodal.html` outside major TD GTFS ferry scope (`gap`). |
| **Park Island (`PI`)** | Excluded | N/A (`NLB↔PI` excluded agency) | N/A | N/A | `audited-none` *(out-of-scope agency)* | `2026-12-26`: `PI` is excluded in `source_register.yaml` (`gtfs_excluded_agencies`). |


---

## 2. DDL v3 Schema (`bbi_rule`)

`pipeline/schema/ddl.sql` bumps `PRAGMA user_version = 3` and adds:

```sql
CREATE TABLE IF NOT EXISTS bbi_rule (
    rule_id TEXT PRIMARY KEY,
    scheme_id TEXT,
    from_op TEXT NOT NULL,
    from_route TEXT NOT NULL,
    from_bound TEXT,                  -- 'O', 'I', or NULL (either/unspecified)
    to_op TEXT NOT NULL,
    to_route TEXT NOT NULL,
    to_bound TEXT,                    -- 'O', 'I', or NULL (either/unspecified)
    interchange_stop_uid TEXT,        -- nullable; set when exact pole resolved
    interchange_group_id TEXT,        -- nullable; set when stop_group resolved
    interchange_name TEXT,            -- display/raw interchange stop name
    match_method TEXT NOT NULL,       -- 'exact_stop_code' | 'stop_group' | 'route_name_match' | 'legacy_code_map' | 'name_match' | 'any_stop' | 'unresolved_name'
    window_min INTEGER NOT NULL,      -- minutes from first-leg tap-on
    discount_type TEXT NOT NULL CHECK (
        discount_type IN ('free', 'fixed_off', 'second_cap', 'combined_cap', 'pay_difference', 'rebate')
    ),
    amount_cents INTEGER,             -- NULL for 'free'/'pay_difference'; required integer >= 0 otherwise
    discount_order TEXT NOT NULL CHECK (
        discount_order IN ('before_concession', 'after_concession')
    ),
    adult_octopus_only INTEGER NOT NULL DEFAULT 1,
    max_successive INTEGER NOT NULL DEFAULT 1,
    source_id TEXT NOT NULL,
    confidence TEXT NOT NULL CHECK (confidence IN ('operator_web', 'community_wiki')),
    source_url TEXT,
    rev_id TEXT,                      -- e.g. HTTP Last-Modified / MediaWiki revid
    raw_discount_text TEXT NOT NULL,  -- audit trail verbatim string
    fetched_at TEXT NOT NULL,         -- ISO-8601 UTC
    effective_from TEXT,              -- ISO-8601 date YYYY-MM-DD (nullable)
    effective_to TEXT,                -- ISO-8601 date YYYY-MM-DD (nullable)
    recheck_after TEXT NOT NULL       -- ISO-8601 date YYYY-MM-DD; fail-closed expiry
);
```

- `recheck_after` defaults:
  - `operator_web` (`kmb_bbi_*`, `ctb_bbi_*`): `fetched_at + 30 days`
  - `community_wiki` (`hkbus_fandom_bbi`): `fetched_at + 90 days`

---

## 3. Matching Semantics (Contract for `T19b` Router Integration)

1. **Window anchor:** `window_min` is measured from **first-leg tap-on (leg start time)** to second-leg tap-on — **not** alighting time.
2. **Same-route exclusion:** Do **not** apply BBI when `from_op == to_op && from_route == to_route` unless an explicit opposite-bound same-route rule (`from_bound != to_bound`, e.g. CTB `A10 F→B`) is present in `bbi_rule`.
3. **Max successive BBI:** Cap consecutive BBI applications at `min(rule.max_successive, 3)` per journey (no unlimited chaining).
4. **Payment assumption:** Default `adult_octopus_only = 1`. UI must clearly note *"Assumes same Octopus / eligible e-payment with no intervening transit rides."*
5. **Direction / bound:** Match `'O'`/`'I'` explicitly when non-null (`KMB F1 -> 'O'`, `KMB B1 -> 'I'`, `CTB F -> 'O'`, `CTB B -> 'I'`). A `NULL` bound matches either direction only when the source explicitly marks bidirectional/unspecified.
6. **Interchange location:**
   - `exact_stop_code`: matches exact pole `interchange_stop_uid` (e.g. KMB `(YT562)` → `KMB:YT562` or stop code suffix).
   - `stop_group`: matches any pole in `interchange_group_id`.
   - `route_name_match`: deterministic single-pole match produced by `_match_route_poles()` in `pipeline/etl/bbi.py` against canonical stops of `(from_op, from_route, eff_bound)`. Emitted only when `len(hits) == 1`; `interchange_stop_uid` holds the resolved pole and `interchange_name` is cleared to `NULL`. Matched in Dart by `interchange_stop_uid`.
   - `legacy_code_map`: consensus mapping from a legacy KMB stop code whose `route_name_match` hits resolve unanimously (`len(cnt) == 1`) or with strong majority (`top_n >= 3` and `top_n / total_n >= 0.85`). `interchange_stop_uid` holds the resolved canonical pole and `interchange_name` is cleared to `NULL`. Matched in Dart by `interchange_stop_uid`.
   - `any_stop`: valid at any shared/connecting stop (`KMB` `"任何能接駁第二程路線的巴士站"`, displayed in UI as `任何車站`).
   - `name_match`: matched conservatively by `interchange_stop_uid` or normalized stop name.
   - `unresolved_name`: stop name could not be deterministically resolved during ETL (`interchange_stop_uid` and `interchange_group_id` remain `NULL`, raw `interchange_name` preserved for audit). **Excluded from `BbiQuerySheet` display and never applied in routing.**
7. **Second-leg section fare basis:** Compute BBI discounts against the resolved **second-leg** fare (respecting one-way vs two-way section fare rules from `docs/ROUTING_RULES.md`):
   - `free`: leg 2 = `0`
   - `fixed_off`: leg 2 = `max(0, leg2 - amount_cents)`
   - `second_cap`: leg 2 = `min(leg2, amount_cents)`
   - `combined_cap`: leg 2 = `max(0, min(leg2, amount_cents - leg1))`
   - `pay_difference`: leg 2 = `max(0, leg2 - leg1)` (e.g. CTB `L1` first-leg rebate)
   - `rebate`: effective net reduction of `min(leg2, amount_cents)` (e.g. KMB `回贈 $N`)
8. **JoyYou `$2 / 20% off` ordering (`T18b` TD/1823 FAQ Q5):**
   - Franchised bus / general BBI: `discount_order = 'before_concession'` (deduct BBI from adult leg 2 **first**, then apply `$2/20%`).
   - MTR-offered interchange discounts (`MTR↔GMB`, `MTR↔LRT`, `MTR↔MTR_BUS`, `LRT↔MTR_BUS`, `AEL↔MTR`, or explicit MTR-sponsored rules): `discount_order = 'after_concession'` (apply `$2/20%` **first**, then deduct MTR discount).
   - **Fail-closed unknown ordering:** Any cross-operator rule whose `discount_order` is missing/invalid/ambiguous (e.g. `MTR↔KMB/CTB/NLB` wiki row without explicit sponsor) is **quarantined** (`reason: "unknown_discount_order"`) — never guessed.
   - `KMB↔TRAM`: official terms exclude `$2/JoyYou`; stored with `adult_octopus_only = 1` and JoyYou exclusion noted in `raw_discount_text`.
9. **Fail-closed expiry:** Any rule where `today_utc > recheck_after` or `(effective_to != NULL && today_utc > effective_to)` or `(effective_from != NULL && today_utc < effective_from)` is **ignored** (zero discount).

---

## 4. Precedence, Quarantine & Non-Blocking Degrade Policy

- **Precedence:** `operator_web` (`kmb_bbi_f1/b1`, `ctb_bbi_en/tc`) **ALWAYS overrides** `community_wiki` (`hkbus_fandom_bbi`, `hkrail_fandom_bbi`) for the same `(from_op, from_route, from_bound, to_op, to_route, to_bound, interchange_key)` tuple.
- **Quarantine (never guess):** Drop & record to `quarantine_report` any row with:
  - Unparseable `discount_max` / `remark` / wikitext cell
  - Unknown CTB `discount` code (outside `{FF, L1, L2, FR, TF}`)
  - Missing/null/negative `amount_cents` for `fixed_off`, `second_cap`, `combined_cap`, or `rebate`
  - Missing `from_route` or `to_route`
  - Unparseable or non-positive `timeLimit` / `validity`
  - Multi-route/template wikitext cell that cannot be deterministically expanded
  - **Unknown/ambiguous `discount_order` (`unknown_discount_order`)** affecting JoyYou `$2/20%` math
- **Non-blocking degrade policy:** If live BBI fetching fails (e.g. CTB `Errno 104`, KMB timeout, Fandom 5xx/layout change), **core Tier-A publish MUST still succeed** with `bbi_rule` either empty (`degraded: true` in manifest `bbi_summary`) or held back while core Tier-A tables publish untouched.

---

## 5. DDL v3 Compatibility, Quality Gates & First Publish Gate

- **`PRAGMA user_version`:** bumped `2 -> 3`; `build_db.py` sets `EXPECTED_SCHEMA_VERSION = 3` and manifest `schema_version = 3`.
- **Old-app rejection:** Existing v2 Flutter app (`ManifestVerifier.supportedSchemaVersion = 2`, `DatabaseManager.expectedSchemaVersion = 2`) cleanly **rejects** v3 manifests and v3 SQLite files without overwriting active DB or LKG backup.
- **LKG rollback preserved:** Updater retains atomic pointer swap and LKG fallback.
- **Manifest `bbi_summary` & Delta Gate:**
  - Per-source metrics: `raw_count`, `parsed_count`, `quarantined_count`, `parse_rate`, `route_resolved_count`, `stop_resolved_count`, `resolution_rate`, `deduped_count`, `precedence_overrides`.
  - Per-operator coverage (`T19a-fix1`): `by_operator` (unique rule counts touching `from_op` or `to_op` per operator) and `audited_none_operators` (currently `["FERRY"]` with kaito caveat noted).
  - Delta gate (`pipeline/delta_gate.py`) holds publication if `bbi_rule` row count shifts by `> max_delta_ratio` (default 20%) vs previous manifest (`bbi_rule_delta_exceeded`) — flagging BBI-layer anomaly without corrupting core Tier-A data.
- **First v3 publish gate:** **NO live publish/deploy in `T19a`**. First v3 publish requires: dry-run build, delta/coverage sanity review, `T19b` Flutter v3 loader ready, and explicit **Doll sign-off**.

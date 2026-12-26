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
| `hkbus_fandom_bbi` | `https://hkbus.fandom.com/api.php` | HTTP `200`, `siteinfo.rightsinfo.text = "CC-BY-SA"` (`香港巴士大典`, `https://www.fandom.com/licensing`) | MediaWiki API `action=query&prop=revisions&rvprop=ids|timestamp|content&rvslots=main`. Gap pages: `八達通轉乘優惠列表/{港島,九龍,新界}` + templates (e.g. `模板:九巴與香港電車轉乘優惠計劃`, `模板:九巴與進智公交轉乘優惠計劃`). Note: `港鐵轉乘優惠` and `八達通轉乘優惠列表/大嶼山` do **not** exist under those titles. | Pages carry explicit red warning banner `"以下轉乘優惠資料尚未完成更新"`. Secondary gap-filler only; CC BY-SA attribution + `rev_id` + 90d fail-closed `recheck_after`. Unparseable/template-only/rowspan-ambiguous rows quarantined cleanly. |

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
    match_method TEXT NOT NULL,       -- 'exact_stop_code' | 'stop_group' | 'name_match' | 'any_stop' | 'unresolved_name'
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
   - `any_stop`: valid at any shared/connecting stop (`KMB` `"任何能接駁第二程路線的巴士站"`).
   - `name_match` / `unresolved_name`: matched conservatively or surfaced as estimated/caution only; **never** apply blindly across unrelated districts.
7. **Second-leg section fare basis:** Compute BBI discounts against the resolved **second-leg** fare (respecting one-way vs two-way section fare rules from `docs/ROUTING_RULES.md`):
   - `free`: leg 2 = `0`
   - `fixed_off`: leg 2 = `max(0, leg2 - amount_cents)`
   - `second_cap`: leg 2 = `min(leg2, amount_cents)`
   - `combined_cap`: leg 2 = `max(0, min(leg2, amount_cents - leg1))`
   - `pay_difference`: leg 2 = `max(0, leg2 - leg1)` (e.g. CTB `L1` first-leg rebate)
   - `rebate`: effective net reduction of `min(leg2, amount_cents)` (e.g. KMB `回贈 $N`)
8. **JoyYou `$2 / 20% off` ordering (`T18b` TD/1823 FAQ Q5):**
   - Franchised bus / general BBI: `discount_order = 'before_concession'` (deduct BBI from adult leg 2 **first**, then apply `$2/20%`).
   - MTR-offered interchange discounts (`from_op == 'MTR'` or `to_op == 'MTR'` when MTR-sponsored): `discount_order = 'after_concession'` (apply `$2/20%` **first**, then deduct MTR discount).
9. **Fail-closed expiry:** Any rule where `today_utc > recheck_after` or `(effective_to != NULL && today_utc > effective_to)` or `(effective_from != NULL && today_utc < effective_from)` is **ignored** (zero discount).

---

## 4. Precedence, Quarantine & Non-Blocking Degrade Policy

- **Precedence:** `operator_web` (`kmb_bbi_f1/b1`, `ctb_bbi_en/tc`) **ALWAYS overrides** `community_wiki` (`hkbus_fandom_bbi`) for the same `(from_op, from_route, from_bound, to_op, to_route, to_bound, interchange_key)` tuple.
- **Quarantine (never guess):** Drop & record to `quarantine_report` any row with:
  - Unparseable `discount_max` / `remark` / wikitext cell
  - Unknown CTB `discount` code (outside `{FF, L1, L2, FR, TF}`)
  - Missing/null/negative `amount_cents` for `fixed_off`, `second_cap`, `combined_cap`, or `rebate`
  - Missing `from_route` or `to_route`
  - Unparseable or non-positive `timeLimit` / `validity`
  - Multi-route/template wikitext cell that cannot be deterministically expanded
- **Non-blocking degrade policy:** If live BBI fetching fails (e.g. CTB `Errno 104`, KMB timeout, Fandom 5xx/layout change), **core Tier-A publish MUST still succeed** with `bbi_rule` either empty (`degraded: true` in manifest `bbi_summary`) or held back while core Tier-A tables publish untouched.

---

## 5. DDL v3 Compatibility, Quality Gates & First Publish Gate

- **`PRAGMA user_version`:** bumped `2 -> 3`; `build_db.py` sets `EXPECTED_SCHEMA_VERSION = 3` and manifest `schema_version = 3`.
- **Old-app rejection:** Existing v2 Flutter app (`ManifestVerifier.supportedSchemaVersion = 2`, `DatabaseManager.expectedSchemaVersion = 2`) cleanly **rejects** v3 manifests and v3 SQLite files without overwriting active DB or LKG backup.
- **LKG rollback preserved:** Updater retains atomic pointer swap and LKG fallback.
- **Manifest `bbi_summary` & Delta Gate:**
  - Per-source metrics: `raw_count`, `parsed_count`, `quarantined_count`, `parse_rate`, `route_resolved_count`, `stop_resolved_count`, `resolution_rate`, `deduped_count`, `precedence_overrides`.
  - Delta gate (`pipeline/delta_gate.py`) holds publication if `bbi_rule` row count shifts by `> max_delta_ratio` (default 20%) vs previous manifest (`bbi_rule_delta_exceeded`) — flagging BBI-layer anomaly without corrupting core Tier-A data.
- **First v3 publish gate:** **NO live publish/deploy in `T19a`**. First v3 publish requires: dry-run build, delta/coverage sanity review, `T19b` Flutter v3 loader ready, and explicit **Doll sign-off**.

# HopHK Transit — Project State

- **last_seq:** 54 (room `66YxwAI1DENA`; prior room `8KuLXDDOrzyh` closed at seq 40)
- **updated_at:** 2026-12-26

## Locked Decisions

- **App stack:** Flutter Android APK with `--split-per-abi` (`app/`).
- **Hosting & updates:** `$0` GitHub Pages (`https://dominicwong437-ops.github.io/hophk-transit/v1/latest.json`) + GitHub Releases, signed manifests with Ed25519 (`k1`/`k2` pinned from `pipeline/keys/public_keys.json`), fail-closed prod/schema/version/SHA-256/SQLite integrity checks, atomic pointer swap + 3-version / LKG rollback retention.
- **Licence gate:** Strict **Tier A only** (`licence_tier == "A"` in `pipeline/source_register.yaml`). Tier B (`HKKF`) and `excluded` sources MUST NOT ship or be imported into the pipeline or app.
- **In-scope operators:**
  - TD GTFS (`td_gtfs_en` / `td_gtfs_tc`): `KMB`, `LWB`, `CTB`, `GMB`, `NLB`, `TRAM`, `FERRY`, `LRTFeeder`, plus joint-op `KMB+CTB` and `LWB+CTB` (`is_joint_op=1`, no double-count). All 58 Tier-A TD GTFS `FERRY` routes accepted static-only (`has_eta=0`); NO HKKF/Fortune API or ETA adapters.
  - Non-GTFS static/ETA: `MTR/AEL`, `LRT`, `MTR_BUS`, `KMB/LWB`, `CTB`, `NLB`, `GMB` (all 7 direct Tier-A ETA adapters implemented in `app/lib/eta/` with timeout, per-operator fault isolation, and explicit Live/Scheduled/Stale/Static Only/Error labels).
  - **MTR/AEL/LRT coords (T10b-fix5):** Curated OSM Overpass snapshot (`pipeline/data/osm_rail_stations.json`, `source_id: osm_rail_stations`, ODbL 1.0, `coord_source=osm_odbl`, 97 MTR/AEL + 68 LRT = 100% matched) replaces CSDI MST (no geometry) and LandsD iGeoCom (503). Gate: >=95% each (`osm_rail_coord_coverage`). NO live Overpass call in `publish_data.yml`.
  - **GMB stops incremental seed (T10b-fix7):** Compact Tier-A seed `pipeline/data/gmb_stops_seed.json.gz` (4,796 stops, 0 quarantined, 195,714 bytes gz) + provenance/SHA-256 sidecar `pipeline/data/gmb_stops_seed.meta.json`. `fetch_live.py` fails closed on corrupt seed (no silent full refetch hammering), fetches ONLY missing/new `stop_id`s (fail-closed) + rotating oldest refresh `<=100/run` (30d TTL; stale-but-present usable with stale count logged), backed by a decoupled long-TTL GHA cache (`/tmp/t10_gmb_stops_cache`).
  - **Live parsing & expected exclusions (T10b-fix8):** Live TD GTFS `trips.txt` omits `direction_id`; `td_gtfs.py`/`tram_ferry.py` deterministically infer `O`/`I` from `<route_id>-<1|2>-...` (ambiguous still quarantines) and `td_gtfs.py` keeps per-route `svc_type` + canonical first-trip `route_stop` dedupe. `mtr.py` maps `LMC-UT`/`LMC-DT` (`svc_type=LMC`) and `TKS-UT`/`TKS-DT` (`svc_type=LHP`), skips blank CSV trailing rows, and tags Racecourse station ID `70` fare pairs `excluded_racecourse_station:70` (non-70 stays `unknown_station`). `fetch_live.py` normalizes live NLB `bound`/`svc_type`/`seq` (keeping `nlb.py` strict). `kmb_lwb.py`/`ctb.py` tag stops cascading from `gtfs_lookup_miss` API-only routes as `orphan_route_from_gtfs_miss` (`orphan_route`/`orphan_stop`/`gap_seq` stay unexpected). Live `--prod` floors updated to ~80% of live-verified counts.
  - **Canonical `route_uid` notes:** `GMB svc_type := route_id` (`= GTFS route_id`), so `route_uid = "GMB:{route_code}:{bound}:{route_id}"` with `route.route_code = "{region}-{route_code}"` in `gmb.py`. `TRAM/FERRY route_code := route_short_name or route_id` in both `td_gtfs.py` and `tram_ferry.py`.
- **Exclusions:** `DB`, `XB`, `PI`, `PTRAM` (excluded GTFS agencies), MTR Racecourse station ID `70` (`excluded_racecourse_station:70`), KMB/CTB API-only special/event routes (`gtfs_lookup_miss` + cascading `orphan_route_from_gtfs_miss`), KMB upstream defect `76A:O:1` deleted stop `A5CCD492A487E458` + resulting `gap_seq` (expiring allowlist, `recheck_after: 2027-01-26`, GTFS static fallback preserved; all other `orphan_stop`/`gap_seq` stay unexpected), `Fortune` ferry ETA, `HKKF` ETA (Tier B deferred), `TRAM` ETA (no open API).
- **Routing rules (P1b / T13):** Locked in `docs/ROUTING_RULES.md` (Tier-A only, `maxLegs=4`, Haversine × `1.30` urban / `1.15` flat, `1.2 m/s`, slope/`hardSlope`/bad-weather hooks, direction-aware walk cache, access/egress `1000m`, transfer `500m`, real pole `stop_group` min `60s`, paid-area tunnels `HOK↔CEN 480s`/`TST↔ETS 600s` ride-only + line-pair `ADM|EAL-ISL 300s`/`MEF 300s`/`DIH 240s`/`ADM 240s`/other `180s` + deep-exit penalties `ADM/HOM 150s`/`HKU/SYP 180s`, `VenueAnchor` multi-entrance w/ `+550m` sprawling pre-filter, calendar/holiday/`first_last` + `headway/2` cap `900s` + transfer buffer `2–5m` + `kExplicitBusMaxWaitSec=10800s`, AEL domestic isolation, no-backtracking prune, adult-only fares w/ `unknown` never `0` + 2026-04-03 elderly-exclusion list, explicit-only BBI, same-side/short-trip dominance, fallback isolation flags, unknown-fare-safe Pareto top 5).
- **Phases & Gates:** P1a = T0–T12 **CLOSED & SIGNED OFF** (`seq 31`; live release `data-20261226T131102Z`: 3,516 routes, 25,048 stops, 65,721 route_stops, 122,841 fare_matrix, 75,459 frequency, 3,012 first_last). P1b = Option A split (`T13` rules + pure-Dart router core + 19 golden queries -> `T14` UI integration + live ETA top-K + perf). Scheduled publish deferred unless Doll requests. Pre-build/pre-deploy gate required before deploys.

## Task Ladder

| Task | Description | Status |
|---|---|---|
| T0 | Hosting spike workflow (GitHub Pages / Releases CI) | PASS |
| T1 | Source register, licence table, raw fixtures | PASS |
| T2 | Register fixes, NLB fixtures, canonical DDL v1 (FTS5 + R-Tree), offline schema tests | PASS |
| T3 | `docs/STATE.md`, TD GTFS parser (`td_gtfs.py`), trimmed EN/TC fixtures, offline tests, fare_stage summary | PASS (`00fcbc9`) |
| T4 | KMB/LWB ETL (`kmb_lwb.py`), trimmed fixtures, offline tests | PASS (`b2838c0`) |
| T5 | CTB/NLB ETL (`ctb.py`, `nlb.py`), BBI schema hooks, trimmed fixtures, offline tests | PASS (`c49e323`) |
| T6 | GMB ETL (`gmb.py`), trimmed fixtures, offline tests | PASS (`800a704`) |
| T7 | MTRx4 ETL (`mtr.py`: MTR, AEL, LRT, MTR Bus), CSDI/iGeoCom coords, fares, offline tests | PASS (`28be0cd`) |
| T8 | Tram/Ferry ETL (`tram_ferry.py`, static-only via TD GTFS) | PASS (`638c3f9`) |
| T9 | SQLite packaging + quality gates (DDL v2, offline dry-run manifest, quarantine classification) | PASS (`148ebf4`) |
| T10a | Offline sign/verify, delta gate, rollback, live fetcher, dry-run publish workflow | PASS (`e2e8932`) |
| T10b | Live key pinning (`k1`+`k2`), `--prod` build mode, live adapters & publish workflow wiring (fix8 + fix9; live release `data-20261226T131102Z` verified) | PASS (`085727e`) |
| T11 | Flutter seed (`assets/seed/hophk_seed.db` fixture-built + live Pages URL config) + fail-closed Ed25519 atomic updater & LKG rollback | PASS (`6013ca1`) |
| T12 | Flutter direct Tier-A ETA adapters (7 live ops + static-only TRAM/FERRY/LRTFeeder) + FTS5/alias route search, detail & stop ETA UI (P1a exit) | PASS (`6013ca1`) |
| T13 | P1b routing rules (`docs/ROUTING_RULES.md`), pure-Dart offline router core (`app/lib/routing/`), 19-query golden HK tests + perf budget (fix1: circular wrap, one-way/two-way section fares, Pareto AEL/fallback demotion, curve backtrack guard, MTR branch + joint-op dedup) | PASS (`7561ffc`) |
| T14 | P1b exit: Journey Planner UI (`app/lib/ui/journey_planner_screen.dart`), 2-char CJK stop picker, generalized score, peak road congestion, GMB/bus full risk, low-freq/last-service margin, short-walk dominance, `DisruptionOverlay` TTL hook, fault-isolated live ETA enrich, widget/golden tests | IN REVIEW (pending Muse+Gemini dual PASS) |

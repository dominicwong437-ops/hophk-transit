# HopHK Transit — Project State

- **last_seq:** 40 (room `8KuLXDDOrzyh`; prior room closed at seq 34)
- **updated_at:** 2026-12-26

## Locked Decisions

- **App stack:** Flutter Android APK with `--split-per-abi`.
- **Hosting & updates:** `$0` GitHub Pages + GitHub Releases, signed manifests with Ed25519, 3-version rollback retention.
- **Licence gate:** Strict **Tier A only** (`licence_tier == "A"` in `pipeline/source_register.yaml`). Tier B (`HKKF`) and `excluded` sources MUST NOT ship or be imported into the pipeline.
- **In-scope operators:**
  - TD GTFS (`td_gtfs_en` / `td_gtfs_tc`): `KMB`, `LWB`, `CTB`, `GMB`, `NLB`, `TRAM`, `FERRY`, `LRTFeeder`, plus joint-op `KMB+CTB` and `LWB+CTB` (`is_joint_op=1`, no double-count). All 58 Tier-A TD GTFS `FERRY` routes accepted static-only (`has_eta=0`); NO HKKF/Fortune API or ETA adapters.
  - Non-GTFS static/ETA (later tasks): `MTR/AEL`, `LRT`, `MTR_BUS`, `KMB/LWB`, `CTB`, `NLB`, `GMB`.
  - **MTR/AEL/LRT coords (T10b-fix5):** Curated OSM Overpass snapshot (`pipeline/data/osm_rail_stations.json`, `source_id: osm_rail_stations`, ODbL 1.0, `coord_source=osm_odbl`, 97 MTR/AEL + 68 LRT = 100% matched) replaces CSDI MST (no geometry) and LandsD iGeoCom (503). Gate: >=95% each (`osm_rail_coord_coverage`). NO live Overpass call in `publish_data.yml`.
  - **Canonical `route_uid` notes:** `GMB svc_type := route_id` (`= GTFS route_id`), so `route_uid = "GMB:{route_code}:{bound}:{route_id}"` with `route.route_code = "{region}-{route_code}"` in `gmb.py`. `TRAM/FERRY route_code := route_short_name or route_id` in both `td_gtfs.py` and `tram_ferry.py`.
- **Exclusions:** `DB`, `XB`, `PI`, `PTRAM` (excluded GTFS agencies), `Fortune` ferry ETA, `HKKF` ETA (Tier B deferred), `TRAM` ETA (no open API).
- **Phases & Gates:** P1a = T0–T12 (direct ETA + basic search UI; place search & traffic/MTR disruption feeds deferred to P2). Pause after each major phase for fresh handoff + Doll sign-off. Pre-build/pre-deploy gate required before T9/T10/T11/deploys (design check, Muse review PASS, CI green, artifact smoke test, delta sanity, rollback path).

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
| T10b | Live key pinning (`k1`+`k2`), `--prod` build mode, live adapters & publish workflow wiring | IN PROGRESS |
| T11 | Flutter seed + atomic update | PENDING |
| T12 | Flutter direct ETA adapters + basic search/ETA UI (P1a exit) | PENDING |

# HopHK Transit — Project State

- **last_seq:** 58
- **updated_at:** 2026-12-26

## Locked Decisions

- **App stack:** Flutter Android APK with `--split-per-abi`.
- **Hosting & updates:** `$0` GitHub Pages + GitHub Releases, signed manifests with Ed25519, 3-version rollback retention.
- **Licence gate:** Strict **Tier A only** (`licence_tier == "A"` in `pipeline/source_register.yaml`). Tier B (`HKKF`) and `excluded` sources MUST NOT ship or be imported into the pipeline.
- **In-scope operators:**
  - TD GTFS (`td_gtfs_en` / `td_gtfs_tc`): `KMB`, `LWB`, `CTB`, `GMB`, `NLB`, `TRAM`, `FERRY`, `LRTFeeder`, plus joint-op `KMB+CTB` and `LWB+CTB` (`is_joint_op=1`, no double-count).
  - Non-GTFS static/ETA (later tasks): `MTR/AEL`, `LRT`, `MTR_BUS`, `KMB/LWB`, `CTB`, `NLB`, `GMB`.
- **Exclusions:** `DB`, `XB`, `PI`, `PTRAM` (excluded GTFS agencies), `Fortune` ferry, `HKKF` (Tier B deferred), `TRAM` ETA (no open API).
- **Phases:** P1a (data foundation + core static/ETA) → P1b (extended UX / offline polish) → P2 (secondary operators / enhancements) → P3 (release hardening / future scope).

## Task Ladder

| Task | Description | Status |
|---|---|---|
| T0 | Hosting spike workflow (GitHub Pages / Releases CI) | PASS |
| T1 | Source register, licence table, raw fixtures | PASS |
| T2 | Register fixes, NLB fixtures, canonical DDL v1 (FTS5 + R-Tree), offline schema tests | PASS |
| T3 | `docs/STATE.md`, TD GTFS parser (`td_gtfs.py`), trimmed EN/TC fixtures, offline tests, fare_stage summary | IN PROGRESS |
| T4 | Pending | PENDING |
| T5 | Pending | PENDING |
| T6 | Pending | PENDING |
| T7 | Pending | PENDING |
| T8 | Pending | PENDING |
| T9 | Pending | PENDING |
| T10 | Pending | PENDING |
| T11 | Pending | PENDING |

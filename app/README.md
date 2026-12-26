# HopHK Transit Flutter App (`app/`)

Offline-first Hong Kong transit companion built on strict **Tier-A** open data (`pipeline/source_register.yaml`).

## Architecture

### T11 — Bundled Seed DB & Fail-Closed Atomic Updater
- **Bundled seed SQLite DB:** `assets/seed/hophk_seed.db` (DDL v2, built via `pipeline/build_db.py`). Extracted atomically on first launch into app support storage.
- **Live update pointer:** `https://dominicwong437-ops.github.io/hophk-transit/v1/latest.json` (HTTPS host/path allowlisted to `dominicwong437-ops.github.io/hophk-transit/...` and `github.com/dominicwong437-ops/hophk-transit/releases/...`).
- **Pinned Ed25519 keys (`k1` + `k2`):** Mirrored verbatim from `pipeline/keys/public_keys.json` in `lib/config/app_config.dart` and `assets/keys/public_keys.json`.
- **Fail-closed verification (`ManifestVerifier` + `UpdateManager`):**
  1. Verifies `manifest_sha256` against raw `manifest.json` bytes.
  2. Enforces production invariants: `dry_run == false`, `allow_quarantine == false`, `unexpected_quarantine_count == 0`, `failed_gates == []`.
  3. Enforces `schema_version == 2` and semver `appVersion >= min_app_version`.
  4. Verifies Ed25519 signature over exact canonical UTF-8 JSON (`sort_keys`, compact separators, `ensure_ascii=False`, excluding top-level `signature`).
  5. Verifies `gz_size_bytes` and `gz_sha256` before bounded gzip decompression, then `raw_size_bytes` and `raw_sha256`.
  6. Validates SQLite `PRAGMA user_version`, `PRAGMA integrity_check`, required tables, core row counts, and `stop_fts` readability before atomic pointer flip.
  7. Preserves the previous verified DB as last-known-good (LKG) for explicit or automatic startup rollback (zero partial swap).

### T12 — Direct Tier-A ETA Adapters & Basic UI
- **Live Tier-A ETA adapters (`lib/eta/`):** `KMB/LWB`, `CTB` (incl. joint-op `KMB+CTB`/`LWB+CTB`), `NLB`, `GMB`, `MTR/AEL`, `LRT`, `MTR_BUS`.
- **Static-only operators (`has_eta == 0`):** `TRAM`, `FERRY`, `LRTFeeder` short-circuit immediately to `EtaStatus.staticOnly` with zero HTTP requests. No HKKF, Fortune Ferry, or TRAM ETA endpoints exist.
- **Resilience & labels:** Per-request timeout, per-operator fault isolation in `EtaCoordinator`, and explicit `Live`, `Scheduled`, `Stale`, `Static Only`, `No Service`, and `Error` badges.
- **UI (`lib/ui/`):** FTS5 (`stop_fts`) + HK normalized `stop_alias` route search (`RouteSearchScreen`), direction switcher & stop list (`RouteDetailScreen`), and stop ETA view (`StopEtaScreen`).

## Commands

```bash
cd app
flutter pub get
flutter analyze
flutter test
flutter build apk --split-per-abi
```

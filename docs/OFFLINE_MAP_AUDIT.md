# HopHK Transit — Offline Map Audit (`T24`)

- **Date:** 2026-12-26
- **Status:** Audit doc only (NO tile implementation, API keys, or bundle size commitment yet; Doll decision gate required before implementation).
- **Current state (`T15`):** `flutter_map` + `latlong2` + `geolocator` (foreground-only, requested on tap) using public OpenStreetMap raster tiles (`AppConfig.mapTileUrlTemplate`) with bounded cache (`12 MiB`), proper User-Agent (`app.hophk.hophk_transit`), visible attribution, NO bulk/prefetch download, and an offline grid fallback that keeps all transit stop pins/clusters and list actions functional.

## 1. Options Compared (Hong Kong Bounding Box: `~22.15–22.57°N, 113.83–114.44°E`)

| Option | Format | Licence & Attribution | Est. HK Bundle Size | Update Cadence | Pros | Cons |
|---|---|---|---|---|---|---|
| **A. Current Dev Tiles (Public OSM Raster)** | PNG/WebP 256×256 | ODbL 1.0 (`© OpenStreetMap contributors`); **NOT** for production bulk/high-volume use per OSMF Tile Usage Policy | `0 MB` app (bounded `12 MiB` cache) | Live upstream | Zero hosting cost, simple | Breaks offline; violates OSMF policy if used in production at scale |
| **B. Self-hosted PMTiles (Protomaps / OpenMapTiles)** | Single `.pmtiles` vector archive (z0–z15) | ODbL 1.0 (`© OpenStreetMap contributors`) + Protomaps/OpenMapTiles attribution | **~18–35 MB** (z0–z14/15 HK extract) | Monthly or quarterly via GitHub Release / Pages | Single file, HTTP range requests, `$0` static hosting (GitHub Releases / R2 / Pages), full offline download option | Requires vector tile renderer (`vector_map_tiles`) + style JSON + build script |
| **C. Pre-baked MBTiles Raster (PNG/WebP)** | SQLite `.mbtiles` (z10–z16) | ODbL 1.0 (`© OpenStreetMap contributors`) | **~90–180 MB** (WebP z10–z16) | Quarterly | Works directly with `flutter_map` | Much larger than vector; blurry on zoom; heavy mobile download |
| **D. LandsD / CSDI Official HK Basemap (WMTS)** | WMTS Raster / Vector | DATA.GOV.HK / CSDI Portal Terms (Tier A; attribution required) | Online-only unless cached (check bulk-download terms) | Upstream-managed | Authoritative HK bilingual labels, official coastlines | Requires term verification for offline caching; not usable offline without explicit permission |
| **E. Grid / Transit-Only Offline Fallback (Status Quo)** | Procedural Dart canvas | None (internal Tier-A stop coordinates only) | `0 MB` | Tied to transit DB | Always works offline, instant load, zero extra licence surface | No roads/shoreline context when offline |

## 2. Licence, Attribution & Privacy Guardrails

- Any OSM-derived pack (**B**, **C**) requires visible `© OpenStreetMap contributors` (ODbL 1.0) attribution and keeping the ODbL share-alike boundary strictly to the map pack (never mixing into core transit tables).
- Any CSDI/LandsD layer (**D**) requires DATA.GOV.HK / CSDI Portal attribution and verifying offline caching/redistribution is permitted under dataset terms before bundling.
- **No unapproved paid/third-party tile keys** (no Mapbox/Google/Stadia commercial keys).
- **No bulk scraping** of public OSM tile servers.
- Location remains **foreground-only, on-tap** and never leaves the device.

## 3. Offline Fallback UX Assessment

- Current `NearbyMapScreen` already degrades cleanly when offline:
  - Grid canvas renders stop clusters/exact poles from the local SQLite R-Tree index (`findStopsInBounds` / `findNearbyStops`).
  - Mode filter chips, pole detail sheet, and Planner / ETA navigation remain 100% functional.
- Low-risk UX improvement for a future implementation task (once Doll chooses an option):
  - Show a subtle `"Offline map · 離線地圖（僅顯示車站）"` badge when tile fetches fail or device is offline so elderly users understand why streets are blank while stops still work.

## 4. Recommendation & Doll Decision Gate

**Recommended path:** **Option B (Optional downloadable HK `.pmtiles` vector pack via GitHub Releases)** as an *opt-in* download (not bundled inside the base APK so APK size stays small), paired with **Option E** (procedural transit-only grid) as the zero-download offline default.

### Options for Doll Gate:
1. **Approve Option B (opt-in `.pmtiles` vector pack):** authorize a future build task to generate/sign a monthly HK `.pmtiles` (~18–35 MB) hosted on GitHub Releases alongside the transit DB.
2. **Stay on Option E + dev/CSDI online tiles:** defer offline basemap packs until after v3 data publish and APK Maven Central 429 resolution.
3. **Investigate Option D (CSDI/LandsD WMTS terms):** run a dedicated licence check for official HK bilingual basemap caching.

---

## 5. `T27a` Design & Spike (Opt-In HK `.pmtiles` + Option E Fallback)

- **Scope:** Design & dependency audit only — **NO binary `.pmtiles` in git, NO app code changes, NO publish.**
- **Locked architecture:** Default **Option E** (procedural transit-only grid, `0 MB`), plus optional **opt-in HK `.pmtiles` download** (separate artifact from the `80 MiB` transit SQLite DB).

### 5.1 Source, Licence, Attribution & Share-Alike Boundary
- **Upstream data:** OpenStreetMap (HK extract), **ODbL 1.0**.
- **Tile schema:** **Protomaps Basemaps** (BSD-3-Clause schema/tooling) *or* **OpenMapTiles** (CC-BY 4.0 schema). Prefer **Protomaps** for single-file `.pmtiles` native tooling (`pmtiles extract`) and zero API-key requirement.
- **Exact in-app attribution text (visible whenever `.pmtiles` layer is active):**
  - Protomaps path: `© OpenStreetMap contributors · Basemap © Protomaps`
  - OpenMapTiles path: `© OpenStreetMap contributors · © OpenMapTiles`
- **Share-alike (ODbL) boundary:** The `.pmtiles` file is a **Produced Work / Derivative Database** kept strictly separate from the core transit SQLite DB (`hophk_transit.db`). No OSM basemap geometry is written into Tier-A transit tables.

### 5.2 Bounding Box, Zoom Range, Size Budget & Manifest Schema
- **HK Bounding Box (incl. Lantau, Cheung Chau, Lamma, Peng Chau, Sai Kung outlying islands):**
  - `min_lon: 113.82`, `min_lat: 22.14`, `max_lon: 114.45`, `max_lat: 22.58`
- **Zoom range proposal:** `z10–z15` (with `z0–z9` optional low-detail overview omitted if redundant since viewport clamps to HK).
- **Size estimate method:**
  - `pmtiles extract` dry-run against a current HK Protomaps build (or planet extract by bbox) measures exact byte count + tile count per zoom level (`z10..z15`).
  - **Budget cap:** **`<= 30–40 MB`** (hard target `<= 35 MB`, separate from the `80 MiB` transit DB budget). If `z15` exceeds `40 MB`, cap at `z14` and rely on vector overzoom (`z14` scaled to `z18`).
- **Manifest schema (`offline_map_manifest.json`, hosted alongside `latest.json` on GitHub Pages):**
  ```json
  {
    "schema_version": 1,
    "pack_id": "hk-protomaps-v1",
    "version": "2026-12-27",
    "url": "https://github.com/dominicwong437-ops/hophk-transit/releases/download/map-v1/hk_z10_z15.pmtiles",
    "bytes": 0,
    "sha256": "<hex>",
    "bbox": [113.82, 22.14, 114.45, 22.58],
    "min_zoom": 10,
    "max_zoom": 15,
    "schema": "protomaps-v4",
    "attribution": "© OpenStreetMap contributors · Basemap © Protomaps"
  }
  ```

### 5.3 Renderer Comparison (Audit Only — No App Code Yet)

| Criterion | `flutter_map` + `vector_map_tiles_pmtiles` | `maplibre_gl` (native) |
|---|---|---|
| **Existing app stack** | **Reuses `flutter_map`** (`NearbyMapScreen`, markers, clusters, gestures) | Replaces `flutter_map` entirely (major refactor) |
| **Offline glyphs/sprites** | Style JSON + local `flutter` asset sprites/fonts (`vector_map_tiles`) — zero network post-download | Native glyph/sprite bundling via local asset URL — zero network post-download |
| **Android / Gradle impact** | Pure Dart/Flutter (`0` new native `.so` libraries; minimal APK delta) | Heavy native MapLibre Android SDK (`.so` per ABI, ~15–25 MB APK delta, higher Maven Central/Gradle risk) |
| **Licence** | `vector_map_tiles_pmtiles`: MIT / BSD-3-Clause; `flutter_map`: BSD-3-Clause | `maplibre_gl` / MapLibre Native: BSD-2-Clause |
| **Performance** | Good for HK-bounded z10–z15 vector tiles | Highest GPU frame rate |

- **Recommendation:** **`flutter_map` + `vector_map_tiles_pmtiles`**. Preserves the existing `T15` map screen, avoids native ABI bloat and Maven Central 429 risk, keeps licences permissive (MIT/BSD), and satisfies zero-network post-download rendering with local style/font assets.

### 5.4 App UX Spec (Zero-Network Post-Download & Failure Safety)
- **Default state:** **Option E** procedural transit-only grid (`0 MB` download).
- **Opt-in download:** Settings / Map sheet toggle showing exact pack size (`MB`), Wi-Fi advisory, and Download button.
- **Verification & atomic swap:** Download to `<appSupportDir>/maps/hk.pmtiles.tmp` -> stream/compute SHA-256 -> verify `bytes` + `sha256` against manifest -> atomic rename to `<appSupportDir>/maps/hk.pmtiles` (keep old pack untouched until verify passes).
- **Delete / re-download:** One-tap `Remove offline map` deletes `hk.pmtiles` and immediately returns to Option E grid.
- **Corrupt / absent fallback:** On missing file, read error, or corrupt header, silently fall back to Option E grid and show the subtle badge `"Offline map · 離線地圖（僅顯示車站）"`. All stops, filters, ETA, and routing stay 100% functional.
- **Storage location:** App support directory (`getApplicationSupportDirectory()/maps/`), excluded from OS cloud backups where supported.

### 5.5 Open Decisions for Doll Gate
1. **Renderer confirmation:** Approve `flutter_map` + `vector_map_tiles_pmtiles` (recommended) over `maplibre_gl`.
2. **Size / zoom budget:** Approve `<= 30–40 MB` target (`z10–z15`, cap at `z14` + overzoom if `z15 > 40 MB`).
3. **Schema confirmation:** Approve Protomaps v4 (`© OpenStreetMap contributors · Basemap © Protomaps`) for `T27b` build dry-run.


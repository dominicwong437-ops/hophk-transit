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

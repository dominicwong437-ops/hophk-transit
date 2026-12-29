# BATCH MAP-SPIKE — Map Renderer & Overzoom/Label Feasibility Study

- **Base commit:** `b7671de` (verified `git rev-parse --short HEAD == b7671de`)
- **Date:** 2026-12-29
- **Status:** `IN REVIEW` (docs-only spike — **NO** code/pubspec changes committed; STOP pending Muse + Doll approval)

## 1. Current Repo Baseline
- **Map stack (`app/pubspec.yaml`):**
  - `flutter_map: ^8.4.0`
  - `latlong2: ^0.9.1`
  - `pmtiles: ^1.3.0`
  - `vector_map_tiles: 9.0.0-beta.9`
  - `vector_map_tiles_pmtiles: ^1.5.3`
  - `vector_tile_renderer: ^6.1.0`
- **Offline basemap pack:** `hk_z10_z15.pmtiles` (`37,095,680 B` ≈ **37.1 MB**, `z10–z15`, HK bbox `[113.82, 22.14, 114.45, 22.58]`, `3,468` bbox grid tiles, SHA-256 verified, **40 MB** Doll cap).
- **Current split-ABI release APK (`app-v0.1.0+4`):** `arm64-v8a` `22.78 MB`, `armeabi-v7a` `20.77 MB`, `x86_64` `24.13 MB`.
- **Observed defects:**
  1. All 4 map surfaces cap at `maxZoom: 15.0` because `vector_map_tiles: 9.0.0-beta.9` cannot smoothly overzoom beyond native tile `maxZoom` without falling back to the empty grid.
  2. `vector_tile_renderer: ^6.1.0` lacks cross-tile screen-space label collision, causing chaotic overlapping street names with heavy halo/blur.
  3. Walk-leg start/end markers collide when endpoints are close at z15.

---

## 2. Side-by-Side Comparison Across All 8 Mandatory Criteria

| Criterion | (a) `flutter_map_vector_tiles` (`^2.12.0`) | (b) Regenerate PMTiles `z10–z17` (keep current renderer) | (c) MapLibre GL Native (`maplibre_gl: ^0.28.2`) |
|---|---|---|---|
| **Exact package & maintenance** | `flutter_map_vector_tiles ^2.12.0` (pub.dev, updated Nov 2026; rewrite of `vector_map_tiles` for `flutter_map >= 8` & Impeller). Note: pub.dev discloses AI-assisted development (maintainer-reviewed releases). | No renderer change (`vector_map_tiles: 9.0.0-beta.9` + `vector_tile_renderer: ^6.1.0`). Official Protomaps builds stop at `maxzoom = 15`. | `maplibre_gl ^0.28.2` (pub.dev, updated Dec 2026; wraps MapLibre Native Android 13.7, OpenGL ES / Vulkan). Requires JDK 21 on Android build. |
| **1. Deep zoom to z18 w/ detailed paths** | **YES** — source `maximumZoom: 15` overzooms smoothly to map `maxZoom: 18` using retained z15 parent tiles; detailed pedestrian/route `PolylineLayer` paths stay razor sharp. | **NO (blocked)** — Protomaps daily builds cap at `z15`. True `z16`/`z17` requires self-hosting Planetiler from raw OSM PBF (still no z18 without overzoom). | **YES** — native GPU overzoom from `z15` source tiles to `z18+` with crisp vector geometry. |
| **2. Zero grid fallback at every zoom** | **YES** — retains ancestor/child GPU textures while overzooming; no empty grid flash at z15–z18. | **NO** — z18 still exceeds z17 tile cap unless overzoom works; current renderer drops to grid past tile maxZoom. | **YES** — native tile pyramid retains parent tiles continuously at all zooms. |
| **3. Offline PMTiles reuse (zero online `TileLayer` / LandsD)** | **YES** — reuses existing **37.1 MB** `hk_z10_z15.pmtiles` via thin `VectorTileProvider` adapter wrapping existing `pmtiles: ^1.3.0`. Set `diskCacheMaximumSizeInBytes: 0`. | **NO** — replaces pack; cannot extract `z16–z17` from Protomaps builds. | **YES** — reuses `hk_z10_z15.pmtiles` via `pmtiles://` / local tile bridge (no online tiles / no LandsD API). |
| **4. Size delta (pack + APK)** | **Pack: 0 MB** (reuses 37.1 MB). **APK: ~0 MB** (pure Dart, zero native `.so` overhead; removes 3 legacy vector packages). | **Pack: +90–115 MB** (`z10–z17` ≈ **130–150 MB** total, **3.2×–3.8× over 40 MB cap**; see §3). **APK: 0 MB**. | **Pack: 0 MB** (reuses 37.1 MB). **APK: +12–20 MB / ABI** (native C++ `.so`; `arm64-v8a` grows `22.8 MB` → `~35–43 MB`). |
| **5. Performance & memory on Android** | Smooth — isolate pool (`concurrency: 3`) off UI thread; each tile rasterized once via `Picture.toImageSync`; `memoryCacheMaxBytes: 24 MB` default (tunable lower). | Poor at high zoom — massive pack + larger disk I/O with unchanged Dart painter jank. | Best — 60 fps native C++ GPU rendering (OpenGL ES / Vulkan), lowest frame jank on mid/low-end phones. |
| **6. Licence (exact SPDX)** | `BSD-3-Clause` (pure Dart, zero native deps). Basemap remains `ODbL-1.0` + `BSD-3-Clause` (Protomaps). | Unchanged (`BSD-3-Clause` / `ODbL-1.0`). Self-hosted Planetiler adds `Apache-2.0` tooling. | `BSD-3-Clause` (Flutter plugin) + `BSD-2-Clause` (MapLibre Native Android) + `Apache-2.0` (OkHttp). |
| **7. Mandatory Label Spec feasibility** | **PASS (7/7):**<br>• Collision ON (`LabelMode.screen`): **PASS**<br>• Minor streets z17+ only: **PASS**<br>• Major roads/places mid zoom: **PASS**<br>• Thin/no halo, zero blur: **PASS**<br>• No dense repeats: **PASS**<br>• Horizontal place labels: **PASS**<br>• Light basemap ALWAYS: **PASS** | **FAIL (1/7):**<br>• Collision ON: **FAIL** (renderer limit)<br>• Minor streets z17+ only: **FAIL** (no z17 source)<br>• Major roads/places mid zoom: Partial<br>• Thin/no halo, zero blur: **FAIL** (current renderer blur/overlap)<br>• No dense repeats: **FAIL**<br>• Horizontal place labels: Partial<br>• Light basemap ALWAYS: **PASS** | **PASS (7/7):**<br>• Collision ON: **PASS** (gold standard)<br>• Minor streets z17+ only: **PASS**<br>• Major roads/places mid zoom: **PASS**<br>• Thin/no halo, zero blur: **PASS**<br>• No dense repeats: **PASS**<br>• Horizontal place labels: **PASS**<br>• Light basemap ALWAYS: **PASS** |
| **8. Integration effort across 4 surfaces** | **LOW–MEDIUM** — keeps `flutter_map`, all `MarkerLayer`, `PolylineLayer`, `CameraFit.bounds`, `+`/`−` controls, sheets, overlays, and headless widget tests intact. Only `offline_pmtiles_theme.dart` + 4 `VectorTileLayer` call sites + thin PMTiles provider change. | **LOW** in Dart (no API change) + **HIGH** in pipeline (self-hosted Planetiler + CI/release infra), still fails label spec. | **HIGH** — full rewrite of all 4 map surfaces (`flutter_map` → `MapLibreMap`), platform-view z-ordering issues with Flutter sheets/Liquid Glass, JDK 21 toolchain check, breaks headless widget tests. |

---

## 3. Tile-Count Grounding for Option (b) (`HK_BBOX = [113.82, 22.14, 114.45, 22.58]`)

Exact Slippy tile grid counts computed from `pipeline/map/build_pmtiles.py`:

| Zoom | Grid | Tiles | Note |
|---|---|---|---|
| z10 | 3 × 2 | 6 | — |
| z11 | 5 × 3 | 15 | — |
| z12 | 8 × 6 | 48 | — |
| z13 | 15 × 12 | 180 | — |
| z14 | 29 × 23 | 667 | — |
| z15 | 58 × 44 | 2,552 | **Current cap: 3,468 total (`37.1 MB` actual)** |
| z16 | 115 × 88 | 10,120 | **Protomaps builds do NOT publish z16** (~2× file size → ~65–75 MB) |
| z17 | 230 × 174 | 40,020 | **Protomaps builds do NOT publish z17** (~4× file size → ~130–150 MB) |

---

## 4. Recommendation

### **RECOMMEND: Option (a) — Migrate to `flutter_map_vector_tiles` (`^2.12.0`)**

- **Why:**
  1. Solves **both** core defects immediately — smooth **z15 → z18 overzoom** (zero grid fallback) and **MapLibre-style screen-space label collision** (`LabelMode.screen`, crisp halo-free text, zero tile-seam clipping).
  2. **Zero pack size bloat** (reuses existing `37.1 MB` `hk_z10_z15.pmtiles`, stays under Doll's 40 MB cap) and **zero APK bloat** (pure Dart, BSD-3-Clause, no native `.so` increase).
  3. **Lowest risk & fastest integration** — preserves `flutter_map`, all existing `MarkerLayer`/`PolylineLayer`/sheet overlays, and headless widget testability across all 4 surfaces.
- **Why NOT (b):** Official Protomaps builds stop at `z15`; `z17` violates the 40 MB cap (`~130–150 MB`) and still fails label collision/halo rendering.
- **Why NOT (c) now:** Strongest native GPU renderer, but adds `+12–20 MB` native `.so` per ABI, requires JDK 21, forces a full rewrite of all 4 `flutter_map` surfaces, risks Android platform-view z-ordering issues with sheets/Liquid Glass overlays, and breaks headless Flutter widget tests. Keep (c) as fallback **only** if (a) fails S24 CJK font/performance acceptance.

### Top Risks & Mitigations
1. **CJK (`zh-Hant`) glyph rendering & font fallback on Android S24** (top risk): Test `flutter_map_vector_tiles` early on a single real-device smoke screen with `NotoSansCJK` / system fallback configured and `text-halo-blur: 0`, `text-halo-width: 0.75` (thin) or `0` (none).
2. **Newer community package (`2.12.0`, AI-assisted maintainer workflow):** Pin exact version in `pubspec.yaml` (no floating caret) and isolate behind `offline_pmtiles_theme.dart` + a single adapter class so fallback to (c) remains clean if ever needed.
3. **Unintended disk caching:** Explicitly set `diskCacheMaximumSizeInBytes: 0` when reading offline `.pmtiles` so we never duplicate tiles onto disk.

---

## 5. Implementation Plan Preview (For Approval Only — Do NOT Implement Yet)

1. **Dependencies (`app/pubspec.yaml`):** Replace `vector_map_tiles`, `vector_map_tiles_pmtiles`, and `vector_tile_renderer` with pinned `flutter_map_vector_tiles: 2.12.0` (keep `pmtiles: ^1.3.0`, `flutter_map: ^8.4.0`, `latlong2: ^0.9.1`).
2. **Thin offline PMTiles adapter (`app/lib/map/offline_pmtiles_provider.dart`):** Wrap `PmTilesArchive.from(...)` into `flutter_map_vector_tiles`'s `VectorTileProvider` interface with `maximumZoom: 15`, zero HTTP calls, and `diskCacheMaximumSizeInBytes: 0`.
3. **Style sheet (`app/lib/map/offline_pmtiles_theme.dart`):** Author a clean MapLibre v8 **LIGHT-only** JSON style using `coalesce(name:zh-Hant, name:zh, name)`:
   - `LabelMode.screen` collision detection ON
   - `places_locality` z10+, `places_subplace` z12+, `roads_labels_major` z12+, `roads_labels_minor` **z17+ overzoom only**
   - Thin halo (`text-halo-width: 0.75`, `text-halo-blur: 0`) — zero shadow blur
   - Wide `symbol-spacing` (400–500px) to eliminate repeats; horizontal `places_*` labels
   - Zero commercial POI/shop layers
4. **Update all 4 map surfaces (`maxZoom: 18.0`, source `maximumZoom: 15`):**
   - `HomeMapFirstScreen`
   - `NearbyMapScreen`
   - `RouteShapeMapCard`
   - `WalkLegMapScreen` — also add marker separation / offset when start & end pins are close (`< 24px` screen distance) and fit-bounds padding tuned for deep zoom
   - Clamp `+`/`−` zoom buttons cleanly to `[10.0, 18.0]` on all 4 surfaces.
5. **Verification gate:** Targeted widget tests + real-font Light/Dark screenshot check + S24 on-device visual sign-off before deleting legacy fallbacks.

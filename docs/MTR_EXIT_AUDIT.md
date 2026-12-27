# HopHK Transit — MTR Exit Coordinates Audit (`T30`)

- **Date:** 2026-12-27
- **Status:** Source gate **blocked** for exit-level extraction — audit + recommender/UI fallback delivered; **NO exits fabricated**.

## 1. Current Coverage in DB / Seed
| Table / Asset | MTR/AEL Stations | Exit-Level Coordinates | Notes |
|---|---|---|---|
| `pipeline/data/osm_rail_stations.json` | 97 | **0 / 97 (0%)** | Station centroids only (`coord_source=osm_odbl`) |
| `pipeline/schema/ddl.sql` (v3) | — | No `mtr_exit` table | Core static DB has no exit table yet |
| `docs/ROUTING_RULES.md` §2.4 | 4 deep stations | Penalties only | `ADM +150s`, `HKU +180s`, `SYP +180s`, `HOM +150s` unchanged |

**Measured exit coverage:** `0 / 97` (`0.0%`). All MTR/AEL access/egress walks currently use station centroid fallback (`isEstimated = true`).

## 2. Source Gate Check (LandsD / CSDI 3D Indoor Map & Network)
- `docs/LICENCES.md` records `CSDI Portal / LandsD` `PedRouteRelTerminalPoly` as **Tier A station centroids only, NOT exit-level points**.
- Extracting individual MTR exit letter/coordinates from LandsD 3D Indoor Map/Network requires verifying separate dataset-level licence/attribution/logo/redistribution terms (and confirming exit-letter completeness across all 97 stations).
- **Per T30 source gate rule:** stopped before extracting unverified exit points; **zero exits fabricated**.

## 3. Delivered in `T30`
- Pure-Dart `MtrExitRecommender` (`app/lib/routing/mtr_exit_recommender.dart`) with:
  - Real-exit nearest selection (`Haversine × 1.30` urban detour / `1.2 m/s` -> e.g. `Exit E · 3 min walk`, `isEstimated: false`).
  - Honest centroid fallback (`Exit (est.) · N min walk`, `isEstimated: true` — never invents an exit letter).
  - `loadMtrExitsSafely(db)` checking `sqlite_master` for optional `mtr_exit` table (100% v2-LKG safe).
- Planner UI shows `leg_mtr_exit_<routeCode>` chip on `MTR`/`AEL` legs with explicit `Exit (est.)` fallback when exit coords are absent.
- Deep-station penalties (`ADM`, `HKU`, `SYP`, `HOM`) remain unchanged.

## 4. Open Decision for Doll Gate
1. Approve a dedicated licence/terms check & ETL task for LandsD 3D Indoor Map exit points (or OSM `railway=subway_entrance` under ODbL, kept strictly separate from core Tier-A tables if needed).
2. Or keep honest `Exit (est.)` centroid fallback until post-v3 publish.

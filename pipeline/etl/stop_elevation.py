"""Optional per-stop elevation seed loader (PLAN-12-FIX2, mirrors walk_penalty).

Source: CSDI 3D Pedestrian Network (landsd_rcd_1637222018065_52265, returnZ=true).
Licence: CSDI Terms and Conditions of Use, cl. 3 (Tier A with attribution:
  "Source: Government of HKSAR / CSDI Portal / Lands Department").

No schema user_version bump: creates optional table `stop_elevation` if absent.
"""

from __future__ import annotations

import json
import math
import sqlite3
from pathlib import Path
from typing import Any

DEFAULT_STOP_ELEVATION_SEED = (
    Path(__file__).resolve().parent.parent / "data" / "stop_elevation_seed.json"
)


def load_stop_elevation_to_sqlite(
    conn: sqlite3.Connection,
    seed_path: Path = DEFAULT_STOP_ELEVATION_SEED,
) -> dict[str, Any]:
    """Load stop_elevation_seed.json into optional table `stop_elevation`.

    Table schema:
      stop_elevation(stop_uid TEXT PRIMARY KEY, elevation_m REAL)
    """
    payload = json.loads(Path(seed_path).read_text(encoding="utf-8"))
    raw_elevations = payload.get("elevations") or payload.get("stops") or {}
    if isinstance(raw_elevations, dict):
        items = list(raw_elevations.items())
    elif isinstance(raw_elevations, list):
        items = [
            (row.get("stop_uid", ""), row.get("elevation_m"))
            for row in raw_elevations
            if isinstance(row, dict)
        ]
    else:
        raise ValueError("stop_elevation seed missing dict/list `elevations`")

    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS stop_elevation (
            stop_uid TEXT PRIMARY KEY,
            elevation_m REAL NOT NULL
        )
        """
    )

    inserted = 0
    quarantined = 0
    seen: set[str] = set()
    rows_to_insert: list[tuple[str, float]] = []

    for stop_uid, elev in items:
        uid = str(stop_uid or "").strip()
        if not uid or uid in seen:
            quarantined += 1
            continue
        try:
            elev_f = float(elev)
        except (TypeError, ValueError):
            quarantined += 1
            continue
        if math.isnan(elev_f) or math.isinf(elev_f):
            quarantined += 1
            continue
        seen.add(uid)
        rows_to_insert.append((uid, round(elev_f, 2)))
        inserted += 1

    conn.executemany(
        "INSERT OR REPLACE INTO stop_elevation (stop_uid, elevation_m) VALUES (?, ?)",
        rows_to_insert,
    )
    return {"row_count": inserted, "quarantined": quarantined}

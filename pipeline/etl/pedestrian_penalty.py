"""Heuristic walk-penalty seed ETL (T32c, Option A).

Source: CSDI Portal downloadable datasets (NO Map API calls):
  - 3D Pedestrian Network: landsd_rcd_1637222018065_52265
  - 3D Indoor Network:     landsd_rcd_1742809197336_78665
Licence: CSDI Terms and Conditions of Use, cl. 3 (Tier A with attribution:
  "Source: Government of HKSAR / CSDI Portal / Lands Department").
"""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path
from typing import Any

CAP_MAX = 3

FEATURE_TYPE_MAP: dict[int, str] = {
    30: "signalized",
    31: "zebra",
    32: "zebra",  # Crossing - Cautionary folded into zebra/unsignalized bucket per T32c spec
    2: "footbridge",
    4: "subway",
    12: "stairs",
    8: "escalator",
    10: "lift",
}

DEFAULT_WALK_PENALTY_SEED = (
    Path(__file__).resolve().parent.parent / "data" / "walk_penalty_seed.json"
)


def cap_count(value: int) -> int:
    return max(0, min(CAP_MAX, int(value)))


def load_walk_penalty_to_sqlite(
    conn: sqlite3.Connection,
    seed_path: Path = DEFAULT_WALK_PENALTY_SEED,
) -> dict[str, Any]:
    """Load walk_penalty_seed.json into the optional v3 walk_penalty table."""
    payload = json.loads(Path(seed_path).read_text(encoding="utf-8"))
    profiles = payload.get("profiles", {})
    inserted = 0
    quarantined = 0
    seen: set[str] = set()

    if isinstance(profiles, dict):
        items = list(profiles.items())
    else:
        items = [(row.get("stop_uid", ""), row) for row in profiles if isinstance(row, dict)]

    for stop_uid, row in items:
        uid = str(stop_uid or "").strip()
        if not uid or uid in seen or not isinstance(row, dict):
            quarantined += 1
            continue
        seen.add(uid)
        vals = {
            k: cap_count(row.get(k, 0))
            for k in ("signalized", "zebra", "footbridge", "subway", "stairs", "escalator", "lift")
        }
        try:
            covered_frac = float(row.get("covered_frac", 0.0))
        except (TypeError, ValueError):
            covered_frac = 0.0
        covered_frac = max(0.0, min(1.0, covered_frac))
        if all(v == 0 for v in vals.values()) and covered_frac == 0.0:
            quarantined += 1
            continue
        conn.execute(
            """
            INSERT OR REPLACE INTO walk_penalty (
                stop_uid, signalized, zebra, footbridge, subway,
                stairs, escalator, lift, covered_frac
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                uid,
                vals["signalized"],
                vals["zebra"],
                vals["footbridge"],
                vals["subway"],
                vals["stairs"],
                vals["escalator"],
                vals["lift"],
                round(covered_frac, 4),
            ),
        )
        inserted += 1

    return {"row_count": inserted, "quarantined": quarantined}

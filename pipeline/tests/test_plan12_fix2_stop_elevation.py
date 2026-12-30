"""Unit tests for optional stop_elevation SQLite loader (PLAN-12-FIX2)."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.etl.stop_elevation import load_stop_elevation_to_sqlite


def test_load_stop_elevation_creates_optional_table_without_schema_bump(tmp_path: Path) -> None:
    seed = tmp_path / "stop_elevation_seed.json"
    seed.write_text(
        json.dumps(
            {
                "source_id": "csdi_3d_pedestrian_network",
                "elevations": {
                    "KMB:8C6EF1266E4EE05B": 14.6,
                    "KMB:F718BAC64885E69E": 46.9,
                    "": 10.0,
                    "KMB:BAD": "not-a-number",
                },
            }
        ),
        encoding="utf-8",
    )

    conn = sqlite3.connect(":memory:")
    try:
        conn.execute("PRAGMA user_version = 4;")
        summary = load_stop_elevation_to_sqlite(conn, seed)
        assert summary == {"row_count": 2, "quarantined": 2}
        assert conn.execute("PRAGMA user_version;").fetchone()[0] == 4
        rows = dict(conn.execute("SELECT stop_uid, elevation_m FROM stop_elevation").fetchall())
        assert rows == {"KMB:8C6EF1266E4EE05B": 14.6, "KMB:F718BAC64885E69E": 46.9}
    finally:
        conn.close()

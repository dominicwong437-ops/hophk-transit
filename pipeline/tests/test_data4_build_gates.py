"""DATA-4 blocking `build_database()` integration proof & fail-closed gate tests."""

from __future__ import annotations

import shutil
import sqlite3
from pathlib import Path

from pipeline.build_db import build_database

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
FIXTURES_DIR = REPO_ROOT / "pipeline" / "fixtures"


def test_build_database_fixture_integration_proof(tmp_path: Path):
    """Real build_database() run on repo fixtures asserting all 4 DATA-4 invariants:
    (a) td_gtfs_fares inserted_rows > 0
    (b) NLB fare_stage rows preserved unclobbered
    (c) waypoints_shape applied > 0
    (d) failed_gates == []
    """
    out_db = tmp_path / "hophk.db"
    manifest = build_database(
        out_path=out_db,
        manifest_path=tmp_path / "manifest.json",
        gz_out_path=tmp_path / "hophk.db.gz",
        fixtures_dir=FIXTURES_DIR,
        data_version="data4-fixture-proof",
        allow_quarantine=True,
    )
    assert manifest["failed_gates"] == []

    conn = sqlite3.connect(out_db)
    try:
        fare_meta = conn.execute(
            "SELECT row_count FROM build_meta WHERE module = 'td_gtfs_fares'"
        ).fetchone()
        assert fare_meta is not None and fare_meta[0] > 0

        nlb_rows = conn.execute(
            "SELECT COUNT(*) FROM fare_stage fs JOIN route r ON r.route_uid = fs.route_uid WHERE r.operator = 'NLB'"
        ).fetchone()[0]
        assert nlb_rows > 0

        wp_meta = conn.execute(
            "SELECT row_count FROM build_meta WHERE module = 'waypoints_shape'"
        ).fetchone()
        assert wp_meta is not None and wp_meta[0] > 0

        wp_table = conn.execute(
            "SELECT COUNT(*) FROM route_shape WHERE source_type = 'waypoints'"
        ).fetchone()[0]
        assert wp_table == wp_meta[0]
    finally:
        conn.close()


def test_missing_and_corrupt_waypoints_seed_fail_gate(tmp_path: Path):
    """Missing or corrupt waypoints seed MUST trigger waypoints_shape_integrity gate failure."""
    missing = tmp_path / "does_not_exist.json"
    m_missing = build_database(
        out_path=tmp_path / "m1.db",
        manifest_path=tmp_path / "m1.json",
        gz_out_path=tmp_path / "m1.db.gz",
        fixtures_dir=FIXTURES_DIR,
        data_version="data4-neg-missing",
        allow_quarantine=True,
        waypoints_seed_path=missing,
    )
    assert "waypoints_shape_integrity" in m_missing["failed_gates"]

    corrupt = tmp_path / "corrupt.json"
    corrupt.write_text("{not valid json", encoding="utf-8")
    m_corrupt = build_database(
        out_path=tmp_path / "m2.db",
        manifest_path=tmp_path / "m2.json",
        gz_out_path=tmp_path / "m2.db.gz",
        fixtures_dir=FIXTURES_DIR,
        data_version="data4-neg-corrupt",
        allow_quarantine=True,
        waypoints_seed_path=corrupt,
    )
    assert "waypoints_shape_integrity" in m_corrupt["failed_gates"]


def test_zero_inserted_fares_on_live_shaped_input_fails_gate(tmp_path: Path):
    """When fare_rules has live-shaped 4-part IDs matching zero active routes,
    td_gtfs_fares_populated MUST fail closed.
    """
    fx = tmp_path / "fx"
    shutil.copytree(FIXTURES_DIR, fx)
    # Valid 4-part fare ID for non-existent route 999999 -> fare_rules_ok == 1, inserted_rows == 0.
    (fx / "gtfs_en" / "fare_attributes.txt").write_text(
        "fare_id,price,currency_type,payment_method,transfers\n"
        "999999-1-1-2,6.50,HKD,0,0\n",
        encoding="utf-8",
    )
    (fx / "gtfs_en" / "fare_rules.txt").write_text(
        "fare_id,route_id,origin_id,destination_id\n"
        "999999-1-1-2,999999,S1,S2\n",
        encoding="utf-8",
    )

    manifest = build_database(
        out_path=tmp_path / "f1.db",
        manifest_path=tmp_path / "f1.json",
        gz_out_path=tmp_path / "f1.db.gz",
        fixtures_dir=fx,
        data_version="data4-neg-fares",
        allow_quarantine=True,
    )
    assert "td_gtfs_fares_populated" in manifest["failed_gates"]

"""Offline tests for T4 KMB/LWB ETL parser and fixtures."""

from __future__ import annotations

import sqlite3
from pathlib import Path

from pipeline.etl.kmb_lwb import (
    JOINT_AGENCIES,
    KMB_FAMILY_AGENCIES,
    load_kmb_lwb_to_sqlite,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURES_DIR = REPO_ROOT / "pipeline" / "fixtures"


def test_kmb_lwb_split_joint_and_quarantine() -> None:
    conn = sqlite3.connect(":memory:")
    report = load_kmb_lwb_to_sqlite(conn)

    # KMB vs LWB split via GTFS agency_id + joint ops present with 1 row each
    assert set(report["operator_route_counts"].keys()) == KMB_FAMILY_AGENCIES
    for op in KMB_FAMILY_AGENCIES:
        assert report["operator_route_counts"][op] == 1

    # Joint-op is_joint_op=1, non-joint is_joint_op=0, no double-count
    joint_rows = conn.execute(
        "SELECT operator, COUNT(*), SUM(is_joint_op) FROM route WHERE operator IN ('KMB+CTB', 'LWB+CTB') GROUP BY operator"
    ).fetchall()
    assert len(joint_rows) == len(JOINT_AGENCIES)
    for op, cnt, joint_sum in joint_rows:
        assert cnt == 1, f"{op} should not be double-counted"
        assert joint_sum == 1, f"{op} must have is_joint_op=1"

    non_joint_bad = conn.execute(
        "SELECT COUNT(*) FROM route WHERE operator NOT IN ('KMB+CTB', 'LWB+CTB') AND is_joint_op != 0"
    ).fetchone()[0]
    assert non_joint_bad == 0

    # gtfs_id preserved from TD GTFS lookup
    missing_gtfs = conn.execute("SELECT COUNT(*) FROM route WHERE gtfs_id IS NULL OR gtfs_id = ''").fetchone()[0]
    assert missing_gtfs == 0

    # source_provenance populated for all 3 KMB sources
    assert report["table_counts"]["source_provenance"] == 3

    # Quarantine contains bad bound and orphan stop
    reasons = {q["reason"] for q in report["quarantine"]}
    assert "unknown_bound:X" in reasons
    assert "orphan_stop:ORPHAN999" in reasons

    conn.close()


def test_kmb_lwb_integrity_and_has_eta() -> None:
    conn = sqlite3.connect(":memory:")
    load_kmb_lwb_to_sqlite(conn)

    # dup PK = 0
    assert (
        conn.execute("SELECT COUNT(*) FROM (SELECT route_uid FROM route GROUP BY route_uid HAVING COUNT(*) > 1)").fetchone()[0]
        == 0
    )
    assert (
        conn.execute("SELECT COUNT(*) FROM (SELECT stop_uid FROM stop GROUP BY stop_uid HAVING COUNT(*) > 1)").fetchone()[0]
        == 0
    )
    assert (
        conn.execute("SELECT COUNT(*) FROM (SELECT route_uid, seq FROM route_stop GROUP BY route_uid, seq HAVING COUNT(*) > 1)").fetchone()[0]
        == 0
    )

    # orphan FK = 0
    assert (
        conn.execute(
            "SELECT COUNT(*) FROM route_stop rs LEFT JOIN route r ON rs.route_uid = r.route_uid WHERE r.route_uid IS NULL"
        ).fetchone()[0]
        == 0
    )
    assert (
        conn.execute(
            "SELECT COUNT(*) FROM route_stop rs LEFT JOIN stop s ON rs.stop_uid = s.stop_uid WHERE s.stop_uid IS NULL"
        ).fetchone()[0]
        == 0
    )

    # has_eta = 1 on all route_stop rows
    assert conn.execute("SELECT COUNT(*) FROM route_stop WHERE has_eta != 1").fetchone()[0] == 0

    # contiguous route_stop.seq (1..N)
    route_uids = [r[0] for r in conn.execute("SELECT DISTINCT route_uid FROM route_stop").fetchall()]
    assert len(route_uids) == 4
    for ruid in route_uids:
        seqs = [
            r[0]
            for r in conn.execute("SELECT seq FROM route_stop WHERE route_uid = ? ORDER BY seq", (ruid,)).fetchall()
        ]
        assert seqs == list(range(1, len(seqs) + 1))

    conn.close()


def test_all_fixtures_under_50kb() -> None:
    oversized = [p for p in FIXTURES_DIR.rglob("*") if p.is_file() and p.stat().st_size > 50 * 1024]
    assert oversized == [], f"Oversized fixture files: {oversized}"

"""Offline tests for T3 TD GTFS ETL parser and trimmed fixtures."""

from __future__ import annotations

import sqlite3
from pathlib import Path

from pipeline.etl.td_gtfs import (
    ALLOWLIST_AGENCIES,
    EXCLUDED_AGENCIES,
    JOINT_ALLOWLIST,
    load_gtfs_to_sqlite,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURES_DIR = REPO_ROOT / "pipeline" / "fixtures"


def test_gtfs_etl_allowlist_joint_and_quarantine() -> None:
    conn = sqlite3.connect(":memory:")
    report = load_gtfs_to_sqlite(conn)

    # Every allowlisted agency present with expected count (1 route each in fixture)
    assert set(report["agency_route_counts"].keys()) == ALLOWLIST_AGENCIES
    for agency in ALLOWLIST_AGENCIES:
        expected = 3 if agency in ("TRAM", "FERRY") else 1
        assert report["agency_route_counts"][agency] == expected

    # No excluded or unknown agency made it into route table
    operators = {r[0] for r in conn.execute("SELECT DISTINCT operator FROM route").fetchall()}
    assert operators == ALLOWLIST_AGENCIES
    assert operators.isdisjoint(EXCLUDED_AGENCIES)
    assert "UNK" not in operators

    # Joint ops flagged is_joint_op=1 and not double-counted
    joint_rows = conn.execute(
        "SELECT operator, COUNT(*), SUM(is_joint_op) FROM route WHERE operator IN ('KMB+CTB', 'LWB+CTB') GROUP BY operator"
    ).fetchall()
    assert len(joint_rows) == len(JOINT_ALLOWLIST)
    for op, cnt, joint_sum in joint_rows:
        assert cnt == 1, f"{op} should not be double-counted"
        assert joint_sum == 1, f"{op} must have is_joint_op=1"

    # Non-joint ops have is_joint_op=0
    non_joint_bad = conn.execute(
        "SELECT COUNT(*) FROM route WHERE operator NOT IN ('KMB+CTB', 'LWB+CTB') AND is_joint_op != 0"
    ).fetchone()[0]
    assert non_joint_bad == 0

    # Quarantine contains DB, XB, PI, PTRAM, UNK, and unknown_bound:99
    q_reasons = {(q["agency_id"], q["reason"]) for q in report["quarantine"]}
    for ex in EXCLUDED_AGENCIES:
        assert (ex, "excluded_agency") in q_reasons
    assert ("UNK", "unknown_agency") in q_reasons
    assert ("KMB", "unknown_bound:99") in q_reasons

    # Raw fare_rules deferred (not imported)
    assert report["fare_rules_imported"] is False
    assert report["table_counts"]["fare_stage"] == 0
    assert "KMB" in report["fare_stage_summary"]
    assert report["fare_stage_summary"]["KMB"]["routes_with_fare_rules"] == 1
    assert report["fare_stage_summary"]["CTB"]["routes_with_fare_rules"] == 1
    assert report["fare_stage_summary"]["CTB"]["routes_missing_fare_rules"] == 0
    assert report["fare_stage_summary"]["LRTFeeder"]["routes_missing_fare_rules"] == 1

    conn.close()


def test_gtfs_etl_integrity_pk_fk_and_contiguous_seq() -> None:
    conn = sqlite3.connect(":memory:")
    load_gtfs_to_sqlite(conn)

    # Duplicate PK checks = 0
    dup_route = conn.execute(
        "SELECT COUNT(*) FROM (SELECT route_uid FROM route GROUP BY route_uid HAVING COUNT(*) > 1)"
    ).fetchone()[0]
    dup_stop = conn.execute(
        "SELECT COUNT(*) FROM (SELECT stop_uid FROM stop GROUP BY stop_uid HAVING COUNT(*) > 1)"
    ).fetchone()[0]
    dup_rs = conn.execute(
        "SELECT COUNT(*) FROM (SELECT route_uid, seq FROM route_stop GROUP BY route_uid, seq HAVING COUNT(*) > 1)"
    ).fetchone()[0]
    assert dup_route == 0
    assert dup_stop == 0
    assert dup_rs == 0

    # Orphan FK checks = 0
    orphan_rs_route = conn.execute(
        "SELECT COUNT(*) FROM route_stop rs LEFT JOIN route r ON rs.route_uid = r.route_uid WHERE r.route_uid IS NULL"
    ).fetchone()[0]
    orphan_rs_stop = conn.execute(
        "SELECT COUNT(*) FROM route_stop rs LEFT JOIN stop s ON rs.stop_uid = s.stop_uid WHERE s.stop_uid IS NULL"
    ).fetchone()[0]
    orphan_cal = conn.execute(
        "SELECT COUNT(*) FROM service_calendar sc LEFT JOIN route r ON sc.route_uid = r.route_uid WHERE r.route_uid IS NULL"
    ).fetchone()[0]
    orphan_freq = conn.execute(
        "SELECT COUNT(*) FROM frequency f LEFT JOIN route r ON f.route_uid = r.route_uid WHERE r.route_uid IS NULL"
    ).fetchone()[0]
    orphan_fl = conn.execute(
        "SELECT COUNT(*) FROM first_last fl LEFT JOIN route r ON fl.route_uid = r.route_uid WHERE r.route_uid IS NULL"
    ).fetchone()[0]
    assert (orphan_rs_route, orphan_rs_stop, orphan_cal, orphan_freq, orphan_fl) == (0, 0, 0, 0, 0)

    # route_stop.seq contiguous (1..N) per route_uid
    route_uids = [r[0] for r in conn.execute("SELECT DISTINCT route_uid FROM route_stop").fetchall()]
    assert len(route_uids) == 14
    for ruid in route_uids:
        seqs = [
            r[0]
            for r in conn.execute(
                "SELECT seq FROM route_stop WHERE route_uid = ? ORDER BY seq", (ruid,)
            ).fetchall()
        ]
        assert seqs == list(range(1, len(seqs) + 1)), f"Non-contiguous seq for {ruid}: {seqs}"

    conn.close()


def test_all_fixtures_under_50kb() -> None:
    oversized = [p for p in FIXTURES_DIR.rglob("*") if p.is_file() and p.stat().st_size > 50 * 1024]
    assert oversized == [], f"Oversized fixture files: {oversized}"

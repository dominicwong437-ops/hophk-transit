"""Offline tests for T4 KMB/LWB ETL parser, T3->T4 merge, and quarantine rules."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.etl.kmb_lwb import (
    JOINT_AGENCIES,
    KMB_FAMILY_AGENCIES,
    load_kmb_lwb_to_sqlite,
)
from pipeline.etl.td_gtfs import load_gtfs_to_sqlite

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


def test_t3_to_t4_merge_single_canonical_route_and_no_tail_rows() -> None:
    conn = sqlite3.connect(":memory:")
    load_gtfs_to_sqlite(conn)

    # Inject a synthetic GTFS tail stop (seq=99) on KMB:1A:O:1 to verify T4 deletes stale rows.
    conn.execute(
        "INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES ('KMB:1A:O:1', 99, 'gtfs:S1', 0)"
    )
    conn.commit()

    load_kmb_lwb_to_sqlite(conn)

    # Exactly 1 route row per KMB-family route (no gtfs:* duplicates)
    kmb_routes = conn.execute(
        "SELECT route_uid, operator FROM route WHERE operator IN ('KMB', 'LWB', 'KMB+CTB', 'LWB+CTB')"
    ).fetchall()
    assert len(kmb_routes) == 4
    assert all(not ruid.startswith("gtfs:") for ruid, _ in kmb_routes)

    # GTFS service_calendar / frequency / first_last join cleanly on canonical route_uid
    cal_joined = conn.execute(
        "SELECT COUNT(*) FROM service_calendar sc JOIN route r ON sc.route_uid = r.route_uid "
        "WHERE r.operator IN ('KMB', 'LWB', 'KMB+CTB', 'LWB+CTB')"
    ).fetchone()[0]
    freq_joined = conn.execute(
        "SELECT COUNT(*) FROM frequency f JOIN route r ON f.route_uid = r.route_uid "
        "WHERE r.operator IN ('KMB', 'LWB', 'KMB+CTB', 'LWB+CTB')"
    ).fetchone()[0]
    fl_joined = conn.execute(
        "SELECT COUNT(*) FROM first_last fl JOIN route r ON fl.route_uid = r.route_uid "
        "WHERE r.operator IN ('KMB', 'LWB', 'KMB+CTB', 'LWB+CTB')"
    ).fetchone()[0]
    assert cal_joined == 4
    assert freq_joined >= 3
    assert fl_joined == 4

    # All KMB-family route_stop rows have has_eta = 1 and zero leftover seq=99 tail row
    assert (
        conn.execute(
            "SELECT COUNT(*) FROM route_stop rs JOIN route r ON rs.route_uid = r.route_uid "
            "WHERE r.operator IN ('KMB', 'LWB', 'KMB+CTB', 'LWB+CTB') AND rs.has_eta != 1"
        ).fetchone()[0]
        == 0
    )
    assert (
        conn.execute("SELECT COUNT(*) FROM route_stop WHERE route_uid = 'KMB:1A:O:1' AND seq = 99").fetchone()[0]
        == 0
    )

    conn.close()


def test_kmb_lwb_quarantine_seq_coords_miss_and_collision(tmp_path: Path) -> None:
    gtfs_dir = tmp_path / "gtfs_en"
    gtfs_dir.mkdir()
    (gtfs_dir / "routes.txt").write_text(
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        "1001,KMB,1A,Star Ferry - Sau Mau Ping,3\n"
        "1002,KMB,COLL,Origin - Dest,3\n"
        "1003,LWB,COLL,Origin - Dest,3\n"
        "1004,KMB,GAP1,Origin - Dest,3\n"
        "1005,KMB,DUP1,Origin - Dest,3\n"
        "1006,KMB,FLT1,Origin - Dest,3\n"
        "1007,KMB,BOOL1,Origin - Dest,3\n"
        "1008,KMB,UNI1,Origin - Dest,3\n",
        encoding="utf-8",
    )

    kmb_dir = tmp_path / "kmb"
    kmb_dir.mkdir()
    (kmb_dir / "routes.json").write_text(
        json.dumps(
            {
                "data": [
                    {"route": "1A", "bound": "O", "service_type": "1"},
                    {"route": "COLL", "bound": "O", "service_type": "1"},
                    {"route": "MISS1", "bound": "O", "service_type": "1"},
                    {"route": "GAP1", "bound": "O", "service_type": "1"},
                    {"route": "DUP1", "bound": "O", "service_type": "1"},
                    {"route": "FLT1", "bound": "O", "service_type": "1"},
                    {"route": "BOOL1", "bound": "O", "service_type": "1"},
                    {"route": "UNI1", "bound": "O", "service_type": "1"},
                ]
            }
        ),
        encoding="utf-8",
    )
    (kmb_dir / "stops.json").write_text(
        json.dumps(
            {
                "data": [
                    {"stop": "S1", "name_en": "OK", "name_tc": "OK", "lat": "22.30", "long": "114.17"},
                    {"stop": "S2", "name_en": "OK2", "name_tc": "OK2", "lat": "22.31", "long": "114.18"},
                    {"stop": "BAD_OOR", "name_en": "OOR", "name_tc": "OOR", "lat": "25.00", "long": "114.17"},
                    {"stop": "BAD_NAN", "name_en": "NAN", "name_tc": "NAN", "lat": "oops", "long": "114.17"},
                ]
            }
        ),
        encoding="utf-8",
    )
    (kmb_dir / "route_stops.json").write_text(
        json.dumps(
            {
                "data": [
                    {"route": "GAP1", "bound": "O", "service_type": "1", "seq": "1", "stop": "S1"},
                    {"route": "GAP1", "bound": "O", "service_type": "1", "seq": "3", "stop": "S2"},
                    {"route": "DUP1", "bound": "O", "service_type": "1", "seq": "1", "stop": "S1"},
                    {"route": "DUP1", "bound": "O", "service_type": "1", "seq": "1", "stop": "S2"},
                    {"route": "FLT1", "bound": "O", "service_type": "1", "seq": 1.5, "stop": "S1"},
                    {"route": "BOOL1", "bound": "O", "service_type": "1", "seq": True, "stop": "S1"},
                    {"route": "UNI1", "bound": "O", "service_type": "1", "seq": "²", "stop": "S1"},
                ]
            }
        ),
        encoding="utf-8",
    )

    conn = sqlite3.connect(":memory:")
    report = load_kmb_lwb_to_sqlite(conn, kmb_dir=kmb_dir, gtfs_en_dir=gtfs_dir)
    reasons = {q["reason"] for q in report["quarantine"]}

    assert "gtfs_agency_collision" in reasons
    assert "gtfs_lookup_miss" in reasons
    assert "gap_seq" in reasons
    assert "dup_seq" in reasons
    assert "invalid_seq:1.5" in reasons
    assert "invalid_seq:True" in reasons
    assert "invalid_seq:²" in reasons
    assert "invalid_or_out_of_hk_coords" in reasons

    # Only 1A, GAP1, DUP1, FLT1, BOOL1, UNI1 routes inserted (COLL and MISS1 quarantined); all bad route_stops have 0 rows inserted.
    assert conn.execute("SELECT COUNT(*) FROM route").fetchone()[0] == 6
    assert conn.execute("SELECT COUNT(*) FROM stop").fetchone()[0] == 2
    assert conn.execute("SELECT COUNT(*) FROM route_stop").fetchone()[0] == 0

    conn.close()


def test_all_fixtures_under_50kb() -> None:
    oversized = [p for p in FIXTURES_DIR.rglob("*") if p.is_file() and p.stat().st_size > 50 * 1024]
    assert oversized == [], f"Oversized fixture files: {oversized}"

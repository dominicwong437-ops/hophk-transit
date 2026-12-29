"""Targeted unit tests for DATA-1 / DATA-1-fix compact TD GTFS fare_stage ETL."""

from __future__ import annotations

import sqlite3
import sys
from pathlib import Path

PIPELINE_DIR = Path(__file__).resolve().parent.parent
if str(PIPELINE_DIR) not in sys.path:
    sys.path.insert(0, str(PIPELINE_DIR))

from etl.td_gtfs_fares import apply_td_gtfs_fares_to_sqlite, load_compressed_td_gtfs_fares  # noqa: E402


def _make_schema(conn: sqlite3.Connection) -> None:
    conn.execute(
        "CREATE TABLE route (route_uid TEXT PRIMARY KEY, operator TEXT, route_code TEXT, bound TEXT, gtfs_id TEXT, active INTEGER)"
    )
    conn.execute("CREATE TABLE route_stop (route_uid TEXT, seq INTEGER, stop_uid TEXT)")
    conn.execute(
        """
        CREATE TABLE fare_stage (
            route_uid TEXT, from_seq INTEGER, to_seq INTEGER, day_type TEXT,
            fare_full_cents INTEGER, fare_half_cents INTEGER, source_id TEXT,
            concession_eligible INTEGER, bbi_group TEXT
        )
        """
    )


def test_load_compressed_td_gtfs_fares_merges_consecutive_steps(tmp_path: Path):
    (tmp_path / "fare_attributes.txt").write_text(
        "fare_id,price,currency_type,payment_method,transfers,agency_id\n"
        "1001-1-1-2,6.7,HKD,0,0,KMB\n"
        "1001-1-1-3,6.7,HKD,0,0,KMB\n"
        "1001-1-2-3,6.7,HKD,0,0,KMB\n"
        "1001-1-3-4,4.8,HKD,0,0,KMB\n"
        "1001-1-4-5,4.8,HKD,0,0,KMB\n",
        encoding="utf-8",
    )
    (tmp_path / "fare_rules.txt").write_text(
        "fare_id,route_id,origin_id,destination_id\n"
        "1001-1-1-2,1001,S1,S2\n"
        "1001-1-1-3,1001,S1,S3\n"
        "1001-1-2-3,1001,S2,S3\n"
        "1001-1-3-4,1001,S3,S4\n"
        "1001-1-4-5,1001,S4,S5\n",
        encoding="utf-8",
    )

    compressed, stats = load_compressed_td_gtfs_fares(tmp_path)
    assert stats["fare_rules_ok"] == 5
    assert compressed[("1001", "1")] == [(1, 670), (3, 480)]


def test_fail_closed_missing_bound_and_bound_keyed_mtr_bus(tmp_path: Path):
    """DATA-1-fix Item 2: NO silent opposite-bound fallback; MTR_BUS matches code + bound."""
    (tmp_path / "fare_attributes.txt").write_text(
        "fare_id,price,currency_type,payment_method,transfers,agency_id\n"
        "1001-1-1-2,6.7,HKD,0,0,KMB\n"
        "8422-1-1-2,5.1,HKD,0,0,LRTFeeder\n",
        encoding="utf-8",
    )
    (tmp_path / "fare_rules.txt").write_text(
        "fare_id,route_id,origin_id,destination_id\n"
        "1001-1-1-2,1001,S1,S2\n"
        "8422-1-1-2,8422,L1,L2\n",
        encoding="utf-8",
    )

    conn = sqlite3.connect(":memory:")
    _make_schema(conn)
    conn.executemany(
        "INSERT INTO route VALUES (?, ?, ?, ?, ?, 1)",
        [
            ("KMB:1:O:1", "KMB", "1", "O", "1001"),
            ("KMB:1:I:1", "KMB", "1", "I", "1001"),  # missing bound=2 in fare_rules
            ("LRTFeeder:506:O:1", "LRTFeeder", "506", "O", "8422"),
            ("MTR_BUS:506-1:O:1", "MTR_BUS", "506-1", "O", None),  # matches (506, '1')
            ("MTR_BUS:506-1:I:1", "MTR_BUS", "506-1", "I", None),  # missing (506, '2')
        ],
    )
    for uid in ("KMB:1:O:1", "KMB:1:I:1", "LRTFeeder:506:O:1", "MTR_BUS:506-1:O:1", "MTR_BUS:506-1:I:1"):
        conn.execute("INSERT INTO route_stop VALUES (?, 1, 'S1')", (uid,))
        conn.execute("INSERT INTO route_stop VALUES (?, 2, 'S2')", (uid,))

    res = apply_td_gtfs_fares_to_sqlite(conn, tmp_path)
    # KMB:O covered, KMB:I MUST fail closed (not borrow O).
    assert res["by_operator"]["KMB"]["covered"] == 1
    assert res["by_operator"]["KMB"]["total"] == 2
    assert res["exceptions"]["KMB"] == [
        {"route_uid": "KMB:1:I:1", "reason": "missing_gtfs_fare:1001:2"}
    ]
    # MTR_BUS:O matches LRTFeeder (506, O), MTR_BUS:I MUST fail closed.
    assert res["by_operator"]["MTR_BUS"]["covered"] == 1
    assert res["by_operator"]["MTR_BUS"]["total"] == 2
    assert res["exceptions"]["MTR_BUS"] == [
        {"route_uid": "MTR_BUS:506-1:I:1", "reason": "no_lrt_feeder_fare_match:506-1:2"}
    ]


def test_apply_td_gtfs_fares_preserves_existing_nlb_tram_ferry_rows(tmp_path: Path):
    (tmp_path / "fare_attributes.txt").write_text(
        "fare_id,price,currency_type,payment_method,transfers,agency_id\n"
        "1001-1-1-2,6.7,HKD,0,0,KMB\n"
        "2001-1-1-2,8.0,HKD,0,0,CTB\n"
        "3001-1-1-2,5.5,HKD,0,0,GMB\n",
        encoding="utf-8",
    )
    (tmp_path / "fare_rules.txt").write_text(
        "fare_id,route_id,origin_id,destination_id\n"
        "1001-1-1-2,1001,S1,S2\n"
        "2001-1-1-2,2001,C1,C2\n"
        "3001-1-1-2,3001,G1,G2\n",
        encoding="utf-8",
    )
    conn = sqlite3.connect(":memory:")
    _make_schema(conn)
    conn.executemany(
        "INSERT INTO route VALUES (?, ?, ?, ?, ?, 1)",
        [
            ("KMB:1:O:1", "KMB", "1", "O", "1001"),
            ("CTB:2:O:1", "CTB", "2", "O", "2001"),
            ("GMB:3:O:1", "GMB", "3", "O", "3001"),
            ("NLB:3M:O:1", "NLB", "3M", "O", None),
            ("TRAM:4001:O:1", "TRAM", "4001", "O", "4001"),
            ("FERRY:7005:O:1", "FERRY", "7005", "O", "7005"),
        ],
    )
    for uid in ("KMB:1:O:1", "CTB:2:O:1", "GMB:3:O:1"):
        conn.execute("INSERT INTO route_stop VALUES (?, 1, 'S1')", (uid,))
        conn.execute("INSERT INTO route_stop VALUES (?, 2, 'S2')", (uid,))
    # Existing NLB / TRAM / FERRY rows must remain untouched.
    conn.executemany(
        "INSERT INTO fare_stage VALUES (?, 1, 2, 'ALL', ?, NULL, ?, NULL, NULL)",
        [
            ("NLB:3M:O:1", 1120, "nlb_stop"),
            ("TRAM:4001:O:1", 300, "td_gtfs_en"),
            ("FERRY:7005:O:1", 1720, "td_gtfs_en"),
        ],
    )

    res = apply_td_gtfs_fares_to_sqlite(conn, tmp_path)
    assert res["by_operator"]["KMB"]["covered"] == 1
    assert res["by_operator"]["CTB"]["covered"] == 1
    assert res["by_operator"]["GMB"]["covered"] == 1
    preserved = conn.execute(
        "SELECT route_uid, fare_full_cents FROM fare_stage WHERE route_uid IN ('NLB:3M:O:1','TRAM:4001:O:1','FERRY:7005:O:1') ORDER BY route_uid"
    ).fetchall()
    assert preserved == [
        ("FERRY:7005:O:1", 1720),
        ("NLB:3M:O:1", 1120),
        ("TRAM:4001:O:1", 300),
    ]

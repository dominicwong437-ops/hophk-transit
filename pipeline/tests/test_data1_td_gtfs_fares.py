"""Targeted unit tests for DATA-1 compact TD GTFS fare_stage ETL."""

from __future__ import annotations

import sqlite3
import sys
from pathlib import Path

PIPELINE_DIR = Path(__file__).resolve().parent.parent
if str(PIPELINE_DIR) not in sys.path:
    sys.path.insert(0, str(PIPELINE_DIR))

from etl.td_gtfs_fares import apply_td_gtfs_fares_to_sqlite, load_compressed_td_gtfs_fares  # noqa: E402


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


def test_apply_td_gtfs_fares_populates_bus_and_mtr_bus_without_clobbering_nlb(tmp_path: Path):
    (tmp_path / "fare_attributes.txt").write_text(
        "fare_id,price,currency_type,payment_method,transfers,agency_id\n"
        "1001-1-1-2,6.7,HKD,0,0,KMB\n"
        "1001-1-3-4,4.8,HKD,0,0,KMB\n"
        "8422-1-1-2,5.1,HKD,0,0,LRTFeeder\n",
        encoding="utf-8",
    )
    (tmp_path / "fare_rules.txt").write_text(
        "fare_id,route_id,origin_id,destination_id\n"
        "1001-1-1-2,1001,S1,S2\n"
        "1001-1-3-4,1001,S3,S4\n"
        "8422-1-1-2,8422,L1,L2\n",
        encoding="utf-8",
    )

    conn = sqlite3.connect(":memory:")
    conn.execute(
        "CREATE TABLE route (route_uid TEXT PRIMARY KEY, operator TEXT, route_code TEXT, bound TEXT, gtfs_id TEXT, active INTEGER)"
    )
    conn.execute(
        "CREATE TABLE route_stop (route_uid TEXT, seq INTEGER, stop_uid TEXT)"
    )
    conn.execute(
        """
        CREATE TABLE fare_stage (
            route_uid TEXT, from_seq INTEGER, to_seq INTEGER, day_type TEXT,
            fare_full_cents INTEGER, fare_half_cents INTEGER, source_id TEXT,
            concession_eligible INTEGER, bbi_group TEXT
        )
        """
    )
    conn.executemany(
        "INSERT INTO route VALUES (?, ?, ?, ?, ?, 1)",
        [
            ("KMB:1:O:1", "KMB", "1", "O", "1001"),
            ("LRTFeeder:506:O:1", "LRTFeeder", "506", "O", "8422"),
            ("MTR_BUS:506-1:O:1", "MTR_BUS", "506-1", "O", None),
            ("MTR_BUS:K12:O:1", "MTR_BUS", "K12", "O", None),
        ],
    )
    for uid, n in [
        ("KMB:1:O:1", 4),
        ("LRTFeeder:506:O:1", 2),
        ("MTR_BUS:506-1:O:1", 2),
        ("MTR_BUS:K12:O:1", 2),
    ]:
        for s in range(1, n + 1):
            conn.execute("INSERT INTO route_stop VALUES (?, ?, ?)", (uid, s, f"S{s}"))

    res = apply_td_gtfs_fares_to_sqlite(conn, tmp_path)
    assert res["by_operator"]["KMB"]["covered"] == 1
    assert res["by_operator"]["LRTFeeder"]["covered"] == 1
    assert res["by_operator"]["MTR_BUS"]["covered"] == 1
    assert res["by_operator"]["MTR_BUS"]["total"] == 2
    assert len(res["exceptions"]["MTR_BUS"]) == 1
    assert res["exceptions"]["MTR_BUS"][0]["route_uid"] == "MTR_BUS:K12:O:1"

    kmb_rows = conn.execute(
        "SELECT from_seq, to_seq, fare_full_cents FROM fare_stage WHERE route_uid='KMB:1:O:1' ORDER BY from_seq"
    ).fetchall()
    assert kmb_rows == [(1, 4, 670), (3, 4, 480)]

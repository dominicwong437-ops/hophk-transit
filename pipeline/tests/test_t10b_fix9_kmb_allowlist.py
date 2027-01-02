"""Unit tests for T10b-fix9 tightly scoped, expiring KMB 76A:O:1 defect allowlist."""

from __future__ import annotations

import json
import sqlite3
from datetime import date
from pathlib import Path

from pipeline.build_db import (
    EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS,
    classify_quarantine,
    is_expected_exclusion,
)
from pipeline.etl.kmb_lwb import load_kmb_lwb_to_sqlite

ALLOWLISTED_PAIR = [
    {
        "module": "kmb_lwb",
        "entity": "route_stop",
        "id": "76A:O:1:A5CCD492A487E458",
        "reason": "orphan_stop:A5CCD492A487E458",
    },
    {
        "module": "kmb_lwb",
        "entity": "route_stop_set",
        "id": "KMB:76A:O:1",
        "reason": "gap_seq",
    },
]


def test_kmb_76a_allowlist_metadata_and_expiry():
    kmb_76a = {
        k: v for k, v in EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS.items() if "76A" in k[2]
    }
    assert len(kmb_76a) == 2
    assert len(EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS) == 23
    for meta in kmb_76a.values():
        assert meta.get("recheck_after") == "2027-01-26"
        assert "A5CCD492A487E458" in meta.get("evidence", "")
        assert "KMB:76A:O:1" in meta.get("evidence", "")

    orphan_key = ("kmb_lwb", "route_stop", "76A:O:1:A5CCD492A487E458", "orphan_stop:A5CCD492A487E458")
    assert '{"data":{}}' in EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS[orphan_key]["evidence"]

    # Active before and on recheck_after boundary.
    for d in (date(2026, 12, 26), date(2027, 1, 26)):
        summary = classify_quarantine(ALLOWLISTED_PAIR, as_of=d)
        assert summary["expected_excluded_count"] == 2
        assert summary["unexpected_count"] == 0

    # Expired after recheck_after -> reverts to unexpected to force live recheck.
    expired = classify_quarantine(ALLOWLISTED_PAIR, as_of=date(2027, 1, 27))
    assert expired["expected_excluded_count"] == 0
    assert expired["unexpected_count"] == 2
    assert expired["unexpected_by_reason"] == {
        "gap_seq": 1,
        "orphan_stop:A5CCD492A487E458": 1,
    }


def test_kmb_270_273b_orphan_route_allowlist_expiry():
    drift_entries = [
        {"module": mod, "entity": ent, "id": iid, "reason": rsn}
        for (mod, ent, iid, rsn) in EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS
        if rsn == "orphan_route"
    ]
    assert len(drift_entries) == 19
    for item in drift_entries:
        key = (item["module"], item["entity"], item["id"], item["reason"])
        assert EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS[key]["recheck_after"] == "2027-01-27"
        assert is_expected_exclusion(item, as_of=date(2026, 12, 28)) is True
        assert is_expected_exclusion(item, as_of=date(2027, 1, 27)) is True
        assert is_expected_exclusion(item, as_of=date(2027, 1, 28)) is False

    # Other orphan_route items stay strictly unexpected.
    assert (
        is_expected_exclusion(
            {"module": "kmb_lwb", "entity": "route_stop", "id": "999:O:1:DEADBEEF", "reason": "orphan_route"},
            as_of=date(2026, 12, 28),
        )
        is False
    )


def test_other_orphan_stop_and_gap_seq_stay_unexpected():
    as_of = date(2026, 12, 26)
    non_allowlisted = [
        # Different stop ID on same route
        {"module": "kmb_lwb", "entity": "route_stop", "id": "76A:O:1:DEADBEEF", "reason": "orphan_stop:DEADBEEF"},
        # Same stop ID on different route
        {"module": "kmb_lwb", "entity": "route_stop", "id": "76A:I:1:A5CCD492A487E458", "reason": "orphan_stop:A5CCD492A487E458"},
        # Same stop ID in different module
        {"module": "ctb", "entity": "route_stop", "id": "76A:O:1:A5CCD492A487E458", "reason": "orphan_stop:A5CCD492A487E458"},
        # Different route gap_seq
        {"module": "kmb_lwb", "entity": "route_stop_set", "id": "KMB:1A:O:1", "reason": "gap_seq"},
        # Same route opposite bound gap_seq
        {"module": "kmb_lwb", "entity": "route_stop_set", "id": "KMB:76A:I:1", "reason": "gap_seq"},
        # Different module gap_seq
        {"module": "ctb", "entity": "route_stop_set", "id": "KMB:76A:O:1", "reason": "gap_seq"},
        # Different entity gap_seq
        {"module": "kmb_lwb", "entity": "route_stop", "id": "KMB:76A:O:1", "reason": "gap_seq"},
    ]
    for item in non_allowlisted:
        assert is_expected_exclusion(item, as_of=as_of) is False

    mixed = classify_quarantine(ALLOWLISTED_PAIR + non_allowlisted, as_of=as_of)
    assert mixed["expected_excluded_count"] == 2
    assert mixed["unexpected_count"] == len(non_allowlisted)


def test_kmb_76a_preserves_gtfs_fallback_and_classifies_cleanly(tmp_path: Path):
    gtfs_en = tmp_path / "gtfs_en"
    gtfs_en.mkdir()
    (gtfs_en / "routes.txt").write_text(
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        "1076,KMB,76A,YUEN LONG - SHEUNG SHUI,3\n",
        encoding="utf-8",
    )

    kmb_dir = tmp_path / "kmb"
    kmb_dir.mkdir()
    (kmb_dir / "routes.json").write_text(
        json.dumps(
            {
                "data": [
                    {
                        "route": "76A",
                        "bound": "O",
                        "service_type": "1",
                        "orig_en": "YUEN LONG",
                        "orig_tc": "元朗",
                        "orig_sc": "元朗",
                        "dest_en": "SHEUNG SHUI",
                        "dest_tc": "上水",
                        "dest_sc": "上水",
                    }
                ]
            }
        ),
        encoding="utf-8",
    )
    (kmb_dir / "stops.json").write_text(
        json.dumps(
            {
                "data": [
                    {"stop": "S1", "name_en": "Stop 1", "name_tc": "站1", "name_sc": "站1", "lat": "22.44", "long": "114.03"},
                    {"stop": "S3", "name_en": "Stop 3", "name_tc": "站3", "name_sc": "站3", "lat": "22.50", "long": "114.12"},
                ]
            }
        ),
        encoding="utf-8",
    )
    (kmb_dir / "route_stops.json").write_text(
        json.dumps(
            {
                "data": [
                    {"route": "76A", "bound": "O", "service_type": "1", "seq": "1", "stop": "S1"},
                    {"route": "76A", "bound": "O", "service_type": "1", "seq": "2", "stop": "A5CCD492A487E458"},
                    {"route": "76A", "bound": "O", "service_type": "1", "seq": "3", "stop": "S3"},
                ]
            }
        ),
        encoding="utf-8",
    )

    conn = sqlite3.connect(":memory:")
    ddl = (Path(__file__).resolve().parents[1] / "schema" / "ddl.sql").read_text(encoding="utf-8")
    conn.executescript(ddl)
    # Seed prior GTFS static fallback rows (has_eta=0) for KMB:76A:O:1.
    conn.execute(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        ("KMB:GTFS_1", "KMB", "bus", "GTFS_1", "GTFS 站1", "GTFS Stop 1", 22.44, 114.03, 1, "td_gtfs_en"),
    )
    conn.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, is_joint_op, orig_zh, orig_en, dest_zh, dest_en, active, source_id) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        ("KMB:76A:O:1", "KMB", "bus", "76A", "O", "1", 0, "元朗", "YUEN LONG", "上水", "SHEUNG SHUI", 1, "td_gtfs_en"),
    )
    conn.execute(
        "INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES (?, ?, ?, ?)",
        ("KMB:76A:O:1", 1, "KMB:GTFS_1", 0),
    )

    res = load_kmb_lwb_to_sqlite(conn, kmb_dir=kmb_dir, gtfs_en_dir=gtfs_en)
    tagged = [dict(q, module="kmb_lwb") for q in res["quarantine"]]
    summary = classify_quarantine(tagged, as_of=date(2026, 12, 26))
    assert summary["expected_excluded_count"] == 2
    assert summary["unexpected_count"] == 0

    # Prior GTFS static fallback route_stop row MUST remain intact (has_eta=0).
    fallback_rows = conn.execute(
        "SELECT seq, stop_uid, has_eta FROM route_stop WHERE route_uid='KMB:76A:O:1' ORDER BY seq"
    ).fetchall()
    assert fallback_rows == [(1, "KMB:GTFS_1", 0)]
    conn.close()

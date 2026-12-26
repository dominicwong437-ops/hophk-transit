"""Offline tests for T5 CTB and NLB ETL parsers."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.etl.ctb import load_ctb_to_sqlite
from pipeline.etl.kmb_lwb import load_kmb_lwb_to_sqlite
from pipeline.etl.nlb import load_nlb_to_sqlite
from pipeline.etl.td_gtfs import load_gtfs_to_sqlite

REPO_ROOT = Path(__file__).resolve().parents[2]
CTB_DIR = REPO_ROOT / "pipeline" / "fixtures" / "ctb"
NLB_DIR = REPO_ROOT / "pipeline" / "fixtures" / "nlb"
GTFS_EN_DIR = REPO_ROOT / "pipeline" / "fixtures" / "gtfs_en"


def test_t5_fixtures_under_50kb():
    for d in (CTB_DIR, NLB_DIR):
        files = [f for f in d.iterdir() if f.is_file()]
        assert len(files) > 0
        for f in files:
            assert f.stat().st_size <= 50 * 1024, f"{f.name} exceeds 50KB"


def test_t3_t4_t5_merge_same_db():
    conn = sqlite3.connect(":memory:")
    load_gtfs_to_sqlite(conn)
    load_kmb_lwb_to_sqlite(conn)
    ctb_report = load_ctb_to_sqlite(conn)
    nlb_report = load_nlb_to_sqlite(conn)

    assert ctb_report["quarantine"] == []
    assert nlb_report["quarantine"] == []

    # Joint-op routes must appear only once per route_uid (no double-count across T3/T4/T5)
    for uid in ("KMB+CTB:101:O:1", "LWB+CTB:A11:O:1"):
        row = conn.execute(
            "SELECT COUNT(*), MAX(is_joint_op) FROM route WHERE route_uid = ?",
            (uid,),
        ).fetchone()
        assert row == (1, 1), f"Expected 1 joint-op row for {uid}, got {row}"

    # CTB and NLB route_stop rows must have has_eta = 1
    assert conn.execute(
        "SELECT MIN(has_eta) FROM route_stop WHERE route_uid = 'CTB:10:O:1'"
    ).fetchone()[0] == 1
    assert conn.execute(
        "SELECT MIN(has_eta) FROM route_stop WHERE route_uid = 'NLB:1:O:1'"
    ).fetchone()[0] == 1

    # NLB fare_stage must have source_id='nlb_stop' and concession_eligible IS NULL
    nlb_fares = conn.execute(
        "SELECT source_id, concession_eligible, fare_full_cents FROM fare_stage WHERE route_uid = 'NLB:1:O:1' AND from_seq = 1"
    ).fetchall()
    assert len(nlb_fares) == 2
    for src, conc, cents in nlb_fares:
        assert src == "nlb_stop"
        assert conc is None
        assert cents in (1280, 2100)

    conn.close()


def _write_json(path: Path, data: dict) -> None:
    path.write_text(json.dumps(data), encoding="utf-8")


def test_ctb_quarantine_invalid_seq_coords_orphan_and_bound(tmp_path: Path):
    ctb_dir = tmp_path / "ctb"
    ctb_dir.mkdir()
    _write_json(
        ctb_dir / "routes.json",
        {
            "data": [
                {"route": "R_FLOAT", "bound": "O"},
                {"route": "R_BOOL", "bound": "O"},
                {"route": "R_SUP", "bound": "O"},
                {"route": "R_GAP", "bound": "O"},
                {"route": "R_DUP", "bound": "O"},
                {"route": "R_BADBOUND", "bound": "X"},
            ]
        },
    )
    _write_json(
        ctb_dir / "stops.json",
        {
            "data": [
                {"stop": "S1", "name_tc": "站1", "name_en": "S1", "lat": "22.3", "long": "114.2"},
                {"stop": "S2", "name_tc": "站2", "name_en": "S2", "lat": "22.31", "long": "114.21"},
                {"stop": "S_OOB", "name_tc": "外", "name_en": "OOB", "lat": "23.5", "long": "114.2"},
            ]
        },
    )
    _write_json(
        ctb_dir / "route_stops.json",
        {
            "data": [
                {"route": "R_FLOAT", "dir": "O", "seq": 1.5, "stop": "S1"},
                {"route": "R_BOOL", "dir": "O", "seq": True, "stop": "S1"},
                {"route": "R_SUP", "dir": "O", "seq": "²", "stop": "S1"},
                {"route": "R_GAP", "dir": "O", "seq": 1, "stop": "S1"},
                {"route": "R_GAP", "dir": "O", "seq": 3, "stop": "S2"},
                {"route": "R_DUP", "dir": "O", "seq": 1, "stop": "S1"},
                {"route": "R_DUP", "dir": "O", "seq": 1, "stop": "S2"},
                {"route": "R_GAP", "dir": "O", "seq": 2, "stop": "S_MISSING"},
            ]
        },
    )

    conn = sqlite3.connect(":memory:")
    report = load_ctb_to_sqlite(conn, ctb_dir=ctb_dir, gtfs_en_dir=GTFS_EN_DIR)
    reasons = [q["reason"] for q in report["quarantine"]]
    assert "unknown_bound:X" in reasons
    assert "invalid_or_out_of_hk_coords" in reasons
    assert "orphan_stop:S_MISSING" in reasons
    assert "invalid_seq:1.5" in reasons
    assert "invalid_seq:True" in reasons
    assert "invalid_seq:²" in reasons
    assert "gap_seq" in reasons
    assert "dup_seq" in reasons
    conn.close()


def test_nlb_quarantine_invalid_seq_coords_and_bound(tmp_path: Path):
    nlb_dir = tmp_path / "nlb"
    nlb_dir.mkdir()
    _write_json(
        nlb_dir / "routes.json",
        {
            "routes": [
                {"routeId": 1, "routeNo": "N1", "bound": "O", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 2, "routeNo": "N2", "bound": "O", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 3, "routeNo": "N3", "bound": "O", "routeName_c": "A > B", "routeName_e": "A > B"},
                {"routeId": 4, "routeNo": "N4", "bound": "Z", "routeName_c": "A > B", "routeName_e": "A > B"},
            ]
        },
    )
    _write_json(
        nlb_dir / "stops.json",
        {
            "routeStops": {
                "1": [
                    {"stopId": "10", "latitude": "22.25", "longitude": "113.95", "seq": 1.2, "fare": "10.0"},
                ],
                "2": [
                    {"stopId": "11", "latitude": "22.25", "longitude": "113.95", "seq": False, "fare": "10.0"},
                ],
                "3": [
                    {"stopId": "12", "latitude": "22.25", "longitude": "113.95", "seq": "²", "fare": "10.0"},
                    {"stopId": "13", "latitude": "10.0", "longitude": "113.95", "seq": 2, "fare": "10.0"},
                ],
            }
        },
    )

    conn = sqlite3.connect(":memory:")
    report = load_nlb_to_sqlite(conn, nlb_dir=nlb_dir)
    reasons = [q["reason"] for q in report["quarantine"]]
    assert "unknown_bound:Z" in reasons
    assert "invalid_or_out_of_hk_coords" in reasons
    assert "invalid_seq:1.2" in reasons
    assert "invalid_seq:False" in reasons
    assert "invalid_seq:²" in reasons
    conn.close()

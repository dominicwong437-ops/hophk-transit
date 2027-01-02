"""Batch 4 tests: audit scripts, auto-generated DATA_GAPS, and date-gated #21/#22."""

from __future__ import annotations

import json
import sqlite3
import subprocess
import sys
from datetime import date
from pathlib import Path

from pipeline.build_db import EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS
from pipeline.etl.ferry_variant import DEFAULT_SEED_PATH, load_ferry_variants_to_sqlite
from pipeline.etl.route_shape import encode_polyline
from pipeline.scripts import (
    audit_fare_exceptions,
    audit_ferry_coverage,
    audit_frequency,
    audit_route_shape,
    recheck_76a,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"


def _init_db(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path))
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    conn.execute(
        "INSERT INTO build_meta (module, build_id, fetched_at, row_count, is_lkg) "
        "VALUES ('td_gtfs', 'TEST_BUILD', '2027-01-01T00:00:00Z', 0, 0)"
    )
    return conn


def test_audit_ferry_coverage(tmp_path: Path):
    db_path = tmp_path / "ferry.db"
    json_out = tmp_path / "ferry.json"
    conn = _init_db(db_path)
    routes = [
        ("FERRY:7005:O:1", "FERRY", "FERRY", "7005", "O", "1", "中環", "長洲", "7005"),
        ("FERRY:7007:O:1", "FERRY", "FERRY", "7007", "O", "1", "中環", "坪洲", "7007"),
        ("FERRY:7021:O:1", "FERRY", "FERRY", "7021", "O", "1", "北角", "觀塘", "7021"),
        ("FERRY:7030:O:1", "FERRY", "FERRY", "7030", "O", "1", "尖沙咀", "中環", "7030"),
        ("FERRY:7000029:O:1", "FERRY", "FERRY", "7000029", "O", "1", "大水坑", "荔枝窩", "7000029"),
    ]
    conn.executemany(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, orig_zh, dest_zh, gtfs_id, active) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1)",
        routes,
    )
    # 7005 has first_last, frequency, fare_stage, ferry_variant
    conn.execute("INSERT INTO first_last VALUES ('FERRY:7005:O:1', 'ALL', '06:00:00', '23:00:00')")
    conn.execute("INSERT INTO frequency VALUES ('FERRY:7005:O:1', 'S1', '07:00:00', '22:00:00', 1800)")
    conn.execute(
        "INSERT INTO fare_stage (route_uid, from_seq, to_seq, day_type, fare_full_cents, source_id) "
        "VALUES ('FERRY:7005:O:1', 1, 2, 'ALL', 1670, 'td_gtfs_en')"
    )
    conn.execute(
        "INSERT INTO ferry_variant_source (source_id, operator, source_url, fetched_at, licence, confidence) "
        "VALUES (1, 'Sun Ferry', 'https://example.com', '2027-01-01T00:00:00Z', 'test', 'operator_web')"
    )
    conn.execute(
        "INSERT INTO ferry_variant (source_id, route_code, bound, from_stop_code, to_stop_code, "
        "variant_code, fare_class, day_type, fare_full_cents) "
        "VALUES (1, '7005', 'O', '101102', '101101', 'ORD', 'STD', 'WEEKDAY', 1670)"
    )
    # 7007 has first_last + fare_stage only
    conn.execute("INSERT INTO first_last VALUES ('FERRY:7007:O:1', 'ALL', '07:00:00', '23:00:00')")
    conn.execute(
        "INSERT INTO fare_stage (route_uid, from_seq, to_seq, day_type, fare_full_cents, source_id) "
        "VALUES ('FERRY:7007:O:1', 1, 2, 'ALL', 1980, 'td_gtfs_en')"
    )
    conn.commit()
    conn.close()

    proc = subprocess.run(
        [
            sys.executable,
            str(REPO_ROOT / "pipeline" / "scripts" / "audit_ferry_coverage.py"),
            "--db",
            str(db_path),
            "--json-out",
            str(json_out),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    assert "| `tier_a_live_sunferry` | `1` |" in proc.stdout
    assert "FERRY:7000029:O:1" in proc.stdout

    report = json.loads(json_out.read_text(encoding="utf-8"))
    assert report["total_routes"] == 5
    assert report["first_last_covered"] == 2
    assert report["frequency_covered"] == 1
    assert report["fare_stage_covered"] == 2
    assert report["ferry_variant_covered"] == 1
    assert report["live_eta_covered"] == 2

    by_uid = {r["route_uid"]: r for r in report["routes"]}
    assert by_uid["FERRY:7005:O:1"]["eta_tier"] == "tier_a_live_sunferry"
    assert by_uid["FERRY:7005:O:1"]["reason_codes"] == []
    assert by_uid["FERRY:7007:O:1"]["eta_tier"] == "tier_a_live_hkkf"
    assert "missing_frequency_gtfs_omits_headway" in by_uid["FERRY:7007:O:1"]["reason_codes"]
    assert by_uid["FERRY:7021:O:1"]["eta_tier"] == "gap_cloudflare_403_fortune_watertaxi"
    assert by_uid["FERRY:7030:O:1"]["eta_tier"] == "audited_none_starferry"
    assert "missing_first_last" in by_uid["FERRY:7000029:O:1"]["reason_codes"]
    assert "missing_fare_stage_no_gtfs_rule" in by_uid["FERRY:7000029:O:1"]["reason_codes"]


def test_audit_route_shape(tmp_path: Path):
    db_path = tmp_path / "shape.db"
    seed_path = tmp_path / "seed.json"
    conn = _init_db(db_path)

    # Shared stop pair along lat=22.3000 from lon=114.1700 to 114.1800
    stops = [
        ("S1", "KMB", "BUS", "S1", "A", "A", 22.3000, 114.1700),
        ("S2", "KMB", "BUS", "S2", "B", "B", 22.3000, 114.1800),
        ("S3", "KMB", "BUS", "S3", "C", "C", 22.3050, 114.1800),  # ~556m north
    ]
    conn.executemany(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)",
        stops,
    )
    routes = [
        ("KMB:1:O:1", "KMB", "BUS", "1", "O", "1", "1001"),
        ("KMB:2:O:1", "KMB", "BUS", "2", "O", "1", "1002"),
        ("KMB:3:O:1", "KMB", "BUS", "3", "O", "1", "1003"),
        ("KMB:4:O:1", "KMB", "BUS", "4", "O", "1", "1004"),
        ("FERRY:7030:O:1", "FERRY", "FERRY", "7030", "O", "1", "7030"),
    ]
    conn.executemany(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, gtfs_id, active) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, 1)",
        routes,
    )
    good_poly = encode_polyline([(22.3000, 114.1700), (22.3000, 114.1800)])
    # KMB:1 good csdi (not flagged)
    conn.execute("INSERT INTO route_stop (route_uid, seq, stop_uid) VALUES ('KMB:1:O:1', 1, 'S1'), ('KMB:1:O:1', 2, 'S2')")
    conn.execute("INSERT INTO route_shape VALUES ('KMB:1:O:1', ?, 'csdi', 2, 1000.0)", (good_poly,))
    # KMB:2 high-error csdi -> fit_fail
    conn.execute("INSERT INTO route_stop (route_uid, seq, stop_uid) VALUES ('KMB:2:O:1', 1, 'S1'), ('KMB:2:O:1', 2, 'S3')")
    conn.execute("INSERT INTO route_shape VALUES ('KMB:2:O:1', ?, 'csdi', 2, 1000.0)", (good_poly,))
    # KMB:3 schematic absent from seed -> not_in_csdi
    conn.execute("INSERT INTO route_stop (route_uid, seq, stop_uid) VALUES ('KMB:3:O:1', 1, 'S1'), ('KMB:3:O:1', 2, 'S2')")
    conn.execute("INSERT INTO route_shape VALUES ('KMB:3:O:1', ?, 'schematic', 2, 1000.0)", (good_poly,))
    # KMB:4 schematic present in seed with accurate csdi -> fit_fail + tier_a_recoverable
    conn.execute("INSERT INTO route_stop (route_uid, seq, stop_uid) VALUES ('KMB:4:O:1', 1, 'S1'), ('KMB:4:O:1', 2, 'S2')")
    conn.execute("INSERT INTO route_shape VALUES ('KMB:4:O:1', ?, 'schematic', 2, 1000.0)", (good_poly,))
    # FERRY:7030 schematic non-CSDI operator -> no_source
    conn.execute("INSERT INTO route_stop (route_uid, seq, stop_uid) VALUES ('FERRY:7030:O:1', 1, 'S1'), ('FERRY:7030:O:1', 2, 'S2')")
    conn.execute("INSERT INTO route_shape VALUES ('FERRY:7030:O:1', ?, 'schematic', 2, 1000.0)", (good_poly,))
    conn.commit()
    conn.close()

    seed_path.write_text(
        json.dumps({"rows": [{"route_uid": "KMB:4:O:1", "source_type": "csdi", "polyline": good_poly}]}),
        encoding="utf-8",
    )

    report = audit_route_shape.audit_route_shape(db_path, seed_path=seed_path, error_threshold_m=100.0)
    assert report["total_active_routes"] == 5
    assert report["high_error_csdi_count"] == 1
    assert report["schematic_count"] == 3
    assert report["tier_a_recoverable_count"] == 1

    flagged = {r["route_uid"]: r for r in report["flagged_routes"]}
    assert "KMB:1:O:1" not in flagged
    assert flagged["KMB:2:O:1"]["cause"] == "fit_fail"
    assert flagged["KMB:3:O:1"]["cause"] == "not_in_csdi"
    assert flagged["KMB:4:O:1"]["cause"] == "fit_fail"
    assert flagged["KMB:4:O:1"]["tier_a_recoverable"] is True
    assert flagged["FERRY:7030:O:1"]["cause"] == "no_source"

    md = audit_route_shape.render_markdown(report)
    assert "tier_a_recoverable=1" in md
    assert "KMB:2:O:1" in md


def test_audit_fare_exceptions_handles_null_route_uid_in_fare_matrix(tmp_path: Path):
    db_path = tmp_path / "fares.db"
    conn = _init_db(db_path)
    conn.executemany(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active) "
        "VALUES (?, ?, ?, ?, ?, ?, 22.3, 114.1, 1)",
        [
            ("ST1", "KMB", "BUS", "1", "A", "A"),
            ("M1", "MTR", "MTR", "CEN", "中環", "Central"),
            ("M2", "MTR", "MTR", "ADM", "金鐘", "Admiralty"),
        ],
    )
    routes = [
        ("KMB:1:O:1", "KMB", "BUS", "1", "O", "1", "1001"),        # covered by fare_stage
        ("KMB:1:I:1", "KMB", "BUS", "1", "I", "1", "1001"),        # single_bound_gtfs
        ("KMB:2:O:1", "KMB", "BUS", "2", "O", "1", "1002"),        # no_rule
        ("KMB:3:O:1", "KMB", "BUS", "3", "O", "1", None),          # null_gtfs_id
        ("KMB:4:O:1", "KMB", "BUS", "4", "O", "1", "1004"),        # zero_stops
        ("MTR_BUS:K12:O:1", "MTR_BUS", "MTR_BUS", "K12", "O", "1", None),  # mtr_bus_no_lrt_feeder_match
        ("MTR:ISL:O:1", "MTR", "MTR", "ISL", "O", "1", None),      # operator_excluded (fare_matrix)
        ("AEL:AEL:O:1", "AEL", "AEL", "AEL", "O", "1", None),      # operator_excluded
    ]
    conn.executemany(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, gtfs_id, active) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, 1)",
        routes,
    )
    for uid in ("KMB:1:O:1", "KMB:1:I:1", "KMB:2:O:1", "KMB:3:O:1", "MTR_BUS:K12:O:1", "MTR:ISL:O:1", "AEL:AEL:O:1"):
        conn.execute("INSERT INTO route_stop (route_uid, seq, stop_uid) VALUES (?, 1, 'ST1')", (uid,))
    conn.execute(
        "INSERT INTO fare_stage (route_uid, from_seq, to_seq, day_type, fare_full_cents, source_id) "
        "VALUES ('KMB:1:O:1', 1, 1, 'ALL', 500, 'td_gtfs_en')"
    )
    # Regression guard: fare_matrix row has route_uid = NULL!
    conn.execute(
        "INSERT INTO fare_matrix (from_stop_uid, to_stop_uid, fare_type, cents, operator, route_uid, source_id) "
        "VALUES ('M1', 'M2', 'OCT_ADULT', 500, 'MTR', NULL, 'mtr_fares')"
    )
    conn.commit()
    conn.close()

    report = audit_fare_exceptions.audit_fare_exceptions(db_path)
    assert report["total_active_routes"] == 8
    assert report["fare_stage_covered"] == 1
    assert report["rail_fare_matrix_routes"] == 1
    assert report["unpriced_exception_count"] == 5

    by_uid = {e["route_uid"]: e["reason_code"] for e in report["exceptions"]}
    assert by_uid == {
        "KMB:1:I:1": "single_bound_gtfs",
        "KMB:2:O:1": "no_rule",
        "KMB:3:O:1": "null_gtfs_id",
        "KMB:4:O:1": "zero_stops",
        "MTR_BUS:K12:O:1": "mtr_bus_no_lrt_feeder_match",
        "MTR:ISL:O:1": "operator_excluded",
        "AEL:AEL:O:1": "operator_excluded",
    }


def test_audit_frequency_and_headway_export(tmp_path: Path):
    db_path = tmp_path / "freq.db"
    hw_out = tmp_path / "headways.json"
    conn = _init_db(db_path)
    routes = [
        ("KMB:1:O:1", "KMB", "BUS", "1", "O", "1"),
        ("KMB:2:O:2", "KMB", "BUS", "2", "O", "2"),
        ("GMB:1:O:2001001", "GMB", "GMB", "1", "O", "2001001"),
        ("MTR:ISL:O:1", "MTR", "MTR", "ISL", "O", "1"),
    ]
    conn.executemany(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, active) "
        "VALUES (?, ?, ?, ?, ?, ?, 1)",
        routes,
    )
    conn.executemany(
        "INSERT INTO frequency (route_uid, service_id, start_time, end_time, headway_sec) VALUES (?, 'S1', ?, ?, ?)",
        [
            ("KMB:1:O:1", "07:30:00", "09:30:00", 600),
            ("KMB:1:O:1", "08:00:00", "09:00:00", 800),
            ("KMB:1:O:1", "11:00:00", "15:00:00", 1200),
        ],
    )
    conn.commit()
    conn.close()

    subprocess.run(
        [
            sys.executable,
            str(REPO_ROOT / "pipeline" / "scripts" / "audit_frequency.py"),
            "--db",
            str(db_path),
            "--headway-table-out",
            str(hw_out),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    report = audit_frequency.audit_frequency(db_path)
    assert report["total_active_routes"] == 4
    assert report["has_frequency_total"] == 1
    assert report["missing_frequency_total"] == 3

    classes = {
        (r["operator"], r["service_class"]): r
        for r in report["summary_by_operator_service_class"]
    }
    assert classes[("GMB", "route_specific")]["missing_frequency"] == 1

    hw_table = json.loads(hw_out.read_text(encoding="utf-8"))
    assert hw_table["KMB:BUS"]["peak_median_sec"] == 700
    assert hw_table["KMB:BUS"]["offpeak_median_sec"] == 1200
    assert hw_table["KMB:BUS"]["source"] == "db_frequency_median"
    assert hw_table["MTR:MTR"]["sample_count"] == 0
    assert hw_table["MTR:MTR"]["source"] == "mode_fallback_no_db_frequency"


def test_star_ferry_2027_01_25_date_gate():
    conn_before = sqlite3.connect(":memory:")
    rep_before = load_ferry_variants_to_sqlite(
        conn_before, seed_path=DEFAULT_SEED_PATH, as_of=date(2027, 1, 24)
    )
    assert rep_before["quarantine"] == []
    assert rep_before["source_count"] == 8
    assert rep_before["variant_count"] == 66
    assert rep_before["deferred_future_variant_count"] == 12
    assert rep_before["deferred_future_sources"] == ["starferry_official_2027"]

    before_7030 = {
        (b, fc, dt): full
        for b, fc, dt, full in conn_before.execute(
            "SELECT bound, fare_class, day_type, fare_full_cents FROM ferry_variant WHERE route_code='7030'"
        )
    }
    assert before_7030[("O", "UPPER", "WEEKDAY")] == 500
    assert before_7030[("O", "UPPER", "SAT")] == 650
    assert before_7030[("O", "UPPER", "SUN_PH")] == 650
    assert before_7030[("O", "LOWER", "WEEKDAY")] == 400
    assert before_7030[("I", "LOWER", "SUN_PH")] == 560
    conn_before.close()

    conn_after = sqlite3.connect(":memory:")
    rep_after = load_ferry_variants_to_sqlite(
        conn_after, seed_path=DEFAULT_SEED_PATH, as_of=date(2027, 1, 25)
    )
    assert rep_after["quarantine"] == []
    assert rep_after["source_count"] == 9
    assert rep_after["variant_count"] == 66
    assert rep_after["deferred_future_variant_count"] == 0
    assert rep_after["superseded_older_effective_count"] == 12

    after_7030 = {
        (b, fc, dt): full
        for b, fc, dt, full in conn_after.execute(
            "SELECT bound, fare_class, day_type, fare_full_cents FROM ferry_variant WHERE route_code='7030'"
        )
    }
    assert after_7030[("O", "UPPER", "WEEKDAY")] == 600
    assert after_7030[("O", "UPPER", "SAT")] == 830
    assert after_7030[("O", "UPPER", "SUN_PH")] == 830
    assert after_7030[("O", "LOWER", "WEEKDAY")] == 480
    assert after_7030[("O", "LOWER", "SAT")] == 720
    assert after_7030[("I", "LOWER", "SUN_PH")] == 720

    # Route 7031 must remain unchanged at 2023-04-03 fares.
    after_7031 = {
        (b, fc, dt): full
        for b, fc, dt, full in conn_after.execute(
            "SELECT bound, fare_class, day_type, fare_full_cents FROM ferry_variant WHERE route_code='7031'"
        )
    }
    assert after_7031[("O", "UPPER", "WEEKDAY")] == 500
    assert after_7031[("O", "UPPER", "SUN_PH")] == 650
    conn_after.close()


def test_recheck_76a_date_gate_and_allowlist_untouched():
    # Assert active allowlist in pipeline/build_db.py was NOT modified.
    assert len(EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS) == 21
    kmb_76a = [
        meta
        for (mod, ent, iid, rsn), meta in EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS.items()
        if "76A" in iid
    ]
    assert len(kmb_76a) == 2
    assert all(m["recheck_after"] == "2027-01-26" for m in kmb_76a)

    broken_stop = {"data": {}}
    broken_rs = {
        "data": [
            {"seq": "1", "stop": "STOP1"},
            {"seq": "2", "stop": recheck_76a.STOP_ID},
            {"seq": "3", "stop": "STOP3"},
        ]
    }
    fixed_stop = {"data": {"stop": recheck_76a.STOP_ID, "lat": "22.4", "long": "114.1"}}
    removed_rs = {
        "data": [
            {"seq": "1", "stop": "STOP1"},
            {"seq": "2", "stop": "STOP3"},
        ]
    }

    r_keep = recheck_76a.evaluate_76a_recheck(broken_stop, broken_rs, as_of=date(2027, 1, 25))
    assert r_keep["action"] == "KEEP_ALLOWLIST"
    assert r_keep["allowlist_active"] is True

    r_defer = recheck_76a.evaluate_76a_recheck(fixed_stop, broken_rs, as_of=date(2027, 1, 25))
    assert r_defer["action"] == "DEFER_REMOVAL_UNTIL_2027_01_26"

    r_remove_restored = recheck_76a.evaluate_76a_recheck(fixed_stop, broken_rs, as_of=date(2027, 1, 26))
    assert r_remove_restored["action"] == "REMOVE_ALLOWLIST"

    r_remove_dropped = recheck_76a.evaluate_76a_recheck(broken_stop, removed_rs, as_of=date(2027, 1, 26))
    assert r_remove_dropped["action"] == "REMOVE_ALLOWLIST"

    r_renew = recheck_76a.evaluate_76a_recheck(broken_stop, broken_rs, as_of=date(2027, 1, 26))
    assert r_renew["action"] == "RENEW_OR_ESCALATE"
    assert r_renew["mutated_build_db"] is False


def test_data_gaps_doc_is_auto_generated():
    doc_path = REPO_ROOT / "docs" / "DATA_GAPS.md"
    content = doc_path.read_text(encoding="utf-8")
    assert content.startswith("<!-- AUTO-GENERATED by pipeline/scripts/audit_*.py -->")
    for heading in (
        "## 1. Ferry Coverage & ETA Matrix",
        "## 2. Route Shape Coverage & Error Audit",
        "## 3. Fare Exceptions Audit",
        "## 4. Frequency Coverage & Mode-Typical Headway Table",
        "## 5. BBI Live DB Status",
        "## 6. Dated / Scheduled Items",
    ):
        assert heading in content

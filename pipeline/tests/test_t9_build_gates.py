"""Offline tests for T9 SQLite builder, DDL v2, stop groups/aliases, gates, and GMB route_id>0 guard."""

from __future__ import annotations

import gzip
import hashlib
import json
import sqlite3
import subprocess
import sys
from pathlib import Path

import pytest

from pipeline.build_db import (
    EXPECTED_SCHEMA_VERSION,
    build_database,
    build_stop_groups_and_aliases,
    classify_quarantine,
    cluster_diameter_m,
    evaluate_gates,
    normalize_search,
    normalize_strict,
    search_stops_by_alias,
    validate_manifest_for_prod,
)
from pipeline.etl.gmb import load_gmb_to_sqlite

REPO_ROOT = Path(__file__).resolve().parents[2]
DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _write_json(path: Path, data: dict) -> None:
    path.write_text(json.dumps(data), encoding="utf-8")


def test_ddl_v2_columns_fk_and_indexes():
    conn = sqlite3.connect(":memory:")
    conn.execute("PRAGMA foreign_keys = ON;")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))

    assert conn.execute("PRAGMA user_version;").fetchone()[0] == 4

    alias_cols = {r[1] for r in conn.execute("PRAGMA table_info(stop_alias)").fetchall()}
    assert {"stop_uid", "alias", "alias_norm", "lang", "kind", "source_id"}.issubset(alias_cols)

    alias_idxs = {r[1] for r in conn.execute("PRAGMA index_list(stop_alias)").fetchall()}
    assert "idx_stop_alias_norm" in alias_idxs

    psg_fks = conn.execute("PRAGMA foreign_key_list(physical_stop_group)").fetchall()
    assert any(fk[2] == "stop_group" and fk[3] == "group_id" and fk[4] == "group_id" for fk in psg_fks)
    assert any(fk[2] == "stop" and fk[3] == "stop_uid" and fk[4] == "stop_uid" for fk in psg_fks)

    psg_idxs = {r[1] for r in conn.execute("PRAGMA index_list(physical_stop_group)").fetchall()}
    assert "idx_physical_stop_group_stop_uid" in psg_idxs

    # Reject invalid kind value via CHECK constraint
    with pytest.raises(sqlite3.IntegrityError):
        conn.execute(
            "INSERT INTO stop_alias (stop_uid, alias, alias_norm, lang, kind, source_id) "
            "VALUES ('KMB:1', 'x', 'x', 'en', 'bogus', 'kmb_stop')"
        )
    conn.close()


def test_fixture_build_cli_strict_fails_closed_no_partial_output(tmp_path: Path):
    out_db = tmp_path / "strict.db"
    out_gz = tmp_path / "strict.db.gz"
    out_mf = tmp_path / "strict.manifest.json"
    proc = subprocess.run(
        [
            sys.executable,
            "-m",
            "pipeline.build_db",
            "--out",
            str(out_db),
            "--manifest",
            str(out_mf),
            "--gz-out",
            str(out_gz),
            "--data-version",
            "t9-strict-test",
        ],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 1
    summary = json.loads(proc.stdout)
    assert "quarantine_empty" in summary["failed_gates"]
    assert summary["allow_quarantine"] is False
    assert summary["quarantine_count"] == 12
    assert summary["expected_excluded_count"] == 8
    assert summary["expected_excluded_by_module"] == {"td_gtfs": 4, "tram_ferry": 4}
    assert summary["unexpected_quarantine_count"] == 4
    assert summary["unexpected_by_module"] == {"kmb_lwb": 2, "td_gtfs": 2}
    assert not out_db.exists()
    assert not out_gz.exists()
    assert not out_mf.exists()


def test_fixture_build_e2e_manifest_hashes_and_golden(tmp_path: Path):
    out_db = tmp_path / "hophk.db"
    out_gz = tmp_path / "hophk.db.gz"
    out_mf = tmp_path / "manifest.json"
    proc = subprocess.run(
        [
            sys.executable,
            "-m",
            "pipeline.build_db",
            "--out",
            str(out_db),
            "--manifest",
            str(out_mf),
            "--gz-out",
            str(out_gz),
            "--data-version",
            "t9-dryrun-1",
            "--min-app-version",
            "0.2.0",
            "--allow-quarantine",
        ],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={proc.stdout}"
    assert out_db.exists() and out_gz.exists() and out_mf.exists()

    mf = json.loads(out_mf.read_text(encoding="utf-8"))
    assert mf["schema_version"] == EXPECTED_SCHEMA_VERSION == 4
    assert mf["min_app_version"] == "0.2.0"
    assert mf["data_version"] == "t9-dryrun-1"
    assert mf["dry_run"] is True
    assert mf["signature"] is None
    assert mf["allow_quarantine"] is True
    assert mf["quarantine_allowed"] is True
    assert mf["quarantine_count"] == 12
    assert mf["expected_excluded_count"] == 8
    assert mf["expected_excluded_by_module"] == {"td_gtfs": 4, "tram_ferry": 4}
    assert mf["expected_excluded_by_reason"] == {
        "excluded_agency:DB": 2,
        "excluded_agency:PI": 2,
        "excluded_agency:PTRAM": 2,
        "excluded_agency:XB": 2,
    }
    assert mf["unexpected_quarantine_count"] == 4
    assert mf["unexpected_by_module"] == {"kmb_lwb": 2, "td_gtfs": 2}
    assert mf["unexpected_by_reason"] == {
        "orphan_stop:ORPHAN999": 1,
        "unknown_agency": 1,
        "unknown_bound:99": 1,
        "unknown_bound:X": 1,
    }
    assert mf["failed_gates"] == []
    assert mf["raw_size_bytes"] == out_db.stat().st_size
    assert mf["gz_size_bytes"] == out_gz.stat().st_size
    assert mf["raw_sha256"] == _sha256(out_db)
    assert mf["gz_sha256"] == _sha256(out_gz)

    # Gzip payload must decompress to exact raw DB bytes
    assert gzip.decompress(out_gz.read_bytes()) == out_db.read_bytes()

    # Unsigned, dry-run, allow_quarantine, or unexpected_quarantine manifests must fail closed downstream
    with pytest.raises(ValueError):
        validate_manifest_for_prod(mf)
    with pytest.raises(ValueError):
        validate_manifest_for_prod({**mf, "dry_run": False, "signature": None})
    with pytest.raises(ValueError):
        validate_manifest_for_prod({**mf, "dry_run": False, "signature": "ed25519:dummy"})
    with pytest.raises(ValueError):
        validate_manifest_for_prod({
            **mf,
            "dry_run": False,
            "allow_quarantine": False,
            "quarantine_allowed": False,
            "signature": "ed25519:dummy",
        })
    # Signed prod manifest with expected exclusions only and no override passes
    validate_manifest_for_prod({
        **mf,
        "dry_run": False,
        "allow_quarantine": False,
        "quarantine_allowed": False,
        "unexpected_quarantine_count": 0,
        "signature": "ed25519:dummy",
    })

    # FTS5 trigram check reported
    fts_chk = mf["fts5_trigram_check"]
    assert "trigram_supported" in fts_chk
    assert "cjk_3char_pass" in fts_chk
    assert "cjk_2char_pass" in fts_chk

    conn = sqlite3.connect(str(out_db))
    try:
        assert conn.execute("PRAGMA user_version;").fetchone()[0] == 4
        assert conn.execute("PRAGMA journal_mode;").fetchone()[0].lower() == "delete"
        assert conn.execute("PRAGMA integrity_check;").fetchall() == [("ok",)]
        assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []

        # Every active stop in exactly 1 stop_group
        active_cnt = conn.execute("SELECT COUNT(*) FROM stop WHERE active = 1").fetchone()[0]
        mapped_cnt = conn.execute("SELECT COUNT(*) FROM physical_stop_group").fetchone()[0]
        distinct_mapped = conn.execute("SELECT COUNT(DISTINCT stop_uid) FROM physical_stop_group").fetchone()[0]
        assert active_cnt == mapped_cnt == distinct_mapped

        # AEL domestic fare absent, MTR present
        mtr_hok_kow = conn.execute(
            "SELECT COUNT(*) FROM fare_matrix WHERE operator='MTR' AND from_stop_uid='MTR:HOK' AND to_stop_uid='MTR:KOW'"
        ).fetchone()[0]
        ael_hok_kow = conn.execute(
            "SELECT COUNT(*) FROM fare_matrix WHERE operator='AEL' AND from_stop_uid='AEL:HOK' AND to_stop_uid='AEL:KOW'"
        ).fetchone()[0]
        assert mtr_hok_kow > 0
        assert ael_hok_kow == 0

        # Ferry static-only (has_eta=0)
        bad_ferry = conn.execute(
            "SELECT COUNT(*) FROM route_stop rs JOIN route r ON r.route_uid=rs.route_uid "
            "WHERE r.operator='FERRY' AND rs.has_eta != 0"
        ).fetchone()[0]
        ferry_rs = conn.execute(
            "SELECT COUNT(*) FROM route_stop rs JOIN route r ON r.route_uid=rs.route_uid "
            "WHERE r.operator='FERRY'"
        ).fetchone()[0]
        assert ferry_rs > 0 and bad_ferry == 0

        # Portable 2-char CJK substring search via normalized alias index
        hits = search_stops_by_alias(conn, "尖沙")
        assert len(hits) >= 1
    finally:
        conn.close()


def test_normalization_rules():
    # Strict fold: NFKC + 巿/市 + 臺/台 only
    assert normalize_strict("臺灣巿場") == normalize_strict("台灣市場")
    # 邨/村 is search-only, NOT strict
    assert normalize_strict("沙角邨") != normalize_strict("沙角村")
    assert normalize_search("沙角邨") == normalize_search("沙角村")
    # 美/尾 and 督/篤 are NEVER globally folded
    for a, b in (("大尾督", "大美督"), ("大尾督", "大尾篤"), ("大美督", "大美篤")):
        assert normalize_strict(a) != normalize_strict(b)
        assert normalize_search(a) != normalize_search(b)
    # EN abbreviation expansion for search
    assert normalize_search("Nathan Rd.") == normalize_search("Nathan Road")


def test_stop_group_diameter_cap_and_curated_alias_golden():
    conn = sqlite3.connect(":memory:")
    conn.execute("PRAGMA foreign_keys = ON;")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))

    # 1. 4 poles 80m apart (~240m span <= 300m), mixing 臺/台/巿/市 strict variants -> 1 cluster, poles unmerged
    d_lat_80m = 0.00072
    poles_ok = [
        ("KMB:P1", "KMB", "BUS", "臺灣巿政大廈", "TW Bldg", 22.3000, 114.1700),
        ("KMB:P2", "KMB", "BUS", "台灣市政大廈", "TW Bldg", 22.3000 + d_lat_80m, 114.1700),
        ("CTB:P3", "CTB", "BUS", "臺灣市政大廈", "TW Bldg", 22.3000 + 2 * d_lat_80m, 114.1700),
        ("GMB:P4", "GMB", "GMB", "台灣巿政大廈", "TW Bldg", 22.3000 + 3 * d_lat_80m, 114.1700),
    ]
    # 2. 6 poles 80m apart (~400m span > 300m) -> must split deterministically, each cluster <= 300m
    poles_long = [
        (f"KMB:L{i}", "KMB", "BUS", "彌敦道", "Nathan Rd", 22.3100 + i * d_lat_80m, 114.1700)
        for i in range(6)
    ]
    # 3. 邨 vs 村 -> must NOT auto-group, only match via alias_norm search
    poles_estate = [
        ("KMB:E1", "KMB", "BUS", "沙角邨", "Sha Kok Est", 22.3700, 114.1900),
        ("CTB:E2", "CTB", "BUS", "沙角村", "Sha Kok Estate", 22.3701, 114.1900),
    ]
    # 4. Synthetic 大尾督 / 大美督 / 大尾篤 / 大美篤 curated alias golden case
    poles_tmt = [
        ("KMB:T1", "KMB", "BUS", "大尾督", "Tai Mei Tuk", 22.4700, 114.2300),
        ("GMB:T2", "GMB", "GMB", "大美督", "Tai Mei Tuk", 22.4701, 114.2301),
        ("CTB:T3", "CTB", "BUS", "大尾篤", "Tai Mei Tuk", 22.4702, 114.2302),
        ("NLB:T4", "NLB", "BUS", "大美篤", "Tai Mei Tuk", 22.4703, 114.2303),
    ]

    all_stops = poles_ok + poles_long + poles_estate + poles_tmt
    conn.executemany(
        """
        INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, 'kmb_stop', 'test')
        """,
        [(s[0], s[1], s[2], s[0], s[3], s[4], s[5], s[6]) for s in all_stops],
    )

    overrides = {
        "cross_name_groups": [
            {
                "group_id": "curated:tai_mei_tuk",
                "name_zh": "大美督",
                "name_en": "Tai Mei Tuk",
                "match_names": ["大尾督", "大美督", "大尾篤", "大美篤"],
                "aliases": [
                    {"alias": "大尾督", "lang": "zh"},
                    {"alias": "大美督", "lang": "zh"},
                    {"alias": "大尾篤", "lang": "zh"},
                    {"alias": "大美篤", "lang": "zh"},
                ],
                "source_id": "curated_override",
            }
        ]
    }
    summary = build_stop_groups_and_aliases(conn, curated_overrides=overrides)
    assert summary["curated_group_count"] == 1
    assert summary["split_component_count"] == 1

    # Poles remain unmerged
    assert conn.execute("SELECT COUNT(*) FROM stop").fetchone()[0] == len(all_stops)

    # 4 strict-variant poles within 240m -> 1 cluster group
    ok_groups = {
        r[0]
        for r in conn.execute(
            "SELECT group_id FROM physical_stop_group WHERE stop_uid IN ('KMB:P1','KMB:P2','CTB:P3','GMB:P4')"
        ).fetchall()
    }
    assert len(ok_groups) == 1

    # Long corridor 6 poles -> split into >= 2 groups, each diameter <= 300m
    long_rows = conn.execute(
        """
        SELECT p.group_id, s.stop_uid, s.lat, s.lon, g.method
        FROM physical_stop_group p
        JOIN stop s ON s.stop_uid = p.stop_uid
        JOIN stop_group g ON g.group_id = p.group_id
        WHERE s.stop_uid LIKE 'KMB:L%'
        """
    ).fetchall()
    by_grp: dict[str, list[dict]] = {}
    for gid, uid, lat, lon, method in long_rows:
        assert method == "name_chain_100m_split_300m"
        by_grp.setdefault(gid, []).append({"stop_uid": uid, "lat": lat, "lon": lon})
    assert len(by_grp) >= 2
    for gid, members in by_grp.items():
        assert cluster_diameter_m(members) <= 300.0, f"{gid} exceeds 300m"

    # 邨 vs 村: separate groups, BOTH returned by search_stops_by_alias
    est_groups = {
        r[0]
        for r in conn.execute(
            "SELECT group_id FROM physical_stop_group WHERE stop_uid IN ('KMB:E1','CTB:E2')"
        ).fetchall()
    }
    assert len(est_groups) == 2
    est_search_uids = {uid for uid, _ in search_stops_by_alias(conn, "沙角村")}
    assert {"KMB:E1", "CTB:E2"} == est_search_uids
    # Source display names preserved untouched
    assert conn.execute("SELECT name_zh FROM stop WHERE stop_uid='KMB:E1'").fetchone()[0] == "沙角邨"

    # Golden case: all 4 spellings search to the SAME curated group
    for spelling in ("大尾督", "大美督", "大尾篤", "大美篤"):
        hits = search_stops_by_alias(conn, spelling)
        gids = {gid for _, gid in hits}
        uids = {uid for uid, _ in hits}
        assert gids == {"curated:tai_mei_tuk"}, f"spelling={spelling} hits={hits}"
        assert uids == {"KMB:T1", "GMB:T2", "CTB:T3", "NLB:T4"}
    conn.close()


def _make_minimal_valid_conn() -> sqlite3.Connection:
    conn = sqlite3.connect(":memory:")
    conn.execute("PRAGMA foreign_keys = OFF;")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    conn.execute(
        "INSERT INTO source_provenance (source_id, operator, licence_tier, licence_url, checked_at, fetched_at, raw_sha256) "
        "VALUES ('kmb_stop', 'KMB/LWB', 'A', 'https://example.com', '2026-01-01', '2026-01-01', 'abc')"
    )
    conn.execute(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source) "
        "VALUES ('KMB:1', 'KMB', 'BUS', '1', '甲', 'A', 22.3, 114.17, 1, 'kmb_stop', 'test')"
    )
    conn.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, active, source_id) "
        "VALUES ('KMB:1:O:1', 'KMB', 'BUS', '1', 'O', '1', 1, 'kmb_stop')"
    )
    conn.execute(
        "INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES ('KMB:1:O:1', 1, 'KMB:1', 1)"
    )
    build_stop_groups_and_aliases(conn)
    return conn


def test_gate_failure_injection():
    def failed_names(conn, quarantine=None, **kw) -> set[str]:
        gates = evaluate_gates(
            conn,
            quarantine or [],
            operator_floors={"KMB": 1},
            raw_size_bytes=kw.get("raw_size_bytes", 1024),
            gz_size_bytes=kw.get("gz_size_bytes", 512),
            raw_max_bytes=kw.get("raw_max_bytes", 80 * 1024 * 1024),
            gz_max_bytes=kw.get("gz_max_bytes", 25 * 1024 * 1024),
        )
        return {g["name"] for g in gates if not g["passed"]}

    # Baseline clean DB passes
    c = _make_minimal_valid_conn()
    assert failed_names(c) == set()
    c.close()

    # Orphan route_stop.stop_uid
    c = _make_minimal_valid_conn()
    c.execute("INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES ('KMB:1:O:1', 2, 'KMB:ORPHAN', 1)")
    assert "null_and_orphan_keys" in failed_names(c)
    c.close()

    # Bad coord (out of HK bbox)
    c = _make_minimal_valid_conn()
    c.execute("UPDATE stop SET lat = 30.0 WHERE stop_uid = 'KMB:1'")
    assert "hk_bbox" in failed_names(c)
    c.close()

    # Non-empty quarantine
    c = _make_minimal_valid_conn()
    assert "quarantine_empty" in failed_names(c, quarantine=[{"reason": "bad_row"}])
    c.close()

    # Non-Tier-A source provenance
    c = _make_minimal_valid_conn()
    c.execute(
        "INSERT INTO source_provenance (source_id, operator, licence_tier, licence_url, checked_at, fetched_at, raw_sha256) "
        "VALUES ('hkkf_route', 'HKKF', 'B', 'https://example.com', '2026-01-01', '2026-01-01', 'def')"
    )
    assert "tier_a_only_provenance" in failed_names(c)
    c.close()

    # Non-contiguous route_stop seq
    c = _make_minimal_valid_conn()
    c.execute("INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES ('KMB:1:O:1', 3, 'KMB:1', 1)")
    assert "route_stop_contiguous_seq" in failed_names(c)
    c.close()

    # GMB svc_type <= 0
    c = _make_minimal_valid_conn()
    c.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, active, source_id) "
        "VALUES ('GMB:1:O:0', 'GMB', 'GMB', 'HKI-1', 'O', '0', 1, 'kmb_stop')"
    )
    assert "gmb_svc_type_positive_int" in failed_names(c)
    c.close()

    # Uncovered active stop
    c = _make_minimal_valid_conn()
    c.execute(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source) "
        "VALUES ('KMB:2', 'KMB', 'BUS', '2', '乙', 'B', 22.3, 114.17, 1, 'kmb_stop', 'test')"
    )
    assert "stop_group_coverage" in failed_names(c)
    c.close()

    # Size limit failure
    c = _make_minimal_valid_conn()
    assert "size_limits" in failed_names(c, raw_size_bytes=200, raw_max_bytes=100)
    assert "size_limits" in failed_names(c, gz_size_bytes=200, gz_max_bytes=100)
    c.close()


def test_build_database_size_limit_leaves_no_output(tmp_path: Path):
    out_db = tmp_path / "tiny.db"
    out_gz = tmp_path / "tiny.db.gz"
    out_mf = tmp_path / "tiny.json"
    mf = build_database(
        out_db,
        out_mf,
        gz_out_path=out_gz,
        allow_quarantine=True,
        raw_max_bytes=10,
    )
    assert "size_limits" in mf["failed_gates"]
    assert not out_db.exists()
    assert not out_gz.exists()
    assert not out_mf.exists()


def test_gmb_route_id_non_positive_quarantined(tmp_path: Path):
    gmb_dir = tmp_path / "gmb"
    gmb_dir.mkdir()
    _write_json(
        gmb_dir / "routes.json",
        {
            "data": [
                {"region": "HKI", "route_code": "Z0"},
                {"region": "HKI", "route_code": "N5"},
                {"region": "HKI", "route_code": "S0"},
                {"region": "HKI", "route_code": "SN1"},
                {"region": "HKI", "route_code": "RS0"},
            ]
        },
    )
    _write_json(
        gmb_dir / "route_details.json",
        {
            "data": [
                {"route_id": 0, "region": "HKI", "route_code": "Z0", "route_seq": 1},
                {"route_id": -5, "region": "HKI", "route_code": "N5", "route_seq": 1},
                {"route_id": "0", "region": "HKI", "route_code": "S0", "route_seq": 1},
                {"route_id": "-1", "region": "HKI", "route_code": "SN1", "route_seq": 1},
                {"route_id": 42, "region": "HKI", "route_code": "RS0", "route_seq": 1},
            ]
        },
    )
    _write_json(
        gmb_dir / "stops.json",
        {"data": [{"stop_id": 1, "name_tc": "站1", "name_en": "S1", "lat": 22.3, "lon": 114.2}]},
    )
    _write_json(
        gmb_dir / "route_stops.json",
        {
            "data": [
                {"route_id": 42, "region": "HKI", "route_code": "RS0", "route_seq": 1, "stop_seq": 1, "stop_id": 1},
                {"route_id": 0, "region": "HKI", "route_code": "RS0", "route_seq": 1, "stop_seq": 2, "stop_id": 1},
            ]
        },
    )
    conn = sqlite3.connect(":memory:")
    report = load_gmb_to_sqlite(conn, gmb_dir=gmb_dir)
    reasons = [q["reason"] for q in report["quarantine"]]
    assert reasons.count("invalid_route_id:0") == 3
    assert "invalid_route_id:-5" in reasons
    assert "invalid_route_id:-1" in reasons
    # Only RS0 detail inserted; tainted by route_id=0 row in route_stops -> 0 route_stop rows
    assert conn.execute("SELECT COUNT(*) FROM route").fetchone()[0] == 1
    assert conn.execute("SELECT COUNT(*) FROM route_stop").fetchone()[0] == 0
    conn.close()


def test_quarantine_classification_strict_vs_override():
    expected_only = [
        {"entity": "route", "id": "2001", "agency_id": "DB", "reason": "excluded_agency", "module": "td_gtfs"},
        {"entity": "route", "id": "2002", "agency_id": "XB", "reason": "excluded_agency", "module": "td_gtfs"},
        {"entity": "route", "id": "2003", "agency_id": "PI", "reason": "excluded_agency", "module": "td_gtfs"},
        {"entity": "route", "id": "2004", "agency_id": "PTRAM", "reason": "excluded_agency", "module": "td_gtfs"},
        {"entity": "route", "id": "DB:2001", "reason": "excluded_agency:DB", "module": "tram_ferry"},
        {"entity": "route", "id": "XB:2002", "reason": "excluded_agency:XB", "module": "tram_ferry"},
        {"entity": "route", "id": "PI:2003", "reason": "excluded_agency:PI", "module": "tram_ferry"},
        {"entity": "route", "id": "PTRAM:2004", "reason": "excluded_agency:PTRAM", "module": "tram_ferry"},
    ]
    split = classify_quarantine(expected_only)
    assert split["expected_excluded_count"] == 8
    assert split["unexpected_count"] == 0

    conn = _make_minimal_valid_conn()
    try:
        # Expected exclusions ONLY pass strict (allow_quarantine=False)
        gates = evaluate_gates(
            conn,
            expected_only,
            operator_floors={"KMB": 1},
            raw_size_bytes=1024,
            gz_size_bytes=512,
            allow_quarantine=False,
        )
        q_gate = next(g for g in gates if g["name"] == "quarantine_empty")
        assert q_gate["passed"] is True
        assert q_gate["detail"]["expected_excluded_count"] == 8
        assert q_gate["detail"]["unexpected_count"] == 0
        assert q_gate["detail"]["overridden"] is False

        # Non-allowlisted excluded_agency:FOO and agency_id=FOO MUST fail strict
        bogus_excl = [
            {"entity": "route", "id": "9999", "agency_id": "FOO", "reason": "excluded_agency", "module": "td_gtfs"},
            {"entity": "route", "id": "FOO:9999", "reason": "excluded_agency:FOO", "module": "tram_ferry"},
        ]
        gates_bogus = evaluate_gates(
            conn,
            expected_only + bogus_excl,
            operator_floors={"KMB": 1},
            raw_size_bytes=1024,
            gz_size_bytes=512,
            allow_quarantine=False,
        )
        qb = next(g for g in gates_bogus if g["name"] == "quarantine_empty")
        assert qb["passed"] is False
        assert qb["detail"]["expected_excluded_count"] == 8
        assert qb["detail"]["unexpected_count"] == 2
        assert qb["detail"]["overridden"] is False

        # allow_quarantine overrides unexpected only and sets overridden=True
        gates_override = evaluate_gates(
            conn,
            expected_only + [{"entity": "route", "id": "2005", "reason": "unknown_agency", "module": "td_gtfs"}],
            operator_floors={"KMB": 1},
            raw_size_bytes=1024,
            gz_size_bytes=512,
            allow_quarantine=True,
        )
        qo = next(g for g in gates_override if g["name"] == "quarantine_empty")
        assert qo["passed"] is True
        assert qo["detail"]["expected_excluded_count"] == 8
        assert qo["detail"]["unexpected_count"] == 1
        assert qo["detail"]["overridden"] is True
    finally:
        conn.close()

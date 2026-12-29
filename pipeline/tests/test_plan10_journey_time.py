"""Targeted unit tests for TD Routes & Fares XML JOURNEY_TIME parser (PLAN-10)."""

from __future__ import annotations

from pipeline.etl.td_journey_time import (
    join_journey_times_to_routes,
    parse_journey_time_xml,
)

SAMPLE_ROUTE_BUS_XML = b"""<?xml version="1.0" encoding="UTF-8"?>
<dataroot>
  <ROUTE>
    <ROUTE_ID>1275</ROUTE_ID>
    <ROUTE_NAMEE>66M</ROUTE_NAMEE>
    <JOURNEY_TIME>37</JOURNEY_TIME>
  </ROUTE>
  <ROUTE>
    <ROUTE_ID>1261</ROUTE_ID>
    <ROUTE_NAMEE>60M</ROUTE_NAMEE>
    <JOURNEY_TIME>34</JOURNEY_TIME>
  </ROUTE>
  <ROUTE>
    <ROUTE_ID>9999</ROUTE_ID>
    <ROUTE_NAMEE>ZERO</ROUTE_NAMEE>
    <JOURNEY_TIME>0</JOURNEY_TIME>
  </ROUTE>
  <ROUTE>
    <ROUTE_ID>8888</ROUTE_ID>
    <ROUTE_NAMEE>BAD</ROUTE_NAMEE>
    <JOURNEY_TIME>N/A</JOURNEY_TIME>
  </ROUTE>
</dataroot>
"""


def test_parse_journey_time_xml_filters_invalid_and_non_positive() -> None:
    parsed = parse_journey_time_xml(SAMPLE_ROUTE_BUS_XML)
    assert parsed == {"1275": 37, "1261": 34}


def test_join_journey_times_to_routes_reports_exact_counts() -> None:
    jt = parse_journey_time_xml(SAMPLE_ROUTE_BUS_XML)
    routes = [
        ("KMB:66M:O:1", "1275"),
        ("KMB:66M:I:1", "1275"),
        ("KMB:60M:O:1", "1261"),
        ("MTR:TML:O:1", None),
    ]
    joined, matched_n, total_n = join_journey_times_to_routes(routes, jt)
    assert joined == {
        "KMB:66M:O:1": 37,
        "KMB:66M:I:1": 37,
        "KMB:60M:O:1": 34,
    }
    assert matched_n == 3
    assert total_n == 4


def test_build_db_e2e_journey_time_v4_and_empty_xml_fails_closed(tmp_path) -> None:
    import shutil
    import sqlite3
    from pathlib import Path

    from pipeline.build_db import build_database

    repo_root = Path(__file__).resolve().parent.parent.parent
    fx_src = repo_root / "pipeline" / "fixtures"

    # 1. Populated fixture XML dir (maps KMB fixture gtfs_id '1001' -> 37 mins, like 66M-style join)
    fx_ok = tmp_path / "fx_ok"
    shutil.copytree(fx_src, fx_ok)
    xml_dir = fx_ok / "td_routes_fares_xml"
    xml_dir.mkdir(parents=True, exist_ok=True)
    (xml_dir / "ROUTE_BUS.xml").write_bytes(
        b"""<?xml version="1.0" encoding="UTF-8"?>
<dataroot>
  <ROUTE>
    <ROUTE_ID>1001</ROUTE_ID>
    <ROUTE_NAMEE>66M</ROUTE_NAMEE>
    <JOURNEY_TIME>37</JOURNEY_TIME>
  </ROUTE>
</dataroot>
"""
    )

    out_db = tmp_path / "jt_ok.db"
    out_mf = tmp_path / "jt_ok.manifest.json"
    mf = build_database(
        out_db,
        out_mf,
        data_version="jt4-fixture-ok",
        fixtures_dir=fx_ok,
        allow_quarantine=True,
    )
    assert mf["schema_version"] == 4
    assert mf["min_app_version"] == "0.1.0"
    assert mf["failed_gates"] == []
    assert mf["journey_time_summary"]["matched"] >= 1
    assert mf["journey_time_summary"]["total"] >= mf["journey_time_summary"]["matched"]
    assert "coverage_pct" in mf["journey_time_summary"]
    assert "by_operator" in mf["journey_time_summary"]

    conn = sqlite3.connect(str(out_db))
    try:
        assert conn.execute("PRAGMA user_version;").fetchone()[0] == 4
        jt_rows = conn.execute(
            "SELECT route_uid, operator, gtfs_id, journey_time_min FROM route WHERE gtfs_id = '1001'"
        ).fetchall()
        assert jt_rows, "expected joined route with gtfs_id='1001'"
        assert all(r[3] == 37 for r in jt_rows)

        rail_rows = conn.execute(
            "SELECT operator, journey_time_min FROM route WHERE operator IN ('MTR', 'LRT')"
        ).fetchall()
        assert rail_rows, "expected MTR/LRT routes in fixture DB"
        assert all(r[1] is None for r in rail_rows)

        prov_ids = {r[0] for r in conn.execute("SELECT source_id FROM source_provenance").fetchall()}
        assert "td_route_bus_xml" in prov_ids
    finally:
        conn.close()

    # 2. Empty XML dir MUST fail closed on journey_time_populated gate
    fx_empty = tmp_path / "fx_empty"
    shutil.copytree(fx_src, fx_empty)
    (fx_empty / "td_routes_fares_xml").mkdir(parents=True, exist_ok=True)
    out_db_empty = tmp_path / "jt_empty.db"
    out_mf_empty = tmp_path / "jt_empty.manifest.json"
    mf_empty = build_database(
        out_db_empty,
        out_mf_empty,
        data_version="jt4-fixture-empty",
        fixtures_dir=fx_empty,
        allow_quarantine=True,
    )
    assert "journey_time_populated" in mf_empty["failed_gates"]
    assert not out_db_empty.exists()


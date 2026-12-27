"""T25d offline tests: isolated ferry_variant supplement schema, ETL, precedence, quarantine, isolation, and CC golden."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.build_db import build_database
from pipeline.etl.ferry_variant import DEFAULT_SEED_PATH, load_ferry_variants_to_sqlite
from pipeline.etl.tram_ferry import load_tram_ferry_to_sqlite


def test_real_seed_loads_and_central_cheung_chau_ord_vs_fast_golden():
    conn = sqlite3.connect(":memory:")
    report = load_ferry_variants_to_sqlite(conn, seed_path=DEFAULT_SEED_PATH)
    assert report["quarantine"] == []
    assert report["source_count"] == 6
    assert report["by_confidence"] == {"operator_web": report["variant_count"]}
    assert set(report["by_route"].keys()) == {"7005", "7006", "7007", "7008", "7009", "7014"}

    # Central -> Cheung Chau (7005 O) golden: ORD STD vs ORD DELUXE vs FAST STD
    rows = conn.execute(
        """
        SELECT variant_code, fare_class, day_type, fare_full_cents, fare_half_cents,
               concession_eligible, duration_min_sec, duration_max_sec
        FROM ferry_variant
        WHERE route_code = '7005' AND bound = 'O'
        ORDER BY variant_code, fare_class, day_type
        """
    ).fetchall()
    by_key = {(v, c, d): (full, half, conc, dmin, dmax) for v, c, d, full, half, conc, dmin, dmax in rows}
    assert by_key[("ORD", "STD", "WEEKDAY")] == (1670, 830, 1, 3300, 3600)
    assert by_key[("ORD", "STD", "SUN_PH")] == (2480, 1240, 1, 3300, 3600)
    assert by_key[("ORD", "DELUXE", "WEEKDAY")] == (2610, 1300, 0, 3300, 3600)
    assert by_key[("ORD", "DELUXE", "SUN_PH")] == (3800, 1900, 0, 3300, 3600)
    assert by_key[("FAST", "STD", "WEEKDAY")] == (3290, 1640, 1, 2100, 2400)
    assert by_key[("FAST", "STD", "SUN_PH")] == (4760, 2380, 1, 2100, 2400)

    # Central -> Mui Wo (7006) lists Fast Ferry only (no ORD/DELUXE invented)
    mw_variants = conn.execute(
        "SELECT DISTINCT variant_code, fare_class FROM ferry_variant WHERE route_code='7006'"
    ).fetchall()
    assert mw_variants == [("FAST", "STD")]
    conn.close()


def test_isolation_core_tables_untouched():
    conn = sqlite3.connect(":memory:")
    load_tram_ferry_to_sqlite(conn)
    core_tables = ("route", "stop", "route_stop", "fare_stage", "first_last")
    before = {t: conn.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0] for t in core_tables}
    before_dump = {
        t: conn.execute(f"SELECT * FROM {t} ORDER BY 1").fetchall() for t in core_tables
    }

    report = load_ferry_variants_to_sqlite(conn, seed_path=DEFAULT_SEED_PATH)
    assert report["variant_count"] > 0

    after = {t: conn.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0] for t in core_tables}
    after_dump = {
        t: conn.execute(f"SELECT * FROM {t} ORDER BY 1").fetchall() for t in core_tables
    }
    assert after == before
    assert after_dump == before_dump
    conn.close()


def test_precedence_official_over_wiki_and_quarantine(tmp_path: Path):
    seed = {
        "sources": [
            {
                "key": "wiki_no_rev",
                "operator": "Sun Ferry",
                "source_url": "https://hkferry.fandom.com/wiki/NoRev",
                "fetched_at": "2026-12-27T00:00:00Z",
                "licence": "CC BY-SA 3.0",
                "confidence": "community_wiki",
                "rev_id": None,
            },
            {
                "key": "wiki_ok",
                "operator": "Sun Ferry",
                "source_url": "https://hkferry.fandom.com/wiki/CC",
                "fetched_at": "2026-12-27T00:00:00Z",
                "licence": "CC BY-SA 3.0",
                "confidence": "community_wiki",
                "rev_id": "12345",
            },
            {
                "key": "official_1",
                "operator": "Sun Ferry",
                "source_url": "https://www.sunferry.com.hk/en/route-and-fare/timetable",
                "fetched_at": "2026-12-27T00:00:00Z",
                "licence": "Operator official web page",
                "confidence": "operator_web",
            },
            {
                "key": "official_2",
                "operator": "Sun Ferry",
                "source_url": "https://www.sunferry.com.hk/en/route-and-fare",
                "fetched_at": "2026-12-27T00:00:00Z",
                "licence": "Operator official web page",
                "confidence": "operator_web",
            },
        ],
        "variants": [
            # Wiki vs official -> official wins (1670 over 9999)
            {
                "source_key": "wiki_ok",
                "route_code": "7005",
                "bound": "O",
                "variant_code": "ORD",
                "fare_class": "STD",
                "day_type": "WEEKDAY",
                "fare_full_cents": 9999,
            },
            {
                "source_key": "official_1",
                "route_code": "7005",
                "bound": "O",
                "variant_code": "ORD",
                "fare_class": "STD",
                "day_type": "WEEKDAY",
                "fare_full_cents": 1670,
            },
            # Same-tier conflict (official_1 vs official_2) -> BOTH quarantined
            {
                "source_key": "official_1",
                "route_code": "7006",
                "bound": "O",
                "variant_code": "FAST",
                "fare_class": "STD",
                "day_type": "WEEKDAY",
                "fare_full_cents": 3350,
            },
            {
                "source_key": "official_2",
                "route_code": "7006",
                "bound": "O",
                "variant_code": "FAST",
                "fare_class": "STD",
                "day_type": "WEEKDAY",
                "fare_full_cents": 3400,
            },
            # Invalid rows -> quarantined
            {
                "source_key": "wiki_no_rev",
                "route_code": "7007",
                "bound": "O",
                "variant_code": "ORD",
                "fare_class": "STD",
                "day_type": "WEEKDAY",
                "fare_full_cents": 3190,
            },
            {
                "source_key": "official_1",
                "route_code": "7008",
                "bound": "O",
                "variant_code": "SUPER",
                "fare_class": "STD",
                "day_type": "WEEKDAY",
                "fare_full_cents": 3090,
            },
            {
                "source_key": "official_1",
                "route_code": "7009",
                "bound": "O",
                "variant_code": "ORD",
                "fare_class": "STD",
                "day_type": "WEEKDAY",
                "fare_full_cents": -10,
            },
            {
                "source_key": "official_1",
                "route_code": "7014",
                "bound": "O",
                "variant_code": "ORD",
                "fare_class": "STD",
                "day_type": "WEEKDAY",
                "fare_full_cents": 2100,
                "duration_min_sec": 3600,
                "duration_max_sec": 1800,
            },
        ],
    }
    seed_file = tmp_path / "seed.json"
    seed_file.write_text(json.dumps(seed), encoding="utf-8")

    conn = sqlite3.connect(":memory:")
    report = load_ferry_variants_to_sqlite(conn, seed_path=seed_file)
    assert report["variant_count"] == 1
    assert report["overridden_lower_tier"] == 1
    row = conn.execute(
        "SELECT route_code, fare_full_cents FROM ferry_variant"
    ).fetchall()
    assert row == [("7005", 1670)]

    reasons = [q["reason"] for q in report["quarantine"]]
    assert "wiki_missing_rev_id" in reasons
    assert "unresolved_same_tier_conflict" in reasons
    assert "invalid_variant:SUPER" in reasons
    assert "invalid_fare_full_cents:-10" in reasons
    assert "duration_min_gt_max" in reasons
    conn.close()


def test_build_db_populates_isolated_ferry_variant_counts(tmp_path: Path):
    out_db = tmp_path / "hophk_t25d.db"
    out_mf = tmp_path / "manifest.json"
    mf = build_database(out_db, out_mf, data_version="20261227T010000Z")
    assert mf["table_counts"]["ferry_variant"] > 0
    assert mf["table_counts"]["ferry_variant_source"] == 6

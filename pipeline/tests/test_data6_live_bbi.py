"""DATA-6 targeted tests: live BBI fetch (fail-closed), build_database() BBI integration, and prod gate."""

from __future__ import annotations

import json
import shutil
import sqlite3
from pathlib import Path
from typing import Any

import pytest

from pipeline.build_db import (
    DEFAULT_REGISTER_PATH,
    build_database,
    evaluate_gates,
)
from pipeline.fetch_live import (
    CTB_BBI_SCHEME_IDS,
    HKBUS_FANDOM_BBI_TITLES,
    HKRAIL_FANDOM_BBI_TITLES,
    FetchError,
    LiveFetcher,
    fetch_live_bbi_snapshots,
)

FIXTURES_DIR = Path(__file__).resolve().parents[1] / "fixtures"


def _mock_bbi_transport(fail_substr: str | None = None):
    kmb_f1 = json.dumps({"data": [{"route": "1A", "bound": "1", "seq": 1, "bbr": []}]}).encode("utf-8")
    kmb_b1 = json.dumps({"data": [{"route": "1A", "bound": "2", "seq": 1, "bbr": []}]}).encode("utf-8")
    ctb_entry = json.dumps([{"firstBusRoute": "1", "secondBusRoute": "10"}]).encode("utf-8")

    def _make_wiki_payload(titles: tuple[str, ...]) -> bytes:
        pages = [
            {
                "title": t,
                "revisions": [
                    {
                        "revid": 1000 + idx,
                        "timestamp": "2026-12-29T00:00:00Z",
                        "slots": {"main": {"content": "{|class=\"wikitable\"\n! A\n|-\n| B\n|}"}},
                    }
                ],
            }
            for idx, t in enumerate(titles)
        ]
        return json.dumps({"query": {"pages": pages}}).encode("utf-8")

    hkbus_bytes = _make_wiki_payload(HKBUS_FANDOM_BBI_TITLES)
    hkrail_bytes = _make_wiki_payload(HKRAIL_FANDOM_BBI_TITLES)

    def _transport(url: str, method: str, body: bytes | None, timeout: float) -> tuple[int, bytes, dict[str, str]]:
        if fail_substr and fail_substr in url:
            return 503, b"Service Unavailable", {"content-type": "text/plain"}
        if "BBI_routeF1" in url:
            return 200, kmb_f1, {"content-type": "application/json"}
        if "BBI_routeB1" in url:
            return 200, kmb_b1, {"content-type": "application/json"}
        if "citybus.com.hk" in url:
            return 200, ctb_entry, {"content-type": "application/json"}
        if "hkbus.fandom.com" in url:
            return 200, hkbus_bytes, {"content-type": "application/json"}
        if "hkrail.fandom.com" in url:
            return 200, hkrail_bytes, {"content-type": "application/json"}
        return 404, b"not found", {"content-type": "text/plain"}

    return _transport


def test_fetch_live_bbi_snapshots_layout_and_provenance(tmp_path: Path) -> None:
    fetcher = LiveFetcher(
        tmp_path,
        register_path=DEFAULT_REGISTER_PATH,
        min_interval_sec=0.0,
        host_min_intervals={},
        max_retries=0,
        transport=_mock_bbi_transport(),
        sleeper=lambda _: None,
    )
    recs, summary = fetch_live_bbi_snapshots(fetcher, use_cache=False)

    snap_bbi = tmp_path / "snapshots" / "bbi"
    expected_files = (
        "kmb_bbi_f1.json",
        "kmb_bbi_b1.json",
        "ctb_bbi_en.json",
        "fandom_bbi.json",
        "hkrail_fandom_bbi.json",
    )
    for fname in expected_files:
        fp = snap_bbi / fname
        assert fp.is_file(), f"Missing {fname}"
        assert fp.stat().st_size > 0

    assert len(recs) == 2 + len(CTB_BBI_SCHEME_IDS) + 2
    assert all(r["licence_tier"] == "B_bbi_exception" for r in recs)
    sources = summary["sources"]
    assert set(sources.keys()) == {
        "kmb_bbi_f1",
        "kmb_bbi_b1",
        "ctb_bbi_en",
        "hkbus_fandom_bbi",
        "hkrail_fandom_bbi",
    }
    assert sources["ctb_bbi_en"]["scheme_count"] == len(CTB_BBI_SCHEME_IDS)
    assert sources["ctb_bbi_en"]["entry_count"] == len(CTB_BBI_SCHEME_IDS)
    for sid in ("kmb_bbi_f1", "kmb_bbi_b1", "ctb_bbi_en", "hkbus_fandom_bbi", "hkrail_fandom_bbi"):
        assert len(sources[sid]["sha256"]) == 64
        assert sources[sid]["fetched_at"]


@pytest.mark.parametrize("fail_target", ["BBI_routeF1", "citybus.com.hk", "hkbus.fandom.com", "hkrail.fandom.com"])
def test_fetch_live_bbi_fails_closed_on_error(tmp_path: Path, fail_target: str) -> None:
    fetcher = LiveFetcher(
        tmp_path,
        register_path=DEFAULT_REGISTER_PATH,
        min_interval_sec=0.0,
        host_min_intervals={},
        max_retries=0,
        transport=_mock_bbi_transport(fail_substr=fail_target),
        sleeper=lambda _: None,
    )
    with pytest.raises(FetchError):
        fetch_live_bbi_snapshots(fetcher, use_cache=False)


def test_build_database_bbi_integration_and_fk_integrity(tmp_path: Path) -> None:
    out_db = tmp_path / "data6.db"
    out_gz = tmp_path / "data6.db.gz"
    out_mf = tmp_path / "manifest.json"
    summary = build_database(
        out_path=out_db,
        manifest_path=out_mf,
        gz_out_path=out_gz,
        fixtures_dir=FIXTURES_DIR,
        data_version="data6-fixture-test",
        allow_quarantine=True,
        prod=False,
    )

    bbi_sum = summary["bbi_summary"]
    assert summary["table_counts"]["bbi_rule"] > 0
    assert bbi_sum["row_count"] == summary["table_counts"]["bbi_rule"]
    assert bbi_sum["quarantine_count"] >= 0
    assert "by_source" in bbi_sum and bbi_sum["by_source"]
    assert "bbi_rule_populated" not in summary["failed_gates"]

    conn = sqlite3.connect(out_db)
    try:
        conn.execute("PRAGMA foreign_keys = ON;")
        assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []
        bm_row = conn.execute("SELECT row_count FROM build_meta WHERE module = 'bbi'").fetchone()
        assert bm_row is not None and int(bm_row[0]) == summary["table_counts"]["bbi_rule"]
        orphan_meta = conn.execute(
            """
            SELECT COUNT(*) FROM bbi_rule b
            LEFT JOIN bbi_source_meta m ON m.meta_id = b.meta_id
            WHERE m.meta_id IS NULL
            """
        ).fetchone()[0]
        orphan_stop = conn.execute(
            """
            SELECT COUNT(*) FROM bbi_rule b
            LEFT JOIN stop s ON s.stop_uid = b.interchange_stop_uid
            WHERE b.interchange_stop_uid IS NOT NULL AND b.interchange_stop_uid != '' AND s.stop_uid IS NULL
            """
        ).fetchone()[0]
        assert orphan_meta == 0
        assert orphan_stop == 0
    finally:
        conn.close()


def test_prod_build_gate_fails_when_bbi_rule_zero(tmp_path: Path) -> None:
    # Copy fixtures WITHOUT bbi/ directory to verify prod build fails closed
    fx_copy = tmp_path / "fixtures_no_bbi"
    shutil.copytree(FIXTURES_DIR, fx_copy, ignore=shutil.ignore_patterns("bbi"))
    out_db = tmp_path / "prod_no_bbi.db"
    out_gz = tmp_path / "prod_no_bbi.db.gz"
    out_mf = tmp_path / "manifest_no_bbi.json"

    summary = build_database(
        out_path=out_db,
        manifest_path=out_mf,
        gz_out_path=out_gz,
        fixtures_dir=fx_copy,
        data_version="data6-prod-zero-bbi",
        prod=True,
    )
    assert summary["table_counts"]["bbi_rule"] == 0
    assert "bbi_rule_populated" in summary["failed_gates"]
    assert summary["dry_run"] is True
    assert not out_db.exists()
    assert not out_gz.exists()

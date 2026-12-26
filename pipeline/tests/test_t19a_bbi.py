"""T19a offline tests: DDL v3 bbi_rule, KMB/CTB/Fandom parsers, precedence,
quarantine, fail-closed expiry, non-blocking degrade, provenance isolation,
and delta anomaly gate.
"""

from __future__ import annotations

from datetime import date
import json
from pathlib import Path
import shutil
import sqlite3

from pipeline.build_db import EXPECTED_SCHEMA_VERSION, build_database, evaluate_gates
from pipeline.delta_gate import evaluate_delta_gate
from pipeline.etl.bbi import (
    BBI_EXCEPTION_TIER,
    is_bbi_rule_expired,
    load_bbi_exception_sources,
    load_bbi_to_sqlite,
    merge_and_dedupe_bbi_rules,
    parse_ctb_bbi,
    parse_fandom_bbi_wikitext,
    parse_kmb_bbi,
    parse_kmb_discount,
    parse_kmb_validity,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"
REGISTER_PATH = REPO_ROOT / "pipeline" / "source_register.yaml"
FIXTURES_DIR = REPO_ROOT / "pipeline" / "fixtures"
BBI_FIXTURES_DIR = FIXTURES_DIR / "bbi"


def test_ddl_v3_bbi_rule_and_register_isolation():
    assert EXPECTED_SCHEMA_VERSION == 3
    conn = sqlite3.connect(":memory:")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    assert conn.execute("PRAGMA user_version;").fetchone()[0] == 3

    cols = {r[1] for r in conn.execute("PRAGMA table_info(bbi_rule)").fetchall()}
    required = {
        "id", "meta_id", "scheme_text_id", "from_op", "from_route", "from_bound",
        "to_op", "to_route", "to_bound", "interchange_stop_uid",
        "interchange_group_id", "interchange_name", "match_method",
        "window_min", "discount_type", "amount_cents", "discount_order",
        "adult_octopus_only", "max_successive", "raw_text_id",
        "effective_from", "effective_to",
    }
    assert required.issubset(cols)
    meta_cols = {r[1] for r in conn.execute("PRAGMA table_info(bbi_source_meta)").fetchall()}
    assert {"meta_id", "source_id", "confidence", "source_url", "rev_id", "fetched_at", "recheck_after"}.issubset(meta_cols)
    txt_cols = {r[1] for r in conn.execute("PRAGMA table_info(bbi_text)").fetchall()}
    assert {"text_id", "text"}.issubset(txt_cols)
    conn.close()

    exc = load_bbi_exception_sources(REGISTER_PATH)
    assert {
        "kmb_bbi_f1",
        "kmb_bbi_b1",
        "ctb_bbi_en",
        "ctb_bbi_tc",
        "hkbus_fandom_bbi",
        "hkrail_fandom_bbi",
    }.issubset(exc.keys())
    assert all(e["licence_tier"] == BBI_EXCEPTION_TIER for e in exc.values())


def test_kmb_bbi_parser_and_quarantine():
    assert parse_kmb_discount("免費") == ("free", None)
    assert parse_kmb_discount("減 $4.2") == ("fixed_off", 420)
    assert parse_kmb_discount("兩程合共 $10.8") == ("combined_cap", 1080)
    assert parse_kmb_discount("付 $2.7") == ("second_cap", 270)
    assert parse_kmb_discount("回贈 $2.0") == ("rebate", 200)
    assert parse_kmb_discount("不詳優惠字眼") is None

    assert parse_kmb_validity("^") == 30
    assert parse_kmb_validity("#") == 60
    assert parse_kmb_validity("*") == 90
    assert parse_kmb_validity("@") == 120
    assert parse_kmb_validity("") == 150
    assert parse_kmb_validity("UNKNOWN") is None

    data = json.loads((BBI_FIXTURES_DIR / "kmb_bbi_f1_sample.json").read_text(encoding="utf-8"))
    rules, q = parse_kmb_bbi(
        data,
        bound="O",
        source_id="kmb_bbi_f1",
        source_url="https://www.kmb.hk/storage/BBI_routeF1.js",
        fetched_at="2026-12-26T15:00:00Z",
    )
    assert len(rules) == 4
    assert len(q) == 1
    assert q[0]["reason"] == "unparseable_discount"

    by_to = {r.to_route: r for r in rules}
    assert by_to["1A"].discount_type == "fixed_off"
    assert by_to["1A"].amount_cents == 420
    assert by_to["1A"].window_min == 120
    assert by_to["1A"].match_method == "exact_stop_code"
    assert by_to["1A"].interchange_stop_uid == "CODE:YT562"
    assert by_to["1A"].discount_order == "before_concession"
    assert by_to["1A"].confidence == "operator_web"
    assert by_to["W4"].discount_type == "free"
    assert by_to["W4"].match_method == "any_stop"
    assert by_to["W4"].max_successive == 2
    assert by_to["296D"].discount_type == "combined_cap"
    assert by_to["296D"].amount_cents == 1080
    assert by_to["296D"].window_min == 150
    assert by_to["296D"].max_successive == 3
    assert by_to["13"].discount_type == "second_cap"
    assert by_to["13"].amount_cents == 270
    assert by_to["13"].window_min == 60


def test_ctb_bbi_parser_and_quarantine():
    schemes = json.loads((BBI_FIXTURES_DIR / "ctb_bbi_en_sample.json").read_text(encoding="utf-8"))
    rules = []
    q = []
    for sch in schemes:
        rs, qs = parse_ctb_bbi(
            sch["entries"],
            scheme_id=sch["scheme_id"],
            source_id="ctb_bbi_en",
            source_url="https://www.citybus.com.hk/concessionApi/public/bbi/api/v1/scheme/en/20",
            fetched_at="2026-12-26T15:00:00Z",
        )
        rules.extend(rs)
        q.extend(qs)

    assert len(rules) == 5
    assert len(q) == 2
    reasons = {item["reason"] for item in q}
    assert reasons == {"unknown_ctb_discount_code", "missing_discount_amount"}

    by_pair = {(r.from_route, r.to_route): r for r in rules}
    assert by_pair[("A10", "A11")].discount_type == "free"
    assert by_pair[("A10", "A11")].from_bound == "O"
    assert by_pair[("S52P", "S56")].discount_type == "free"
    assert by_pair[("S52P", "S56")].from_bound == "I"
    assert by_pair[("50", "B3X")].discount_type == "fixed_off"
    assert by_pair[("50", "B3X")].amount_cents == 150
    assert by_pair[("56", "B3A")].discount_type == "combined_cap"
    assert by_pair[("56", "B3A")].amount_cents == 1650
    assert by_pair[("B3X", "50")].discount_type == "pay_difference"
    assert by_pair[("B3X", "50")].amount_cents is None


def test_fandom_parser_rowspan_precedence_and_expiry():
    payload = json.loads((BBI_FIXTURES_DIR / "fandom_bbi_sample.json").read_text(encoding="utf-8"))
    pg = payload["pages"][0]
    wiki_rules, wiki_q = parse_fandom_bbi_wikitext(
        pg["wikitext"],
        page_title=pg["title"],
        rev_id=pg["revid"],
        source_url=pg["url"],
        fetched_at="2026-12-26T15:00:00Z",
    )
    assert len(wiki_rules) == 3
    assert len(wiki_q) == 1
    assert wiki_q[0]["reason"] == "unparseable_wiki_route"

    # Verify MTR -> GMB gap row uses after_concession and 90-day recheck_after.
    mtr_rule = next(r for r in wiki_rules if r.from_op == "MTR")
    assert mtr_rule.to_op == "GMB"
    assert mtr_rule.window_min == 90  # carried from rowspan=2
    assert mtr_rule.amount_cents == 50
    assert mtr_rule.discount_order == "after_concession"
    assert mtr_rule.confidence == "community_wiki"
    assert mtr_rule.rev_id == "2595298"
    assert mtr_rule.recheck_after == "2027-03-26"

    # Fail-closed expiry checks
    assert is_bbi_rule_expired(mtr_rule, date(2027, 3, 26)) is False
    assert is_bbi_rule_expired(mtr_rule, date(2027, 3, 27)) is True

    # Precedence: KMB operator_web ALWAYS overrides Fandom community_wiki (420 vs 990 cents).
    kmb_data = json.loads((BBI_FIXTURES_DIR / "kmb_bbi_f1_sample.json").read_text(encoding="utf-8"))
    kmb_rules, _ = parse_kmb_bbi(
        kmb_data,
        bound="O",
        source_id="kmb_bbi_f1",
        source_url="https://www.kmb.hk/storage/BBI_routeF1.js",
        fetched_at="2026-12-26T15:00:00Z",
    )
    # Force matching key on wiki row to test precedence override directly.
    wiki_kmb = next(r for r in wiki_rules if r.from_op == "KMB" and r.to_route == "1A")
    wiki_kmb_aligned = type(wiki_kmb)(
        **{
            **wiki_kmb.__dict__,
            "from_bound": "O",
            "interchange_stop_uid": "CODE:YT562",
        }
    )
    merged, deduped, overrides = merge_and_dedupe_bbi_rules([wiki_kmb_aligned, *kmb_rules])
    winner = next(r for r in merged if r.from_route == "1" and r.to_route == "1A")
    assert winner.source_id == "kmb_bbi_f1"
    assert winner.confidence == "operator_web"
    assert winner.amount_cents == 420
    assert deduped >= 1 and overrides >= 1


def test_build_db_v3_with_bbi_and_non_blocking_degrade(tmp_path: Path):
    # 1. Full dry-run build with fixtures/bbi present
    out_db = tmp_path / "hophk_v3.db"
    out_mf = tmp_path / "manifest.json"
    mf = build_database(
        out_db,
        out_mf,
        data_version="t19a-dryrun-1",
        fixtures_dir=FIXTURES_DIR,
        allow_quarantine=True,
    )
    assert mf["schema_version"] == 3
    assert mf["failed_gates"] == []
    assert mf["table_counts"]["bbi_rule"] >= 10
    assert mf["bbi_summary"]["degraded"] is False
    assert mf["bbi_summary"]["quarantine_count"] >= 4
    assert mf["bbi_summary"]["precedence_overrides"] >= 0

    # Verify core Tier-A gate catches illegal B_bbi_exception in core route table
    # and bbi_exception_provenance catches unregistered Tier-B source in bbi_rule.
    conn = sqlite3.connect(str(out_db))
    conn.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, active, source_id) "
        "VALUES ('BAD:1:O:1', 'KMB', 'bus', 'BAD1', 'O', '1', 1, 'kmb_bbi_f1')"
    )
    conn.execute(
        "INSERT INTO bbi_source_meta (meta_id, source_id, confidence, fetched_at, recheck_after) "
        "VALUES (9999, 'hkkf_route', 'operator_web', '2026-12-26T00:00:00Z', '2027-01-25')"
    )
    conn.execute("INSERT OR IGNORE INTO bbi_text (text_id, text) VALUES (9999, 'free')")
    conn.execute(
        "INSERT INTO bbi_rule (id, meta_id, from_op, from_route, to_op, to_route, match_method, window_min, "
        "discount_type, discount_order, raw_text_id) "
        "VALUES (999999, 9999, 'FERRY', '1', 'KMB', '1', 'any_stop', 60, 'free', 'before_concession', 9999)"
    )
    conn.commit()
    gates = evaluate_gates(
        conn,
        [],
        raw_size_bytes=out_db.stat().st_size,
        gz_size_bytes=(tmp_path / "hophk_v3.db.gz").stat().st_size,
        register_path=REGISTER_PATH,
        allow_quarantine=True,
    )
    failed = {g["name"] for g in gates if not g["passed"]}
    conn.close()
    assert "tier_a_only_provenance" in failed
    assert "bbi_exception_provenance" in failed

    # 2. Non-blocking degrade: corrupt BBI JSON MUST NOT fail core Tier-A build!
    bad_fixtures = tmp_path / "bad_fixtures"
    shutil.copytree(FIXTURES_DIR, bad_fixtures)
    (bad_fixtures / "bbi" / "kmb_bbi_f1_sample.json").write_text("{NOT_VALID_JSON", encoding="utf-8")
    deg_db = tmp_path / "hophk_deg.db"
    deg_mf = tmp_path / "deg_manifest.json"
    mf_deg = build_database(
        deg_db,
        deg_mf,
        data_version="t19a-degrade-1",
        fixtures_dir=bad_fixtures,
        allow_quarantine=True,
    )
    assert mf_deg["failed_gates"] == []
    assert mf_deg["bbi_summary"]["degraded"] is True
    assert "error" in mf_deg["bbi_summary"]["by_source"]["kmb_bbi_f1"]


def test_delta_gate_holds_bbi_rule_anomaly():
    prev = {
        "schema_version": 3,
        "min_app_version": "0.1.0",
        "raw_size_bytes": 100000,
        "gz_size_bytes": 20000,
        "operator_route_counts": {"KMB": 10},
        "operator_stop_counts": {"KMB": 50},
        "table_counts": {"bbi_rule": 1000},
    }
    curr_ok = {**prev, "table_counts": {"bbi_rule": 1050}}
    assert evaluate_delta_gate(curr_ok, prev)["passed"] is True

    curr_drop = {**prev, "table_counts": {"bbi_rule": 500}}
    res = evaluate_delta_gate(curr_drop, prev)
    assert res["passed"] is False
    assert any(h["reason"] == "bbi_rule_delta_exceeded" for h in res["holds"])


def test_load_bbi_to_sqlite_records_provenance():
    conn = sqlite3.connect(":memory:")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    summary = load_bbi_to_sqlite(
        conn,
        bbi_dir=BBI_FIXTURES_DIR,
        register_path=REGISTER_PATH,
        fetched_at="2026-12-26T15:00:00Z",
    )
    assert summary["degraded"] is False
    assert summary["row_count"] >= 14
    assert summary["quarantine_by_reason"].get("unknown_discount_order", 0) >= 1
    assert summary["audited_none_operators"] == ["FERRY"]
    by_op = summary["by_operator"]
    for op in ("KMB", "LWB", "CTB", "NLB", "MTR", "GMB", "MTR_BUS", "LRT", "TRAM"):
        assert by_op.get(op, 0) >= 1, f"Missing operator count for {op}: {by_op}"
    assert "FERRY" not in by_op

    prov = dict(conn.execute("SELECT source_id, licence_tier FROM source_provenance").fetchall())
    assert prov["kmb_bbi_f1"] == BBI_EXCEPTION_TIER
    assert prov["ctb_bbi_en"] == BBI_EXCEPTION_TIER
    assert prov["hkbus_fandom_bbi"] == BBI_EXCEPTION_TIER
    assert prov["hkrail_fandom_bbi"] == BBI_EXCEPTION_TIER
    conn.close()


def test_cross_operator_rules_and_unknown_discount_order_quarantine():
    rail_payload = json.loads((BBI_FIXTURES_DIR / "hkrail_fandom_bbi_sample.json").read_text(encoding="utf-8"))
    pg = rail_payload["pages"][0]
    rail_rules, rail_q = parse_fandom_bbi_wikitext(
        pg["wikitext"],
        page_title=pg["title"],
        rev_id=pg["revid"],
        source_id="hkrail_fandom_bbi",
        source_url=pg["url"],
        fetched_at="2026-12-26T15:00:00Z",
        effective_from=pg.get("effective_from"),
        effective_to=pg.get("effective_to"),
    )
    assert len(rail_rules) == 3
    assert len(rail_q) == 1
    assert rail_q[0]["reason"] == "unknown_discount_order"
    assert rail_q[0]["from_op"] == "MTR" and rail_q[0]["to_op"] == "KMB"

    by_pair = {(r.from_op, r.to_op): r for r in rail_rules}
    assert by_pair[("MTR", "GMB")].amount_cents == 50
    assert by_pair[("MTR", "GMB")].discount_order == "after_concession"
    assert by_pair[("MTR", "GMB")].effective_from == "2023-11-05"
    assert by_pair[("MTR", "GMB")].effective_to == "2028-06-30"
    assert by_pair[("MTR", "MTR_BUS")].discount_type == "free"
    assert by_pair[("MTR", "MTR_BUS")].discount_order == "after_concession"
    assert by_pair[("MTR", "LRT")].discount_type == "free"
    assert by_pair[("MTR", "LRT")].discount_order == "after_concession"

    # KMB<->TRAM (joyyou_excluded flagged) and NLB<->LWB
    bus_payload = json.loads((BBI_FIXTURES_DIR / "fandom_bbi_sample.json").read_text(encoding="utf-8"))
    tram_pg = bus_payload["pages"][1]
    tram_rules, tram_q = parse_fandom_bbi_wikitext(
        tram_pg["wikitext"],
        page_title=tram_pg["title"],
        rev_id=tram_pg["revid"],
        source_id="hkbus_fandom_bbi",
        source_url=tram_pg["url"],
        fetched_at="2026-12-26T15:00:00Z",
    )
    assert len(tram_q) == 0 and len(tram_rules) == 1
    assert tram_rules[0].from_op == "KMB" and tram_rules[0].to_op == "TRAM"
    assert tram_rules[0].discount_type == "free"
    assert tram_rules[0].window_min == 180
    assert "joyyou_excluded" in tram_rules[0].raw_discount_text

    nlb_pg = bus_payload["pages"][2]
    nlb_rules, nlb_q = parse_fandom_bbi_wikitext(
        nlb_pg["wikitext"],
        page_title=nlb_pg["title"],
        rev_id=nlb_pg["revid"],
        source_id="hkbus_fandom_bbi",
        source_url=nlb_pg["url"],
        fetched_at="2026-12-26T15:00:00Z",
    )
    assert len(nlb_q) == 0 and len(nlb_rules) == 1
    assert nlb_rules[0].from_op == "NLB" and nlb_rules[0].to_op == "LWB"
    assert nlb_rules[0].amount_cents == 100
    assert nlb_rules[0].discount_order == "before_concession"

    # CTB API row referencing MTR without explicit discountOrder must quarantine fail-closed
    ctb_rs, ctb_qs = parse_ctb_bbi(
        [
            {
                "firstProvider": "CTB",
                "firstRoute": "1",
                "firstBound": "F",
                "secondProvider": "MTR",
                "secondRoute": "TWL",
                "secondBound": "F",
                "timeLimit": "90",
                "discount": "FR",
                "discountAmount": {"adult": "1.0"},
            }
        ],
        scheme_id="CTB:MTR_AMBIG",
        source_id="ctb_bbi_en",
        source_url="https://www.citybus.com.hk/",
        fetched_at="2026-12-26T15:00:00Z",
    )
    assert ctb_rs == []
    assert len(ctb_qs) == 1
    assert ctb_qs[0]["reason"] == "unknown_discount_order"


def test_t19c_legacy_code_and_live_fandom_parsers():
    from pipeline.etl.bbi import resolve_bbi_rules_against_db

    # 1. Unclosed KMB legacy code `(KC714` extracted properly
    rs_kmb, q_kmb = parse_kmb_bbi(
        {
            "1A": {
                "Records": [
                    {
                        "sec_routeno": "3B",
                        "xchange": "九龍城轉車站-宋皇臺公園 (KC714",
                        "discount_max": "免費",
                        "validity": "*",
                        "success_cnt": "1",
                    }
                ]
            }
        },
        bound="O",
        source_id="kmb_bbi_f1",
        source_url="https://www.kmb.hk/storage/BBI_routeF1.js",
        fetched_at="2026-12-26T22:00:00Z",
    )
    assert len(q_kmb) == 0 and len(rs_kmb) == 1
    assert rs_kmb[0].interchange_stop_uid == "CODE:KC714"

    # 2. Deterministic route-stop match + legacy_code_map consensus
    conn = sqlite3.connect(":memory:")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    conn.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, active, source_id) "
        "VALUES ('KMB:1A:O:1', 'KMB', 'bus', '1A', 'O', '1', 1, 'kmb_route')"
    )
    conn.execute(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source) "
        "VALUES ('KMB:HEX001', 'KMB/LWB', 'bus', 'HEX001', '宋皇臺公園', 'SUNG WONG TOI PARK', 22.32, 114.19, 1, 'kmb_stop', 'api')"
    )
    conn.execute(
        "INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES ('KMB:1A:O:1', 5, 'KMB:HEX001', 1)"
    )
    resolved, stats = resolve_bbi_rules_against_db(conn, rs_kmb)
    conn.close()
    assert resolved[0].interchange_stop_uid == "KMB:HEX001"
    assert resolved[0].match_method == "route_name_match"
    assert resolved[0].interchange_name is None  # slimmed once resolved
    assert stats["legacy_codes_mapped"] == 1

    # 3. Live hkrail MTR-centric wikitable: HKGMB|4M parsed (after_concession), tiered 52 & CTB quarantined
    hkrail_wt = """
{| class="wikitable"
!小巴路綫
!colspan=3|起訖點
!指定轉車站
!成人可享每程優惠{{Ref|MID|3|3}}
!特惠人士可享每程優惠
|-
|'''{{HKGMB|4M}}'''
|港鐵黃竹坑站
|↺
|香港仔（石排灣）
|rowspan=2|{{stn|黃竹坑}}
|$0.7{{Ref|MID|2|2}}
|$0.5
|-
|'''{{HKGMB|52}}'''
|香港仔
|↔
|赤柱監獄
|$0.5／$1.0
|$0.5
|}
{| class="wikitable"
!巴士路綫
!colspan=3|起訖點
!指定轉車站
!成人可享每程優惠
!特惠人士可享每程優惠
|-
|'''{{CTB|1M}}'''
|會展站
|↺
|黃泥涌峽
|{{stn|會展}}
|$2.0
|不適用
|}
"""
    r_rail, q_rail = parse_fandom_bbi_wikitext(
        hkrail_wt,
        page_title="港鐵轉乘優惠",
        rev_id="194130",
        source_id="hkrail_fandom_bbi",
        source_url="https://hkrail.fandom.com/wiki/港鐵轉乘優惠",
        fetched_at="2026-12-26T22:00:00Z",
    )
    assert len(r_rail) == 2  # MTR<->GMB:HKI-4M both directions
    assert all(r.discount_order == "after_concession" and r.amount_cents == 70 for r in r_rail)
    assert {r.to_route for r in r_rail} | {r.from_route for r in r_rail} == {"*", "HKI-4M"}
    q_reasons = {q["reason"] for q in q_rail}
    assert "tiered_wiki_discount" in q_reasons
    assert "unknown_discount_order" in q_reasons

    # 4. Live hkbus KMB-TRAM scheme page
    tram_wt = """
電車乘客在香港島轉乘該等九巴過海路線，亦享金額相同的車資折扣，即$3.3。
{|class="wikitable"
!路線!!起迄點!!備註
|-
|{{CHT|108}}
|{{Rtdest|CHT 108}}
|全日服務
|}
"""
    r_tr, q_tr = parse_fandom_bbi_wikitext(
        tram_wt,
        page_title="九巴與香港電車轉乘優惠計劃",
        rev_id="2625508",
        source_id="hkbus_fandom_bbi",
        source_url="https://hkbus.fandom.com/wiki/九巴與香港電車轉乘優惠計劃",
        fetched_at="2026-12-26T22:00:00Z",
    )
    assert q_tr == [] and len(r_tr) == 2
    by_dir = {(r.from_op, r.to_op): r for r in r_tr}
    assert by_dir[("KMB", "TRAM")].discount_type == "free"
    assert by_dir[("KMB", "TRAM")].window_min == 180
    assert by_dir[("TRAM", "KMB")].amount_cents == 330
    assert by_dir[("TRAM", "KMB")].window_min == 60
    assert "[joyyou_excluded]" in by_dir[("KMB", "TRAM")].raw_discount_text



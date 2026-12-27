"""T26 offline tests: stop-name normalization, override distance guard, 大美督 4 spellings, and BBI direction-alias seed."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.build_db import (
    build_stop_groups_and_aliases,
    normalize_strict,
    split_dirty_stop_name,
)
from pipeline.etl.bbi import (
    DEFAULT_DIRECTION_ALIAS_SEED_PATH,
    load_direction_alias_seed,
    resolve_direction_std_key,
)

DDL_PATH = Path(__file__).resolve().parents[1] / "schema" / "ddl.sql"
OVERRIDES_PATH = Path(__file__).resolve().parents[1] / "data" / "stop_group_overrides.json"


def test_strip_operator_prefix_and_split_dirty_names():
    assert split_dirty_stop_name("[KMB] Central Pier|Star Ferry") == ["Central Pier", "Star Ferry"]
    assert split_dirty_stop_name("[CTB] Admiralty<BR>Queensway") == ["Admiralty", "Queensway"]
    assert normalize_strict("[KMB] 尖沙咀碼頭") == normalize_strict("尖沙咀碼頭")
    assert normalize_strict("[CTB] Central<BR>Extra") == normalize_strict("Central")


def test_tai_mei_tuk_4_spellings_collapse_and_queen_st_distance_guard():
    conn = sqlite3.connect(":memory:")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    # 4 spellings of 大美督 at the same bus terminus (within 50m)
    # Plus Queen St vs Queen Victoria St (>300m apart, distinct names)
    stops = [
        ("KMB:TMT1", "KMB", "bus", "TMT1", "大美督", "Tai Mei Tuk", 22.4715, 114.2360),
        ("GMB:TMT2", "GMB", "gmb", "TMT2", "大尾篤", "Tai Mei Tuk", 22.4716, 114.2361),
        ("CTB:TMT3", "CTB", "bus", "TMT3", "大尾督", "Tai Mei Tuk", 22.4717, 114.2362),
        ("NLB:TMT4", "NLB", "bus", "TMT4", "大美篤", "Tai Mei Tuk", 22.4718, 114.2363),
        # Distant same-name stop (should NOT merge due to 500m distance guard!)
        ("KMB:TMT_FAR", "KMB", "bus", "TMTF", "大美督", "Tai Mei Tuk", 22.4900, 114.2600),
        # Queen St vs Queen Victoria St
        ("CTB:QS", "CTB", "bus", "QS", "皇后街", "Queen Street", 22.2869, 114.1469),
        ("CTB:QVS", "CTB", "bus", "QVS", "域多利皇后街", "Queen Victoria Street", 22.2852, 114.1558),
    ]
    conn.executemany(
        """
        INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, 'test', 'api')
        """,
        stops,
    )
    overrides = json.loads(OVERRIDES_PATH.read_text(encoding="utf-8"))
    build_stop_groups_and_aliases(conn, curated_overrides=overrides)

    tmt_groups = {
        r[0]
        for r in conn.execute(
            "SELECT group_id FROM physical_stop_group WHERE stop_uid IN ('KMB:TMT1','GMB:TMT2','CTB:TMT3','NLB:TMT4')"
        ).fetchall()
    }
    assert tmt_groups == {"curated:tai_mei_tuk"}

    far_group = conn.execute(
        "SELECT group_id FROM physical_stop_group WHERE stop_uid = 'KMB:TMT_FAR'"
    ).fetchone()[0]
    assert far_group != "curated:tai_mei_tuk"

    qs_g = conn.execute("SELECT group_id FROM physical_stop_group WHERE stop_uid='CTB:QS'").fetchone()[0]
    qvs_g = conn.execute("SELECT group_id FROM physical_stop_group WHERE stop_uid='CTB:QVS'").fetchone()[0]
    assert qs_g != qvs_g
    conn.close()


def test_bbi_direction_alias_seed_blocks_ambiguous_bare_agnostic():
    idx = load_direction_alias_seed(DEFAULT_DIRECTION_ALIAS_SEED_PATH)
    assert idx["direction_alias_count"] == 2700
    assert idx["ambiguous_key_count"] >= 760

    # Non-ambiguous key resolves to canonical std_key
    assert resolve_direction_std_key(idx, "|1@中環(港澳碼頭)|") == "CTB|1|往中環(港澳碼頭)"

    # Ambiguous, bare, and agnostic keys MUST return None (never match alone)
    assert resolve_direction_std_key(idx, "|12|") is None
    assert resolve_direction_std_key(idx, "|20A@不限|") is None
    assert resolve_direction_std_key(idx, "|999@(無方向)|") is None
    assert resolve_direction_std_key(idx, "") is None
    assert resolve_direction_std_key(idx, None) is None


def test_resolve_bbi_rules_against_db_wires_direction_alias_seed():
    from pipeline.etl.bbi import BbiRule, resolve_bbi_rules_against_db

    conn = sqlite3.connect(":memory:")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    # Two opposite-bound stops sharing the same display name so bound inference
    # from the resolved seed std_key is what disambiguates the pole in Pass 1.
    conn.executemany(
        """
        INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source)
        VALUES (?, 'CTB', 'bus', ?, ?, ?, 22.2819, 114.1580, 1, 'test', 'api')
        """,
        [
            ("CTB:S1_O", "S1O", "港澳碼頭", "Macau Ferry", ),
            ("CTB:S1_I", "S1I", "港澳碼頭", "Macau Ferry", ),
        ],
    )
    conn.executemany(
        """
        INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, dest_zh, dest_en, active, source_id)
        VALUES (?, 'CTB', 'bus', ?, ?, '1', ?, ?, 1, 'test')
        """,
        [
            ("CTB:1:O:1", "1", "O", "中環(港澳碼頭)", "Central (Macau Ferry)"),
            ("CTB:1:I:1", "1", "I", "跑馬地", "Happy Valley"),
        ],
    )
    conn.executemany(
        """
        INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta)
        VALUES (?, 1, ?, 1)
        """,
        [
            ("CTB:1:O:1", "CTB:S1_O"),
            ("CTB:1:I:1", "CTB:S1_I"),
        ],
    )

    rules = [
        BbiRule(
            rule_id="r_ok_infer_bound",
            scheme_id="S1",
            from_op="CTB",
            from_route="1",
            from_bound=None,
            from_dest_text="中環(港澳碼頭)",
            to_op="CTB",
            to_route="2",
            to_bound="O",
            interchange_stop_uid=None,
            interchange_group_id=None,
            interchange_name="港澳碼頭",
            match_method="unresolved_name",
            window_min=60,
            discount_type="free",
            amount_cents=0,
            discount_order="before_concession",
            adult_octopus_only=True,
            max_successive=1,
            source_id="ctb_bbi_en",
            confidence="operator_web",
            source_url="https://example.com",
            rev_id=None,
            raw_discount_text="Free",
            fetched_at="2026-12-27T00:00:00Z",
            effective_from=None,
            effective_to=None,
            recheck_after="2027-01-27",
        ),
        BbiRule(
            rule_id="r_bare",
            scheme_id="S1",
            from_op="CTB",
            from_route="12",
            from_bound=None,
            from_dest_text=None,
            to_op="CTB",
            to_route="2",
            to_bound="I",
            interchange_stop_uid=None,
            interchange_group_id=None,
            interchange_name=None,
            match_method="any_stop",
            window_min=60,
            discount_type="free",
            amount_cents=0,
            discount_order="before_concession",
            adult_octopus_only=True,
            max_successive=1,
            source_id="ctb_bbi_en",
            confidence="operator_web",
            source_url="https://example.com",
            rev_id=None,
            raw_discount_text="Free",
            fetched_at="2026-12-27T00:00:00Z",
            effective_from=None,
            effective_to=None,
            recheck_after="2027-01-27",
        ),
    ]
    resolved, stats = resolve_bbi_rules_against_db(conn, rules)
    assert stats["direction_seed_resolved"] == 1
    assert stats["direction_bound_inferred"] == 1
    assert stats["direction_seed_blocked"] == 1
    # Bound inference disambiguated CTB:S1_O via route_name_match (not ambiguous).
    assert resolved[0].interchange_stop_uid == "CTB:S1_O"
    assert resolved[0].match_method == "route_name_match"
    conn.close()


def test_e2e_prod_parsers_populate_from_dest_text():
    from pipeline.etl.bbi import (
        parse_fandom_bbi_wikitext,
        parse_kmb_bbi,
        resolve_bbi_rules_against_db,
    )

    conn = sqlite3.connect(":memory:")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    conn.executemany(
        """
        INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source)
        VALUES (?, 'CTB', 'bus', ?, ?, ?, 22.2819, 114.1580, 1, 'test', 'api')
        """,
        [
            ("CTB:S1_O", "S1O", "港澳碼頭", "Macau Ferry"),
            ("CTB:S1_I", "S1I", "港澳碼頭", "Macau Ferry"),
        ],
    )
    conn.executemany(
        """
        INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, dest_zh, dest_en, active, source_id)
        VALUES (?, 'CTB', 'bus', ?, ?, '1', ?, ?, 1, 'test')
        """,
        [
            ("CTB:1:O:1", "1", "O", "中環(港澳碼頭)", "Central (Macau Ferry)"),
            ("CTB:1:I:1", "1", "I", "跑馬地", "Happy Valley"),
        ],
    )
    conn.executemany(
        "INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES (?, 1, ?, 1)",
        [("CTB:1:O:1", "CTB:S1_O"), ("CTB:1:I:1", "CTB:S1_I")],
    )

    wikitext = """
{| class="wikitable"
! 目標
! 第一程路線
! 轉車站
! 第二程路線
! 優惠
! 時限
! 備註
|-
| 成人
| {{CTB|1}} 往中環(港澳碼頭)
| 港澳碼頭
| {{CTB|2}}
| 免費
| 60分鐘
|
|}
"""
    wiki_rules, wiki_q = parse_fandom_bbi_wikitext(
        wikitext,
        page_title="test_bbi_page",
        rev_id="r1",
        source_id="hkbus_wiki_bbi",
        source_url="https://example.com/wiki",
        fetched_at="2026-12-27T00:00:00Z",
    )
    assert not wiki_q
    assert len(wiki_rules) == 1
    assert wiki_rules[0].from_dest_text == "中環(港澳碼頭)"

    # KMB row with NO direction/destination text stays honest None (blocked).
    kmb_rules, kmb_q = parse_kmb_bbi(
        {
            "12": {
                "Records": [
                    {
                        "sec_routeno": "3B",
                        "xchange": "九龍城轉車站",
                        "discount_max": "免費",
                        "validity": "*",
                        "success_cnt": "1",
                    }
                ]
            }
        },
        bound="O",
        source_id="kmb_bbi_f1",
        source_url="https://example.com/kmb",
        fetched_at="2026-12-27T00:00:00Z",
    )
    assert not kmb_q
    assert len(kmb_rules) == 1
    assert kmb_rules[0].from_dest_text is None

    all_rules = wiki_rules + kmb_rules
    assert sum(1 for r in all_rules if r.from_dest_text) == 1

    # Before: without direction_alias_seed, wiki rule cannot disambiguate bound via route_name_match (0/2).
    before_resolved, _ = resolve_bbi_rules_against_db(
        conn, all_rules, direction_alias_seed={"direction_aliases": {}, "blocked_keys": set()}
    )
    before_route_matched = sum(1 for r in before_resolved if r.match_method == "route_name_match")

    # After: with real seed, wiki rule infers O bound -> disambiguates CTB:S1_O via route_name_match (1/2).
    after_resolved, stats = resolve_bbi_rules_against_db(conn, all_rules)
    after_route_matched = sum(1 for r in after_resolved if r.match_method == "route_name_match")

    assert stats["direction_seed_resolved"] == 1
    assert stats["direction_seed_blocked"] == 1
    assert stats["direction_bound_inferred"] == 1
    assert before_route_matched == 0
    assert after_route_matched == 1
    assert after_resolved[0].interchange_stop_uid == "CTB:S1_O"
    assert after_resolved[0].match_method == "route_name_match"
    conn.close()



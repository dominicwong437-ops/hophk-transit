"""Batch 3 pipeline regression tests covering #1, #2, #4, #6, #8, #11, #13."""
from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from pipeline.build_db import (
    build_stop_groups_and_aliases,
    evaluate_gates,
    normalize_stop_group_key,
    prune_orphan_stops,
)
from pipeline.etl.bbi import (
    BbiRule,
    load_bbi_to_sqlite,
    parse_kmb_bbi,
    parse_kmb_discount,
    resolve_bbi_rules_against_db,
)
from pipeline.etl.kmb_lwb import _match_variant_gtfs_id
from pipeline.etl.route_shape import build_route_shapes
from pipeline.etl.td_gtfs_fares import apply_td_gtfs_fares_to_sqlite
from pipeline.fetch_live import CTB_BBI_SCHEME_IDS, HKBUS_FANDOM_BBI_TITLES
from pipeline.scripts.build_hk_building_labels import (
    classify_hk_building_category,
    extract_building_labels_from_geojson,
    write_building_labels_seed,
)
from pipeline.scripts import build_osm_route_shape_seed as osm_shape_mod

DDL_PATH = Path(__file__).resolve().parents[1] / "schema" / "ddl.sql"


def _make_db() -> sqlite3.Connection:
    conn = sqlite3.connect(":memory:")
    conn.executescript(DDL_PATH.read_text(encoding="utf-8"))
    return conn


def test_b3_1_prune_orphan_stops_and_gate():
    conn = _make_db()
    conn.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, active) "
        "VALUES ('KMB:66M:O:1', 'KMB', 'BUS', '66M', 'O', '1', 1)"
    )
    conn.executemany(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)",
        [
            ("KMB:S1", "KMB", "BUS", "S1", "大興總站", "Tai Hing", 22.403, 113.972),
            ("KMB:ORPHAN", "KMB", "BUS", "ORPH", "廢棄站", "Retired", 22.404, 113.973),
            ("gtfs:9999", "TD_GTFS", "MULTI", "9999", "孤兒GTFS站", "Orphan GTFS", 22.405, 113.974),
        ],
    )
    conn.execute(
        "INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES ('KMB:66M:O:1', 1, 'KMB:S1', 1)"
    )

    res = prune_orphan_stops(conn)
    assert res["pruned_total"] == 2
    assert res["by_operator"] == {"KMB": 1, "TD_GTFS": 1}
    remaining = [r[0] for r in conn.execute("SELECT stop_uid FROM stop").fetchall()]
    assert remaining == ["KMB:S1"]

    build_stop_groups_and_aliases(conn)
    gates = evaluate_gates(conn, quarantine=[], raw_size_bytes=1000, gz_size_bytes=500)
    null_gate = next(g for g in gates if g["name"] == "null_and_orphan_keys")
    assert null_gate["passed"] is True
    assert null_gate["detail"]["orphan_issues"] == {}

    # Re-inserting an unreferenced active stop MUST fail the quality gate.
    conn.execute(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active) "
        "VALUES ('gtfs:BAD', 'TD_GTFS', 'MULTI', 'BAD', '孤兒', 'Orphan', 22.405, 113.974, 1)"
    )
    gates_bad = evaluate_gates(conn, quarantine=[], raw_size_bytes=1000, gz_size_bytes=500)
    null_gate_bad = next(g for g in gates_bad if g["name"] == "null_and_orphan_keys")
    assert null_gate_bad["passed"] is False
    assert null_gate_bad["detail"]["orphan_issues"].get("stop.unreferenced_active") == 1


def test_b3_6_normalize_stop_group_key_merges_bay_and_road_qualifiers():
    assert normalize_stop_group_key("豐景園") == normalize_stop_group_key("豐景園, 海珠路")
    assert normalize_stop_group_key("豐景園") == normalize_stop_group_key("海珠路, 豐景園外")
    assert normalize_stop_group_key("城門隧道轉車站 (B1)") == normalize_stop_group_key("城門隧道轉車站 (B2)")


def test_b3_2_td_gtfs_fares_picks_mainline_trip_and_aligns_section_start(tmp_path: Path):
    gtfs = tmp_path / "gtfs_en"
    gtfs.mkdir()
    # Stops 1..4 along Tuen Mun -> Kwai Fong corridor
    (gtfs / "stops.txt").write_text(
        "stop_id,stop_name,stop_lat,stop_lon\n"
        "S1,Po Tin,22.4100,113.9650\n"
        "S2,Tuen Mun Rd BBI,22.3620,114.0160\n"
        "S3,Tsuen Wan,22.3730,114.1150\n"
        "S4,Kwai Fong,22.3570,114.1280\n",
        encoding="utf-8",
    )
    # First trip in trips.txt is a 2-stop short-working; second trip is the 4-stop mainline!
    (gtfs / "trips.txt").write_text(
        "route_id,service_id,trip_id,direction_id\n"
        "1207,W,1207-1-SHORT,0\n"
        "1207,W,1207-1-MAIN,0\n",
        encoding="utf-8",
    )
    (gtfs / "stop_times.txt").write_text(
        "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n"
        "1207-1-SHORT,07:00:00,07:00:00,S1,1\n"
        "1207-1-SHORT,07:10:00,07:10:00,S2,2\n"
        "1207-1-MAIN,08:00:00,08:00:00,S1,1\n"
        "1207-1-MAIN,08:15:00,08:15:00,S2,2\n"
        "1207-1-MAIN,08:30:00,08:30:00,S3,3\n"
        "1207-1-MAIN,08:40:00,08:40:00,S4,4\n",
        encoding="utf-8",
    )
    (gtfs / "fare_attributes.txt").write_text(
        "fare_id,price,currency_type,payment_method,transfers,agency_id\n"
        "1207-1-1-4,10.7,HKD,0,0,KMB\n"
        "1207-1-2-4,9.6,HKD,0,0,KMB\n"
        "1207-1-3-4,5.1,HKD,0,0,KMB\n"
        "1207-1-1-2,4.8,HKD,0,0,KMB\n",
        encoding="utf-8",
    )
    (gtfs / "fare_rules.txt").write_text(
        "fare_id,route_id,origin_id,destination_id\n"
        "1207-1-1-4,1207,S1,S4\n"
        "1207-1-2-4,1207,S2,S4\n"
        "1207-1-3-4,1207,S3,S4\n"
        "1207-1-1-2,1207,S1,S2\n",
        encoding="utf-8",
    )

    conn = _make_db()
    conn.execute(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, gtfs_id, active) "
        "VALUES ('KMB:67M:O:1', 'KMB', 'BUS', '67M', 'O', '1', '1207', 1)"
    )
    # Operator has an extra intermediate stop between S2 and S3 -> Tsuen Wan is seq=4, Kwai Fong seq=5.
    op_stops = [
        ("KMB:1", 1, "寶田總站", 22.4100, 113.9650),
        ("KMB:2", 2, "屯門公路轉車站", 22.3620, 114.0160),
        ("KMB:3", 3, "荃景圍天橋", 22.3780, 114.1060),
        ("KMB:4", 4, "荃灣站", 22.3730, 114.1150),
        ("KMB:5", 5, "葵芳站", 22.3570, 114.1280),
    ]
    for su, seq, zh, lat, lon in op_stops:
        conn.execute(
            "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, lat, lon, active) "
            "VALUES (?, 'KMB', 'BUS', ?, ?, ?, ?, 1)",
            (su, su, zh, lat, lon),
        )
        conn.execute(
            "INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES ('KMB:67M:O:1', ?, ?, 1)",
            (seq, su),
        )

    apply_td_gtfs_fares_to_sqlite(conn, gtfs)
    rows = conn.execute(
        "SELECT from_seq, to_seq, fare_full_cents FROM fare_stage WHERE route_uid='KMB:67M:O:1' ORDER BY from_seq, to_seq"
    ).fetchall()
    # One-way stages: 1->5 ($10.7), 2->5 ($9.6), 4->5 ($5.1 aligned to Tsuen Wan seq=4!).
    # Two-way short hop: 1->2 ($4.8).
    assert (1, 5, 1070) in rows
    assert (2, 5, 960) in rows
    assert (4, 5, 510) in rows
    assert (1, 2, 480) in rows


def test_b3_2_kmb_variant_gtfs_matching_tokens():
    cands = [
        {"route_id": "1207", "route_long_name": "Po Tin - Kwai Fong Station"},
        {"route_id": "1000742", "route_long_name": "Siu Hong - Kwai Fong"},
    ]
    assert _match_variant_gtfs_id("1207", "2", "SIU HONG COURT", "KWAI FONG STATION", cands) == "1000742"


def test_b3_4_osm_route_shape_import_and_csdi_code_fallback():
    assert callable(osm_shape_mod.simplify_douglas_peucker)
    assert "KMB" in osm_shape_mod.TARGET_OPS
    assert "CTB" in osm_shape_mod.TARGET_OPS
    assert "TRAM" in osm_shape_mod.TARGET_OPS
    assert "FERRY" in osm_shape_mod.TARGET_OPS

    # CSDI fallback via ROUTE_NAMEE rescues a variant whose gtfs_id is missing from CSDI.
    routes = [
        {"route_uid": "KMB:67M:O:2", "operator": "KMB", "mode": "BUS", "route_code": "67M", "bound": "O", "gtfs_id": "999999"},
    ]
    stops_by_route = {
        "KMB:67M:O:2": [(22.400, 113.970), (22.385, 114.020), (22.370, 114.120)],
    }
    fb_features = [
        {
            "properties": {"ROUTE_ID": 1207, "ROUTE_SEQ": 1, "ROUTE_NAMEE": "67M"},
            "geometry": {
                "type": "LineString",
                "coordinates": [[113.970, 22.400], [114.020, 22.385], [114.120, 22.370]],
            },
        }
    ]
    rows, _ = build_route_shapes(
        routes=routes,
        stops_by_route=stops_by_route,
        fb_features=fb_features,
        gmb_features=[],
    )
    assert len(rows) == 1
    assert rows[0]["source_type"] == "csdi"


def test_b3_8_publish_ped_graph_yml_matches_v2_filenames():
    yml = (Path(__file__).resolve().parents[2] / ".github" / "workflows" / "publish_ped_graph.yml").read_text(encoding="utf-8")
    assert "hk_pedestrian_graph_v2.bin.gz" in yml
    assert "offline_ped_graph_v2_manifest.json" in yml
    assert "ped-v2-latest" in yml


def test_b3_11_bbi_kmb_discounts_dest_shing_mun_and_ctb_range(tmp_path: Path):
    assert parse_kmb_discount("免費*") == ("free", None)
    assert parse_kmb_discount("免費轉乘") == ("free", None)
    assert parse_kmb_discount("$0.0") == ("free", None)
    assert parse_kmb_discount("補差價") == ("pay_difference", None)
    assert len(CTB_BBI_SCHEME_IDS) >= 50
    assert "城門隧道轉車站" in HKBUS_FANDOM_BBI_TITLES

    # Parent bus_arr[0].dest extracted as from_dest_text
    raw_kmb = {
        "48X": {
            "bus_arr": [{"dest": "荃灣(灣景花園)"}],
            "Records": [
                {"sec_routeno": "234A", "discount_max": "減 $4.2", "validity": "", "xchange": "城門隧道轉車站 (B1)"}
            ],
        }
    }
    rules, q = parse_kmb_bbi(raw_kmb, bound="O", source_id="kmb_bbi_f1", source_url="https://kmb", fetched_at="2027-01-02T00:00:00Z")
    assert not q
    assert rules[0].from_dest_text == "荃灣(灣景花園)"

    # End-to-end DB check: multi-bay Shing Mun Tunnels resolves (not unresolved_name) + 48X -> 49X free generated.
    conn = _make_db()
    conn.executemany(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, orig_zh, dest_zh, active) "
        "VALUES (?, 'KMB', 'BUS', ?, 'O', '1', ?, ?, 1)",
        [
            ("KMB:48X:O:1", "48X", "禾輋", "荃灣(灣景花園)"),
            ("KMB:49X:O:1", "49X", "廣源", "青衣碼頭"),
        ],
    )
    conn.executemany(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active) "
        "VALUES (?, 'KMB', 'BUS', ?, ?, ?, ?, ?, 1)",
        [
            ("KMB:SMT_B1", "SMT1", "城門隧道轉車站 (B1)", "SHING MUN TUNNELS B1", 22.3812, 114.1375),
            ("KMB:SMT_B2", "SMT2", "城門隧道轉車站 (B2)", "SHING MUN TUNNELS B2", 22.3814, 114.1377),
        ],
    )
    conn.executemany(
        "INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES (?, ?, ?, 1)",
        [
            ("KMB:48X:O:1", 1, "KMB:SMT_B1"),
            ("KMB:49X:O:1", 1, "KMB:SMT_B2"),
        ],
    )
    build_stop_groups_and_aliases(conn)

    bbi_dir = tmp_path / "bbi"
    bbi_dir.mkdir()
    (bbi_dir / "kmb_bbi_f1.json").write_text(json.dumps(raw_kmb), encoding="utf-8")
    load_bbi_to_sqlite(
        conn,
        bbi_dir=bbi_dir,
        register_path=Path(__file__).resolve().parents[1] / "source_register.yaml",
        fetched_at="2027-01-02T00:00:00Z",
    )

    row = conn.execute(
        "SELECT discount_type, match_method, interchange_group_id, interchange_stop_uid "
        "FROM bbi_rule WHERE from_route='48X' AND to_route='49X' AND from_bound='O'"
    ).fetchone()
    assert row is not None
    assert row[0] == "free"
    assert row[1] != "unresolved_name"
    assert row[2] is not None or row[3] is not None


def test_b3_13_hk_building_labels_builder(tmp_path: Path):
    cat, prio = classify_hk_building_category("大興花園")
    assert cat == "estate" and prio == 5
    cat2, prio2 = classify_hk_building_category("廣昌閣")
    assert cat2 == "building" and prio2 == 2

    feats = [
        {
            "properties": {"CHINESENAME": "大興花園", "ENGLISHNAME": "Tai Hing Gardens"},
            "geometry": {"type": "Point", "coordinates": [113.9720, 22.4035]},
        },
        {
            "properties": {"CHINESENAME": "大興花園", "ENGLISHNAME": "Tai Hing Gardens"},
            "geometry": {"type": "Point", "coordinates": [113.97201, 22.40351]},
        },
        {
            "properties": {"CHINESENAME": "廣昌閣", "ENGLISHNAME": "Kwong Cheong Court"},
            "geometry": {"type": "Point", "coordinates": [114.1280, 22.3680]},
        },
    ]
    labels = extract_building_labels_from_geojson(feats)
    assert len(labels) == 2
    assert labels[0]["name_zh"] == "大興花園"
    out = tmp_path / "bldg.json.gz"
    res = write_building_labels_seed(labels, out)
    assert res["label_count"] == 2 and out.is_file()


def test_new_2_3_tram_first_last_and_ferry_freq_departures(tmp_path: Path):
    from pipeline.etl.tram_ferry import load_tram_ferry_to_sqlite

    gtfs_en = tmp_path / "gtfs_en"
    gtfs_tc = tmp_path / "gtfs_tc"
    gtfs_en.mkdir()
    gtfs_tc.mkdir()

    routes_csv = (
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        "4003,TRAM,4003,Shau Kei Wan - Western Market,0\n"
        "7031,FERRY,7031,Tsim Sha Tsui - Wan Chai,4\n"
    )
    (gtfs_en / "routes.txt").write_text(routes_csv, encoding="utf-8")
    (gtfs_tc / "routes.txt").write_text(
        "route_id,agency_id,route_short_name,route_long_name,route_type\n"
        "4003,TRAM,4003,筲箕灣 - 上環(西港城),0\n"
        "7031,FERRY,7031,尖沙咀 - 灣仔,4\n",
        encoding="utf-8",
    )
    stops_csv = (
        "stop_id,stop_name,stop_lat,stop_lon\n"
        "T1,Shau Kei Wan,22.2790,114.2290\n"
        "T2,Western Market,22.2870,114.1500\n"
        "F1,Tsim Sha Tsui Pier,22.2935,114.1688\n"
        "F2,Wan Chai Pier,22.2830,114.1755\n"
    )
    (gtfs_en / "stops.txt").write_text(stops_csv, encoding="utf-8")
    (gtfs_tc / "stops.txt").write_text(stops_csv, encoding="utf-8")
    (gtfs_en / "calendar.txt").write_text(
        "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date\n"
        "SAT,0,0,0,0,0,1,0,20260101,20271231\n",
        encoding="utf-8",
    )
    (gtfs_en / "trips.txt").write_text(
        "route_id,service_id,trip_id,direction_id\n"
        "4003,SAT,TR_LATE,1\n"
        "7031,SAT,FR_BAND,0\n",
        encoding="utf-8",
    )
    (gtfs_en / "stop_times.txt").write_text(
        "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n"
        "TR_LATE,22:35:00,22:35:00,T1,1\n"
        "TR_LATE,23:15:00,23:15:00,T2,2\n"
        "FR_BAND,08:00:00,08:00:00,F1,1\n"
        "FR_BAND,08:10:00,08:10:00,F2,2\n",
        encoding="utf-8",
    )
    (gtfs_en / "frequencies.txt").write_text(
        "trip_id,start_time,end_time,headway_secs\n"
        "TR_LATE,22:35:00,24:45:00,720\n"
        "FR_BAND,08:00:00,09:30:00,1800\n",
        encoding="utf-8",
    )
    (gtfs_en / "fare_attributes.txt").write_text("fare_id,price,currency_type\nF_T,3.0,HKD\nF_F,5.0,HKD\n", encoding="utf-8")
    (gtfs_en / "fare_rules.txt").write_text(
        "fare_id,route_id,origin_id,destination_id\nF_T,4003,,\nF_F,7031,,\n", encoding="utf-8"
    )

    conn = _make_db()
    load_tram_ferry_to_sqlite(conn, gtfs_en_dir=gtfs_en, gtfs_tc_dir=gtfs_tc)

    fl = conn.execute(
        "SELECT first_time, last_time FROM first_last WHERE route_uid='TRAM:4003:I:1' AND day_type='SATURDAY'"
    ).fetchone()
    assert fl == ("22:35:00", "24:45:00")

    deps = [
        r[0]
        for r in conn.execute(
            "SELECT dep_time FROM route_departure WHERE route_uid='FERRY:7031:O:1' AND day_type='SATURDAY' ORDER BY dep_time"
        ).fetchall()
    ]
    assert deps == ["08:00", "08:30", "09:00", "09:30"]


def test_new_5_intermodal_bbi_and_mtr_free_wiki(tmp_path: Path):
    conn = _make_db()
    conn.executemany(
        "INSERT INTO route (route_uid, operator, mode, route_code, bound, svc_type, orig_zh, dest_zh, active) "
        "VALUES (?, ?, ?, ?, 'O', '1', '屯門', '兆康', 1)",
        [
            ("MTR:TML:O:1", "MTR", "MTR", "TML"),
            ("LRT:507:O:1", "LRT", "LRT", "507"),
            ("MTR_BUS:K51:O:1", "MTR_BUS", "BUS", "K51"),
        ],
    )
    conn.executemany(
        "INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)",
        [
            ("MTR:TUM", "MTR", "MTR", "TUM", "屯門站", "Tuen Mun", 22.3953, 113.9731),
            ("LRT:295", "LRT", "LRT", "295", "屯門站", "Tuen Mun", 22.3951, 113.9733),
            ("MTR_BUS:K51_1", "MTR_BUS", "BUS", "K51_1", "屯門站", "Tuen Mun", 22.3952, 113.9732),
        ],
    )
    conn.executemany(
        "INSERT INTO route_stop (route_uid, seq, stop_uid, has_eta) VALUES (?, 1, ?, 0)",
        [
            ("MTR:TML:O:1", "MTR:TUM"),
            ("LRT:507:O:1", "LRT:295"),
            ("MTR_BUS:K51:O:1", "MTR_BUS:K51_1"),
        ],
    )
    build_stop_groups_and_aliases(conn)

    bbi_dir = tmp_path / "bbi"
    bbi_dir.mkdir()
    hkrail_sample = {
        "pages": [
            {
                "title": "港鐵轉乘優惠",
                "revid": "1",
                "wikitext": (
                    "{|class=\"wikitable\"\n"
                    "!小巴路線!!起點!!方向!!終點!!指定轉車站!!成人可享每程優惠!!特惠\n"
                    "|-\n"
                    "|{{KLNGMB|12A}}\n|A\n|↔\n|B\n|{{stn|九龍}}\n|減$0.5（只限成人）\n|不適用\n"
                    "|}\n"
                ),
            }
        ]
    }
    (bbi_dir / "hkrail_fandom_bbi.json").write_text(json.dumps(hkrail_sample), encoding="utf-8")
    load_bbi_to_sqlite(
        conn,
        bbi_dir=bbi_dir,
        register_path=Path(__file__).resolve().parents[1] / "source_register.yaml",
        fetched_at="2027-01-02T00:00:00Z",
    )

    gmb_row = conn.execute(
        "SELECT amount_cents, discount_order FROM bbi_rule WHERE from_op='MTR' AND to_op='GMB' AND to_route='KLN-12A'"
    ).fetchone()
    assert gmb_row == (50, "after_concession")

    k51_row = conn.execute(
        "SELECT discount_type, window_min FROM bbi_rule WHERE from_op='MTR' AND to_op='MTR_BUS' AND to_route='K51'"
    ).fetchone()
    assert k51_row == ("free", 60)

    lrt_row = conn.execute(
        "SELECT discount_type, window_min, interchange_stop_uid, interchange_group_id FROM bbi_rule "
        "WHERE from_op='MTR' AND to_op='LRT' AND (interchange_stop_uid IS NOT NULL OR interchange_group_id IS NOT NULL)"
    ).fetchone()
    assert lrt_row is not None and lrt_row[0] == "free" and lrt_row[1] == 120


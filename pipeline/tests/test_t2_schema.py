from pathlib import Path
import sqlite3
import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
REGISTER_PATH = REPO_ROOT / "pipeline" / "source_register.yaml"
DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"
RAW_DIR = REPO_ROOT / "pipeline" / "fixtures" / "raw"

REQUIRED_KEYS = {
    "source_id",
    "operator",
    "data_type",
    "url",
    "method",
    "licence_tier",
    "licence_url",
    "checked_at",
    "http_status",
    "notes",
}


def filter_tier_a(entries):
    return [e for e in entries if e.get("licence_tier") == "A"]


def test_source_register_schema_and_tiers():
    data = yaml.safe_load(REGISTER_PATH.read_text(encoding="utf-8"))
    assert isinstance(data, list) and len(data) > 0

    by_id = {}
    for entry in data:
        assert REQUIRED_KEYS.issubset(entry.keys()), f"Missing keys in {entry.get('source_id')}"
        by_id[entry["source_id"]] = entry

    # NLB = Tier A
    assert by_id["nlb_route"]["licence_tier"] == "A"
    assert by_id["nlb_stop"]["licence_tier"] == "A"
    assert by_id["nlb_eta"]["licence_tier"] == "A"

    # HKKF = Tier B, Fortune = excluded, DB/XB/PI/PTRAM = excluded
    assert by_id["hkkf_route"]["licence_tier"] == "B"
    assert by_id["fortune_ferry"]["licence_tier"] == "excluded"
    assert by_id["gtfs_excluded_agencies"]["licence_tier"] == "excluded"

    # GTFS note must not falsely claim MTR heavy/AEL/LRT-rail coverage
    gtfs_notes = by_id["td_gtfs_en"]["notes"]
    assert "NO MTR heavy/AEL/LRT-rail" in gtfs_notes

    # Helper skips non-Tier-A entries
    tier_a_ids = {e["source_id"] for e in filter_tier_a(data)}
    assert "nlb_route" in tier_a_ids
    assert "hkkf_route" not in tier_a_ids
    assert "fortune_ferry" not in tier_a_ids
    assert "gtfs_excluded_agencies" not in tier_a_ids


def test_ddl_sqlite_fts_and_rtree():
    ddl = DDL_PATH.read_text(encoding="utf-8")
    conn = sqlite3.connect(":memory:")
    conn.executescript(ddl)

    user_version = conn.execute("PRAGMA user_version;").fetchone()[0]
    assert user_version == 1

    # Insert sample stop and populate rowid map, FTS5, and R-Tree
    conn.execute(
        """
        INSERT INTO stop (stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, source_id, coord_source)
        VALUES ('kmb:001', 'KMB', 'bus', '001', '尖沙咀碼頭', 'Tsim Sha Tsui Pier', 22.2940, 114.1690, 1, 'kmb_stop', 'api')
        """
    )
    rowid = conn.execute("SELECT rowid FROM stop WHERE stop_uid='kmb:001'").fetchone()[0]
    conn.execute("INSERT INTO stop_rowid_map (rowid, stop_uid) VALUES (?, ?)", (rowid, "kmb:001"))
    conn.execute("INSERT INTO stop_fts(stop_fts) VALUES ('rebuild')")
    conn.execute(
        "INSERT INTO stop_rtree (id, min_lat, max_lat, min_lon, max_lon) VALUES (?, ?, ?, ?, ?)",
        (rowid, 22.2940, 22.2940, 114.1690, 114.1690),
    )

    fts_rows = conn.execute(
        "SELECT stop_uid FROM stop_fts WHERE stop_fts MATCH 'Tsim'"
    ).fetchall()
    assert fts_rows == [("kmb:001",)]

    rtree_rows = conn.execute(
        """
        SELECT m.stop_uid
        FROM stop_rtree r
        JOIN stop_rowid_map m ON m.rowid = r.id
        WHERE r.min_lat >= 22.29 AND r.max_lat <= 22.30
          AND r.min_lon >= 114.16 AND r.max_lon <= 114.18
        """
    ).fetchall()
    assert rtree_rows == [("kmb:001",)]
    conn.close()


def test_raw_fixtures_under_50kb():
    files = list(RAW_DIR.iterdir())
    assert len(files) > 0
    for f in files:
        if f.is_file():
            assert f.stat().st_size <= 50 * 1024, f"{f.name} exceeds 50KB"

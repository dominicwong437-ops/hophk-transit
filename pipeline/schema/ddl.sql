PRAGMA user_version = 3;
PRAGMA page_size = 4096;
PRAGMA journal_mode = DELETE;

CREATE TABLE IF NOT EXISTS build_meta (
    module TEXT PRIMARY KEY,
    build_id TEXT,
    fetched_at TEXT,
    row_count INTEGER,
    is_lkg INTEGER
);

CREATE TABLE IF NOT EXISTS source_provenance (
    source_id TEXT PRIMARY KEY,
    operator TEXT,
    licence_tier TEXT,
    licence_url TEXT,
    checked_at TEXT,
    fetched_at TEXT,
    raw_sha256 TEXT
);

CREATE TABLE IF NOT EXISTS route (
    route_uid TEXT PRIMARY KEY,
    operator TEXT,
    mode TEXT,
    route_code TEXT,
    bound TEXT,
    svc_type TEXT,
    is_joint_op INTEGER DEFAULT 0,
    orig_zh TEXT,
    orig_en TEXT,
    dest_zh TEXT,
    dest_en TEXT,
    gtfs_id TEXT,
    active INTEGER,
    start_date TEXT,
    end_date TEXT,
    source_id TEXT,
    bbi_scheme_id TEXT
);

CREATE TABLE IF NOT EXISTS route_alias (
    old_uid TEXT,
    new_uid TEXT,
    valid_from TEXT,
    PRIMARY KEY (old_uid, new_uid)
);

CREATE TABLE IF NOT EXISTS stop (
    stop_uid TEXT PRIMARY KEY,
    operator TEXT,
    mode TEXT,
    stop_code TEXT,
    name_zh TEXT,
    name_en TEXT,
    lat REAL,
    lon REAL,
    active INTEGER,
    source_id TEXT,
    coord_source TEXT,
    gtfs_stop_id TEXT
);

CREATE TABLE IF NOT EXISTS stop_alias (
    stop_uid TEXT,
    alias TEXT,
    alias_norm TEXT,
    lang TEXT,
    kind TEXT NOT NULL DEFAULT 'source' CHECK (kind IN ('variant', 'curated', 'source')),
    source_id TEXT,
    PRIMARY KEY (stop_uid, alias)
);
CREATE INDEX IF NOT EXISTS idx_stop_alias_norm ON stop_alias(alias_norm);

CREATE TABLE IF NOT EXISTS stop_group (
    group_id TEXT PRIMARY KEY,
    group_type TEXT,
    name_zh TEXT,
    name_en TEXT,
    centroid_lat REAL,
    centroid_lon REAL,
    method TEXT,
    confidence REAL,
    disambiguator_zh TEXT,
    disambiguator_en TEXT
);

CREATE TABLE IF NOT EXISTS physical_stop_group (
    group_id TEXT,
    stop_uid TEXT,
    source_id TEXT,
    PRIMARY KEY (group_id, stop_uid),
    FOREIGN KEY (group_id) REFERENCES stop_group(group_id),
    FOREIGN KEY (stop_uid) REFERENCES stop(stop_uid)
);
CREATE INDEX IF NOT EXISTS idx_physical_stop_group_stop_uid ON physical_stop_group(stop_uid);

CREATE TABLE IF NOT EXISTS route_stop (
    route_uid TEXT,
    seq INTEGER,
    stop_uid TEXT,
    has_eta INTEGER,
    sched_offset_sec INTEGER,
    PRIMARY KEY (route_uid, seq)
);

CREATE TABLE IF NOT EXISTS fare_stage (
    route_uid TEXT,
    from_seq INTEGER,
    to_seq INTEGER,
    day_type TEXT,
    fare_full_cents INTEGER,
    fare_half_cents INTEGER,
    source_id TEXT,
    concession_eligible INTEGER,
    bbi_group TEXT,
    PRIMARY KEY (route_uid, from_seq, to_seq, day_type)
);

CREATE TABLE IF NOT EXISTS fare_matrix (
    from_stop_uid TEXT,
    to_stop_uid TEXT,
    fare_type TEXT,
    cents INTEGER,
    operator TEXT,
    route_uid TEXT,
    source_id TEXT,
    PRIMARY KEY (from_stop_uid, to_stop_uid, fare_type)
);

CREATE TABLE IF NOT EXISTS service_calendar (
    route_uid TEXT,
    service_id TEXT,
    mon INTEGER,
    tue INTEGER,
    wed INTEGER,
    thu INTEGER,
    fri INTEGER,
    sat INTEGER,
    sun INTEGER,
    ph INTEGER,
    start_date TEXT,
    end_date TEXT,
    special_tag TEXT,
    PRIMARY KEY (route_uid, service_id)
);

CREATE TABLE IF NOT EXISTS calendar_date (
    service_id TEXT,
    date TEXT,
    exception_type INTEGER,
    PRIMARY KEY (service_id, date)
);

CREATE TABLE IF NOT EXISTS frequency (
    route_uid TEXT,
    service_id TEXT,
    start_time TEXT,
    end_time TEXT,
    headway_sec INTEGER,
    PRIMARY KEY (route_uid, service_id, start_time)
);

CREATE TABLE IF NOT EXISTS first_last (
    route_uid TEXT,
    day_type TEXT,
    first_time TEXT,
    last_time TEXT,
    PRIMARY KEY (route_uid, day_type)
);

CREATE TABLE IF NOT EXISTS stop_rowid_map (
    rowid INTEGER PRIMARY KEY,
    stop_uid TEXT UNIQUE
);

CREATE VIRTUAL TABLE IF NOT EXISTS stop_fts USING fts5(
    stop_uid,
    name_zh,
    name_en,
    content='stop',
    content_rowid='rowid'
);

CREATE VIRTUAL TABLE IF NOT EXISTS stop_rtree USING rtree(
    id,
    min_lat,
    max_lat,
    min_lon,
    max_lon
);

-- Isolated BBI / interchange-discount rule layer (DDL v3, T19a + T19c normalized).
-- Populated solely from Doll-approved Option 2 B_bbi_exception sources
-- (operator_web: KMB/CTB BBI JSONs; community_wiki: hkbus/hkrail.fandom.com CC BY-SA).
-- Core Tier-A tables remain strictly untouched.
CREATE TABLE IF NOT EXISTS bbi_source_meta (
    meta_id INTEGER PRIMARY KEY,
    source_id TEXT NOT NULL,
    confidence TEXT NOT NULL CHECK (confidence IN ('operator_web', 'community_wiki')),
    source_url TEXT,
    rev_id TEXT,
    fetched_at TEXT NOT NULL,
    recheck_after TEXT NOT NULL,
    UNIQUE (source_id, source_url, rev_id, fetched_at, recheck_after)
);

CREATE TABLE IF NOT EXISTS bbi_text (
    text_id INTEGER PRIMARY KEY,
    text TEXT NOT NULL UNIQUE
);

CREATE TABLE IF NOT EXISTS bbi_rule (
    id INTEGER PRIMARY KEY,
    meta_id INTEGER NOT NULL REFERENCES bbi_source_meta(meta_id),
    scheme_text_id INTEGER REFERENCES bbi_text(text_id),
    from_op TEXT NOT NULL,
    from_route TEXT NOT NULL,
    from_bound TEXT,
    to_op TEXT NOT NULL,
    to_route TEXT NOT NULL,
    to_bound TEXT,
    interchange_stop_uid TEXT,
    interchange_group_id TEXT,
    interchange_name TEXT,
    match_method TEXT NOT NULL,
    window_min INTEGER NOT NULL,
    discount_type TEXT NOT NULL CHECK (
        discount_type IN ('free', 'fixed_off', 'second_cap', 'combined_cap', 'pay_difference', 'rebate')
    ),
    amount_cents INTEGER,
    discount_order TEXT NOT NULL CHECK (
        discount_order IN ('before_concession', 'after_concession')
    ),
    adult_octopus_only INTEGER NOT NULL DEFAULT 1,
    max_successive INTEGER NOT NULL DEFAULT 1,
    raw_text_id INTEGER NOT NULL REFERENCES bbi_text(text_id),
    effective_from TEXT,
    effective_to TEXT
);
CREATE INDEX IF NOT EXISTS idx_bbi_rule_from_to
    ON bbi_rule(from_op, from_route, to_op, to_route);



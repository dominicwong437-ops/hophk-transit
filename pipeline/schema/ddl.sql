PRAGMA user_version = 4;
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
    bbi_scheme_id TEXT,
    journey_time_min INTEGER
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

-- Isolated ferry variant fare/schedule supplement (DDL v3, T25d).
-- Populated solely from Doll-authorized sources: operator official pages/PDFs
-- (confidence='operator_web') and hkferry.fandom.com CC BY-SA (confidence='community_wiki').
-- Core Tier-A tables (route, route_stop, fare_stage, first_last) remain strictly untouched.
CREATE TABLE IF NOT EXISTS ferry_variant_source (
    source_id INTEGER PRIMARY KEY,
    operator TEXT NOT NULL,
    source_url TEXT NOT NULL,
    fetched_at TEXT NOT NULL,
    licence TEXT NOT NULL,
    confidence TEXT NOT NULL CHECK (confidence IN ('operator_web', 'community_wiki')),
    rev_id TEXT,
    effective_from TEXT,
    UNIQUE (operator, source_url, fetched_at, licence, confidence, rev_id)
);

CREATE TABLE IF NOT EXISTS ferry_variant (
    id INTEGER PRIMARY KEY,
    source_id INTEGER NOT NULL REFERENCES ferry_variant_source(source_id),
    route_code TEXT NOT NULL,
    bound TEXT NOT NULL CHECK (bound IN ('O', 'I')),
    from_stop_code TEXT NOT NULL,
    to_stop_code TEXT NOT NULL,
    variant_code TEXT NOT NULL CHECK (variant_code IN ('ORD', 'FAST')),
    fare_class TEXT NOT NULL CHECK (fare_class IN ('STD', 'DELUXE', 'UPPER', 'LOWER')),
    day_type TEXT NOT NULL CHECK (day_type IN ('WEEKDAY', 'SAT', 'SUN_PH')),
    fare_full_cents INTEGER NOT NULL CHECK (fare_full_cents >= 0),
    fare_half_cents INTEGER CHECK (fare_half_cents IS NULL OR fare_half_cents >= 0),
    concession_eligible INTEGER CHECK (concession_eligible IS NULL OR concession_eligible IN (0, 1)),
    duration_min_sec INTEGER,
    duration_max_sec INTEGER,
    headway_min_sec INTEGER,
    first_time TEXT,
    last_time TEXT,
    notes TEXT,
    UNIQUE (route_code, bound, from_stop_code, to_stop_code, variant_code, fare_class, day_type)
);
CREATE INDEX IF NOT EXISTS idx_ferry_variant_route
    ON ferry_variant(route_code, bound, from_stop_code, to_stop_code, day_type);

-- Optional additive MTR exit coordinates (DDL v3, T30c-fix1).
-- Source: CSDI Portal downloadable 3D Indoor Map (landsd_rcd_1671437329821_60808),
-- licence: CSDI Terms and Conditions of Use, cl. 3.
-- App credits: "Source: Government of HKSAR / CSDI Portal / Lands Department".
-- v2-LKG safe: Flutter loads via loadMtrExitsSafely() checking sqlite_master.
CREATE TABLE IF NOT EXISTS mtr_exit (
    station_code TEXT NOT NULL,
    exit_code TEXT NOT NULL,
    lat REAL NOT NULL,
    lon REAL NOT NULL,
    floor TEXT,
    PRIMARY KEY (station_code, exit_code)
);
CREATE INDEX IF NOT EXISTS idx_mtr_exit_station
    ON mtr_exit(station_code);

-- Optional additive heuristic walk-penalty layer (DDL v3, T32c).
-- Source: CSDI 3D Pedestrian Network (landsd_rcd_1637222018065_52265) +
-- 3D Indoor Network (landsd_rcd_1742809197336_78665), TNC cl. 3.
-- App credits: "Source: Government of HKSAR / CSDI Portal / Lands Department".
-- v2-LKG safe: Flutter loads via sqlite_master check (absent = no penalty).
CREATE TABLE IF NOT EXISTS walk_penalty (
    stop_uid TEXT PRIMARY KEY,
    signalized INTEGER NOT NULL DEFAULT 0,
    zebra INTEGER NOT NULL DEFAULT 0,
    footbridge INTEGER NOT NULL DEFAULT 0,
    subway INTEGER NOT NULL DEFAULT 0,
    stairs INTEGER NOT NULL DEFAULT 0,
    escalator INTEGER NOT NULL DEFAULT 0,
    lift INTEGER NOT NULL DEFAULT 0,
    covered_frac REAL NOT NULL DEFAULT 0.0
);

-- Optional additive route geometry layer (DDL v3, Item 6a).
-- Bus/GMB: direct CSDI FeatureServer (td_rcd_1638844988873_41214,
-- td_rcd_1697082463580_57453), TNC cl. 3.
-- All other / unmatched routes: station-to-station polyline tagged source_type='schematic'.
-- ZERO GPL code/geometry (never hkbus/route-waypoints).
-- App credits: "Route geometry: Government of HKSAR / CSDI Portal / Transport Department".
-- schema_version decision: stays 3 (additive v3-LKG safe; existing v3 clients ignore unknown tables).
CREATE TABLE IF NOT EXISTS route_shape (
    route_uid TEXT PRIMARY KEY,
    polyline TEXT NOT NULL,
    source_type TEXT NOT NULL CHECK (source_type IN ('csdi', 'waypoints', 'osm', 'schematic')),
    point_count INT NOT NULL CHECK (point_count >= 2),
    length_m REAL
);

-- Optional additive discrete departure timetable (DDL v4 additive, Issue #4).
-- Populated from Tier-A TD GTFS stop_times.txt for fixed-clock routes (e.g. ferries)
-- that omit frequencies.txt. v4-LKG safe via sqlite_master check.
CREATE TABLE IF NOT EXISTS route_departure (
    route_uid TEXT NOT NULL,
    day_type TEXT NOT NULL,
    dep_time TEXT NOT NULL,
    notes TEXT,
    PRIMARY KEY (route_uid, day_type, dep_time)
);
CREATE INDEX IF NOT EXISTS idx_route_departure_route_day
    ON route_departure(route_uid, day_type);

-- Optional additive multi-entrance venue layer (DDL v4 additive, Issue #18).
-- Populated from isolated OpenStreetMap (ODbL 1.0) snapshots for HK universities,
-- major estates, and shopping malls. Attribution: "© OpenStreetMap contributors (ODbL 1.0)".
-- v4-LKG safe via sqlite_master check.
CREATE TABLE IF NOT EXISTS venue_entrance (
    venue_key TEXT NOT NULL,
    name_zh TEXT NOT NULL,
    name_en TEXT NOT NULL,
    category TEXT NOT NULL,
    entrance_id TEXT NOT NULL,
    label_zh TEXT,
    lat REAL NOT NULL,
    lon REAL NOT NULL,
    source_id TEXT NOT NULL,
    PRIMARY KEY (venue_key, entrance_id)
);
CREATE INDEX IF NOT EXISTS idx_venue_entrance_name_zh ON venue_entrance(name_zh);
CREATE INDEX IF NOT EXISTS idx_venue_entrance_coords ON venue_entrance(lat, lon);

-- Optional additive offline HK building/estate label index (DDL v4 additive, Batch 3 #13 Option B).
-- Populated from Tier-A CSDI / Lands Department GeoInfo/Building open data.
-- Attribution: "Source: Government of HKSAR / CSDI Portal / Lands Department".
-- v4-LKG safe via sqlite_master check.
CREATE TABLE IF NOT EXISTS building_label (
    label_id INTEGER PRIMARY KEY,
    name_zh TEXT NOT NULL,
    name_en TEXT,
    lat REAL NOT NULL,
    lon REAL NOT NULL,
    category TEXT NOT NULL DEFAULT 'building',
    priority INTEGER NOT NULL DEFAULT 1,
    source_id TEXT NOT NULL DEFAULT 'csdi_building_label'
);
CREATE INDEX IF NOT EXISTS idx_building_label_priority ON building_label(priority DESC);

CREATE VIRTUAL TABLE IF NOT EXISTS building_label_rtree USING rtree(
    id,
    min_lat,
    max_lat,
    min_lon,
    max_lon
);

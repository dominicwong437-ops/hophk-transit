"""Tier-A TD Routes & Fares XML `JOURNEY_TIME` ingestion module (PLAN-10).

Source: https://static.data.gov.hk/td/routes-fares-xml/
Dataset: `hk-td-tis_14-routes-fares-xml` (DATA.GOV.HK Terms, Tier A).
Attribution: "Transport Department (Routes & Fares XML)".

NOTE: Storing `journey_time_min` as a column on `route` requires a DDL schema
bump (`schema_version 3 -> 4`). Per PLAN-10 hard gate, this module is staged
independently and NOT wired into `pipeline/schema/ddl.sql` or live publish
until Doll signs off on the schema bump.
"""

from __future__ import annotations

import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Mapping

TD_ROUTES_FARES_XML_BASE = "https://static.data.gov.hk/td/routes-fares-xml/"
TD_ROUTES_FARES_XML_FILES: tuple[str, ...] = (
    "ROUTE_BUS.xml",
    "ROUTE_GMB.xml",
    "ROUTE_FERRY.xml",
    "ROUTE_TRAM.xml",
)
TD_JOURNEY_TIME_ATTRIBUTION = "Transport Department (Routes & Fares XML)"


def parse_journey_time_xml(xml_bytes: bytes) -> dict[str, int]:
    """Parse `ROUTE_ID -> JOURNEY_TIME` (positive integer minutes) from TD XML."""
    root = ET.fromstring(xml_bytes)
    out: dict[str, int] = {}
    for elem in root:
        rid = (elem.findtext("ROUTE_ID") or "").strip()
        jt_raw = (elem.findtext("JOURNEY_TIME") or "").strip()
        if not rid or not jt_raw:
            continue
        try:
            jt_val = int(round(float(jt_raw)))
        except ValueError:
            continue
        if jt_val > 0:
            out[rid] = jt_val
    return out


def load_journey_times_from_dir(xml_dir: Path) -> dict[str, int]:
    """Load merged `ROUTE_ID -> journey_time_min` across available TD XML files."""
    merged: dict[str, int] = {}
    for fname in TD_ROUTES_FARES_XML_FILES:
        fp = xml_dir / fname
        if fp.is_file():
            merged.update(parse_journey_time_xml(fp.read_bytes()))
    return merged


def join_journey_times_to_routes(
    routes: list[tuple[str, str | None]],
    jt_by_gtfs_id: Mapping[str, int],
) -> tuple[dict[str, int], int, int]:
    """Join `gtfs_id -> journey_time_min` onto `(route_uid, gtfs_id)` rows.

    Returns `(by_route_uid, matched_count, total_count)`.
    """
    matched: dict[str, int] = {}
    for route_uid, gtfs_id in routes:
        if gtfs_id is None:
            continue
        gid = str(gtfs_id).strip()
        if gid and gid in jt_by_gtfs_id:
            matched[route_uid] = jt_by_gtfs_id[gid]
    return matched, len(matched), len(routes)

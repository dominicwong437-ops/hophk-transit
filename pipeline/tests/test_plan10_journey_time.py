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

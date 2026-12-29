"""Shared BBI fixture HTTP transport helper for mocked live-fetch pipeline tests.

Serves payloads loaded from `pipeline/fixtures/bbi/` for:
- KMB `BBI_routeF1` / `BBI_routeB1`
- CTB EN scheme endpoint (`citybus.com.hk`)
- `hkbus.fandom.com` & `hkrail.fandom.com` MediaWiki API endpoints
"""

from __future__ import annotations

import json
from pathlib import Path

from pipeline.fetch_live import (
    HKBUS_FANDOM_BBI_TITLES,
    HKRAIL_FANDOM_BBI_TITLES,
)

BBI_FIXTURES_DIR = Path(__file__).resolve().parents[1] / "fixtures" / "bbi"

_KMB_F1_BYTES = (BBI_FIXTURES_DIR / "kmb_bbi_f1_sample.json").read_bytes()
_KMB_B1_BYTES = (BBI_FIXTURES_DIR / "kmb_bbi_b1_sample.json").read_bytes()
_CTB_RAW = json.loads((BBI_FIXTURES_DIR / "ctb_bbi_en_sample.json").read_text(encoding="utf-8"))
_CTB_ENTRIES_BYTES = json.dumps(
    _CTB_RAW[0]["entries"] if isinstance(_CTB_RAW, list) and _CTB_RAW else _CTB_RAW
).encode("utf-8")


def _wrap_fandom_fixture(sample_filename: str, titles: tuple[str, ...]) -> bytes:
    raw = json.loads((BBI_FIXTURES_DIR / sample_filename).read_text(encoding="utf-8"))
    pages_src = raw.get("pages") or []
    wikitexts = [str(p.get("wikitext") or "") for p in pages_src if isinstance(p, dict)]
    fallback_wt = wikitexts[0] if wikitexts else "{|class=\"wikitable\"\n! A\n|-\n| B\n|}"
    pages = [
        {
            "title": title,
            "revisions": [
                {
                    "revid": 1000 + idx,
                    "timestamp": "2026-12-29T00:00:00Z",
                    "slots": {
                        "main": {
                            "content": wikitexts[idx] if idx < len(wikitexts) else fallback_wt,
                        }
                    },
                }
            ],
        }
        for idx, title in enumerate(titles)
    ]
    return json.dumps({"query": {"pages": pages}}, ensure_ascii=False).encode("utf-8")


_HKBUS_WIKI_BYTES = _wrap_fandom_fixture("fandom_bbi_sample.json", HKBUS_FANDOM_BBI_TITLES)
_HKRAIL_WIKI_BYTES = _wrap_fandom_fixture("hkrail_fandom_bbi_sample.json", HKRAIL_FANDOM_BBI_TITLES)


def mock_bbi_fixture_response(url: str) -> tuple[int, bytes, dict[str, str]] | None:
    """Return a mocked `(status, body, headers)` tuple for BBI URLs, or `None`."""
    if "BBI_routeF1" in url:
        return 200, _KMB_F1_BYTES, {"content-type": "application/json"}
    if "BBI_routeB1" in url:
        return 200, _KMB_B1_BYTES, {"content-type": "application/json"}
    if "citybus.com.hk" in url:
        return 200, _CTB_ENTRIES_BYTES, {"content-type": "application/json"}
    if "hkbus.fandom.com" in url:
        return 200, _HKBUS_WIKI_BYTES, {"content-type": "application/json"}
    if "hkrail.fandom.com" in url:
        return 200, _HKRAIL_WIKI_BYTES, {"content-type": "application/json"}
    if "static.data.gov.hk/td/routes-fares-xml/" in url:
        return (
            200,
            b'<?xml version="1.0" encoding="UTF-8"?><dataroot><ROUTE><ROUTE_ID>1001</ROUTE_ID><JOURNEY_TIME>37</JOURNEY_TIME></ROUTE></dataroot>',
            {"content-type": "application/xml"},
        )
    return None

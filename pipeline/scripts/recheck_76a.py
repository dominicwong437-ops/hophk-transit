"""Date-gated recheck script for KMB 76A:O:1 allowlist expiry (#22, 2027-01-26).

Read-only tool: NEVER modifies pipeline/build_db.py or EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS.

Usage (offline):
    python3 pipeline/scripts/recheck_76a.py \
      --stop-json /path/to/stop.json \
      --route-stop-json /path/to/route_stop.json \
      --as-of 2027-01-26

Usage (live):
    python3 pipeline/scripts/recheck_76a.py --live --json-out /tmp/recheck_76a.json
"""

from __future__ import annotations

import argparse
import json
import sys
import urllib.request
from datetime import date
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from pipeline.build_db import (  # noqa: E402
    EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS,
    classify_quarantine,
)

STOP_ID = "A5CCD492A487E458"
ROUTE_CODE = "76A"
BOUND = "O"
SVC_TYPE = "1"
RECHECK_DATE = date(2027, 1, 26)
KMB_STOP_URL = f"https://data.etabus.gov.hk/v1/transport/kmb/stop/{STOP_ID}"
KMB_ROUTE_STOP_URL = (
    f"https://data.etabus.gov.hk/v1/transport/kmb/route-stop/{ROUTE_CODE}/outbound/{SVC_TYPE}"
)

ALLOWLIST_PAIR = [
    {
        "module": "kmb_lwb",
        "entity": "route_stop",
        "id": f"{ROUTE_CODE}:{BOUND}:{SVC_TYPE}:{STOP_ID}",
        "reason": f"orphan_stop:{STOP_ID}",
    },
    {
        "module": "kmb_lwb",
        "entity": "route_stop_set",
        "id": f"KMB:{ROUTE_CODE}:{BOUND}:{SVC_TYPE}",
        "reason": "gap_seq",
    },
]


def _parse_as_of(raw: str | None) -> date:
    if raw is None or not raw.strip():
        return date.today()
    return date.fromisoformat(raw.strip())


def evaluate_76a_recheck(
    stop_payload: dict[str, Any],
    route_stop_payload: dict[str, Any],
    as_of: date | None = None,
) -> dict[str, Any]:
    effective_as_of = as_of if as_of is not None else date.today()

    rs_data = route_stop_payload.get("data")
    if not isinstance(rs_data, list):
        rs_data = []

    seqs: list[int] = []
    stop_in_route = False
    for row in rs_data:
        if not isinstance(row, dict):
            continue
        if str(row.get("stop") or "").strip() == STOP_ID:
            stop_in_route = True
        try:
            seqs.append(int(row["seq"]))
        except (KeyError, TypeError, ValueError):
            continue

    sorted_seqs = sorted(seqs)
    has_seq_gap = bool(sorted_seqs) and sorted_seqs != list(range(1, len(sorted_seqs) + 1))

    sdata = stop_payload.get("data")
    stop_exists_in_upstream = bool(
        isinstance(sdata, dict)
        and str(sdata.get("stop") or "").strip() == STOP_ID
        and sdata.get("lat")
        and sdata.get("long")
    )

    orphan_defect_present = stop_in_route and not stop_exists_in_upstream
    defect_present = orphan_defect_present or has_seq_gap

    allowlist_entries = {
        f"{mod}:{ent}:{iid}:{rsn}": meta
        for (mod, ent, iid, rsn), meta in EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS.items()
        if "76A" in iid
    }
    q_summary = classify_quarantine(ALLOWLIST_PAIR, as_of=effective_as_of)
    allowlist_active = q_summary["expected_excluded_count"] == len(ALLOWLIST_PAIR)
    allowlist_expired = q_summary["unexpected_count"] == len(ALLOWLIST_PAIR)

    if not defect_present:
        if effective_as_of >= RECHECK_DATE:
            action = "REMOVE_ALLOWLIST"
        else:
            action = "DEFER_REMOVAL_UNTIL_2027_01_26"
    else:
        if effective_as_of < RECHECK_DATE:
            action = "KEEP_ALLOWLIST"
        else:
            action = "RENEW_OR_ESCALATE"

    return {
        "check": "recheck_76a",
        "as_of": effective_as_of.isoformat(),
        "recheck_date": RECHECK_DATE.isoformat(),
        "route_uid": f"KMB:{ROUTE_CODE}:{BOUND}:{SVC_TYPE}",
        "stop_id": STOP_ID,
        "route_stop_count": len(rs_data),
        "stop_in_route": stop_in_route,
        "stop_exists_in_upstream": stop_exists_in_upstream,
        "orphan_defect_present": orphan_defect_present,
        "has_seq_gap": has_seq_gap,
        "defect_present": defect_present,
        "allowlist_entry_count": len(allowlist_entries),
        "allowlist_active": allowlist_active,
        "allowlist_expired": allowlist_expired,
        "action": action,
        "mutated_build_db": False,
    }


def _fetch_json(url: str, timeout: int = 20) -> dict[str, Any]:
    req = urllib.request.Request(url, headers={"User-Agent": "hophk-transit-audit/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def render_markdown(report: dict[str, Any]) -> str:
    lines = [
        f"# KMB `76A:O:1` Allowlist Recheck (`as_of={report['as_of']}`)",
        "",
        f"- **Action:** `{report['action']}`",
        f"- **Target recheck date:** `{report['recheck_date']}`",
        f"- **Stop ID:** `{report['stop_id']}` (in route: `{report['stop_in_route']}`, exists upstream: `{report['stop_exists_in_upstream']}`)",
        f"- **Orphan defect present:** `{report['orphan_defect_present']}`",
        f"- **Sequence gap present:** `{report['has_seq_gap']}` (`{report['route_stop_count']}` route-stops)",
        f"- **Allowlist active / expired:** `{report['allowlist_active']}` / `{report['allowlist_expired']}` (`{report['allowlist_entry_count']}` entries in `EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS`)",
        f"- **Mutated `pipeline/build_db.py`:** `{report['mutated_build_db']}`",
    ]
    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Evaluate KMB 76A:O:1 allowlist status without modifying pipeline/build_db.py."
    )
    parser.add_argument("--stop-json", type=Path, default=None, help="Offline /stop/{id} JSON file.")
    parser.add_argument(
        "--route-stop-json",
        type=Path,
        default=None,
        help="Offline /route-stop/76A/outbound/1 JSON file.",
    )
    parser.add_argument("--live", action="store_true", help="Fetch live KMB endpoints.")
    parser.add_argument("--as-of", type=str, default=None, help="ISO date YYYY-MM-DD (default today).")
    parser.add_argument("--json-out", type=Path, default=None, help="Optional JSON report path.")
    args = parser.parse_args()

    if args.live:
        stop_payload = _fetch_json(KMB_STOP_URL)
        route_stop_payload = _fetch_json(KMB_ROUTE_STOP_URL)
    elif args.stop_json is not None and args.route_stop_json is not None:
        stop_payload = json.loads(args.stop_json.read_text(encoding="utf-8"))
        route_stop_payload = json.loads(args.route_stop_json.read_text(encoding="utf-8"))
    else:
        raise SystemExit("Provide either --live or both --stop-json and --route-stop-json.")

    report = evaluate_76a_recheck(stop_payload, route_stop_payload, as_of=_parse_as_of(args.as_of))
    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    print(render_markdown(report), end="")


if __name__ == "__main__":
    main()

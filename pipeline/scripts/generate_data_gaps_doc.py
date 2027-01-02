"""Auto-generate docs/DATA_GAPS.md directly from the 4 Batch 4 audit scripts.

Usage:
    python3 -m pipeline.scripts.generate_data_gaps_doc \
      --db /tmp/hophk_live.db \
      --out docs/DATA_GAPS.md \
      --json-dir /tmp/batch4_audits
"""

from __future__ import annotations

import argparse
import json
import sqlite3
import sys
from datetime import date
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from pipeline.build_db import EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS  # noqa: E402
from pipeline.scripts import (  # noqa: E402
    audit_fare_exceptions,
    audit_ferry_coverage,
    audit_frequency,
    audit_route_shape,
)

DEFAULT_FERRY_SEED = REPO_ROOT / "pipeline" / "data" / "ferry_variant_seed.json"


def _query_db_meta(db_path: Path) -> dict[str, Any]:
    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    try:
        build_row = conn.execute(
            "SELECT build_id FROM build_meta WHERE module = 'td_gtfs' LIMIT 1"
        ).fetchone()
        build_id = str(build_row["build_id"]) if build_row else "unknown"
        schema_ver = conn.execute("PRAGMA user_version").fetchone()[0]
        tables = {
            r[0]
            for r in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")
        }
        bbi_counts = {}
        for tbl in ("bbi_source_meta", "bbi_text", "bbi_rule"):
            if tbl in tables:
                bbi_counts[tbl] = int(conn.execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0])
            else:
                bbi_counts[tbl] = 0
        return {
            "build_id": build_id,
            "schema_version": schema_ver,
            "bbi_counts": bbi_counts,
        }
    finally:
        conn.close()


def _dated_gates_summary() -> list[dict[str, str]]:
    gates: list[dict[str, str]] = []
    if DEFAULT_FERRY_SEED.exists():
        seed = json.loads(DEFAULT_FERRY_SEED.read_text(encoding="utf-8"))
        future_sources = [
            s
            for s in seed.get("sources", [])
            if isinstance(s, dict) and s.get("effective_from") == "2027-01-25"
        ]
        future_rows = [
            v
            for v in seed.get("variants", [])
            if isinstance(v, dict)
            and (
                v.get("effective_from") == "2027-01-25"
                or v.get("source_key") in {s.get("key") for s in future_sources}
            )
        ]
        gates.append(
            {
                "item": "Star Ferry fare increase (`7030`)",
                "target_date": "2027-01-25",
                "state": "SCHEDULED (gated; inactive before 2027-01-25)",
                "detail": (
                    f"{len(future_rows)} rows under `effective_from=2027-01-25` in "
                    "`pipeline/data/ferry_variant_seed.json`; loader enforces `as_of >= 2027-01-25`."
                ),
            }
        )

    kmb_76a = [
        meta
        for (mod, ent, iid, rsn), meta in EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS.items()
        if "76A" in iid
    ]
    recheck_dates = sorted({m.get("recheck_after", "") for m in kmb_76a})
    gates.append(
        {
            "item": "KMB `76A:O:1` allowlist expiry review",
            "target_date": ", ".join(recheck_dates) or "2027-01-26",
            "state": "SCHEDULED (allowlist untouched; review via `recheck_76a.py`)",
            "detail": (
                f"{len(kmb_76a)} expiring entries in `EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS` "
                "(total allowlist size "
                f"`{len(EXPECTED_UPSTREAM_DEFECT_EXCLUSIONS)}`); read-only script `pipeline/scripts/recheck_76a.py`."
            ),
        }
    )
    return gates


def generate_doc(
    db_path: Path,
    out_path: Path,
    json_dir: Path | None = None,
    as_of: date | None = None,
) -> dict[str, Any]:
    effective_as_of = as_of if as_of is not None else date.today()
    meta = _query_db_meta(db_path)

    ferry_report = audit_ferry_coverage.audit_ferry_coverage(db_path)
    shape_report = audit_route_shape.audit_route_shape(db_path)
    fare_report = audit_fare_exceptions.audit_fare_exceptions(db_path)
    freq_report = audit_frequency.audit_frequency(db_path)

    if json_dir is not None:
        json_dir.mkdir(parents=True, exist_ok=True)
        (json_dir / "ferry_coverage.json").write_text(
            json.dumps(ferry_report, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        (json_dir / "route_shape.json").write_text(
            json.dumps(shape_report, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        (json_dir / "fare_exceptions.json").write_text(
            json.dumps(fare_report, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        (json_dir / "frequency.json").write_text(
            json.dumps(freq_report, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        (json_dir / "mode_typical_headway.json").write_text(
            json.dumps(freq_report["mode_typical_headway_sec"], ensure_ascii=False, indent=2),
            encoding="utf-8",
        )

    bbi = meta["bbi_counts"]
    gates = _dated_gates_summary()

    sections = [
        "<!-- AUTO-GENERATED by pipeline/scripts/audit_*.py -->",
        "# HopHK Transit — Data Gaps Report",
        "",
        f"- **Generated date:** `{effective_as_of.isoformat()}`",
        f"- **Live DB audited:** `{meta['build_id']}` (`schema_version={meta['schema_version']}`)",
        "- **Generator:** `pipeline/scripts/generate_data_gaps_doc.py` (invokes `audit_ferry_coverage.py`, `audit_route_shape.py`, `audit_fare_exceptions.py`, `audit_frequency.py`)",
        "- **Policy:** Strict Tier A only for core tables. Zero Tier-B ingestion, no WAF bypass, no early activation of future-dated gates.",
        "",
        "---",
        "",
        "## 1. Ferry Coverage & ETA Matrix (`audit_ferry_coverage.py`)",
        "",
        audit_ferry_coverage.render_markdown(ferry_report).strip(),
        "",
        "---",
        "",
        "## 2. Route Shape Coverage & Error Audit (`audit_route_shape.py`)",
        "",
        audit_route_shape.render_markdown(shape_report).strip(),
        "",
        "---",
        "",
        "## 3. Fare Exceptions Audit (`audit_fare_exceptions.py`)",
        "",
        audit_fare_exceptions.render_markdown(fare_report).strip(),
        "",
        "---",
        "",
        "## 4. Frequency Coverage & Mode-Typical Headway Table (`audit_frequency.py`)",
        "",
        audit_frequency.render_markdown(freq_report).strip(),
        "",
        "---",
        "",
        "## 5. BBI Live DB Status (queried from SQLite)",
        "",
        "| Table | Rows |",
        "|---|---:|",
        f"| `bbi_source_meta` | `{bbi['bbi_source_meta']}` |",
        f"| `bbi_text` | `{bbi['bbi_text']}` |",
        f"| `bbi_rule` | `{bbi['bbi_rule']}` |",
        "",
        "---",
        "",
        "## 6. Dated / Scheduled Items (NOT Activated Early)",
        "",
        "| Item | Target Date | Current State | Verification |",
        "|---|---|---|---|",
    ]
    for g in gates:
        sections.append(
            f"| **{g['item']}** | `{g['target_date']}` | **`{g['state']}`** | {g['detail']} |"
        )

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(sections) + "\n", encoding="utf-8")
    return {
        "build_id": meta["build_id"],
        "ferry": ferry_report,
        "shape": shape_report,
        "fare": fare_report,
        "frequency": freq_report,
        "bbi_counts": bbi,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Auto-generate docs/DATA_GAPS.md from audit scripts.")
    parser.add_argument("--db", type=Path, required=True, help="Path to SQLite DB.")
    parser.add_argument(
        "--out",
        type=Path,
        default=REPO_ROOT / "docs" / "DATA_GAPS.md",
        help="Output Markdown path.",
    )
    parser.add_argument(
        "--json-dir",
        type=Path,
        default=None,
        help="Optional directory to write individual audit JSON outputs.",
    )
    parser.add_argument("--as-of", type=str, default=None, help="Optional ISO date YYYY-MM-DD.")
    args = parser.parse_args()

    effective_as_of = date.fromisoformat(args.as_of.strip()) if args.as_of else None
    result = generate_doc(args.db, args.out, json_dir=args.json_dir, as_of=effective_as_of)
    print(f"Generated {args.out} from DB build {result['build_id']}")


if __name__ == "__main__":
    main()

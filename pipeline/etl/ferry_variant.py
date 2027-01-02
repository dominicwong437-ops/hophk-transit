"""Isolated Ferry Variant Supplement ETL (T25d).

Loads the curated seed ``pipeline/data/ferry_variant_seed.json`` into the
isolated DDL v3 tables ``ferry_variant_source`` and ``ferry_variant``.

Guarantees:
- NEVER writes or mutates core Tier-A tables (``route``, ``stop``,
  ``route_stop``, ``fare_stage``, ``first_last``).
- Enforces source provenance: ``source_url``, ``fetched_at``, ``licence``,
  ``confidence`` in (``operator_web``, ``community_wiki``), and ``rev_id``
  required when ``confidence == 'community_wiki'``.
- Enforces precedence: ``operator_web`` overrides ``community_wiki`` on
  duplicate key ``(route_code, bound, variant_code, fare_class, day_type)``.
- Same-tier conflicting duplicates or malformed rows are quarantined cleanly
  (never silently guessed or invented).
"""

from __future__ import annotations

import argparse
import json
import sqlite3
from datetime import date
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_DDL_PATH = REPO_ROOT / "pipeline" / "schema" / "ddl.sql"
DEFAULT_SEED_PATH = REPO_ROOT / "pipeline" / "data" / "ferry_variant_seed.json"

ALLOWED_CONFIDENCE = frozenset({"operator_web", "community_wiki"})
CONFIDENCE_RANK = {"community_wiki": 1, "operator_web": 2}
ALLOWED_BOUNDS = frozenset({"O", "I"})
ALLOWED_VARIANTS = frozenset({"ORD", "FAST"})
ALLOWED_CLASSES = frozenset({"STD", "DELUXE", "UPPER", "LOWER"})
ALLOWED_DAY_TYPES = frozenset({"WEEKDAY", "SAT", "SUN_PH"})

MAX_FARE_CENTS = 100_000


def _ensure_tables(conn: sqlite3.Connection, ddl_path: Path) -> None:
    conn.executescript(ddl_path.read_text(encoding="utf-8"))


def _is_nonneg_int(val: Any) -> bool:
    return isinstance(val, int) and not isinstance(val, bool) and val >= 0


def _parse_iso_date(val: Any) -> date | None:
    if val is None:
        return None
    s = str(val).strip()
    if not s:
        return None
    return date.fromisoformat(s)


def _is_valid_time_str(val: Any) -> bool:
    if val is None:
        return True
    if not isinstance(val, str):
        return False
    parts = val.strip().split(":")
    if len(parts) != 3:
        return False
    try:
        h, m, s = (int(p) for p in parts)
    except ValueError:
        return False
    return h >= 0 and 0 <= m < 60 and 0 <= s < 60


def load_ferry_variants_to_sqlite(
    conn: sqlite3.Connection,
    seed_path: Path = DEFAULT_SEED_PATH,
    ddl_path: Path = DEFAULT_DDL_PATH,
    as_of: date | None = None,
) -> dict[str, Any]:
    """Load curated ferry variant supplement into isolated tables only."""
    effective_as_of = as_of if as_of is not None else date.today()
    _ensure_tables(conn, ddl_path)
    payload = json.loads(seed_path.read_text(encoding="utf-8"))
    if not isinstance(payload, dict):
        raise ValueError("ferry_variant_seed.json must be a JSON object")

    quarantine: list[dict[str, str]] = []
    sources_raw = payload.get("sources", [])
    variants_raw = payload.get("variants", [])
    gaps = payload.get("gaps", [])

    if not isinstance(sources_raw, list) or not isinstance(variants_raw, list):
        raise ValueError("ferry_variant_seed.json requires list fields 'sources' and 'variants'")

    # Validate & register sources (key -> meta); defer sources whose effective_from > as_of.
    valid_sources: dict[str, dict[str, Any]] = {}
    deferred_sources: set[str] = set()
    for s in sources_raw:
        if not isinstance(s, dict):
            quarantine.append({"entity": "ferry_variant_source", "id": "", "reason": "not_a_dict"})
            continue
        key = str(s.get("key") or "").strip()
        operator = str(s.get("operator") or "").strip()
        source_url = str(s.get("source_url") or "").strip()
        fetched_at = str(s.get("fetched_at") or "").strip()
        licence = str(s.get("licence") or "").strip()
        confidence = str(s.get("confidence") or "").strip()
        rev_id = s.get("rev_id")
        if rev_id is not None:
            rev_id = str(rev_id).strip() or None
        effective_from = s.get("effective_from")
        if effective_from is not None:
            effective_from = str(effective_from).strip() or None

        if not key or not operator or not source_url or not fetched_at or not licence:
            quarantine.append(
                {"entity": "ferry_variant_source", "id": key, "reason": "missing_required_provenance"}
            )
            continue
        if not source_url.startswith(("https://", "http://")):
            quarantine.append(
                {"entity": "ferry_variant_source", "id": key, "reason": "invalid_source_url"}
            )
            continue
        if confidence not in ALLOWED_CONFIDENCE:
            quarantine.append(
                {
                    "entity": "ferry_variant_source",
                    "id": key,
                    "reason": f"invalid_confidence:{confidence}",
                }
            )
            continue
        if confidence == "community_wiki" and not rev_id:
            quarantine.append(
                {"entity": "ferry_variant_source", "id": key, "reason": "wiki_missing_rev_id"}
            )
            continue
        if key in valid_sources or key in deferred_sources:
            quarantine.append(
                {"entity": "ferry_variant_source", "id": key, "reason": "duplicate_source_key"}
            )
            continue
        try:
            eff_date = _parse_iso_date(effective_from)
        except ValueError:
            quarantine.append(
                {
                    "entity": "ferry_variant_source",
                    "id": key,
                    "reason": f"invalid_effective_from:{effective_from}",
                }
            )
            continue
        if eff_date is not None and eff_date > effective_as_of:
            deferred_sources.add(key)
            continue

        valid_sources[key] = {
            "operator": operator,
            "source_url": source_url,
            "fetched_at": fetched_at,
            "licence": licence,
            "confidence": confidence,
            "rev_id": rev_id,
            "effective_from": effective_from,
            "effective_date": eff_date,
        }

    # Resolve variants with precedence: operator_web > community_wiki.
    # Same-tier entries with strictly newer active effective_from supersede older rows.
    # Same-tier, same-effective-date conflict with differing fare/duration -> quarantine BOTH rows.
    accepted: dict[tuple[str, str, str, str, str, str, str], tuple[int, dict[str, Any], str, date | None]] = {}
    conflicted_keys: set[tuple[str, str, str, str, str, str, str]] = set()
    overridden_wiki_count = 0
    deferred_future_variant_count = 0
    superseded_older_effective_count = 0

    for idx, v in enumerate(variants_raw):
        if not isinstance(v, dict):
            quarantine.append({"entity": "ferry_variant", "id": str(idx), "reason": "not_a_dict"})
            continue
        src_key = str(v.get("source_key") or "").strip()
        if src_key in deferred_sources:
            deferred_future_variant_count += 1
            continue
        if src_key not in valid_sources:
            quarantine.append(
                {"entity": "ferry_variant", "id": f"{idx}:{src_key}", "reason": "unknown_source_key"}
            )
            continue
        row_eff_raw = v.get("effective_from")
        row_eff_date: date | None = None
        if row_eff_raw is not None:
            try:
                row_eff_date = _parse_iso_date(row_eff_raw)
            except ValueError:
                quarantine.append(
                    {
                        "entity": "ferry_variant",
                        "id": f"{idx}:{src_key}",
                        "reason": f"invalid_effective_from:{row_eff_raw}",
                    }
                )
                continue
            if row_eff_date is not None and row_eff_date > effective_as_of:
                deferred_future_variant_count += 1
                continue
        eff_date = row_eff_date if row_eff_date is not None else valid_sources[src_key]["effective_date"]
        route_code = str(v.get("route_code") or "").strip().upper()
        bound = str(v.get("bound") or "").strip().upper()
        from_stop_code = str(v.get("from_stop_code") or "").strip()
        to_stop_code = str(v.get("to_stop_code") or "").strip()
        variant_code = str(v.get("variant_code") or "").strip().upper()
        fare_class = str(v.get("fare_class") or "").strip().upper()
        day_type = str(v.get("day_type") or "").strip().upper()

        if not route_code:
            quarantine.append({"entity": "ferry_variant", "id": str(idx), "reason": "missing_route_code"})
            continue
        if bound not in ALLOWED_BOUNDS:
            quarantine.append({"entity": "ferry_variant", "id": route_code, "reason": f"invalid_bound:{bound}"})
            continue
        if not from_stop_code or not to_stop_code:
            quarantine.append({"entity": "ferry_variant", "id": route_code, "reason": "missing_stop_code"})
            continue
        if variant_code not in ALLOWED_VARIANTS:
            quarantine.append(
                {"entity": "ferry_variant", "id": route_code, "reason": f"invalid_variant:{variant_code}"}
            )
            continue
        if fare_class not in ALLOWED_CLASSES:
            quarantine.append(
                {"entity": "ferry_variant", "id": route_code, "reason": f"invalid_fare_class:{fare_class}"}
            )
            continue
        if day_type not in ALLOWED_DAY_TYPES:
            quarantine.append(
                {"entity": "ferry_variant", "id": route_code, "reason": f"invalid_day_type:{day_type}"}
            )
            continue

        fare_full = v.get("fare_full_cents")
        fare_half = v.get("fare_half_cents")
        if not _is_nonneg_int(fare_full) or fare_full > MAX_FARE_CENTS:
            quarantine.append(
                {"entity": "ferry_variant", "id": route_code, "reason": f"invalid_fare_full_cents:{fare_full}"}
            )
            continue
        if fare_half is not None and (not _is_nonneg_int(fare_half) or fare_half > MAX_FARE_CENTS):
            quarantine.append(
                {"entity": "ferry_variant", "id": route_code, "reason": f"invalid_fare_half_cents:{fare_half}"}
            )
            continue

        concession = v.get("concession_eligible")
        if concession is not None and (not isinstance(concession, int) or isinstance(concession, bool) or concession not in (0, 1)):
            quarantine.append(
                {"entity": "ferry_variant", "id": route_code, "reason": f"invalid_concession:{concession}"}
            )
            continue

        dur_min = v.get("duration_min_sec")
        dur_max = v.get("duration_max_sec")
        headway = v.get("headway_min_sec")
        for label, val in (("duration_min_sec", dur_min), ("duration_max_sec", dur_max), ("headway_min_sec", headway)):
            if val is not None and not _is_nonneg_int(val):
                quarantine.append({"entity": "ferry_variant", "id": route_code, "reason": f"invalid_{label}:{val}"})
                dur_min = "ERR"
                break
        if dur_min == "ERR":
            continue
        if dur_min is not None and dur_max is not None and dur_min > dur_max:
            quarantine.append(
                {"entity": "ferry_variant", "id": route_code, "reason": "duration_min_gt_max"}
            )
            continue

        first_time = v.get("first_time")
        last_time = v.get("last_time")
        if not _is_valid_time_str(first_time) or not _is_valid_time_str(last_time):
            quarantine.append(
                {"entity": "ferry_variant", "id": route_code, "reason": "invalid_first_last_time"}
            )
            continue

        key = (route_code, bound, from_stop_code, to_stop_code, variant_code, fare_class, day_type)
        rank = CONFIDENCE_RANK[valid_sources[src_key]["confidence"]]
        row_dict = {
            "source_key": src_key,
            "route_code": route_code,
            "bound": bound,
            "from_stop_code": from_stop_code,
            "to_stop_code": to_stop_code,
            "variant_code": variant_code,
            "fare_class": fare_class,
            "day_type": day_type,
            "fare_full_cents": fare_full,
            "fare_half_cents": fare_half,
            "concession_eligible": concession,
            "duration_min_sec": dur_min,
            "duration_max_sec": dur_max,
            "headway_min_sec": headway,
            "first_time": first_time,
            "last_time": last_time,
            "notes": v.get("notes"),
        }

        if key in conflicted_keys:
            quarantine.append(
                {"entity": "ferry_variant", "id": ":".join(key), "reason": "unresolved_same_tier_conflict"}
            )
            continue
        if key not in accepted:
            accepted[key] = (rank, row_dict, src_key, eff_date)
            continue

        prev_rank, prev_row, _, prev_eff_date = accepted[key]
        if rank > prev_rank:
            overridden_wiki_count += 1
            accepted[key] = (rank, row_dict, src_key, eff_date)
        elif rank < prev_rank:
            overridden_wiki_count += 1
        elif eff_date is not None and prev_eff_date is not None and eff_date != prev_eff_date:
            # Same confidence tier, strictly different active effective_from: newer schedule wins.
            if eff_date > prev_eff_date:
                accepted[key] = (rank, row_dict, src_key, eff_date)
            superseded_older_effective_count += 1
        else:
            # Same confidence tier and effective date: identical values dedupe, differing values quarantine.
            cmp_fields = ("fare_full_cents", "fare_half_cents", "duration_min_sec", "duration_max_sec")
            if any(prev_row[f] != row_dict[f] for f in cmp_fields):
                del accepted[key]
                conflicted_keys.add(key)
                quarantine.append(
                    {"entity": "ferry_variant", "id": ":".join(key), "reason": "unresolved_same_tier_conflict"}
                )

    # Clear and repopulate isolated tables deterministically
    conn.execute("DELETE FROM ferry_variant")
    conn.execute("DELETE FROM ferry_variant_source")

    used_source_keys = sorted(
        {src_key for _, _, src_key, _ in accepted.values()}
        | ({"td_service_details"} if "td_service_details" in valid_sources else set())
    )
    source_id_by_key: dict[str, int] = {}
    for sid, key in enumerate(used_source_keys, start=1):
        meta = valid_sources[key]
        conn.execute(
            """
            INSERT INTO ferry_variant_source (
                source_id, operator, source_url, fetched_at, licence, confidence, rev_id, effective_from
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                sid,
                meta["operator"],
                meta["source_url"],
                meta["fetched_at"],
                meta["licence"],
                meta["confidence"],
                meta["rev_id"],
                meta["effective_from"],
            ),
        )
        source_id_by_key[key] = sid

    rows_to_insert = []
    by_route: dict[str, int] = {}
    by_confidence: dict[str, int] = {}
    for key in sorted(accepted.keys()):
        _, r, src_key, _ = accepted[key]
        sid = source_id_by_key[src_key]
        conf = valid_sources[src_key]["confidence"]
        by_route[r["route_code"]] = by_route.get(r["route_code"], 0) + 1
        by_confidence[conf] = by_confidence.get(conf, 0) + 1
        rows_to_insert.append(
            (
                sid,
                r["route_code"],
                r["bound"],
                r["from_stop_code"],
                r["to_stop_code"],
                r["variant_code"],
                r["fare_class"],
                r["day_type"],
                r["fare_full_cents"],
                r["fare_half_cents"],
                r["concession_eligible"],
                r["duration_min_sec"],
                r["duration_max_sec"],
                r["headway_min_sec"],
                r["first_time"],
                r["last_time"],
                r["notes"],
            )
        )

    if rows_to_insert:
        conn.executemany(
            """
            INSERT INTO ferry_variant (
                source_id, route_code, bound, from_stop_code, to_stop_code,
                variant_code, fare_class, day_type,
                fare_full_cents, fare_half_cents, concession_eligible,
                duration_min_sec, duration_max_sec, headway_min_sec,
                first_time, last_time, notes
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            rows_to_insert,
        )

    conn.commit()
    return {
        "as_of": effective_as_of.isoformat(),
        "source_count": len(used_source_keys),
        "variant_count": len(rows_to_insert),
        "by_route": dict(sorted(by_route.items())),
        "by_confidence": dict(sorted(by_confidence.items())),
        "overridden_lower_tier": overridden_wiki_count,
        "deferred_future_sources": sorted(deferred_sources),
        "deferred_future_variant_count": deferred_future_variant_count,
        "superseded_older_effective_count": superseded_older_effective_count,
        "gap_count": len(gaps) if isinstance(gaps, list) else 0,
        "quarantine": quarantine,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Load isolated ferry variant supplement seed into SQLite.")
    parser.add_argument("--seed", type=Path, default=DEFAULT_SEED_PATH)
    parser.add_argument("--as-of", type=str, default=None, help="ISO date YYYY-MM-DD (default today).")
    parser.add_argument("--summary", action="store_true")
    args = parser.parse_args()
    if args.summary:
        conn = sqlite3.connect(":memory:")
        as_of_date = date.fromisoformat(args.as_of.strip()) if args.as_of else None
        report = load_ferry_variants_to_sqlite(conn, seed_path=args.seed, as_of=as_of_date)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        conn.close()


if __name__ == "__main__":
    main()

"""Delta gate comparing a candidate manifest against the previous live manifest (T10a).

Holds publication when:
- schema_version changed
- min_app_version changed
- raw_size_bytes or gz_size_bytes changed by > max_delta_ratio (default 20%)
- any per-operator route or stop count changed by > max_delta_ratio (or operator added/removed)

First baseline build (prev_manifest is None) passes automatically.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

DEFAULT_MAX_DELTA_RATIO = 0.20


def _ratio_delta(prev_val: int, curr_val: int) -> float | None:
    if prev_val == 0:
        return 0.0 if curr_val == 0 else None
    return abs(curr_val - prev_val) / prev_val


def evaluate_delta_gate(
    current_manifest: dict[str, Any],
    prev_manifest: dict[str, Any] | None,
    *,
    max_delta_ratio: float = DEFAULT_MAX_DELTA_RATIO,
) -> dict[str, Any]:
    """Evaluate delta gate between current and previous manifests."""
    if prev_manifest is None:
        return {
            "passed": True,
            "baseline": True,
            "max_delta_ratio": max_delta_ratio,
            "holds": [],
            "deltas": {},
        }

    holds: list[dict[str, Any]] = []
    deltas: dict[str, Any] = {}

    if current_manifest.get("schema_version") != prev_manifest.get("schema_version"):
        holds.append({
            "reason": "schema_version_changed",
            "prev": prev_manifest.get("schema_version"),
            "curr": current_manifest.get("schema_version"),
        })

    if current_manifest.get("min_app_version") != prev_manifest.get("min_app_version"):
        holds.append({
            "reason": "min_app_version_changed",
            "prev": prev_manifest.get("min_app_version"),
            "curr": current_manifest.get("min_app_version"),
        })

    size_deltas: dict[str, Any] = {}
    for field in ("raw_size_bytes", "gz_size_bytes"):
        prev_v = int(prev_manifest.get(field) or 0)
        curr_v = int(current_manifest.get(field) or 0)
        ratio = _ratio_delta(prev_v, curr_v)
        size_deltas[field] = {"prev": prev_v, "curr": curr_v, "ratio": ratio}
        if ratio is None or ratio > max_delta_ratio:
            holds.append({
                "reason": f"{field}_delta_exceeded",
                "prev": prev_v,
                "curr": curr_v,
                "ratio": ratio,
            })
    deltas["sizes"] = size_deltas

    for field, label in (
        ("operator_route_counts", "operator_route"),
        ("operator_stop_counts", "operator_stop"),
    ):
        prev_map = {str(k): int(v) for k, v in (prev_manifest.get(field) or {}).items()}
        curr_map = {str(k): int(v) for k, v in (current_manifest.get(field) or {}).items()}
        op_deltas: dict[str, Any] = {}
        for op in sorted(set(prev_map) | set(curr_map)):
            pv = prev_map.get(op, 0)
            cv = curr_map.get(op, 0)
            ratio = _ratio_delta(pv, cv)
            op_deltas[op] = {"prev": pv, "curr": cv, "ratio": ratio}
            if ratio is None or ratio > max_delta_ratio:
                holds.append({
                    "reason": f"{label}_delta_exceeded:{op}",
                    "operator": op,
                    "prev": pv,
                    "curr": cv,
                    "ratio": ratio,
                })
        deltas[field] = op_deltas

    prev_bbi = (prev_manifest.get("table_counts") or {}).get("bbi_rule")
    curr_bbi = (current_manifest.get("table_counts") or {}).get("bbi_rule")
    if prev_bbi is not None and curr_bbi is not None:
        pv = int(prev_bbi)
        cv = int(curr_bbi)
        ratio = _ratio_delta(pv, cv)
        deltas["bbi_rule"] = {"prev": pv, "curr": cv, "ratio": ratio}
        if ratio is None or ratio > max_delta_ratio:
            holds.append({
                "reason": "bbi_rule_delta_exceeded",
                "prev": pv,
                "curr": cv,
                "ratio": ratio,
            })

    return {
        "passed": len(holds) == 0,
        "baseline": False,
        "max_delta_ratio": max_delta_ratio,
        "holds": holds,
        "deltas": deltas,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Evaluate delta gate between candidate and previous manifests.")
    parser.add_argument("--current", required=True, type=Path)
    parser.add_argument("--prev", type=Path, default=None)
    parser.add_argument("--max-delta", type=float, default=DEFAULT_MAX_DELTA_RATIO)
    args = parser.parse_args(argv)

    curr = json.loads(args.current.read_text(encoding="utf-8"))
    if args.prev is None:
        prev = None
    else:
        if not args.prev.exists():
            print(json.dumps({
                "passed": False,
                "baseline": False,
                "max_delta_ratio": args.max_delta,
                "holds": [{"reason": "prev_manifest_missing", "path": str(args.prev)}],
                "deltas": {},
            }, ensure_ascii=False, indent=2))
            return 1
        prev = json.loads(args.prev.read_text(encoding="utf-8"))
    result = evaluate_delta_gate(curr, prev, max_delta_ratio=args.max_delta)
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())

"""Isolated BBI / interchange-discount ETL for DDL v3 (T19a).

Policy boundary (Doll Option 2 exception, seq 41/45):
- Core tables (route, stop, route_stop, fare_stage, fare_matrix, schedules) stay
  strict Tier-A only.
- Only sources registered with `licence_tier == "B_bbi_exception"` may write to
  the isolated `bbi_rule` table:
    * operator_web (primary): kmb_bbi_f1, kmb_bbi_b1, ctb_bbi_en, ctb_bbi_tc
    * community_wiki (secondary gap-filler): hkbus_fandom_bbi, hkrail_fandom_bbi (CC BY-SA)
- Precedence: operator_web ALWAYS overrides community_wiki.
- Quarantine: unparseable/ambiguous rows are dropped & logged — NEVER guessed.
- Non-blocking degrade: BBI fetch/parse errors must NOT abort core Tier-A publish.
"""

from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
import hashlib
import json
from pathlib import Path
import re
import sqlite3
from typing import Any

import yaml

BBI_EXCEPTION_TIER = "B_bbi_exception"
DEFAULT_OPERATOR_RECHECK_DAYS = 30
DEFAULT_WIKI_RECHECK_DAYS = 90
MAX_SUCCESSIVE_CAP = 3

VALID_DISCOUNT_TYPES = frozenset({
    "free",
    "fixed_off",
    "second_cap",
    "combined_cap",
    "pay_difference",
    "rebate",
})

VALID_DISCOUNT_ORDERS = frozenset({"before_concession", "after_concession"})
MTR_GROUP_OPS = frozenset({"MTR", "AEL", "LRT", "MTR_BUS"})

DEFAULT_DIRECTION_ALIAS_SEED_PATH = (
    Path(__file__).resolve().parents[1] / "data" / "bbi-direction-alias-seed.json"
)
BARE_AGNOSTIC_DESTS = frozenset({"", "(無方向)", "不限", "ANY", "ALL"})
_BARE_KEY_RE = re.compile(r"^\|[^@|]+\|$")


def load_direction_alias_seed(
    seed_path: Path = DEFAULT_DIRECTION_ALIAS_SEED_PATH,
) -> dict[str, Any]:
    """Load T26 BBI direction alias seed into fast lookup dicts.

    Guarantees:
    - All keys in `ambiguous_keys` are tracked in `blocked_keys` and NEVER match alone.
    - Bare `|route|` and agnostic `(無方向)` / `不限` keys NEVER match alone.
    """
    payload = json.loads(seed_path.read_text(encoding="utf-8"))
    blocked_keys: set[str] = {str(k).strip() for k in (payload.get("ambiguous_keys") or {}).keys()}
    safe_map: dict[str, str] = {}
    for entry in payload.get("direction_aliases") or []:
        std_key = str(entry.get("std_key") or "").strip()
        dest = str(entry.get("destination") or "").strip()
        if not std_key or dest in BARE_AGNOSTIC_DESTS:
            continue
        for mk in entry.get("match_keys") or []:
            raw = str(mk.get("raw") or "").strip()
            if not raw or mk.get("ambiguous"):
                if raw:
                    blocked_keys.add(raw)
                continue
            if raw in blocked_keys or _BARE_KEY_RE.match(raw):
                continue
            if "@不限|" in raw or "@(無方向)|" in raw:
                continue
            safe_map.setdefault(raw, std_key)
    return {
        "safe_map": safe_map,
        "blocked_keys": blocked_keys,
        "direction_alias_count": len(payload.get("direction_aliases") or []),
        "ambiguous_key_count": len(blocked_keys),
    }


def resolve_direction_std_key(
    seed_index: dict[str, Any],
    raw_key: str | None,
) -> str | None:
    """Resolve a raw BBI direction key to its canonical std_key, or None if ambiguous/bare/agnostic."""
    if not raw_key:
        return None
    k = raw_key.strip()
    if not k or _BARE_KEY_RE.match(k) or "@不限|" in k or "@(無方向)|" in k:
        return None
    if k in seed_index.get("blocked_keys", ()):
        return None
    return seed_index.get("safe_map", {}).get(k)
AUDITED_NONE_OPERATORS: tuple[str, ...] = ("FERRY",)

KMB_VALIDITY_TO_MIN: dict[str, int] = {
    "^": 30,
    "#": 60,
    "*": 90,
    "@": 120,
    "": 150,
}

CTB_PROVIDER_MAP: dict[str, str] = {
    "CTB": "CTB",
    "NWFB": "CTB",
    "KMB": "KMB",
    "LWB": "LWB",
    "NLB": "NLB",
    "GMB": "GMB",
    "MTR": "MTR",
    "AEL": "AEL",
    "LRT": "LRT",
    "MTR_BUS": "MTR_BUS",
    "TRAM": "TRAM",
    "FERRY": "FERRY",
}

CTB_BOUND_MAP: dict[str, str] = {
    "F": "O",
    "B": "I",
    "O": "O",
    "I": "I",
}

WIKI_OP_TEMPLATE_MAP: dict[str, str] = {
    "CTB": "CTB",
    "NWFB": "CTB",
    "KMB": "KMB",
    "LWB": "LWB",
    "NLB": "NLB",
    "GMB": "GMB",
    "HKGMB": "GMB",
    "KNGMB": "GMB",
    "KLNGMB": "GMB",
    "NTGMB": "GMB",
    "CHT": "KMB+CTB",
    "EHT": "KMB+CTB",
    "WHC": "KMB+CTB",
    "MTR": "MTR",
    "AEL": "AEL",
    "LRT": "LRT",
    "LR": "LRT",
    "MTR_BUS": "MTR_BUS",
    "MTRBUS": "MTR_BUS",
    "LRTFEEDER": "MTR_BUS",
    "TRAM": "TRAM",
    "FERRY": "FERRY",
}

WIKI_GMB_REGION_PREFIX: dict[str, str] = {
    "HKGMB": "HKI-",
    "KNGMB": "KLN-",
    "KLNGMB": "KLN-",
    "NTGMB": "NT-",
}

CONFIDENCE_RANK: dict[str, int] = {
    "community_wiki": 1,
    "operator_web": 2,
}


def resolve_discount_order(
    from_op: str,
    to_op: str,
    *,
    explicit_order: str | None = None,
    note: str = "",
    source_kind: str = "wiki",
) -> str | None:
    """Resolve JoyYou discount_order deterministically, or None to quarantine.

    - Franchised bus / general BBI: 'before_concession'
    - MTR-offered schemes (MTR<->GMB, MTR<->LRT, MTR<->MTR_BUS, LRT<->MTR_BUS, AEL<->MTR): 'after_concession'
    - Ambiguous / unknown sponsor affecting JoyYou math -> None (fail-closed quarantine).
    """
    if explicit_order is not None and str(explicit_order).strip() != "":
        val = str(explicit_order).strip().lower()
        return val if val in VALID_DISCOUNT_ORDERS else None

    note_l = (note or "").lower()
    if any(k in note_l for k in ("unknown_discount_order", "unknown order", "折扣次序不詳", "折扣次序待核")):
        return None
    if any(k in note_l for k in ("after_concession", "港鐵提供", "mtr-offered", "mtr offered")):
        return "after_concession"
    if any(k in note_l for k in ("before_concession", "巴士公司提供", "bus-offered", "bus offered")):
        return "before_concession"

    fop = from_op.upper()
    top = to_op.upper()
    if fop in MTR_GROUP_OPS or top in MTR_GROUP_OPS:
        other_ops = {fop, top} - MTR_GROUP_OPS
        if not other_ops or other_ops <= {"GMB"}:
            return "after_concession"
        # Cross-operator MTR <-> bus/tram/ferry without explicit sponsor is ambiguous.
        return None

    return "before_concession"


@dataclass(frozen=True)
class BbiRule:
    rule_id: str
    scheme_id: str | None
    from_op: str
    from_route: str
    from_bound: str | None
    to_op: str
    to_route: str
    to_bound: str | None
    interchange_stop_uid: str | None
    interchange_group_id: str | None
    interchange_name: str | None
    match_method: str
    window_min: int
    discount_type: str
    amount_cents: int | None
    discount_order: str
    adult_octopus_only: int
    max_successive: int
    source_id: str
    confidence: str
    source_url: str | None
    rev_id: str | None
    raw_discount_text: str
    fetched_at: str
    effective_from: str | None
    effective_to: str | None
    recheck_after: str
    from_dest_text: str | None = None


def _extract_dest_text(raw: Any) -> str | None:
    """Extract clean destination text from source direction/destination strings.

    Returns None when empty or when the source carries no direction text (honest, blocked).
    """
    if raw is None:
        return None
    s = str(raw).strip()
    if not s:
        return None
    m = re.search(r"往\s*([^\s\|,;]+)", s)
    if m:
        val = m.group(1).strip()
        if val.endswith((")", "）")) and val.count("(") + val.count("（") < val.count(")") + val.count("）"):
            val = val[:-1].strip()
        return val or None
    return s if len(s) >= 2 else None


def _parse_cents(raw: Any) -> int | None:
    if raw is None:
        return None
    s = str(raw).strip().lstrip("$").replace(",", "")
    if not s:
        return None
    try:
        dec = Decimal(s)
    except InvalidOperation:
        return None
    if dec < 0:
        return None
    return int((dec * Decimal(100)).quantize(Decimal("1"), rounding=ROUND_HALF_UP))


def _iso_date_plus_days(iso_ts: str, days: int) -> str:
    try:
        dt = datetime.fromisoformat(iso_ts.replace("Z", "+00:00"))
    except ValueError:
        dt = datetime.now(timezone.utc)
    return (dt.date() + timedelta(days=days)).isoformat()


def _make_rule_id(
    *,
    source_id: str,
    scheme_id: str | None,
    from_op: str,
    from_route: str,
    from_bound: str | None,
    to_op: str,
    to_route: str,
    to_bound: str | None,
    interchange_name: str | None,
    discount_type: str,
    amount_cents: int | None,
    window_min: int,
) -> str:
    parts = [
        source_id,
        scheme_id or "",
        from_op,
        from_route,
        from_bound or "",
        to_op,
        to_route,
        to_bound or "",
        (interchange_name or "").strip(),
        discount_type,
        "" if amount_cents is None else str(amount_cents),
        str(window_min),
    ]
    digest = hashlib.sha256("|".join(parts).encode("utf-8")).hexdigest()[:20]
    return f"bbi:{digest}"


def _dedupe_key(r: BbiRule) -> tuple[str, str, str, str, str, str, str]:
    ic_key = (
        r.interchange_stop_uid
        or r.interchange_group_id
        or re.sub(r"\s+", "", (r.interchange_name or "").upper())
    )
    return (
        r.from_op.upper(),
        r.from_route.upper(),
        r.from_bound or "",
        r.to_op.upper(),
        r.to_route.upper(),
        r.to_bound or "",
        ic_key,
    )


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def load_bbi_exception_sources(register_path: Path) -> dict[str, dict[str, Any]]:
    entries = yaml.safe_load(register_path.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise ValueError("source_register.yaml must be a list")
    return {
        str(e["source_id"]): e
        for e in entries
        if e.get("licence_tier") == BBI_EXCEPTION_TIER
    }


def is_bbi_rule_expired(rule: BbiRule, today_utc: date | None = None) -> bool:
    """Fail-closed expiry check against recheck_after and effective_from/to."""
    today = today_utc or datetime.now(timezone.utc).date()
    try:
        recheck = date.fromisoformat(rule.recheck_after)
    except ValueError:
        return True
    if today > recheck:
        return True
    if rule.effective_from:
        try:
            if today < date.fromisoformat(rule.effective_from):
                return True
        except ValueError:
            return True
    if rule.effective_to:
        try:
            if today > date.fromisoformat(rule.effective_to):
                return True
        except ValueError:
            return True
    return False


# ---------------------------------------------------------------------------
# 1. KMB BBI parser (BBI_routeF1.js / BBI_routeB1.js)
# ---------------------------------------------------------------------------

def parse_kmb_discount(raw_text: str) -> tuple[str, int | None] | None:
    s = (raw_text or "").strip()
    if not s:
        return None
    # Strip trailing footnote markers and parenthetical remarks like "免費*" or "減 $4.2 (成人)".
    cleaned = re.sub(r"[*＊]+$", "", s).strip()
    cleaned_no_paren = re.sub(r"\s*[（(][^）)]*[）)]\s*$", "", cleaned).strip() or cleaned
    if (
        cleaned_no_paren in ("免費", "$0", "$0.0", "$0.00", "免費轉乘")
        or "次程免費" in cleaned_no_paren
        or "免費轉乘" in cleaned_no_paren
    ):
        return ("free", None)
    if "補差價" in cleaned_no_paren or "補回差價" in cleaned_no_paren:
        return ("pay_difference", None)
    m = re.fullmatch(r"減\s*\$([0-9]+(?:\.[0-9]+)?)", cleaned_no_paren)
    if m:
        cents = _parse_cents(m.group(1))
        return ("fixed_off", cents) if cents is not None else None
    m = re.fullmatch(r"兩程合共\s*\$([0-9]+(?:\.[0-9]+)?)", cleaned_no_paren)
    if m:
        cents = _parse_cents(m.group(1))
        return ("combined_cap", cents) if cents is not None else None
    m = re.fullmatch(r"(?:次程)?付\s*\$([0-9]+(?:\.[0-9]+)?)", cleaned_no_paren)
    if m:
        cents = _parse_cents(m.group(1))
        return ("second_cap", cents) if cents is not None else None
    m = re.fullmatch(r"回贈\s*\$([0-9]+(?:\.[0-9]+)?)", cleaned_no_paren)
    if m:
        cents = _parse_cents(m.group(1))
        return ("rebate", cents) if cents is not None else None
    return None


def parse_kmb_validity(raw_val: str | None) -> int | None:
    key = "" if raw_val is None else str(raw_val).strip()
    return KMB_VALIDITY_TO_MIN.get(key)


def _infer_kmb_operator(route_code: str) -> str:
    code = route_code.strip().upper()
    if re.match(r"^(A|E|NA|R|S)\d", code) and not code.startswith("S1"):
        return "LWB"
    return "KMB"


def parse_kmb_bbi(
    data: dict[str, Any],
    *,
    bound: str,
    source_id: str,
    source_url: str,
    fetched_at: str,
    rev_id: str | None = None,
) -> tuple[list[BbiRule], list[dict[str, Any]]]:
    """Parse KMB BBI_routeF1.js (bound='O') or BBI_routeB1.js (bound='I')."""
    rules: list[BbiRule] = []
    quarantine: list[dict[str, Any]] = []
    recheck_after = _iso_date_plus_days(fetched_at, DEFAULT_OPERATOR_RECHECK_DAYS)

    if not isinstance(data, dict):
        return [], [{"source_id": source_id, "reason": "invalid_root_type"}]

    for raw_from_route, obj in data.items():
        from_route = str(raw_from_route).strip().upper()
        if not from_route or not isinstance(obj, dict):
            quarantine.append({"source_id": source_id, "reason": "invalid_route_entry", "route": from_route})
            continue
        records = obj.get("Records")
        if not isinstance(records, list):
            continue
        # Extract first-leg destination from parent `bus_arr[0].dest` (KMB BBI_routeF1/B1 schema).
        parent_dest: str | None = None
        bus_arr = obj.get("bus_arr")
        if isinstance(bus_arr, list) and bus_arr and isinstance(bus_arr[0], dict):
            parent_dest = _extract_dest_text(
                bus_arr[0].get("dest") or bus_arr[0].get("dest_tc") or bus_arr[0].get("dest_zh")
            )
        from_op = _infer_kmb_operator(from_route)
        for rec in records:
            if not isinstance(rec, dict):
                quarantine.append({"source_id": source_id, "reason": "invalid_record", "from_route": from_route})
                continue
            to_route = str(rec.get("sec_routeno") or "").strip().upper()
            if not to_route:
                quarantine.append({"source_id": source_id, "reason": "missing_to_route", "from_route": from_route})
                continue
            raw_disc = str(rec.get("discount_max") or "").strip()
            parsed_disc = parse_kmb_discount(raw_disc)
            if parsed_disc is None:
                quarantine.append({
                    "source_id": source_id,
                    "reason": "unparseable_discount",
                    "from_route": from_route,
                    "to_route": to_route,
                    "raw": raw_disc,
                })
                continue
            window_min = parse_kmb_validity(rec.get("validity"))
            if window_min is None:
                quarantine.append({
                    "source_id": source_id,
                    "reason": "unparseable_validity",
                    "from_route": from_route,
                    "to_route": to_route,
                    "raw": str(rec.get("validity")),
                })
                continue
            raw_succ = str(rec.get("success_cnt") or "1").strip()
            try:
                max_succ = max(1, min(MAX_SUCCESSIVE_CAP, int(raw_succ)))
            except ValueError:
                max_succ = 1

            xchange = str(rec.get("xchange") or "").strip()
            if "任何能接駁" in xchange:
                match_method = "any_stop"
                ic_stop_code = None
            else:
                m_code = re.search(r"\(\s*([A-Z]{2}\d{3})\s*\)?\s*$", xchange.upper())
                if not m_code:
                    m_code = re.search(r"\(\s*([A-Z]{2}\d{3})\s*\)", xchange.upper())
                if m_code:
                    match_method = "exact_stop_code"
                    ic_stop_code = m_code.group(1)
                else:
                    match_method = "unresolved_name"
                    ic_stop_code = None

            d_type, amount_cents = parsed_disc
            to_op = _infer_kmb_operator(to_route)
            rid = _make_rule_id(
                source_id=source_id,
                scheme_id=f"KMB:{from_route}:{bound}",
                from_op=from_op,
                from_route=from_route,
                from_bound=bound,
                to_op=to_op,
                to_route=to_route,
                to_bound=None,
                interchange_name=xchange,
                discount_type=d_type,
                amount_cents=amount_cents,
                window_min=window_min,
            )
            rec_dest = _extract_dest_text(
                rec.get("dest_tc") or rec.get("dest_zh") or rec.get("direction") or rec.get("from_dest")
            )
            rules.append(
                BbiRule(
                    rule_id=rid,
                    scheme_id=f"KMB:{from_route}:{bound}",
                    from_op=from_op,
                    from_route=from_route,
                    from_bound=bound,
                    to_op=to_op,
                    to_route=to_route,
                    to_bound=None,
                    interchange_stop_uid=f"CODE:{ic_stop_code}" if ic_stop_code else None,
                    interchange_group_id=None,
                    interchange_name=xchange or None,
                    match_method=match_method,
                    window_min=window_min,
                    discount_type=d_type,
                    amount_cents=amount_cents,
                    discount_order="before_concession",
                    adult_octopus_only=1,
                    max_successive=max_succ,
                    source_id=source_id,
                    confidence="operator_web",
                    source_url=source_url,
                    rev_id=rev_id,
                    raw_discount_text=raw_disc,
                    fetched_at=fetched_at,
                    effective_from=None,
                    effective_to=None,
                    recheck_after=recheck_after,
                    from_dest_text=rec_dest or parent_dest,
                )
            )
    return rules, quarantine


# ---------------------------------------------------------------------------
# 2. CTB BBI parser (concessionApi/public/bbi/api/v1/scheme/{en,tc}/{id})
# ---------------------------------------------------------------------------

def parse_ctb_bbi(
    entries: list[dict[str, Any]],
    *,
    scheme_id: str,
    source_id: str,
    source_url: str,
    fetched_at: str,
    rev_id: str | None = None,
) -> tuple[list[BbiRule], list[dict[str, Any]]]:
    """Parse CTB BBI JSON array for a single scheme ID."""
    rules: list[BbiRule] = []
    quarantine: list[dict[str, Any]] = []
    recheck_after = _iso_date_plus_days(fetched_at, DEFAULT_OPERATOR_RECHECK_DAYS)

    if not isinstance(entries, list):
        return [], [{"source_id": source_id, "reason": "invalid_root_type", "scheme_id": scheme_id}]

    for rec in entries:
        if not isinstance(rec, dict):
            quarantine.append({"source_id": source_id, "reason": "invalid_record", "scheme_id": scheme_id})
            continue
        from_route = str(rec.get("firstRoute") or "").strip().upper()
        to_route = str(rec.get("secondRoute") or "").strip().upper()
        if not from_route or not to_route:
            quarantine.append({
                "source_id": source_id,
                "reason": "missing_route",
                "scheme_id": scheme_id,
                "from_route": from_route,
                "to_route": to_route,
            })
            continue

        raw_fp = str(rec.get("firstProvider") or "CTB").strip().upper()
        raw_tp = str(rec.get("secondProvider") or "CTB").strip().upper()
        from_op = CTB_PROVIDER_MAP.get(raw_fp, raw_fp)
        to_op = CTB_PROVIDER_MAP.get(raw_tp, raw_tp)

        from_bound = CTB_BOUND_MAP.get(str(rec.get("firstBound") or "").strip().upper())
        to_bound = CTB_BOUND_MAP.get(str(rec.get("secondBound") or "").strip().upper())

        raw_tl = str(rec.get("timeLimit") or "").strip()
        try:
            window_min = int(raw_tl)
        except ValueError:
            quarantine.append({
                "source_id": source_id,
                "reason": "unparseable_time_limit",
                "scheme_id": scheme_id,
                "from_route": from_route,
                "to_route": to_route,
                "raw": raw_tl,
            })
            continue
        if window_min <= 0:
            quarantine.append({
                "source_id": source_id,
                "reason": "non_positive_time_limit",
                "scheme_id": scheme_id,
                "raw": raw_tl,
            })
            continue

        code = str(rec.get("discount") or "").strip().upper()
        disc_obj = rec.get("discountAmount") if isinstance(rec.get("discountAmount"), dict) else {}
        tot_obj = rec.get("totalFare") if isinstance(rec.get("totalFare"), dict) else {}

        if code in ("FF", "L2"):
            d_type = "free"
            amount_cents = None
            raw_text = code
        elif code == "L1":
            d_type = "pay_difference"
            amount_cents = None
            raw_text = code
        elif code == "FR":
            amount_cents = _parse_cents(disc_obj.get("adult"))
            if amount_cents is None:
                quarantine.append({
                    "source_id": source_id,
                    "reason": "missing_discount_amount",
                    "scheme_id": scheme_id,
                    "code": code,
                    "from_route": from_route,
                    "to_route": to_route,
                })
                continue
            d_type = "fixed_off"
            raw_text = f"FR:{disc_obj.get('adult')}"
        elif code == "TF":
            amount_cents = _parse_cents(tot_obj.get("adult"))
            if amount_cents is None:
                quarantine.append({
                    "source_id": source_id,
                    "reason": "missing_total_fare",
                    "scheme_id": scheme_id,
                    "code": code,
                    "from_route": from_route,
                    "to_route": to_route,
                })
                continue
            d_type = "combined_cap"
            raw_text = f"TF:{tot_obj.get('adult')}"
        else:
            quarantine.append({
                "source_id": source_id,
                "reason": "unknown_ctb_discount_code",
                "scheme_id": scheme_id,
                "code": code,
                "from_route": from_route,
                "to_route": to_route,
            })
            continue

        disc_order = resolve_discount_order(
            from_op,
            to_op,
            explicit_order=rec.get("discountOrder"),
            note=str(rec.get("remark") or ""),
            source_kind="ctb",
        )
        if disc_order is None:
            quarantine.append({
                "source_id": source_id,
                "reason": "unknown_discount_order",
                "scheme_id": scheme_id,
                "from_op": from_op,
                "from_route": from_route,
                "to_op": to_op,
                "to_route": to_route,
                "raw": str(rec.get("discountOrder") or rec.get("remark") or ""),
            })
            continue

        stop_name = str(rec.get("stopName") or "").strip() or None
        rid = _make_rule_id(
            source_id=source_id,
            scheme_id=scheme_id,
            from_op=from_op,
            from_route=from_route,
            from_bound=from_bound,
            to_op=to_op,
            to_route=to_route,
            to_bound=to_bound,
            interchange_name=stop_name,
            discount_type=d_type,
            amount_cents=amount_cents,
            window_min=window_min,
        )
        rules.append(
            BbiRule(
                rule_id=rid,
                scheme_id=scheme_id,
                from_op=from_op,
                from_route=from_route,
                from_bound=from_bound,
                to_op=to_op,
                to_route=to_route,
                to_bound=to_bound,
                interchange_stop_uid=None,
                interchange_group_id=None,
                interchange_name=stop_name,
                match_method="unresolved_name" if stop_name else "any_stop",
                window_min=window_min,
                discount_type=d_type,
                amount_cents=amount_cents,
                discount_order=disc_order,
                adult_octopus_only=1,
                max_successive=1,
                source_id=source_id,
                confidence="operator_web",
                source_url=source_url,
                rev_id=rev_id,
                raw_discount_text=raw_text,
                fetched_at=fetched_at,
                effective_from=None,
                effective_to=None,
                recheck_after=recheck_after,
            )
        )
    return rules, quarantine


# ---------------------------------------------------------------------------
# 3. Fandom MediaWiki gap parser (CC BY-SA, community_wiki)
# ---------------------------------------------------------------------------

def _extract_single_route(cell: str) -> tuple[str, str] | None:
    """Extract a single (operator, route_code) from wiki cells like `{{CTB|1}}` or `{{HKGMB|4M}}`."""
    main = re.sub(r"（.*?）|\(.*?\)", "", cell).strip()
    matches = re.findall(r"\{\{\s*([A-Za-z_]+)\s*\|\s*([A-Za-z0-9]+)\s*\}\}", main)
    if len(matches) != 1:
        return None
    tmpl, rcode = matches[0]
    t_up = tmpl.upper()
    op = WIKI_OP_TEMPLATE_MAP.get(t_up)
    if op is None:
        return None
    rc_up = rcode.upper()
    prefix = WIKI_GMB_REGION_PREFIX.get(t_up)
    if prefix:
        rc_up = f"{prefix}{rc_up}"
    return (op, rc_up)


def _clean_wiki_text(cell: str) -> str:
    txt = re.sub(r"<!--.*?-->", "", cell, flags=re.S)
    txt = re.sub(r"\{\{\s*[Rr]ef\s*\|[^}]*\}\}", "", txt)
    txt = re.sub(r"<ref[^>]*>.*?</ref>", "", txt, flags=re.S | re.I)
    txt = re.sub(r"<ref[^/>]*/>", "", txt, flags=re.I)
    txt = re.sub(r"\[\[([^|\]]+\|)?([^\]]+)\]\]", r"\2", txt)
    txt = re.sub(r"\{\{\s*[Bb][Tt]\s*\|\s*([^}]+)\}\}", r"\1", txt)
    txt = re.sub(r"\{\{\s*[Ss]tn\s*\|\s*([^}|]+)(?:\|[^}]*)?\}\}", r"\1站", txt)
    txt = re.sub(r"'''?", "", txt)
    txt = re.sub(r"<[^>]+>", " ", txt)
    return re.sub(r"\s+", " ", txt).strip()


def _parse_wiki_window(cell: str) -> int | None:
    m = re.search(r"(\d+)\s*分鐘", cell)
    if not m:
        return None
    val = int(m.group(1))
    return val if val > 0 else None


def _strip_cell_attr(cell_raw: str) -> tuple[int, int, str]:
    """Return (rowspan, colspan, content) for a MediaWiki table cell."""
    rspan = 1
    cspan = 1
    if "|" in cell_raw and not cell_raw.lstrip().startswith(("[[", "{{", "'''[[", "'''{{")):
        attr, content = cell_raw.split("|", 1)
        if re.search(r"\b(rowspan|colspan|width|style|align|class)\s*=", attr, re.I):
            m_rs = re.search(r"rowspan\s*=\s*['\"]?(\d+)", attr, re.I)
            m_cs = re.search(r"colspan\s*=\s*['\"]?(\d+)", attr, re.I)
            if m_rs:
                rspan = max(1, int(m_rs.group(1)))
            if m_cs:
                cspan = max(1, int(m_cs.group(1)))
            return rspan, cspan, content.strip()
    return rspan, cspan, cell_raw.strip()


def _parse_mtr_interchange_table(
    tbl_body: str,
    *,
    page_title: str,
    rev_id: str,
    source_id: str,
    source_url: str,
    fetched_at: str,
    recheck_after: str,
    effective_from: str | None,
    effective_to: str | None,
) -> tuple[list[BbiRule], list[dict[str, Any]]]:
    """Parse live hkrail `港鐵轉乘優惠` MTR-centric tables (colspan=3 + rowspan)."""
    rules: list[BbiRule] = []
    quarantine: list[dict[str, Any]] = []
    rows = re.split(r"\n\|-[^\n]*\n", tbl_body)
    rowspans: dict[int, tuple[int, str]] = {}

    for row_text in rows:
        lines = [ln.strip() for ln in row_text.splitlines() if ln.strip() and not ln.strip().startswith("|-")]
        if not lines or all(ln.startswith("!") for ln in lines):
            continue
        raw_cells: list[str] = []
        for ln in lines:
            if ln.startswith("!"):
                continue
            if ln.startswith("|"):
                raw_cells.append(ln[1:].strip())
        if not raw_cells:
            continue

        cols: list[str] = []
        rc_idx = 0
        col_i = 0
        while col_i < 7:
            if col_i in rowspans:
                rem, val = rowspans[col_i]
                cols.append(val)
                if rem <= 1:
                    del rowspans[col_i]
                else:
                    rowspans[col_i] = (rem - 1, val)
                col_i += 1
                continue
            if rc_idx >= len(raw_cells):
                break
            rspan, cspan, cell_text = _strip_cell_attr(raw_cells[rc_idx])
            rc_idx += 1
            for offset in range(cspan):
                if col_i + offset >= 7:
                    break
                cols.append(cell_text)
                if rspan > 1:
                    rowspans[col_i + offset] = (rspan - 1, cell_text)
            col_i += cspan

        if len(cols) < 6:
            quarantine.append({
                "source_id": source_id,
                "reason": "short_wiki_row",
                "page": page_title,
                "raw": " | ".join(cols)[:120],
            })
            continue

        route_pair = _extract_single_route(cols[0])
        if route_pair is None:
            quarantine.append({
                "source_id": source_id,
                "reason": "unparseable_wiki_route",
                "page": page_title,
                "from_raw": cols[0][:60],
                "to_raw": "MTR",
            })
            continue

        op, rcode = route_pair
        station_clean = _clean_wiki_text(cols[4])
        disc_clean = _clean_wiki_text(cols[5])
        if "／" in disc_clean or "/" in disc_clean:
            quarantine.append({
                "source_id": source_id,
                "reason": "tiered_wiki_discount",
                "page": page_title,
                "route": f"{op}:{rcode}",
                "raw": disc_clean[:60],
            })
            continue
        disc_core = re.sub(r"（.*?）|\(.*?\)", "", disc_clean).strip()
        d_type = "fixed_off"
        amount_cents: int | None = None
        raw_disc_label = disc_clean
        if "免費" in disc_core:
            d_type = "free"
            amount_cents = None
            raw_disc_label = "免費轉乘"
        else:
            m_amt = re.fullmatch(r"(?:減\s*)?\$([0-9]+(?:\.[0-9]+)?)", disc_core)
            if not m_amt:
                quarantine.append({
                    "source_id": source_id,
                    "reason": "unparseable_discount",
                    "page": page_title,
                    "route": f"{op}:{rcode}",
                    "raw": disc_clean[:60],
                })
                continue
            amount_cents = _parse_cents(m_amt.group(1))
            if amount_cents is None:
                continue
            raw_disc_label = f"減 ${m_amt.group(1)}"

        disc_order = resolve_discount_order("MTR", op, source_kind="wiki")
        if disc_order is None:
            quarantine.append({
                "source_id": source_id,
                "reason": "unknown_discount_order",
                "page": page_title,
                "from_op": "MTR",
                "from_route": "*",
                "to_op": op,
                "to_route": rcode,
                "raw": disc_clean[:60],
            })
            continue

        # Handle multi-station interchange cells like `啟德站／宋皇臺站`
        stations = [s.strip() for s in re.split(r"[／/]", station_clean) if s.strip()]
        if not stations:
            stations = [""]
        for st_name in stations:
            for (f_op, f_r, t_op, t_r) in (
                ("MTR", "*", op, rcode),
                (op, rcode, "MTR", "*"),
            ):
                rid = _make_rule_id(
                    source_id=source_id,
                    scheme_id=f"WIKI:{page_title}",
                    from_op=f_op,
                    from_route=f_r,
                    from_bound=None,
                    to_op=t_op,
                    to_route=t_r,
                    to_bound=None,
                    interchange_name=st_name,
                    discount_type=d_type,
                    amount_cents=amount_cents,
                    window_min=60,
                )
                rules.append(
                    BbiRule(
                        rule_id=rid,
                        scheme_id=f"WIKI:{page_title}",
                        from_op=f_op,
                        from_route=f_r,
                        from_bound=None,
                        to_op=t_op,
                        to_route=t_r,
                        to_bound=None,
                        interchange_stop_uid=None,
                        interchange_group_id=None,
                        interchange_name=st_name or None,
                        match_method="unresolved_name" if st_name else "any_stop",
                        window_min=60,
                        discount_type=d_type,
                        amount_cents=amount_cents,
                        discount_order=disc_order,
                        adult_octopus_only=1,
                        max_successive=1,
                        source_id=source_id,
                        confidence="community_wiki",
                        source_url=source_url,
                        rev_id=rev_id,
                        raw_discount_text=raw_disc_label,
                        fetched_at=fetched_at,
                        effective_from=effective_from,
                        effective_to=effective_to,
                        recheck_after=recheck_after,
                    )
                )
    return rules, quarantine


def _parse_fandom_scheme_page(
    wikitext: str,
    *,
    page_title: str,
    rev_id: str,
    source_id: str,
    source_url: str,
    fetched_at: str,
    recheck_after: str,
    effective_from: str | None,
    effective_to: str | None,
) -> tuple[list[BbiRule], list[dict[str, Any]]] | None:
    """Parse live hkbus scheme pages (`九巴與香港電車轉乘優惠計劃`, `九巴與進智公交轉乘優惠計劃`)."""
    wt_clean = re.sub(r"<!--.*?-->", "", wikitext, flags=re.S)
    if page_title.strip() == "九巴與香港電車轉乘優惠計劃":
        bus_codes = sorted(set(re.findall(r"\{\{\s*(?:CHT|EHT|WHC|KMB)\s*\|\s*([A-Za-z0-9]+)\s*\}\}", wt_clean)))
        if not bus_codes:
            return None
        m_amt = re.search(r"車資折扣[，,]即\$([0-9]+(?:\.[0-9]+)?)", wt_clean)
        tram_cents = _parse_cents(m_amt.group(1)) if m_amt else 330
        rules: list[BbiRule] = []
        for raw_c in bus_codes:
            rc = raw_c.upper()
            # Bus -> Tram: free, 180 min; Tram -> Bus: fixed_off $3.3, 60 min (KMB-offered, JoyYou excluded).
            for f_op, f_r, t_op, t_r, d_type, amt, win, rtxt in (
                ("KMB", rc, "TRAM", "*", "free", None, 180, "免費 [joyyou_excluded]"),
                ("TRAM", "*", "KMB", rc, "fixed_off", tram_cents, 60, f"減 ${(tram_cents or 0)/100:.1f} [joyyou_excluded]"),
            ):
                rid = _make_rule_id(
                    source_id=source_id,
                    scheme_id=f"WIKI:{page_title}",
                    from_op=f_op,
                    from_route=f_r,
                    from_bound=None,
                    to_op=t_op,
                    to_route=t_r,
                    to_bound=None,
                    interchange_name=None,
                    discount_type=d_type,
                    amount_cents=amt,
                    window_min=win,
                )
                rules.append(
                    BbiRule(
                        rule_id=rid,
                        scheme_id=f"WIKI:{page_title}",
                        from_op=f_op,
                        from_route=f_r,
                        from_bound=None,
                        to_op=t_op,
                        to_route=t_r,
                        to_bound=None,
                        interchange_stop_uid=None,
                        interchange_group_id=None,
                        interchange_name=None,
                        match_method="any_stop",
                        window_min=win,
                        discount_type=d_type,
                        amount_cents=amt,
                        discount_order="before_concession",
                        adult_octopus_only=1,
                        max_successive=1,
                        source_id=source_id,
                        confidence="community_wiki",
                        source_url=source_url,
                        rev_id=rev_id,
                        raw_discount_text=rtxt,
                        fetched_at=fetched_at,
                        effective_from=effective_from,
                        effective_to=effective_to,
                        recheck_after=recheck_after,
                    )
                )
        return rules, []

    if page_title.strip() == "九巴與進智公交轉乘優惠計劃":
        tables = list(re.finditer(r"\{\|[^\n]*wikitable[^\n]*\n(.*?)\n\|\}", wt_clean, re.S))
        if len(tables) < 2:
            return None
        bus_codes = sorted(set(re.findall(r"\{\{\s*(?:CHT|EHT|WHC|KMB)\s*\|\s*([A-Za-z0-9]+)\s*\}\}", tables[0].group(1))))
        gmb_codes = sorted(set(f"HKI-{c.upper()}" for c in re.findall(r"\{\{\s*HKGMB\s*\|\s*([A-Za-z0-9]+)\s*\}\}", tables[1].group(1))))
        if not bus_codes or not gmb_codes:
            return None
        m_amt = re.search(r"可獲\$([0-9]+(?:\.[0-9]+)?)折扣", wt_clean)
        cents = _parse_cents(m_amt.group(1)) if m_amt else 100
        raw_txt = f"減 ${(cents or 0)/100:.1f} [joyyou_excluded]"
        rules = []
        for bc_raw in bus_codes:
            bc = bc_raw.upper()
            for gc in gmb_codes:
                for f_op, f_r, t_op, t_r in (("KMB", bc, "GMB", gc), ("GMB", gc, "KMB", bc)):
                    rid = _make_rule_id(
                        source_id=source_id,
                        scheme_id=f"WIKI:{page_title}",
                        from_op=f_op,
                        from_route=f_r,
                        from_bound=None,
                        to_op=t_op,
                        to_route=t_r,
                        to_bound=None,
                        interchange_name=None,
                        discount_type="fixed_off",
                        amount_cents=cents,
                        window_min=180,
                    )
                    rules.append(
                        BbiRule(
                            rule_id=rid,
                            scheme_id=f"WIKI:{page_title}",
                            from_op=f_op,
                            from_route=f_r,
                            from_bound=None,
                            to_op=t_op,
                            to_route=t_r,
                            to_bound=None,
                            interchange_stop_uid=None,
                            interchange_group_id=None,
                            interchange_name=None,
                            match_method="any_stop",
                            window_min=180,
                            discount_type="fixed_off",
                            amount_cents=cents,
                            discount_order="before_concession",
                            adult_octopus_only=1,
                            max_successive=1,
                            source_id=source_id,
                            confidence="community_wiki",
                            source_url=source_url,
                            rev_id=rev_id,
                            raw_discount_text=raw_txt,
                            fetched_at=fetched_at,
                            effective_from=effective_from,
                            effective_to=effective_to,
                            recheck_after=recheck_after,
                        )
                    )
        return rules, []
    return None


def parse_fandom_bbi_wikitext(
    wikitext: str,
    *,
    page_title: str,
    rev_id: str,
    source_id: str = "hkbus_fandom_bbi",
    source_url: str,
    fetched_at: str,
    effective_from: str | None = None,
    effective_to: str | None = None,
) -> tuple[list[BbiRule], list[dict[str, Any]]]:
    """Parse HK Bus / Rail Wiki BBI tables (7-col bus schema, hkrail MTR-centric tables,
    and hkbus cross-operator scheme pages). Any ambiguous/multi-route/unknown discount_order
    row is quarantined fail-closed (never guessed).
    """
    recheck_after = _iso_date_plus_days(fetched_at, DEFAULT_WIKI_RECHECK_DAYS)
    scheme_res = _parse_fandom_scheme_page(
        wikitext,
        page_title=page_title,
        rev_id=rev_id,
        source_id=source_id,
        source_url=source_url,
        fetched_at=fetched_at,
        recheck_after=recheck_after,
        effective_from=effective_from,
        effective_to=effective_to,
    )
    if scheme_res is not None:
        return scheme_res

    rules: list[BbiRule] = []
    quarantine: list[dict[str, Any]] = []

    for tbl_m in re.finditer(r"\{\|[^\n]*wikitable[^\n]*\n(.*?)\n\|\}", wikitext, re.S):
        tbl_body = tbl_m.group(1)
        if ("指定轉車站" in tbl_body and "成人可享每程優惠" in tbl_body) and (
            "小巴路綫" in tbl_body
            or "巴士路綫" in tbl_body
            or "小巴路線" in tbl_body
            or "巴士路線" in tbl_body
        ):
            r_sub, q_sub = _parse_mtr_interchange_table(
                tbl_body,
                page_title=page_title,
                rev_id=rev_id,
                source_id=source_id,
                source_url=source_url,
                fetched_at=fetched_at,
                recheck_after=recheck_after,
                effective_from=effective_from,
                effective_to=effective_to,
            )
            rules.extend(r_sub)
            quarantine.extend(q_sub)
            continue

        rows = re.split(r"\n\|-[^\n]*\n", tbl_body)
        rowspans: dict[int, tuple[int, str]] = {}
        for row_text in rows:
            lines = [ln.strip() for ln in row_text.splitlines() if ln.strip()]
            if not lines or all(ln.startswith("!") for ln in lines):
                continue
            raw_cells: list[str] = []
            for ln in lines:
                if ln.startswith("!"):
                    continue
                if ln.startswith("|"):
                    raw_cells.append(ln[1:].strip())
            if not raw_cells:
                continue

            # Expand rowspans into 7-col grid.
            cols: list[str] = []
            rc_idx = 0
            for col_i in range(7):
                if col_i in rowspans:
                    rem, val = rowspans[col_i]
                    cols.append(val)
                    if rem <= 1:
                        del rowspans[col_i]
                    else:
                        rowspans[col_i] = (rem - 1, val)
                    continue
                if rc_idx >= len(raw_cells):
                    break
                rspan, _cspan, cell_text = _strip_cell_attr(raw_cells[rc_idx])
                rc_idx += 1
                cols.append(cell_text)
                if rspan > 1:
                    rowspans[col_i] = (rspan - 1, cell_text)

            if len(cols) < 6:
                quarantine.append({
                    "source_id": source_id,
                    "reason": "short_wiki_row",
                    "page": page_title,
                    "raw": " | ".join(cols)[:120],
                })
                continue

            # Expected 7 cols: [target, first_route, interchange, second_route, discount, window, note]
            first_pair = _extract_single_route(cols[1])
            second_pair = _extract_single_route(cols[3])
            if first_pair is None or second_pair is None:
                quarantine.append({
                    "source_id": source_id,
                    "reason": "unparseable_wiki_route",
                    "page": page_title,
                    "from_raw": cols[1][:60],
                    "to_raw": cols[3][:60],
                })
                continue

            raw_disc = _clean_wiki_text(cols[4])
            parsed_disc = parse_kmb_discount(raw_disc)
            if parsed_disc is None:
                quarantine.append({
                    "source_id": source_id,
                    "reason": "unparseable_discount",
                    "page": page_title,
                    "raw": raw_disc[:80],
                })
                continue

            window_min = _parse_wiki_window(cols[5])
            if window_min is None:
                quarantine.append({
                    "source_id": source_id,
                    "reason": "unparseable_window",
                    "page": page_title,
                    "raw": cols[5][:40],
                })
                continue

            from_op, from_route = first_pair
            to_op, to_route = second_pair
            note_text = _clean_wiki_text(cols[6]) if len(cols) >= 7 else ""
            disc_order = resolve_discount_order(
                from_op,
                to_op,
                note=note_text,
                source_kind="wiki",
            )
            if disc_order is None:
                quarantine.append({
                    "source_id": source_id,
                    "reason": "unknown_discount_order",
                    "page": page_title,
                    "from_op": from_op,
                    "from_route": from_route,
                    "to_op": to_op,
                    "to_route": to_route,
                    "raw": note_text[:80],
                })
                continue

            ic_name = _clean_wiki_text(cols[2]) or None
            d_type, amount_cents = parsed_disc
            raw_disc_audit = raw_disc
            if (
                ("樂悠" in note_text or "joyyou" in note_text.lower())
                and ("不適用" in note_text or "excluded" in note_text.lower())
            ):
                raw_disc_audit = f"{raw_disc} [joyyou_excluded]"

            rid = _make_rule_id(
                source_id=source_id,
                scheme_id=f"WIKI:{page_title}",
                from_op=from_op,
                from_route=from_route,
                from_bound=None,
                to_op=to_op,
                to_route=to_route,
                to_bound=None,
                interchange_name=ic_name,
                discount_type=d_type,
                amount_cents=amount_cents,
                window_min=window_min,
            )
            rules.append(
                BbiRule(
                    rule_id=rid,
                    scheme_id=f"WIKI:{page_title}",
                    from_op=from_op,
                    from_route=from_route,
                    from_bound=None,
                    to_op=to_op,
                    to_route=to_route,
                    to_bound=None,
                    interchange_stop_uid=None,
                    interchange_group_id=None,
                    interchange_name=ic_name,
                    match_method="unresolved_name" if ic_name else "any_stop",
                    window_min=window_min,
                    discount_type=d_type,
                    amount_cents=amount_cents,
                    discount_order=disc_order,
                    adult_octopus_only=1,
                    max_successive=1,
                    source_id=source_id,
                    confidence="community_wiki",
                    source_url=source_url,
                    rev_id=rev_id,
                    raw_discount_text=raw_disc_audit,
                    fetched_at=fetched_at,
                    effective_from=effective_from,
                    effective_to=effective_to,
                    recheck_after=recheck_after,
                    from_dest_text=_extract_dest_text(_clean_wiki_text(cols[1])),
                )
            )
    return rules, quarantine


# ---------------------------------------------------------------------------
# 4. Precedence, dedupe, resolution & SQLite loader
# ---------------------------------------------------------------------------

def merge_and_dedupe_bbi_rules(rules: list[BbiRule]) -> tuple[list[BbiRule], int, int]:
    """Dedupe rules with `operator_web` ALWAYS overriding `community_wiki`."""
    best: dict[tuple[str, str, str, str, str, str, str], BbiRule] = {}
    deduped = 0
    overrides = 0
    for r in rules:
        key = _dedupe_key(r)
        prev = best.get(key)
        if prev is None:
            best[key] = r
            continue
        prev_rank = CONFIDENCE_RANK.get(prev.confidence, 0)
        curr_rank = CONFIDENCE_RANK.get(r.confidence, 0)
        if curr_rank > prev_rank:
            best[key] = r
            overrides += 1
            deduped += 1
        elif curr_rank < prev_rank:
            overrides += 1
            deduped += 1
        else:
            # Same confidence tie: deterministic rule_id ordering
            if r.rule_id < prev.rule_id:
                best[key] = r
            deduped += 1
    out = sorted(best.values(), key=lambda x: x.rule_id)
    return out, deduped, overrides


def _norm_name(s: str | None) -> str:
    if not s:
        return ""
    return re.sub(r"[\s,、\-()（）]", "", s.strip().upper())


def _norm_stop_name(s: str | None) -> str:
    if not s:
        return ""
    out = s.strip().upper().replace("邨", "村")
    # Strip KMB/CTB bay codes like (B1), (A2), (C3) before matching stop names.
    out = re.sub(r"[\(（]\s*[A-Z]{1,2}\d{1,3}\s*[\)）]", "", out)
    out = out.replace("巴士總站", "").replace("總站", "").replace("轉車站", "").replace("站", "")
    out = re.sub(r"[\s,、\-–—·\.。()（）\[\]]", "", out)
    # Canonical HK tunnel / interchange shorthands used in KMB BBI JSON vs official stop API names.
    shorthands = {
        "西隧": "西區海底隧道",
        "東隧": "東區海底隧道",
        "紅隧": "紅磡海底隧道",
        "城隧": "城門隧道",
        "屯轉": "屯門公路",
        "大欖": "大欖隧道",
        "大老山": "大老山隧道",
        "青沙": "青沙公路",
        "獅隧": "獅子山隧道",
        "將隧": "將軍澳隧道",
    }
    return shorthands.get(out, out)


def _extract_kmb_legacy_code_and_name(raw_name: str) -> tuple[str | None, str]:
    m = re.search(r"\(\s*([A-Z]{2}\d{3})\s*\)?\s*$", raw_name.upper())
    if not m:
        m = re.search(r"\(\s*([A-Z]{2}\d{3})\s*\)", raw_name.upper())
    code = m.group(1) if m else None
    clean = re.sub(r"\(\s*[A-Z]{2}\d{3}\s*\)?", "", raw_name, flags=re.I).strip()
    clean = re.sub(r"\s*[\(（]\s*[A-Z]\d{1,2}\s*[\)）]", "", clean).strip()
    return code, clean


def resolve_bbi_rules_against_db(
    conn: sqlite3.Connection,
    rules: list[BbiRule],
    *,
    direction_alias_seed: dict[str, Any] | None = None,
) -> tuple[list[BbiRule], dict[str, int]]:
    """Resolve interchange_stop_uid / group_id deterministically and measure resolution rates.

    Pass 0: load T26 BBI direction-alias seed (when available) and resolve non-ambiguous
            direction keys BEFORE stop matching (ambiguous/bare/agnostic keys NEVER match alone).
    Pass 1: exact stop_code, joint-op aware route+bound stop name match (collapsing multi-bay
            hits when all share exactly 1 physical_stop_group), collecting votes for KMB legacy
            5-char codes (e.g. YT562, KC714).
    Pass 2: apply unambiguous legacy_code -> stop_uid map (100% consensus or >=85% w/ >=3 votes),
            then exact global name / stop_group fallback. Ambiguous stays unresolved (never guessed).
    """
    from collections import defaultdict

    seed_idx = direction_alias_seed
    if seed_idx is None and DEFAULT_DIRECTION_ALIAS_SEED_PATH.is_file():
        seed_idx = load_direction_alias_seed(DEFAULT_DIRECTION_ALIAS_SEED_PATH)
    direction_seed_resolved = 0
    direction_seed_blocked = 0
    direction_bound_inferred = 0

    # Index route dest_zh -> bound so resolved std_key destination can infer O/I bound.
    route_dest_to_bound: dict[tuple[str, str], dict[str, str]] = defaultdict(dict)
    for op, rc, bound, dest_zh in conn.execute(
        "SELECT operator, route_code, bound, dest_zh FROM route WHERE bound IN ('O', 'I')"
    ):
        op_u = str(op or "").upper()
        rc_u = str(rc or "").upper()
        b_u = str(bound or "").upper()
        nd = _norm_stop_name(dest_zh or "")
        if not nd:
            continue
        ops = [p.strip() for p in op_u.split("+")] if "+" in op_u else [op_u]
        for o in ops:
            route_dest_to_bound[(o, rc_u)][nd] = b_u

    # Pass 0: resolve canonical std_key from actual destination text (NEVER from O/I bound)
    # and consume resolved std_dest to infer missing from_bound for Pass 1 stop matching.
    effective_bounds: list[str] = []
    for r in rules:
        eff_b = (r.from_bound or "").strip().upper()
        dest_txt = (r.from_dest_text or "").strip()
        if seed_idx is not None:
            raw_key = f"|{r.from_route}@{dest_txt}|" if dest_txt else f"|{r.from_route}|"
            if not dest_txt or raw_key in seed_idx.get("blocked_keys", ()):
                direction_seed_blocked += 1
            else:
                std_key = resolve_direction_std_key(seed_idx, raw_key)
                if std_key is not None:
                    direction_seed_resolved += 1
                    parts = std_key.split("|", 2)
                    if len(parts) == 3:
                        std_dest = _norm_stop_name(parts[2].lstrip("往"))
                        if not eff_b and std_dest:
                            inferred = route_dest_to_bound.get(
                                (r.from_op.upper(), r.from_route.upper()), {}
                            ).get(std_dest)
                            if inferred:
                                eff_b = inferred
                                direction_bound_inferred += 1
        effective_bounds.append(eff_b)

    route_codes: set[tuple[str, str]] = set()
    for op, rcode in conn.execute("SELECT operator, route_code FROM route"):
        op_u = str(op or "").upper()
        rc_u = str(rcode or "").upper()
        route_codes.add((op_u, rc_u))
        if "+" in op_u:
            for part in op_u.split("+"):
                route_codes.add((part.strip(), rc_u))

    stops_by_code: dict[str, str] = {}
    stops_by_name_zh: dict[str, str] = {}
    stops_by_name_en: dict[str, str] = {}
    for stop_uid, stop_code, name_zh, name_en in conn.execute(
        "SELECT stop_uid, stop_code, name_zh, name_en FROM stop"
    ):
        su = str(stop_uid)
        sc = str(stop_code or "").strip().upper()
        if sc:
            stops_by_code[sc] = su
        nzh = _norm_name(name_zh)
        if nzh and nzh not in stops_by_name_zh:
            stops_by_name_zh[nzh] = su
        nen = _norm_name(name_en)
        if nen and nen not in stops_by_name_en:
            stops_by_name_en[nen] = su

    stop_to_groups: dict[str, set[str]] = defaultdict(set)
    for gid, su in conn.execute("SELECT group_id, stop_uid FROM physical_stop_group"):
        stop_to_groups[str(su)].add(str(gid))

    groups_by_name: dict[str, str] = {}
    for gid, gzh, gen in conn.execute("SELECT group_id, name_zh, name_en FROM stop_group"):
        if gzh:
            groups_by_name[_norm_name(gzh)] = str(gid)
            groups_by_name[_norm_stop_name(gzh)] = str(gid)
        if gen:
            groups_by_name[_norm_name(gen)] = str(gid)

    stop_coords_map: dict[str, tuple[float, float]] = {}
    for su_c, lat_c, lon_c in conn.execute("SELECT stop_uid, lat, lon FROM stop WHERE lat IS NOT NULL AND lon IS NOT NULL"):
        stop_coords_map[str(su_c)] = (float(lat_c), float(lon_c))

    # Index route_stop poles by (op, route_code, bound), expanding joint-op routes.
    route_stops_idx: dict[tuple[str, str, str], list[tuple[str, str, str]]] = defaultdict(list)
    for op, rc, bound, su, nzh, nen in conn.execute(
        """
        SELECT r.operator, r.route_code, r.bound, s.stop_uid, s.name_zh, s.name_en
        FROM route r
        JOIN route_stop rs ON rs.route_uid = r.route_uid
        JOIN stop s ON s.stop_uid = rs.stop_uid
        WHERE r.operator IN (
            'KMB', 'LWB', 'CTB', 'KMB+CTB', 'LWB+CTB', 'MTR', 'GMB',
            'NLB', 'LRT', 'MTR_BUS', 'TRAM', 'AEL', 'LRTFeeder'
        )
        """
    ):
        op_u = str(op or "").upper()
        rc_u = str(rc or "").upper()
        b_u = str(bound or "").upper()
        entry = (str(su), _norm_stop_name(nzh), _norm_name(nen))
        ops = [p.strip() for p in op_u.split("+")] if "+" in op_u else [op_u]
        for o in ops:
            route_stops_idx[(o, rc_u, b_u)].append(entry)
            route_stops_idx[(o, rc_u, "")].append(entry)

    def _hits_within_hub_radius(uids: set[str], max_m: float = 450.0) -> bool:
        pts = [stop_coords_map[u] for u in uids if u in stop_coords_map]
        if len(pts) < 2:
            return False
        for i in range(len(pts)):
            for j in range(i + 1, len(pts)):
                dlat = (pts[i][0] - pts[j][0]) * 111320.0
                dlon = (pts[i][1] - pts[j][1]) * 102900.0
                if (dlat * dlat + dlon * dlon) ** 0.5 > max_m:
                    return False
        return True

    def _match_route_poles(
        r: BbiRule, clean_name: str, eff_bound: str | None = None
    ) -> tuple[str | None, str | None, str | None]:
        """Return (stop_uid, group_id, match_method) or (None, None, None)."""
        bound_key = (eff_bound if eff_bound is not None else (r.from_bound or "")).upper()
        rs_from = route_stops_idx.get((r.from_op.upper(), r.from_route.upper(), bound_key))
        if not rs_from:
            rs_from = route_stops_idx.get((r.from_op.upper(), r.from_route.upper(), ""))
        to_bound_key = (r.to_bound or "").upper()
        rs_to = (
            route_stops_idx.get((r.to_op.upper(), r.to_route.upper(), to_bound_key))
            or route_stops_idx.get((r.to_op.upper(), r.to_route.upper(), ""))
            if r.to_route != "*"
            else None
        )
        if not rs_from and not rs_to:
            return None, None, None
        n_full = _norm_stop_name(clean_name)
        parts = [_norm_stop_name(p) for p in re.split(r"\s*[-–—]\s*", clean_name) if p.strip()]
        n_sub = parts[-1] if len(parts) >= 2 and len(parts[-1]) >= 2 else ""
        n_en = _norm_name(clean_name)

        def _collect_hits(stops_list: list[tuple[str, str, str]] | None) -> set[str]:
            if not stops_list:
                return set()
            found: set[str] = set()
            for su, s_zh, s_en in stops_list:
                if n_full and s_zh and (n_full == s_zh or n_full in s_zh or s_zh in n_full):
                    found.add(su)
                elif n_sub and s_zh and (n_sub == s_zh or n_sub in s_zh):
                    found.add(su)
                elif n_en and s_en and len(n_en) >= 4 and (n_en == s_en or n_en in s_en):
                    found.add(su)
            return found

        hits = _collect_hits(rs_from)
        if not hits:
            # Many KMB BBI entries name the leg-2 boarding stop (e.g. 荃灣富華街 for 49X->39M).
            hits = _collect_hits(rs_to)
        if len(hits) == 1:
            return next(iter(hits)), None, "route_name_match"
        if len(hits) > 1:
            if all(stop_to_groups.get(su) for su in hits):
                common = set.intersection(*(stop_to_groups[su] for su in hits))
                if len(common) == 1:
                    return None, next(iter(common)), "stop_group"
            # Multi-bay interchange hub (e.g. Shing Mun Tunnels B1/B2/A1) when direction bound is known.
            if bound_key and _hits_within_hub_radius(hits, max_m=450.0):
                grp_counts: Counter[str] = Counter()
                for su in hits:
                    for g in stop_to_groups.get(su, ()):
                        grp_counts[g] += 1
                if grp_counts:
                    best_gid = sorted(grp_counts.items(), key=lambda x: (-x[1], x[0]))[0][0]
                    return None, best_gid, "stop_group"
                return sorted(hits)[0], None, "route_name_match"
        return None, None, None

    # Pass 1: collect direct deterministic matches + legacy-code consensus votes.
    pass1_results: list[tuple[str | None, str | None, str | None, str | None]] = []
    code_votes: dict[str, Counter[str]] = defaultdict(Counter)
    for r, eff_b in zip(rules, effective_bounds):
        if r.match_method == "any_stop":
            pass1_results.append((None, None, "any_stop", None))
            continue
        if r.match_method == "exact_stop_code" and r.interchange_stop_uid and r.interchange_stop_uid.startswith("CODE:"):
            raw_code = r.interchange_stop_uid[5:]
            mapped = stops_by_code.get(raw_code)
            if mapped:
                pass1_results.append((mapped, None, "exact_stop_code", raw_code))
                continue
            _, clean_name = _extract_kmb_legacy_code_and_name(r.interchange_name or "")
            su, gid, mm = _match_route_poles(r, clean_name, eff_bound=eff_b) if clean_name else (None, None, None)
            if mm == "route_name_match" and su:
                code_votes[raw_code][su] += 1
            pass1_results.append((su, gid, mm, raw_code))
            continue
        if r.match_method == "unresolved_name" and r.interchange_name:
            lcode, clean_name = _extract_kmb_legacy_code_and_name(r.interchange_name)
            su, gid, mm = _match_route_poles(r, clean_name, eff_bound=eff_b)
            if mm == "route_name_match" and su and lcode:
                code_votes[lcode][su] += 1
            pass1_results.append((su, gid, mm, lcode))
            continue
        pass1_results.append((r.interchange_stop_uid, r.interchange_group_id, r.match_method, None))

    # Build strict unambiguous legacy_code -> stop_uid map.
    unambig_legacy_map: dict[str, str] = {}
    for code, cnt in code_votes.items():
        if len(cnt) == 1:
            unambig_legacy_map[code] = next(iter(cnt))
        else:
            top, top_n = cnt.most_common(1)[0]
            total_n = sum(cnt.values())
            if top_n >= 3 and (top_n / total_n) >= 0.85:
                unambig_legacy_map[code] = top

    resolved: list[BbiRule] = []
    route_ok = 0
    stop_ok = 0
    for r, (p_su, p_gid, p_mm, lcode) in zip(rules, pass1_results):
        from_ok = r.from_route == "*" or (r.from_op.upper(), r.from_route.upper()) in route_codes
        to_ok = r.to_route == "*" or (r.to_op.upper(), r.to_route.upper()) in route_codes
        if from_ok and to_ok:
            route_ok += 1

        stop_uid = p_su
        group_id = p_gid
        method = p_mm or "unresolved_name"

        if stop_uid or group_id or method == "any_stop":
            stop_ok += 1
        elif lcode and lcode in unambig_legacy_map:
            stop_uid = unambig_legacy_map[lcode]
            method = "legacy_code_map"
            stop_ok += 1
        elif r.interchange_name:
            _, clean_name = _extract_kmb_legacy_code_and_name(r.interchange_name)
            norm_raw = _norm_name(clean_name)
            norm_st = _norm_stop_name(clean_name)
            if norm_raw in stops_by_name_zh:
                stop_uid = stops_by_name_zh[norm_raw]
                method = "name_match"
                stop_ok += 1
            elif norm_raw in stops_by_name_en:
                stop_uid = stops_by_name_en[norm_raw]
                method = "name_match"
                stop_ok += 1
            elif norm_raw in groups_by_name:
                group_id = groups_by_name[norm_raw]
                method = "stop_group"
                stop_ok += 1
            elif norm_st in groups_by_name:
                group_id = groups_by_name[norm_st]
                method = "stop_group"
                stop_ok += 1
            else:
                stop_uid = None
                method = "unresolved_name"
        else:
            stop_uid = None
            method = "unresolved_name"

        # Drop redundant raw interchange_name once resolved (saves ~3 MB in live v3 SQLite).
        kept_name = r.interchange_name if method == "unresolved_name" else None
        resolved.append(
            BbiRule(
                **{
                    **r.__dict__,
                    "interchange_stop_uid": stop_uid,
                    "interchange_group_id": group_id,
                    "interchange_name": kept_name,
                    "match_method": method,
                }
            )
        )

    return resolved, {
        "route_resolved_count": route_ok,
        "stop_resolved_count": stop_ok,
        "legacy_codes_mapped": len(unambig_legacy_map),
        "legacy_codes_ambiguous": len(code_votes) - len(unambig_legacy_map),
        "direction_seed_resolved": direction_seed_resolved,
        "direction_seed_blocked": direction_seed_blocked,
        "direction_bound_inferred": direction_bound_inferred,
    }


def _record_bbi_provenance(
    conn: sqlite3.Connection,
    meta: dict[str, Any],
    *,
    fetched_at: str,
    raw_sha256: str,
) -> None:
    conn.execute(
        """
        INSERT OR REPLACE INTO source_provenance
            (source_id, operator, licence_tier, licence_url, checked_at, fetched_at, raw_sha256)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        (
            str(meta["source_id"]),
            str(meta.get("operator") or ""),
            BBI_EXCEPTION_TIER,
            meta.get("licence_url"),
            meta.get("checked_at"),
            fetched_at,
            raw_sha256,
        ),
    )


def load_bbi_to_sqlite(
    conn: sqlite3.Connection,
    *,
    bbi_dir: Path,
    register_path: Path,
    fetched_at: str | None = None,
) -> dict[str, Any]:
    """Load BBI rules from fixture/snapshot directory into isolated `bbi_rule` table.

    Non-blocking: errors on individual sources mark `degraded=True` and NEVER raise
    so core Tier-A publishing cannot be blocked by BBI endpoint changes/outages.
    """
    ts = fetched_at or datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    exc_sources = load_bbi_exception_sources(register_path)

    all_rules: list[BbiRule] = []
    all_quarantine: list[dict[str, Any]] = []
    by_source: dict[str, dict[str, Any]] = {}
    degraded = False

    def _safe_load_json(path: Path) -> Any:
        return json.loads(path.read_text(encoding="utf-8-sig"))

    # KMB F1 / B1
    for fname, sid, bound in (
        ("kmb_bbi_f1_sample.json", "kmb_bbi_f1", "O"),
        ("kmb_bbi_f1.json", "kmb_bbi_f1", "O"),
        ("kmb_bbi_b1_sample.json", "kmb_bbi_b1", "I"),
        ("kmb_bbi_b1.json", "kmb_bbi_b1", "I"),
    ):
        fp = bbi_dir / fname
        if not fp.exists() or sid in by_source:
            continue
        meta = exc_sources.get(sid)
        if not meta:
            degraded = True
            by_source[sid] = {"error": "not_registered_bbi_exception", "parsed": 0, "quarantined": 0}
            continue
        try:
            raw = _safe_load_json(fp)
            rs, qs = parse_kmb_bbi(
                raw,
                bound=bound,
                source_id=sid,
                source_url=str(meta["url"]),
                fetched_at=ts,
            )
            all_rules.extend(rs)
            all_quarantine.extend(qs)
            _record_bbi_provenance(conn, meta, fetched_at=ts, raw_sha256=_sha256_file(fp))
            denom = len(rs) + len(qs)
            by_source[sid] = {
                "parsed": len(rs),
                "quarantined": len(qs),
                "parse_rate": round(len(rs) / denom, 4) if denom else 0.0,
            }
        except Exception as exc:
            degraded = True
            by_source[sid] = {"error": str(exc)[:200], "parsed": 0, "quarantined": 0}

    # CTB EN sample / snapshot (expects {"scheme_id": "...", "entries": [...]})
    for fname in ("ctb_bbi_en_sample.json", "ctb_bbi_en.json"):
        fp = bbi_dir / fname
        sid = "ctb_bbi_en"
        if not fp.exists() or sid in by_source:
            continue
        meta = exc_sources.get(sid)
        if not meta:
            degraded = True
            by_source[sid] = {"error": "not_registered_bbi_exception", "parsed": 0, "quarantined": 0}
            continue
        try:
            raw = _safe_load_json(fp)
            schemes = raw if isinstance(raw, list) else [raw]
            src_rules: list[BbiRule] = []
            src_q: list[dict[str, Any]] = []
            for sch in schemes:
                if not isinstance(sch, dict):
                    continue
                sc_id = str(sch.get("scheme_id") or "CTB:unknown")
                ents = sch.get("entries") or []
                rs, qs = parse_ctb_bbi(
                    ents,
                    scheme_id=sc_id,
                    source_id=sid,
                    source_url=str(meta["url"]).replace("{scheme_id}", sc_id.split(":")[-1]),
                    fetched_at=ts,
                )
                src_rules.extend(rs)
                src_q.extend(qs)
            all_rules.extend(src_rules)
            all_quarantine.extend(src_q)
            _record_bbi_provenance(conn, meta, fetched_at=ts, raw_sha256=_sha256_file(fp))
            denom = len(src_rules) + len(src_q)
            by_source[sid] = {
                "parsed": len(src_rules),
                "quarantined": len(src_q),
                "parse_rate": round(len(src_rules) / denom, 4) if denom else 0.0,
            }
        except Exception as exc:
            degraded = True
            by_source[sid] = {"error": str(exc)[:200], "parsed": 0, "quarantined": 0}

    # Fandom MediaWiki JSON samples / snapshots (secondary CC BY-SA gap-fillers)
    for fname, sid in (
        ("fandom_bbi_sample.json", "hkbus_fandom_bbi"),
        ("fandom_bbi.json", "hkbus_fandom_bbi"),
        ("hkrail_fandom_bbi_sample.json", "hkrail_fandom_bbi"),
        ("hkrail_fandom_bbi.json", "hkrail_fandom_bbi"),
    ):
        fp = bbi_dir / fname
        if not fp.exists() or sid in by_source:
            continue
        meta = exc_sources.get(sid)
        if not meta:
            degraded = True
            by_source[sid] = {"error": "not_registered_bbi_exception", "parsed": 0, "quarantined": 0}
            continue
        try:
            raw = _safe_load_json(fp)
            pages = raw.get("pages") if isinstance(raw, dict) else []
            src_rules = []
            src_q = []
            for pg in pages or []:
                if not isinstance(pg, dict):
                    continue
                title = str(pg.get("title") or "")
                rev_id = str(pg.get("revid") or "")
                wikitext = str(pg.get("wikitext") or "")
                rs, qs = parse_fandom_bbi_wikitext(
                    wikitext,
                    page_title=title,
                    rev_id=rev_id,
                    source_id=sid,
                    source_url=str(pg.get("url") or meta["url"]),
                    fetched_at=ts,
                    effective_from=pg.get("effective_from"),
                    effective_to=pg.get("effective_to"),
                )
                src_rules.extend(rs)
                src_q.extend(qs)
            all_rules.extend(src_rules)
            all_quarantine.extend(src_q)
            _record_bbi_provenance(conn, meta, fetched_at=ts, raw_sha256=_sha256_file(fp))
            denom = len(src_rules) + len(src_q)
            by_source[sid] = {
                "parsed": len(src_rules),
                "quarantined": len(src_q),
                "parse_rate": round(len(src_rules) / denom, 4) if denom else 0.0,
            }
        except Exception as exc:
            degraded = True
            by_source[sid] = {"error": str(exc)[:200], "parsed": 0, "quarantined": 0}

    # Supplement: Shing Mun Tunnels (城門隧道轉車站) Tsuen Wan-bound closed paid-area free
    # interchange network (e.g. 48X -> 49X free 2nd leg). KMB's Octopus-only BBI_routeF1.js
    # omits closed-area physical free interchanges; add missing pairs only for routes present
    # in the DB that actually stop at 城門隧道轉車站.
    if "kmb_bbi_f1" in by_source and "kmb_bbi_f1" in exc_sources:
        smt_meta = exc_sources.get("hkbus_fandom_bbi") or exc_sources["kmb_bbi_f1"]
        smt_src_id = "hkbus_fandom_bbi" if "hkbus_fandom_bbi" in exc_sources else "kmb_bbi_f1"
        smt_conf = "community_wiki" if smt_src_id == "hkbus_fandom_bbi" else "operator_web"
        smt_url = (
            "https://hkbus.fandom.com/wiki/%E5%9F%8E%E9%96%80%E9%9A%A7%E9%81%93%E8%BD%89%E8%BB%8A%E7%AB%99"
            if smt_src_id == "hkbus_fandom_bbi"
            else str(smt_meta["url"])
        )
        smt_recheck = _iso_date_plus_days(ts, DEFAULT_WIKI_RECHECK_DAYS if smt_conf == "community_wiki" else DEFAULT_OPERATOR_RECHECK_DAYS)
        # Core KMB routes serving Shing Mun Tunnels Tsuen Wan / Kwai Chung bound (free 2nd leg in paid area).
        smt_core_routes = {
            "40X", "40P", "43X", "43P", "46X", "46P", "46S",
            "47X", "47A", "48X", "48P", "49X", "49P",
            "73X", "73P", "263", "269D", "278X", "278A", "278P",
        }
        # Find active KMB routes in DB that physically stop at 城門隧道轉車站.
        smt_active_by_bound: dict[str, set[str]] = {"O": set(), "I": set()}
        for rc_r, b_r, dest_r in conn.execute(
            """
            SELECT DISTINCT r.route_code, r.bound, r.dest_zh
            FROM route r
            JOIN route_stop rs ON rs.route_uid = r.route_uid
            JOIN stop s ON s.stop_uid = rs.stop_uid
            WHERE r.active = 1 AND r.operator = 'KMB'
              AND r.bound IN ('O', 'I')
              AND s.name_zh LIKE '%城門隧道%'
            """
        ):
            rc_u = str(rc_r or "").strip().upper()
            b_u = str(b_r or "").strip().upper()
            dest_u = str(dest_r or "")
            if rc_u not in smt_core_routes:
                continue
            # Tsuen Wan / Kwai Chung / Tsing Yi / Tuen Mun / Yuen Long bound = westbound through tunnel.
            if any(k in dest_u for k in ("荃灣", "葵涌", "葵芳", "葵盛", "葵興", "青衣", "屯門", "元朗", "美孚", "荔枝角", "長沙灣", "如心")):
                smt_active_by_bound["O"].add(f"{rc_u}:{b_u}")
            else:
                smt_active_by_bound["I"].add(f"{rc_u}:{b_u}")

        existing_pairs = {
            (r.from_op.upper(), r.from_route.upper(), (r.from_bound or "").upper(), r.to_op.upper(), r.to_route.upper())
            for r in all_rules
        }
        smt_added = 0
        # For westbound (towards Tsuen Wan / Kwai Chung / Tsing Yi), closed paid-area transfer is free.
        wb_entries = sorted(smt_active_by_bound["O"])
        for e1 in wb_entries:
            r1, b1 = e1.split(":", 1)
            for e2 in wb_entries:
                r2, b2 = e2.split(":", 1)
                if r1 == r2:
                    continue
                if ("KMB", r1, b1, "KMB", r2) in existing_pairs:
                    continue
                rid = _make_rule_id(
                    source_id=smt_src_id,
                    scheme_id="KMB:SHING_MUN_TUNNELS_WB",
                    from_op="KMB",
                    from_route=r1,
                    from_bound=b1,
                    to_op="KMB",
                    to_route=r2,
                    to_bound=b2,
                    interchange_name="城門隧道轉車站",
                    discount_type="free",
                    amount_cents=None,
                    window_min=150,
                )
                all_rules.append(
                    BbiRule(
                        rule_id=rid,
                        scheme_id="KMB:SHING_MUN_TUNNELS_WB",
                        from_op="KMB",
                        from_route=r1,
                        from_bound=b1,
                        to_op="KMB",
                        to_route=r2,
                        to_bound=b2,
                        interchange_stop_uid=None,
                        interchange_group_id=None,
                        interchange_name="城門隧道轉車站",
                        match_method="unresolved_name",
                        window_min=150,
                        discount_type="free",
                        amount_cents=None,
                        discount_order="before_concession",
                        adult_octopus_only=0,
                        max_successive=1,
                        source_id=smt_src_id,
                        confidence=smt_conf,
                        source_url=smt_url,
                        rev_id=None,
                        raw_discount_text="城門隧道轉車站次程免費",
                        fetched_at=ts,
                        effective_from=None,
                        effective_to=None,
                        recheck_after=smt_recheck,
                    )
                )
                existing_pairs.add(("KMB", r1, b1, "KMB", r2))
                smt_added += 1
        if smt_added:
            by_source["shing_mun_tunnels_supplement"] = {"parsed": smt_added, "quarantined": 0, "parse_rate": 1.0}

    # Supplement (New #5): Cross-mode MTR/LRT <-> MTR_BUS/LRTFeeder & MTR <-> LRT free
    # interchange network (Tuen Ma Line / Light Rail / MTR Bus feeder rules).
    if "hkrail_fandom_bbi" in by_source and "hkrail_fandom_bbi" in exc_sources:
        im_meta = exc_sources["hkrail_fandom_bbi"]
        im_recheck = _iso_date_plus_days(ts, DEFAULT_WIKI_RECHECK_DAYS)
        im_existing = {
            (r.from_op.upper(), r.from_route.upper(), r.to_op.upper(), r.to_route.upper(), (r.interchange_name or ""))
            for r in all_rules
        }
        im_added = 0
        # 1) Active MTR_BUS / LRTFeeder routes <-> MTR / LRT (free within 60 min, after_concession)
        feeder_routes = conn.execute(
            """
            SELECT DISTINCT operator, route_code
            FROM route
            WHERE active = 1 AND operator IN ('MTR_BUS', 'LRTFeeder')
            """
        ).fetchall()
        for f_op_raw, f_rc_raw in feeder_routes:
            f_op = str(f_op_raw or "").strip()
            f_rc = str(f_rc_raw or "").strip().upper()
            if not f_op or not f_rc:
                continue
            for rail_op in ("MTR", "LRT"):
                for (a_op, a_r, b_op, b_r) in (
                    (rail_op, "*", f_op, f_rc),
                    (f_op, f_rc, rail_op, "*"),
                ):
                    if (a_op, a_r, b_op, b_r, "") in im_existing:
                        continue
                    rid = _make_rule_id(
                        source_id="hkrail_fandom_bbi",
                        scheme_id=f"MTR:INTERMODAL_{rail_op}_{f_op}",
                        from_op=a_op,
                        from_route=a_r,
                        from_bound=None,
                        to_op=b_op,
                        to_route=b_r,
                        to_bound=None,
                        interchange_name="",
                        discount_type="free",
                        amount_cents=None,
                        window_min=60,
                    )
                    all_rules.append(
                        BbiRule(
                            rule_id=rid,
                            scheme_id=f"MTR:INTERMODAL_{rail_op}_{f_op}",
                            from_op=a_op,
                            from_route=a_r,
                            from_bound=None,
                            to_op=b_op,
                            to_route=b_r,
                            to_bound=None,
                            interchange_stop_uid=None,
                            interchange_group_id=None,
                            interchange_name=None,
                            match_method="any_stop",
                            window_min=60,
                            discount_type="free",
                            amount_cents=None,
                            discount_order="after_concession",
                            adult_octopus_only=1,
                            max_successive=1,
                            source_id="hkrail_fandom_bbi",
                            confidence="community_wiki",
                            source_url=str(im_meta["url"]),
                            rev_id=None,
                            raw_discount_text="免費轉乘港鐵巴士／輕鐵接駁巴士",
                            fetched_at=ts,
                            effective_from=None,
                            effective_to=None,
                            recheck_after=im_recheck,
                        )
                    )
                    im_existing.add((a_op, a_r, b_op, b_r, ""))
                    im_added += 1

        # 2) MTR <-> LRT free interchange at Tuen Ma Line interchange stations (within 120 min)
        has_lrt = conn.execute(
            "SELECT 1 FROM route WHERE active = 1 AND operator = 'LRT' LIMIT 1"
        ).fetchone()
        has_mtr = conn.execute(
            "SELECT 1 FROM route WHERE active = 1 AND operator = 'MTR' LIMIT 1"
        ).fetchone()
        if has_lrt and has_mtr:
            for st_name in ("屯門站", "兆康站", "天水圍站", "元朗站"):
                for (a_op, a_r, b_op, b_r) in (("MTR", "*", "LRT", "*"), ("LRT", "*", "MTR", "*")):
                    if (a_op, a_r, b_op, b_r, st_name) in im_existing:
                        continue
                    rid = _make_rule_id(
                        source_id="hkrail_fandom_bbi",
                        scheme_id="MTR:INTERMODAL_MTR_LRT",
                        from_op=a_op,
                        from_route=a_r,
                        from_bound=None,
                        to_op=b_op,
                        to_route=b_r,
                        to_bound=None,
                        interchange_name=st_name,
                        discount_type="free",
                        amount_cents=None,
                        window_min=120,
                    )
                    all_rules.append(
                        BbiRule(
                            rule_id=rid,
                            scheme_id="MTR:INTERMODAL_MTR_LRT",
                            from_op=a_op,
                            from_route=a_r,
                            from_bound=None,
                            to_op=b_op,
                            to_route=b_r,
                            to_bound=None,
                            interchange_stop_uid=None,
                            interchange_group_id=None,
                            interchange_name=st_name,
                            match_method="unresolved_name",
                            window_min=120,
                            discount_type="free",
                            amount_cents=None,
                            discount_order="after_concession",
                            adult_octopus_only=1,
                            max_successive=1,
                            source_id="hkrail_fandom_bbi",
                            confidence="community_wiki",
                            source_url=str(im_meta["url"]),
                            rev_id=None,
                            raw_discount_text="免費轉乘輕鐵／港鐵（輕鐵車費$5.5或以下免費）",
                            fetched_at=ts,
                            effective_from=None,
                            effective_to=None,
                            recheck_after=im_recheck,
                        )
                    )
                    im_existing.add((a_op, a_r, b_op, b_r, st_name))
                    im_added += 1
        if im_added:
            by_source["intermodal_mtr_supplement"] = {"parsed": im_added, "quarantined": 0, "parse_rate": 1.0}

    deduped_rules, deduped_count, overrides = merge_and_dedupe_bbi_rules(all_rules)
    resolved_rules, res_stats = resolve_bbi_rules_against_db(conn, deduped_rules)

    conn.execute("DELETE FROM bbi_rule")
    conn.execute("DELETE FROM bbi_source_meta")
    conn.execute("DELETE FROM bbi_text")

    meta_ids: dict[tuple[str, str, str | None, str | None, str, str], int] = {}
    text_ids: dict[str, int] = {}

    def _get_meta_id(r: BbiRule) -> int:
        key = (r.source_id, r.confidence, r.source_url, r.rev_id, r.fetched_at, r.recheck_after)
        mid = meta_ids.get(key)
        if mid is None:
            mid = len(meta_ids) + 1
            meta_ids[key] = mid
            conn.execute(
                """
                INSERT INTO bbi_source_meta (meta_id, source_id, confidence, source_url, rev_id, fetched_at, recheck_after)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (mid, r.source_id, r.confidence, r.source_url, r.rev_id, r.fetched_at, r.recheck_after),
            )
        return mid

    def _get_text_id(text: str) -> int:
        tid = text_ids.get(text)
        if tid is None:
            tid = len(text_ids) + 1
            text_ids[text] = tid
            conn.execute("INSERT INTO bbi_text (text_id, text) VALUES (?, ?)", (tid, text))
        return tid

    conn.executemany(
        """
        INSERT INTO bbi_rule (
            id, meta_id, scheme_text_id, from_op, from_route, from_bound, to_op, to_route, to_bound,
            interchange_stop_uid, interchange_group_id, interchange_name, match_method,
            window_min, discount_type, amount_cents, discount_order, adult_octopus_only,
            max_successive, raw_text_id, effective_from, effective_to
        ) VALUES (
            ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
        )
        """,
        [
            (
                idx,
                _get_meta_id(r),
                _get_text_id(r.scheme_id) if r.scheme_id else None,
                r.from_op, r.from_route, r.from_bound,
                r.to_op, r.to_route, r.to_bound,
                r.interchange_stop_uid, r.interchange_group_id, r.interchange_name,
                r.match_method, r.window_min, r.discount_type, r.amount_cents,
                r.discount_order, r.adult_octopus_only, r.max_successive,
                _get_text_id(r.raw_discount_text),
                r.effective_from, r.effective_to,
            )
            for idx, r in enumerate(resolved_rules, start=1)
        ],
    )

    total_raw = len(all_rules) + len(all_quarantine)
    total_final = len(resolved_rules)
    q_reasons = Counter(str(q.get("reason") or "unknown") for q in all_quarantine)
    by_op: Counter[str] = Counter()
    by_method: Counter[str] = Counter()
    for r in resolved_rules:
        by_method[r.match_method] += 1
        for op in {r.from_op.upper(), r.to_op.upper()}:
            by_op[op] += 1

    return {
        "degraded": degraded,
        "row_count": total_final,
        "parsed_count": len(all_rules),
        "quarantine_count": len(all_quarantine),
        "quarantine_by_reason": dict(sorted(q_reasons.items())),
        "quarantine_sample": all_quarantine[:20],
        "parse_rate": round(len(all_rules) / total_raw, 4) if total_raw else 0.0,
        "route_resolved_count": res_stats["route_resolved_count"],
        "stop_resolved_count": res_stats["stop_resolved_count"],
        "route_resolution_rate": round(res_stats["route_resolved_count"] / total_final, 4) if total_final else 0.0,
        "stop_resolution_rate": round(res_stats["stop_resolved_count"] / total_final, 4) if total_final else 0.0,
        "legacy_codes_mapped": res_stats.get("legacy_codes_mapped", 0),
        "legacy_codes_ambiguous": res_stats.get("legacy_codes_ambiguous", 0),
        "match_method_counts": dict(sorted(by_method.items())),
        "deduped_count": deduped_count,
        "precedence_overrides": overrides,
        "by_operator": dict(sorted(by_op.items())),
        "audited_none_operators": list(AUDITED_NONE_OPERATORS),
        "by_source": by_source,
        "bbi_source_meta_count": len(meta_ids),
        "bbi_text_count": len(text_ids),
    }

// Pure-Dart BBI (Bus-Bus / Intermodal Interchange) rule model, active-window
// validator, matcher, and fare calculator for DDL v3 `bbi_rule` rows (T19b).
//
// Locked contract (docs/BBI_DESIGN.md & T19b dispatch):
// - Active rules only (`todayUtc <= recheckAfter` and within `[effectiveFrom, effectiveTo]`);
//   malformed or stale rows fail closed (ignored, never crash routing).
// - Match consecutive transit legs by `(fromOp, fromRoute, fromBound, toOp, toRoute, toBound)`,
//   interchange (`exact_stop_code`, `stop_group`, `any_stop`, `name_match`; never blindly apply
//   `unresolved_name`), `window_min` measured from leg-1 tap-on/start time, same-route
//   excluded except explicit opposite-bound rules, and `min(max_successive, 3)`.
// - Precedence: `operator_web` ALWAYS overrides `community_wiki`.
// - Single best rule per consecutive leg pair (lowest final leg-2 fare); NO stacking.
// - Unknown fare safety: unknown fares stay unknown, except `free` (guarantees leg-2 = 0)
//   and `combined_cap` when leg-1 already meets/exceeds the cap (guarantees leg-2 = 0).

import 'dart:math' as math;

import 'routing_models.dart';
import 'schedule_and_fare.dart';

/// Hard global cap on consecutive BBI applications in a single journey.
const int kGlobalMaxSuccessiveBbi = 3;

enum BbiDiscountType {
  free,
  fixedOff,
  secondCap,
  combinedCap,
  payDifference,
  rebate;

  static BbiDiscountType? parse(String? raw) {
    return switch ((raw ?? '').trim().toLowerCase()) {
      'free' => BbiDiscountType.free,
      'fixed_off' => BbiDiscountType.fixedOff,
      'second_cap' => BbiDiscountType.secondCap,
      'combined_cap' => BbiDiscountType.combinedCap,
      'pay_difference' => BbiDiscountType.payDifference,
      'rebate' => BbiDiscountType.rebate,
      _ => null,
    };
  }
}

enum BbiConfidence {
  operatorWeb('operator_web', 2),
  communityWiki('community_wiki', 1);

  const BbiConfidence(this.dbValue, this.rank);

  final String dbValue;
  final int rank;

  static BbiConfidence? parse(String? raw) {
    return switch ((raw ?? '').trim().toLowerCase()) {
      'operator_web' => BbiConfidence.operatorWeb,
      'community_wiki' => BbiConfidence.communityWiki,
      _ => null,
    };
  }
}

enum BbiMatchMethod {
  exactStopCode,
  stopGroup,
  routeNameMatch,
  legacyCodeMap,
  nameMatch,
  anyStop,
  unresolvedName;

  static BbiMatchMethod? parse(String? raw) {
    return switch ((raw ?? '').trim().toLowerCase()) {
      'exact_stop_code' => BbiMatchMethod.exactStopCode,
      'stop_group' => BbiMatchMethod.stopGroup,
      'route_name_match' => BbiMatchMethod.routeNameMatch,
      'legacy_code_map' => BbiMatchMethod.legacyCodeMap,
      'name_match' => BbiMatchMethod.nameMatch,
      'any_stop' => BbiMatchMethod.anyStop,
      'unresolved_name' => BbiMatchMethod.unresolvedName,
      _ => null,
    };
  }
}

class BbiRule {
  const BbiRule({
    required this.ruleId,
    this.schemeId,
    required this.fromOp,
    required this.fromRoute,
    this.fromBound,
    required this.toOp,
    required this.toRoute,
    this.toBound,
    this.interchangeStopUid,
    this.interchangeGroupId,
    this.interchangeName,
    required this.matchMethod,
    required this.windowMin,
    required this.discountType,
    this.amountCents,
    required this.discountOrder,
    this.adultOctopusOnly = true,
    this.maxSuccessive = 1,
    required this.sourceId,
    required this.confidence,
    this.sourceUrl,
    this.revId,
    required this.rawDiscountText,
    required this.fetchedAt,
    this.effectiveFrom,
    this.effectiveTo,
    required this.recheckAfter,
  });

  final String ruleId;
  final String? schemeId;
  final String fromOp;
  final String fromRoute;
  final String? fromBound;
  final String toOp;
  final String toRoute;
  final String? toBound;
  final String? interchangeStopUid;
  final String? interchangeGroupId;
  final String? interchangeName;
  final BbiMatchMethod matchMethod;
  final int windowMin;
  final BbiDiscountType discountType;
  final int? amountCents;
  final BbiDiscountOrder discountOrder;
  final bool adultOctopusOnly;
  final int maxSuccessive;
  final String sourceId;
  final BbiConfidence confidence;
  final String? sourceUrl;
  final String? revId;
  final String rawDiscountText;
  final String fetchedAt;
  final String? effectiveFrom;
  final String? effectiveTo;
  final String recheckAfter;

  bool get isJoyYouExcluded =>
      rawDiscountText.toLowerCase().contains('[joyyou_excluded]');

  String get fromKey => '${fromOp.trim().toUpperCase()}|${fromRoute.trim().toUpperCase()}';

  /// Strict fail-closed parser for a SQLite `bbi_rule` row. Returns `null` on any malformed row.
  static BbiRule? tryFromDbRow(Map<String, Object?> row) {
    final ruleId = _nonEmptyString(row['rule_id']);
    final fromOp = _nonEmptyString(row['from_op'])?.toUpperCase();
    final fromRoute = _nonEmptyString(row['from_route'])?.toUpperCase();
    final toOp = _nonEmptyString(row['to_op'])?.toUpperCase();
    final toRoute = _nonEmptyString(row['to_route'])?.toUpperCase();
    final matchMethod = BbiMatchMethod.parse(row['match_method'] as String?);
    final windowMin = _asInt(row['window_min']);
    final discountType = BbiDiscountType.parse(row['discount_type'] as String?);
    final amountCents = row['amount_cents'] == null ? null : _asInt(row['amount_cents']);
    final discountOrder = _parseDiscountOrder(row['discount_order'] as String?);
    final sourceId = _nonEmptyString(row['source_id']);
    final confidence = BbiConfidence.parse(row['confidence'] as String?);
    final rawDiscountText = (row['raw_discount_text'] as String?) ?? '';
    final fetchedAt = _nonEmptyString(row['fetched_at']);
    final recheckAfter = _nonEmptyString(row['recheck_after']);
    final maxSucc = _asInt(row['max_successive']) ?? 1;

    if (ruleId == null ||
        fromOp == null ||
        fromRoute == null ||
        toOp == null ||
        toRoute == null ||
        matchMethod == null ||
        windowMin == null ||
        windowMin <= 0 ||
        discountType == null ||
        discountOrder == null ||
        sourceId == null ||
        confidence == null ||
        fetchedAt == null ||
        recheckAfter == null ||
        maxSucc < 1) {
      return null;
    }

    final needsAmount = discountType == BbiDiscountType.fixedOff ||
        discountType == BbiDiscountType.secondCap ||
        discountType == BbiDiscountType.combinedCap ||
        discountType == BbiDiscountType.rebate;
    if (needsAmount && (amountCents == null || amountCents < 0)) {
      return null;
    }
    if (amountCents != null && amountCents < 0) {
      return null;
    }

    return BbiRule(
      ruleId: ruleId,
      schemeId: _nullableString(row['scheme_id']),
      fromOp: fromOp,
      fromRoute: fromRoute,
      fromBound: _nullableString(row['from_bound'])?.toUpperCase(),
      toOp: toOp,
      toRoute: toRoute,
      toBound: _nullableString(row['to_bound'])?.toUpperCase(),
      interchangeStopUid: _nullableString(row['interchange_stop_uid']),
      interchangeGroupId: _nullableString(row['interchange_group_id']),
      interchangeName: _nullableString(row['interchange_name']),
      matchMethod: matchMethod,
      windowMin: windowMin,
      discountType: discountType,
      amountCents: amountCents,
      discountOrder: discountOrder,
      adultOctopusOnly: (_asInt(row['adult_octopus_only']) ?? 1) == 1,
      maxSuccessive: maxSucc,
      sourceId: sourceId,
      confidence: confidence,
      sourceUrl: _nullableString(row['source_url']),
      revId: _nullableString(row['rev_id']),
      rawDiscountText: rawDiscountText,
      fetchedAt: fetchedAt,
      effectiveFrom: _nullableString(row['effective_from']),
      effectiveTo: _nullableString(row['effective_to']),
      recheckAfter: recheckAfter,
    );
  }
}

BbiDiscountOrder? _parseDiscountOrder(String? raw) {
  return switch ((raw ?? '').trim().toLowerCase()) {
    'before_concession' => BbiDiscountOrder.beforeConcession,
    'after_concession' => BbiDiscountOrder.afterConcession,
    _ => null,
  };
}

String? _nonEmptyString(Object? v) {
  if (v is! String) return null;
  final s = v.trim();
  return s.isEmpty ? null : s;
}

String? _nullableString(Object? v) => _nonEmptyString(v);

int? _asInt(Object? v) {
  if (v is int) return v;
  if (v is num && v.toInt() == v) return v.toInt();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

DateTime? _parseIsoDateUtc(String? raw) {
  if (raw == null) return null;
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(raw.trim());
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  final dt = DateTime.utc(y, mo, d);
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return dt;
}

/// Fail-closed active-window check matching `docs/BBI_DESIGN.md` & `pipeline/etl/bbi.py`.
bool isBbiRuleActive(BbiRule rule, {required DateTime nowUtc}) {
  if (rule.windowMin <= 0 || rule.maxSuccessive < 1) return false;
  final needsAmount = rule.discountType == BbiDiscountType.fixedOff ||
      rule.discountType == BbiDiscountType.secondCap ||
      rule.discountType == BbiDiscountType.combinedCap ||
      rule.discountType == BbiDiscountType.rebate;
  if (needsAmount && (rule.amountCents == null || rule.amountCents! < 0)) {
    return false;
  }

  final recheck = _parseIsoDateUtc(rule.recheckAfter);
  if (recheck == null) return false;

  final utcNow = nowUtc.toUtc();
  final today = DateTime.utc(utcNow.year, utcNow.month, utcNow.day);
  if (today.isAfter(recheck)) return false;

  if (rule.effectiveFrom != null && rule.effectiveFrom!.trim().isNotEmpty) {
    final effFrom = _parseIsoDateUtc(rule.effectiveFrom);
    if (effFrom == null || today.isBefore(effFrom)) return false;
  }
  if (rule.effectiveTo != null && rule.effectiveTo!.trim().isNotEmpty) {
    final effTo = _parseIsoDateUtc(rule.effectiveTo);
    if (effTo == null || today.isAfter(effTo)) return false;
  }
  return true;
}

String _normStopName(String s) {
  return s.replaceAll(RegExp(r'[\s,、\-()（）]'), '').trim().toUpperCase();
}

/// True when [rule] applies at the interchange between [prevAlightStop] and [nextBoardStop].
bool matchesBbiInterchange({
  required BbiRule rule,
  required RoutingStop nextBoardStop,
  RoutingStop? prevAlightStop,
  required Map<String, List<String>> groupsByStop,
}) {
  bool matchesStopUid(String targetUid, RoutingStop stop) {
    if (stop.stopUid == targetUid) return true;
    if (targetUid.startsWith('CODE:')) {
      final code = targetUid.substring(5).trim().toUpperCase();
      return code.isNotEmpty && stop.stopCode.trim().toUpperCase() == code;
    }
    return false;
  }

  bool matchesSameGroupAs(String targetUid, RoutingStop stop) {
    final targetGroups = groupsByStop[targetUid];
    final stopGroups = groupsByStop[stop.stopUid];
    if (targetGroups == null || stopGroups == null) return false;
    for (final g in targetGroups) {
      if (stopGroups.contains(g)) return true;
    }
    return false;
  }

  bool matchesRuleGroup(String? gid) {
    if (gid == null || gid.isEmpty) return false;
    if ((groupsByStop[nextBoardStop.stopUid] ?? const []).contains(gid)) {
      return true;
    }
    if (prevAlightStop != null &&
        (groupsByStop[prevAlightStop.stopUid] ?? const []).contains(gid)) {
      return true;
    }
    return false;
  }

  switch (rule.matchMethod) {
    case BbiMatchMethod.anyStop:
      return true;
    case BbiMatchMethod.exactStopCode:
    case BbiMatchMethod.routeNameMatch:
    case BbiMatchMethod.legacyCodeMap:
      final target = rule.interchangeStopUid;
      if (target != null && target.isNotEmpty) {
        if (matchesStopUid(target, nextBoardStop)) return true;
        if (prevAlightStop != null && matchesStopUid(target, prevAlightStop)) {
          return true;
        }
        // Fallback: allow same stop_group interchange across bays (e.g. Shing Mun Tunnel / BBI plaza).
        if (matchesSameGroupAs(target, nextBoardStop)) return true;
        if (prevAlightStop != null && matchesSameGroupAs(target, prevAlightStop)) {
          return true;
        }
      }
      if (matchesRuleGroup(rule.interchangeGroupId)) return true;
      return false;
    case BbiMatchMethod.stopGroup:
      return matchesRuleGroup(rule.interchangeGroupId);
    case BbiMatchMethod.nameMatch:
      final targetUid = rule.interchangeStopUid;
      if (targetUid != null && targetUid.isNotEmpty) {
        if (matchesStopUid(targetUid, nextBoardStop)) return true;
        if (prevAlightStop != null && matchesStopUid(targetUid, prevAlightStop)) {
          return true;
        }
        if (matchesSameGroupAs(targetUid, nextBoardStop)) return true;
        if (prevAlightStop != null && matchesSameGroupAs(targetUid, prevAlightStop)) {
          return true;
        }
      }
      if (matchesRuleGroup(rule.interchangeGroupId)) return true;
      final icName = rule.interchangeName;
      if (icName != null && icName.isNotEmpty) {
        final norm = _normStopName(icName);
        if (norm.isEmpty) return false;
        bool stopNameEq(RoutingStop s) =>
            _normStopName(s.nameZh) == norm || _normStopName(s.nameEn) == norm;
        if (stopNameEq(nextBoardStop)) return true;
        if (prevAlightStop != null && stopNameEq(prevAlightStop)) return true;
      }
      return false;
    case BbiMatchMethod.unresolvedName:
      // Never blindly apply unresolved stop names across unrelated districts.
      return false;
  }
}

/// Result of computing a single [BbiRule] against `(leg1, leg2)` under [FareProfile].
class BbiFareEvaluation {
  const BbiFareEvaluation({
    required this.rule,
    required this.finalFareCents,
    required this.fareKnown,
    required this.bbiAppliedCents,
    required this.concessionApplied,
    required this.concessionExcluded,
  });

  final BbiRule rule;
  final int? finalFareCents;
  final bool fareKnown;
  final int bbiAppliedCents;
  final bool concessionApplied;
  final bool concessionExcluded;
}

/// Compute net leg-2 fare and savings for a matched [BbiRule].
/// Returns `null` when the rule is inapplicable (e.g. JoyYou-excluded KMB↔TRAM rule
/// under JoyYou mode, or required leg-1 fare missing for `combined_cap`/`pay_difference`).
BbiFareEvaluation? evaluateBbiRuleFare({
  required BbiRule rule,
  required int? leg1AdultFareCents,
  required int? leg1EffectiveFareCents,
  required int? leg2AdultFareCents,
  required FareProfile fareProfile,
  required bool concessionExcluded,
}) {
  // Official KMB<->TRAM terms exclude $2/JoyYou cardholders.
  if (fareProfile == FareProfile.joyYou && rule.isJoyYouExcluded) {
    return null;
  }

  final isJoy = fareProfile == FareProfile.joyYou && !concessionExcluded;
  final amt = rule.amountCents ?? 0;

  // Helper: apply one of the 6 discount formulas to a base leg-2 fare given leg-1 fare.
  // Returns `(afterBbi2?, savingCents, known)`.
  (int?, int, bool) applyFormula({
    required int? leg1Fare,
    required int? leg2Fare,
  }) {
    switch (rule.discountType) {
      case BbiDiscountType.free:
        // Guarantees leg-2 = 0 regardless of unknown leg fares.
        return (0, leg2Fare ?? 0, true);
      case BbiDiscountType.fixedOff:
      case BbiDiscountType.rebate:
        if (leg2Fare == null) return (null, 0, false);
        final after = math.max(0, leg2Fare - amt);
        return (after, leg2Fare - after, true);
      case BbiDiscountType.secondCap:
        if (leg2Fare == null) return (null, 0, false);
        final after = math.min(leg2Fare, amt);
        return (after, leg2Fare - after, true);
      case BbiDiscountType.combinedCap:
        if (leg1Fare == null) return (null, 0, false);
        final remainingCap = math.max(0, amt - leg1Fare);
        // If leg-1 already met or exceeded the combined cap, leg-2 is guaranteed 0!
        if (remainingCap == 0) {
          return (0, leg2Fare ?? 0, true);
        }
        if (leg2Fare == null) return (null, 0, false);
        final after = math.min(leg2Fare, remainingCap);
        return (after, leg2Fare - after, true);
      case BbiDiscountType.payDifference:
        if (leg1Fare == null || leg2Fare == null) return (null, 0, false);
        final after = math.max(0, leg2Fare - leg1Fare);
        return (after, leg2Fare - after, true);
    }
  }

  // Case A: Adult profile OR JoyYou-excluded leg (full adult basis).
  if (!isJoy) {
    final (after, saving, known) = applyFormula(
      leg1Fare: leg1AdultFareCents,
      leg2Fare: leg2AdultFareCents,
    );
    if (!known) return null;
    return BbiFareEvaluation(
      rule: rule,
      finalFareCents: after,
      fareKnown: true,
      bbiAppliedCents: saving,
      concessionApplied: false,
      concessionExcluded: fareProfile == FareProfile.joyYou && concessionExcluded,
    );
  }

  // Case B: JoyYou active and eligible.
  if (rule.discountOrder == BbiDiscountOrder.afterConcession) {
    final joy2 = leg2AdultFareCents == null
        ? null
        : computeJoyYouFareCents(leg2AdultFareCents);
    final (afterJoy, saving, known) = applyFormula(
      leg1Fare: leg1EffectiveFareCents,
      leg2Fare: joy2,
    );
    if (!known) return null;
    return BbiFareEvaluation(
      rule: rule,
      finalFareCents: afterJoy,
      fareKnown: true,
      bbiAppliedCents: saving,
      concessionApplied: leg2AdultFareCents != null,
      concessionExcluded: false,
    );
  }

  // Case C: JoyYou + before_concession (franchised bus / general BBI).
  // Deduct BBI from adult leg-2 FIRST, then apply $2/20% to discounted adult leg-2.
  final (afterAdult, adultSaving, known) = applyFormula(
    leg1Fare: leg1AdultFareCents,
    leg2Fare: leg2AdultFareCents,
  );
  if (!known || afterAdult == null) return null;
  final joyAfterBbi = computeJoyYouFareCents(afterAdult);
  return BbiFareEvaluation(
    rule: rule,
    finalFareCents: joyAfterBbi,
    fareKnown: true,
    bbiAppliedCents: adultSaving,
    concessionApplied: true,
    concessionExcluded: false,
  );
}

/// Select the single best active BBI rule (NO stacking, `operator_web > community_wiki`)
/// for a consecutive `(prevTransit -> nextRoute)` leg pair.
BbiFareEvaluation? selectBestBbiRule({
  required Map<String, List<BbiRule>> rulesByFromKey,
  required Map<String, List<String>> groupsByStop,
  required TransitLeg prevTransit,
  required RoutingRoute nextRoute,
  required RoutingStop nextBoardStop,
  RoutingStop? prevAlightStop,
  required int elapsedSincePrevTapOnSec,
  required int prevSuccessiveCount,
  required int? leg2AdultFareCents,
  required FareProfile fareProfile,
  required bool concessionExcluded,
  required DateTime nowUtc,
}) {
  if (prevSuccessiveCount >= kGlobalMaxSuccessiveBbi) return null;

  final fromOp = prevTransit.operatorCode.trim().toUpperCase();
  final fromRoute = prevTransit.routeCode.trim().toUpperCase();
  final fromBound = prevTransit.bound.trim().toUpperCase();
  final toOp = nextRoute.operatorCode.trim().toUpperCase();
  final toRoute = nextRoute.routeCode.trim().toUpperCase();
  final toBound = nextRoute.bound.trim().toUpperCase();

  final exactCandidates = rulesByFromKey['$fromOp|$fromRoute'];
  final wildCandidates = rulesByFromKey['$fromOp|*'];
  if ((exactCandidates == null || exactCandidates.isEmpty) &&
      (wildCandidates == null || wildCandidates.isEmpty)) {
    return null;
  }
  final candidates = <BbiRule>[
    if (exactCandidates != null) ...exactCandidates,
    if (wildCandidates != null) ...wildCandidates,
  ];

  final isSameRoute = fromOp == toOp && fromRoute == toRoute;

  final matched = <BbiFareEvaluation>[];
  for (final rule in candidates) {
    if (rule.toOp != toOp || (rule.toRoute != toRoute && rule.toRoute != '*')) {
      continue;
    }
    if (!isBbiRuleActive(rule, nowUtc: nowUtc)) continue;

    // Max successive BBI: respect BOTH per-rule cap and global cap of 3.
    final effMax = math.min(rule.maxSuccessive, kGlobalMaxSuccessiveBbi);
    if (prevSuccessiveCount >= effMax) continue;

    // Bound check: null matches any; explicit mismatch rejects.
    if (rule.fromBound != null && rule.fromBound != fromBound) continue;
    if (rule.toBound != null && rule.toBound != toBound) continue;

    // Same-route exclusion: only allowed with an explicit opposite-bound rule.
    if (isSameRoute) {
      final explicitOpposite = rule.fromBound != null &&
          rule.toBound != null &&
          rule.fromBound != rule.toBound;
      if (!explicitOpposite) continue;
    }

    // Window check: measured from first-leg tap-on/start time.
    if (elapsedSincePrevTapOnSec > rule.windowMin * 60) continue;

    // Interchange stop match.
    if (!matchesBbiInterchange(
      rule: rule,
      nextBoardStop: nextBoardStop,
      prevAlightStop: prevAlightStop,
      groupsByStop: groupsByStop,
    )) {
      continue;
    }

    final eval = evaluateBbiRuleFare(
      rule: rule,
      leg1AdultFareCents: prevTransit.adultFareCents,
      leg1EffectiveFareCents: prevTransit.fareCents,
      leg2AdultFareCents: leg2AdultFareCents,
      fareProfile: fareProfile,
      concessionExcluded: concessionExcluded,
    );
    if (eval != null) {
      matched.add(eval);
    }
  }

  if (matched.isEmpty) return null;

  // Precedence: operator_web ALWAYS overrides community_wiki.
  final hasOperatorWeb = matched.any((e) => e.rule.confidence == BbiConfidence.operatorWeb);
  final pool = hasOperatorWeb
      ? matched.where((e) => e.rule.confidence == BbiConfidence.operatorWeb).toList()
      : matched;

  // Pick single best rule: lowest final leg-2 fare, then highest saving, then ruleId.
  pool.sort((a, b) {
    final fa = a.finalFareCents ?? (1 << 30);
    final fb = b.finalFareCents ?? (1 << 30);
    final fc = fa.compareTo(fb);
    if (fc != 0) return fc;
    final sc = b.bbiAppliedCents.compareTo(a.bbiAppliedCents);
    if (sc != 0) return sc;
    return a.rule.ruleId.compareTo(b.rule.ruleId);
  });
  return pool.first;
}

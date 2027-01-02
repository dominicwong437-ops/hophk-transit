// Query & display-mapping layer for live DDL v3 `bbi_rule` rows (BBI-Q).
//
// Joins `bbi_rule` with `bbi_source_meta` and `bbi_text` for a given
// `(operatorCode, routeCode)` in BOTH directions (`from` -> outbound 轉出,
// `to` -> inbound 轉入), derives display-cleaned transfer-stop names and
// counterpart destinations from `stop` / `stop_group` / `route`, excludes
// `unresolved_name` rows from display (counting them explicitly), and maps
// all 6 live `discount_type` values + condition chips to written Traditional
// Chinese (`書面繁體中文`).

import 'package:sqflite/sqflite.dart';

import '../places/smart_search_utils.dart';
import '../ui/timeline_formatters.dart';
import '../ui/widgets/bbi_query_sheet.dart';
import 'bbi_engine.dart';

/// Result of querying `bbi_rule` for a single `(operator, route)` pair.
class BbiQueryResult {
  const BbiQueryResult({
    required this.entries,
    this.excludedUnresolvedCount = 0,
    this.tableAvailable = true,
  });

  /// Display-ready entries across both outbound (`轉出`) and inbound (`轉入`).
  final List<BbiQueryEntry> entries;

  /// Exact count of `unresolved_name` rows excluded from display.
  final int excludedUnresolvedCount;

  /// `false` on pre-v3 databases where `bbi_rule` does not exist.
  final bool tableAvailable;
}

/// Maps any of the 6 live `discount_type` values + optional [amountCents] to
/// a concise written Traditional Chinese bucket label.
String formatBbiDiscountBucketLabel({
  required BbiDiscountType discountType,
  int? amountCents,
}) {
  final hasAmt = amountCents != null && amountCents > 0;
  final amt = hasAmt ? '\$${(amountCents / 100.0).toStringAsFixed(1)}' : '';
  return switch (discountType) {
    BbiDiscountType.free => '次程免費',
    BbiDiscountType.fixedOff => hasAmt ? '減 $amt' : '固定減免',
    BbiDiscountType.combinedCap => hasAmt ? '兩程合計 $amt' : '兩程合計優惠',
    BbiDiscountType.secondCap => hasAmt ? '次程 $amt' : '次程優惠價',
    BbiDiscountType.payDifference => '補差額',
    BbiDiscountType.rebate => hasAmt ? '回贈 $amt' : '車費回贈',
  };
}

/// Builds written Traditional Chinese condition chips for a [BbiRule].
List<String> buildBbiConditionLabels(BbiRule rule) {
  final chips = <String>[];
  if (rule.windowMin > 0) {
    chips.add('${rule.windowMin} 分鐘內');
  }
  if (rule.adultOctopusOnly) {
    chips.add('成人八達通');
  }
  if (rule.isJoyYouExcluded) {
    chips.add('不適用樂悠咭優惠');
  }
  return chips;
}

String _cleanDisplayName(String? raw) {
  if (raw == null) return '';
  final stripped = stripConcessionParenthetical(raw).trim();
  if (stripped.isEmpty) return '';
  return simplifyTransitDisplayName(stripped).trim();
}

String _formatSourceAttribution(BbiRule rule) {
  final label = rule.confidence == BbiConfidence.operatorWeb
      ? '營運商官方網頁'
      : '社區百科資料（CC BY-SA）';
  return '$label · ${rule.sourceId}';
}

/// Expands joint-operator codes (e.g. `KMB+CTB` -> `['KMB+CTB', 'KMB', 'CTB']`)
/// so BBI rules published under either partner operator surface cleanly (#11).
List<String> _expandOperatorsForBbi(String op) {
  final up = op.trim().toUpperCase();
  if (up == 'KMB+CTB') return const ['KMB+CTB', 'KMB', 'CTB'];
  if (up == 'LWB+CTB') return const ['LWB+CTB', 'LWB', 'CTB'];
  return [up];
}

bool _matchesBound(String? ruleBound, String? queryBound) {
  if (queryBound == null || queryBound.isEmpty) return true;
  final rb = (ruleBound ?? '').trim().toUpperCase();
  if (rb.isEmpty || rb == 'ANY' || rb == 'ALL') return true;
  return rb == queryBound;
}

/// Queries live `bbi_rule` joined with `bbi_source_meta` and `bbi_text` for
/// `(operatorCode, routeCode)` in both outbound (`轉出`) and inbound (`轉入`)
/// directions, optionally scoped to [bound] (`O`/`I`) and expanding joint-op
/// + intermodal wildcard (`*`) rules (#11, New #5).
Future<BbiQueryResult> loadBbiQueryForRoute(
  Database db, {
  required String operatorCode,
  required String routeCode,
  String? bound,
}) async {
  final tableCheck = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'bbi_rule'",
  );
  if (tableCheck.isEmpty) {
    return const BbiQueryResult(entries: [], tableAvailable: false);
  }

  final op = operatorCode.trim().toUpperCase();
  final rc = routeCode.trim().toUpperCase();
  final normBound = bound?.trim().toUpperCase();
  final effectiveBound =
      (normBound == 'O' || normBound == 'I') ? normBound : null;
  if (op.isEmpty || rc.isEmpty) {
    return const BbiQueryResult(entries: [], tableAvailable: true);
  }

  final ops = _expandOperatorsForBbi(op);
  final opSet = ops.toSet();
  final opPh = List.filled(ops.length, '?').join(',');
  final allowWildcardRoute = op == 'MTR' || op == 'LRT' || op == 'TRAM';

  final rows = await db.rawQuery(
    '''
    SELECT CAST(r.id AS TEXT) AS rule_id,
           st.text AS scheme_id,
           r.from_op, r.from_route, r.from_bound,
           r.to_op, r.to_route, r.to_bound,
           r.interchange_stop_uid, r.interchange_group_id, r.interchange_name,
           r.match_method, r.window_min, r.discount_type, r.amount_cents,
           r.discount_order, r.adult_octopus_only, r.max_successive,
           r.effective_from, r.effective_to,
           m.source_id, m.confidence, m.source_url, m.rev_id, m.fetched_at, m.recheck_after,
           rt.text AS raw_discount_text
    FROM bbi_rule r
    JOIN bbi_source_meta m ON m.meta_id = r.meta_id
    JOIN bbi_text rt ON rt.text_id = r.raw_text_id
    LEFT JOIN bbi_text st ON st.text_id = r.scheme_text_id
    WHERE (UPPER(r.from_op) IN ($opPh) AND (UPPER(r.from_route) = ? ${allowWildcardRoute ? "OR r.from_route = '*'" : ''}))
       OR (UPPER(r.to_op) IN ($opPh) AND (UPPER(r.to_route) = ? ${allowWildcardRoute ? "OR r.to_route = '*'" : ''}))
    ''',
    [...ops, rc, ...ops, rc],
  );

  if (rows.isEmpty) {
    return const BbiQueryResult(entries: [], tableAvailable: true);
  }

  bool matchesThisRoute(String rOp, String rRoute) {
    if (!opSet.contains(rOp.toUpperCase())) return false;
    final rr = rRoute.toUpperCase();
    return rr == rc || (allowWildcardRoute && rr == '*');
  }

  final parsedRules = <BbiRule>[];
  var excludedUnresolved = 0;
  final stopUids = <String>{};
  final groupIds = <String>{};
  final counterpartPairs = <(String, String)>{};

  for (final row in rows) {
    final rule = BbiRule.tryFromDbRow(row);
    if (rule == null) continue;
    if (rule.matchMethod == BbiMatchMethod.unresolvedName) {
      excludedUnresolved++;
      continue;
    }
    final isFrom = matchesThisRoute(rule.fromOp, rule.fromRoute) &&
        _matchesBound(rule.fromBound, effectiveBound);
    final isTo = matchesThisRoute(rule.toOp, rule.toRoute) &&
        _matchesBound(rule.toBound, effectiveBound);
    if (!isFrom && !isTo) continue;

    parsedRules.add(rule);
    if (rule.interchangeStopUid != null && rule.interchangeStopUid!.isNotEmpty) {
      stopUids.add(rule.interchangeStopUid!);
    }
    if (rule.interchangeGroupId != null && rule.interchangeGroupId!.isNotEmpty) {
      groupIds.add(rule.interchangeGroupId!);
    }
    if (isFrom) {
      counterpartPairs.add((rule.toOp.toUpperCase(), rule.toRoute.toUpperCase()));
    }
    if (isTo) {
      counterpartPairs.add((rule.fromOp.toUpperCase(), rule.fromRoute.toUpperCase()));
    }
  }

  // Batch-load stop names (chunked to stay well under SQLite variable cap).
  final stopNames = await _loadStopNames(db, stopUids);
  final groupNames = await _loadGroupNames(db, groupIds);
  final routeDests = await _loadRouteDestinations(db, counterpartPairs);

  // Dedupe display rows keeping higher confidence (`operator_web` > `community_wiki`).
  final bestByKey = <String, (int rank, BbiQueryEntry entry)>{};

  void addCandidate({
    required BbiRule rule,
    required BbiQueryDirection direction,
    required String cOp,
    required String cRoute,
    required String? cBound,
  }) {
    final transferName = _resolveTransferStopName(rule, stopNames, groupNames);
    if (transferName.isEmpty) return;

    final destZh = _resolveCounterpartDest(routeDests, cOp, cRoute, cBound);
    final bucket = formatBbiDiscountBucketLabel(
      discountType: rule.discountType,
      amountCents: rule.amountCents,
    );
    final entry = BbiQueryEntry(
      direction: direction,
      counterpartOperatorCode: cOp,
      counterpartRouteCode: cRoute,
      counterpartDestZh: destZh,
      transferStopNameZh: transferName,
      isFreeSecondLeg: rule.discountType == BbiDiscountType.free,
      discountType: rule.discountType,
      discountAmountCents: rule.amountCents,
      discountCents: (rule.discountType == BbiDiscountType.fixedOff ||
              rule.discountType == BbiDiscountType.rebate)
          ? rule.amountCents
          : null,
      discountedFareCents: rule.discountType == BbiDiscountType.secondCap
          ? rule.amountCents
          : null,
      windowMinutes: rule.windowMin,
      conditionLabels: buildBbiConditionLabels(rule),
      sourceAttribution: _formatSourceAttribution(rule),
    );
    final dedupeKey =
        '${direction.name}|$cOp|$cRoute|${cBound ?? ''}|$transferName|$bucket|${rule.windowMin}';
    final existing = bestByKey[dedupeKey];
    if (existing == null || rule.confidence.rank > existing.$1) {
      bestByKey[dedupeKey] = (rule.confidence.rank, entry);
    }
  }

  for (final rule in parsedRules) {
    final isFrom = matchesThisRoute(rule.fromOp, rule.fromRoute) &&
        _matchesBound(rule.fromBound, effectiveBound);
    final isTo = matchesThisRoute(rule.toOp, rule.toRoute) &&
        _matchesBound(rule.toBound, effectiveBound);
    if (isFrom) {
      addCandidate(
        rule: rule,
        direction: BbiQueryDirection.outbound,
        cOp: rule.toOp.toUpperCase(),
        cRoute: rule.toRoute.toUpperCase(),
        cBound: rule.toBound,
      );
    }
    if (isTo) {
      addCandidate(
        rule: rule,
        direction: BbiQueryDirection.inbound,
        cOp: rule.fromOp.toUpperCase(),
        cRoute: rule.fromRoute.toUpperCase(),
        cBound: rule.fromBound,
      );
    }
  }

  final entries = bestByKey.values.map((v) => v.$2).toList(growable: false);
  return BbiQueryResult(
    entries: entries,
    excludedUnresolvedCount: excludedUnresolved,
    tableAvailable: true,
  );
}

String _resolveTransferStopName(
  BbiRule rule,
  Map<String, String> stopNames,
  Map<String, String> groupNames,
) {
  if (rule.matchMethod == BbiMatchMethod.anyStop) {
    return '任何車站';
  }
  final su = rule.interchangeStopUid;
  if (su != null && su.isNotEmpty) {
    final found = stopNames[su];
    if (found != null && found.isNotEmpty) return found;
  }
  final gid = rule.interchangeGroupId;
  if (gid != null && gid.isNotEmpty) {
    final found = groupNames[gid];
    if (found != null && found.isNotEmpty) return found;
  }
  return _cleanDisplayName(rule.interchangeName);
}

String _resolveCounterpartDest(
  Map<String, String> routeDests,
  String op,
  String route,
  String? bound,
) {
  final b = (bound ?? '').trim().toUpperCase();
  if (b.isNotEmpty) {
    final exact = routeDests['$op|$route|$b'];
    if (exact != null && exact.isNotEmpty) return exact;
  }
  return routeDests['$op|$route|'] ?? '';
}

Future<Map<String, String>> _loadStopNames(
  Database db,
  Set<String> stopUids,
) async {
  final out = <String, String>{};
  if (stopUids.isEmpty) return out;
  final list = stopUids.toList(growable: false);
  const chunkSize = 400;
  for (var i = 0; i < list.length; i += chunkSize) {
    final chunk = list.sublist(i, i + chunkSize > list.length ? list.length : i + chunkSize);
    final placeholders = List.filled(chunk.length, '?').join(',');
    final rows = await db.rawQuery(
      'SELECT stop_uid, name_zh, name_en FROM stop WHERE stop_uid IN ($placeholders)',
      chunk,
    );
    for (final r in rows) {
      final uid = r['stop_uid'] as String?;
      if (uid == null) continue;
      final zh = _cleanDisplayName(r['name_zh'] as String?);
      final en = _cleanDisplayName(r['name_en'] as String?);
      final name = zh.isNotEmpty ? zh : en;
      if (name.isNotEmpty) out[uid] = name;
    }
  }
  return out;
}

Future<Map<String, String>> _loadGroupNames(
  Database db,
  Set<String> groupIds,
) async {
  final out = <String, String>{};
  if (groupIds.isEmpty) return out;
  final list = groupIds.toList(growable: false);
  const chunkSize = 400;
  for (var i = 0; i < list.length; i += chunkSize) {
    final chunk = list.sublist(i, i + chunkSize > list.length ? list.length : i + chunkSize);
    final placeholders = List.filled(chunk.length, '?').join(',');
    final rows = await db.rawQuery(
      'SELECT group_id, name_zh, name_en FROM stop_group WHERE group_id IN ($placeholders)',
      chunk,
    );
    for (final r in rows) {
      final gid = r['group_id'] as String?;
      if (gid == null) continue;
      final zh = _cleanDisplayName(r['name_zh'] as String?);
      final en = _cleanDisplayName(r['name_en'] as String?);
      final name = zh.isNotEmpty ? zh : en;
      if (name.isNotEmpty) out[gid] = name;
    }
  }
  return out;
}

Future<Map<String, String>> _loadRouteDestinations(
  Database db,
  Set<(String, String)> pairs,
) async {
  final out = <String, String>{};
  if (pairs.isEmpty) return out;
  final routeCodes = pairs.map((p) => p.$2).toSet().toList(growable: false);
  const chunkSize = 400;
  for (var i = 0; i < routeCodes.length; i += chunkSize) {
    final chunk = routeCodes.sublist(
      i,
      i + chunkSize > routeCodes.length ? routeCodes.length : i + chunkSize,
    );
    final placeholders = List.filled(chunk.length, '?').join(',');
    final rows = await db.rawQuery(
      '''
      SELECT UPPER(operator) AS op, UPPER(route_code) AS rc,
             UPPER(COALESCE(bound, '')) AS b, dest_zh, dest_en
      FROM route
      WHERE UPPER(route_code) IN ($placeholders)
      ''',
      chunk,
    );
    for (final r in rows) {
      final op = (r['op'] as String?) ?? '';
      final rc = (r['rc'] as String?) ?? '';
      if (!pairs.contains((op, rc))) continue;
      final b = (r['b'] as String?) ?? '';
      final zh = _cleanDisplayName(r['dest_zh'] as String?);
      final en = _cleanDisplayName(r['dest_en'] as String?);
      final dest = zh.isNotEmpty ? zh : en;
      if (dest.isEmpty) continue;
      out.putIfAbsent('$op|$rc|$b', () => dest);
      out.putIfAbsent('$op|$rc|', () => dest);
    }
  }
  return out;
}

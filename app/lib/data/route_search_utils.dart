import '../places/smart_search_utils.dart';
import 'models.dart';

/// Parsed components of a Hong Kong transit route code for natural alphanumeric
/// sorting (e.g. `1 < 2 < 10 < 10A < 101`, `A11 < E11 < N11 < S1`).
class _NaturalRouteKey {
  const _NaturalRouteKey({
    required this.prefix,
    required this.number,
    required this.suffix,
    required this.raw,
  });

  final String prefix;
  final int number;
  final String suffix;
  final String raw;
}

final RegExp _routeCodePattern = RegExp(r'^([A-Z]*)(\d+)(.*)$');

_NaturalRouteKey _parseNaturalRouteKey(String code) {
  final raw = code.trim().toUpperCase();
  final match = _routeCodePattern.firstMatch(raw);
  if (match == null) {
    return _NaturalRouteKey(
      prefix: raw,
      number: 999999,
      suffix: '',
      raw: raw,
    );
  }
  return _NaturalRouteKey(
    prefix: match.group(1) ?? '',
    number: int.tryParse(match.group(2) ?? '') ?? 999999,
    suffix: match.group(3) ?? '',
    raw: raw,
  );
}

/// Natural alphanumeric comparator for Hong Kong transit route codes.
///
/// Orders pure-numeric codes before letter-prefixed codes (`1 < 2 < 10 < 10A < 101`),
/// then orders letter prefixes alphabetically (`A < E < N < S`).
int compareRouteCodesNatural(String a, String b) {
  final ka = _parseNaturalRouteKey(a);
  final kb = _parseNaturalRouteKey(b);

  // Pure numeric routes precede letter-prefixed routes.
  final aHasPrefix = ka.prefix.isNotEmpty;
  final bHasPrefix = kb.prefix.isNotEmpty;
  if (aHasPrefix != bHasPrefix) {
    return aHasPrefix ? 1 : -1;
  }

  final prefixCmp = ka.prefix.compareTo(kb.prefix);
  if (prefixCmp != 0) return prefixCmp;

  final numCmp = ka.number.compareTo(kb.number);
  if (numCmp != 0) return numCmp;

  final suffixCmp = ka.suffix.compareTo(kb.suffix);
  if (suffixCmp != 0) return suffixCmp;

  return ka.raw.compareTo(kb.raw);
}

/// Coarse ~100m GPS bucket string for lightweight in-memory cache keys.
String gpsCacheBucket({
  required bool gpsEnabled,
  double? userLat,
  double? userLon,
}) {
  if (!gpsEnabled || userLat == null || userLon == null) return 'off';
  final latBucket = (userLat * 1000).round();
  final lonBucket = (userLon * 1000).round();
  return '$latBucket,$lonBucket';
}

/// Collapsed search entry pairing outbound (`O`) and inbound (`I`) directions
/// of the same route (when both exist) plus display-only tags and distance.
class RouteSearchEntry {
  const RouteSearchEntry({
    required this.key,
    required this.primary,
    this.opposite,
    this.tags = const [],
    this.nearestDistanceMeters,
  });

  final String key;
  final TransitRoute primary;
  final TransitRoute? opposite;
  final List<String> tags;
  final double? nearestDistanceMeters;

  bool get hasDirectionToggle => opposite != null;

  TransitRoute routeForPreferredBound(String? preferredBound) {
    if (opposite == null || preferredBound == null) return primary;
    final pref = preferredBound.trim().toUpperCase();
    if (opposite!.bound.trim().toUpperCase() == pref) return opposite!;
    return primary;
  }
}

final RegExp _pierBadgePattern = RegExp(r'(?:碼頭|Pier)\s*(\d+)', caseSensitive: false);
final RegExp _circularPattern = RegExp(r'循環|circular', caseSensitive: false);

/// Derives concise display-only nature & ferry tags for [route].
/// Never mutates `route.routeUid` or routing/matching keys.
List<String> deriveRouteTags(TransitRoute route) {
  final tags = <String>[];
  final codeUp = route.routeCode.trim().toUpperCase();
  final modeUp = route.mode.trim().toUpperCase();
  final combinedZh = '${route.origZh} ${route.destZh}';
  final combinedEn = '${route.origEn} ${route.destEn}';
  final combined = '$combinedZh $combinedEn';

  if (_circularPattern.hasMatch(combined)) {
    tags.add('循環線');
  }
  if (RegExp(r'^N\d+').hasMatch(codeUp) || codeUp.startsWith('NA')) {
    tags.add('通宵');
  }
  if (route.svcType.isNotEmpty && route.svcType != '1') {
    tags.add('特別班');
  }

  if (modeUp == 'FERRY' || route.operatorCode.toUpperCase() == 'FERRY') {
    if (combined.contains('天星') || combinedEn.toLowerCase().contains('star ferry')) {
      tags.add('天星小輪');
    } else if (combined.contains('街渡') || combinedEn.toLowerCase().contains('kaito')) {
      tags.add('街渡');
    } else if (combined.contains('橫水渡') ||
        combinedEn.toLowerCase().contains('inter-island')) {
      tags.add('橫水渡');
    } else if (combined.contains('高速') ||
        combinedEn.toLowerCase().contains('fast')) {
      tags.add('高速船');
    } else if (combined.contains('普通') ||
        combinedEn.toLowerCase().contains('ordinary')) {
      tags.add('普通渡輪');
    }
    final pierMatch = _pierBadgePattern.firstMatch(combined);
    if (pierMatch != null) {
      tags.add('${pierMatch.group(1)}號碼頭');
    }
  }

  return tags;
}

bool _isCircularRoute(TransitRoute route) =>
    _circularPattern.hasMatch('${route.origZh} ${route.destZh} ${route.origEn} ${route.destEn}');

String _normalizeTerminusStem(String zh, String en) {
  final base = zh.trim().isNotEmpty ? zh : en;
  return normalizeBlockPhaseSuffix(simplifyTransitDisplayName(base));
}

/// Strips `HKI-`, `KLN-`, `NT-` region prefix from GMB route codes for matching/sorting.
String stripGmbRegionPrefixCode(String operatorCode, String routeCode) {
  final trimmed = routeCode.trim();
  if (operatorCode.trim().toUpperCase() == 'GMB') {
    final m = RegExp(r'^(?:HKI|KLN|NT)-(.+)$', caseSensitive: false)
        .firstMatch(trimmed);
    if (m != null) return m.group(1)!.trim();
  }
  return trimmed;
}

String _cleanRouteCodeUp(TransitRoute route) =>
    stripGmbRegionPrefixCode(route.operatorCode, route.routeCode).toUpperCase();

String _matchTierKey(TransitRoute route, String query) {
  final q = query.trim().toUpperCase();
  if (q.isEmpty) return '0';
  final codeUp = _cleanRouteCodeUp(route);
  if (codeUp == q) return '0';
  if (codeUp.startsWith(q)) return '1';
  return '2';
}

/// Deduplicates near-identical same-direction variants (boosting `svc_type == '1'`),
/// collapses matching `O`/`I` direction pairs into single [RouteSearchEntry] rows,
/// and sorts with natural alphanumeric ordering plus GPS proximity tie-breaking
/// when [gpsEnabled] is `true` and [distancesByRouteUid] contains distances.
List<RouteSearchEntry> buildRouteSearchEntries({
  required List<TransitRoute> routes,
  String query = '',
  bool gpsEnabled = false,
  Map<String, double> distancesByRouteUid = const {},
}) {
  if (routes.isEmpty) return const [];

  // 1. Prioritize mainline `svc_type == '1'` and deduplicate near-identical
  //    same-direction variants (keeping distinct termini & circular variants).
  final ordered = List<TransitRoute>.from(routes)
    ..sort((a, b) {
      final sa = a.svcType == '1' ? 0 : 1;
      final sb = b.svcType == '1' ? 0 : 1;
      if (sa != sb) return sa.compareTo(sb);
      final codeCmp = compareRouteCodesNatural(a.routeCode, b.routeCode);
      if (codeCmp != 0) return codeCmp;
      final opCmp = a.operatorCode.compareTo(b.operatorCode);
      if (opCmp != 0) return opCmp;
      return a.bound.compareTo(b.bound);
    });

  final dedupedByVariant = <String, TransitRoute>{};
  for (final r in ordered) {
    final origStem = _normalizeTerminusStem(r.origZh, r.origEn);
    final destStem = _normalizeTerminusStem(r.destZh, r.destEn);
    final circularKey = _isCircularRoute(r) ? '|C:${r.routeUid}' : '';
    final variantKey =
        '${r.operatorCode.toUpperCase()}|${r.routeCode.trim().toUpperCase()}|${r.bound.trim().toUpperCase()}|$origStem|$destStem$circularKey';
    dedupedByVariant.putIfAbsent(variantKey, () => r);
  }
  final deduped = dedupedByVariant.values.toList();

  // 2. Collapse matching outbound (`O`) / inbound (`I`) pairs into 1 entry.
  final used = <int>{};
  final entries = <RouteSearchEntry>[];

  for (var i = 0; i < deduped.length; i++) {
    if (used.contains(i)) continue;
    final r = deduped[i];
    TransitRoute? opp;

    if (!_isCircularRoute(r)) {
      final rBound = r.bound.trim().toUpperCase();
      if (rBound == 'O' || rBound == 'I') {
        final targetBound = rBound == 'O' ? 'I' : 'O';
        for (var j = i + 1; j < deduped.length; j++) {
          if (used.contains(j)) continue;
          final cand = deduped[j];
          if (cand.operatorCode.toUpperCase() == r.operatorCode.toUpperCase() &&
              cand.routeCode.trim().toUpperCase() == r.routeCode.trim().toUpperCase() &&
              cand.bound.trim().toUpperCase() == targetBound &&
              cand.svcType == r.svcType) {
            opp = cand;
            used.add(j);
            break;
          }
        }
      }
    }

    // Prefer outbound `O` as primary when both directions exist.
    final primary =
        (opp != null && r.bound.trim().toUpperCase() == 'I' && opp.bound.trim().toUpperCase() == 'O')
            ? opp
            : r;
    final secondary = identical(primary, r) ? opp : r;

    double? nearestDist;
    if (gpsEnabled) {
      final d1 = distancesByRouteUid[primary.routeUid];
      final d2 = secondary != null ? distancesByRouteUid[secondary.routeUid] : null;
      if (d1 != null && d2 != null) {
        nearestDist = d1 < d2 ? d1 : d2;
      } else {
        nearestDist = d1 ?? d2;
      }
    }

    entries.add(
      RouteSearchEntry(
        key: '${primary.operatorCode}:${primary.routeCode}:${primary.svcType}:${_isCircularRoute(primary) ? primary.routeUid : "pair"}',
        primary: primary,
        opposite: secondary,
        tags: deriveRouteTags(primary),
        nearestDistanceMeters: nearestDist,
      ),
    );
  }

  // 3. Final sort: match tier -> (GPS proximity when enabled & same tier)
  //    -> natural alphanumeric route code -> svc_type '1' first -> operator.
  final q = query.trim().toUpperCase();
  entries.sort((a, b) {
    final ta = _matchTierKey(a.primary, q);
    final tb = _matchTierKey(b.primary, q);

    if (q.isNotEmpty) {
      final aCode = _cleanRouteCodeUp(a.primary);
      final bCode = _cleanRouteCodeUp(b.primary);
      final aExact = aCode == q;
      final bExact = bCode == q;
      if (aExact != bExact) return aExact ? -1 : 1;

      final aPrefix = aCode.startsWith(q);
      final bPrefix = bCode.startsWith(q);
      if (aPrefix != bPrefix) return aPrefix ? -1 : 1;
    }

    // Within the same match tier when GPS is enabled, closer route ranks first.
    if (gpsEnabled && ta == tb) {
      final da = a.nearestDistanceMeters;
      final db = b.nearestDistanceMeters;
      if (da != null && db != null && (da - db).abs() > 1e-6) {
        return da.compareTo(db);
      }
      if (da != null && db == null) return -1;
      if (da == null && db != null) return 1;
    }

    final codeCmp = compareRouteCodesNatural(
      _cleanRouteCodeUp(a.primary),
      _cleanRouteCodeUp(b.primary),
    );
    if (codeCmp != 0) return codeCmp;

    final sa = a.primary.svcType == '1' ? 0 : 1;
    final sb = b.primary.svcType == '1' ? 0 : 1;
    if (sa != sb) return sa.compareTo(sb);

    return a.primary.operatorCode.compareTo(b.primary.operatorCode);
  });

  return entries;
}

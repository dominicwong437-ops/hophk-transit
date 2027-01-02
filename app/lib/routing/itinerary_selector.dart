// Final selection of itineraries to show: Pareto frontier + route-family diversity fill, then
// ONE deterministic comparator. Pure Dart; no OD- or route-specific logic.

import 'routing_models.dart';

int _cost(JourneyItinerary it) => it.generalizedCostSec ?? it.totalTimeSec;
int _fare(JourneyItinerary it) => it.totalFareCents ?? (1 << 30); // unknown fare is "worst", never 0

bool _disrupted(JourneyItinerary it) => it.effectiveTags.contains(ItineraryTag.disrupted);

/// disrupted last -> generalized cost asc -> total time asc -> total fare asc.
int compareItineraries(JourneyItinerary a, JourneyItinerary b) {
  final da = _disrupted(a) ? 1 : 0;
  final db = _disrupted(b) ? 1 : 0;
  if (da != db) return da - db;
  final c = _cost(a).compareTo(_cost(b));
  if (c != 0) return c;
  final t = a.totalTimeSec.compareTo(b.totalTimeSec);
  if (t != 0) return t;
  return _fare(a).compareTo(_fare(b));
}

bool _dominates(JourneyItinerary a, JourneyItinerary b) {
  final le = _cost(a) <= _cost(b) && _fare(a) <= _fare(b) && a.transfers <= b.transfers;
  final lt = _cost(a) < _cost(b) || _fare(a) < _fare(b) || a.transfers < b.transfers;
  return le && lt;
}

Set<String> _familyKeys(JourneyItinerary it) {
  final t = it.transitLegs;
  if (t.isEmpty) return const {};
  return {
    '${t.first.operatorCode}|${t.first.routeCode}',
    '${t.last.operatorCode}|${t.last.routeCode}',
  };
}

String? _firstLegKey(JourneyItinerary it) {
  final t = it.transitLegs;
  if (t.isEmpty) return null;
  final first = t.first;
  return '${first.operatorCode.toUpperCase()}|${first.routeCode.toUpperCase()}|${first.bound.toUpperCase()}';
}

List<JourneyItinerary> selectItineraries(
  List<JourneyItinerary> candidates, {
  int minResults = 5,
  int maxResults = 10,
  bool directWalkFirst = false,
  bool fillToMax = false,
}) {
  // 1. Partition: disrupted options only compete among themselves, never displace healthy ones.
  final healthy = [for (final c in candidates) if (!_disrupted(c)) c];
  final disrupted = [for (final c in candidates) if (_disrupted(c)) c];

  List<JourneyItinerary> frontier(List<JourneyItinerary> pool) => [
        for (final a in pool)
          if (!pool.any((b) => !identical(a, b) && _dominates(b, a))) a,
      ];

  // 2. Pareto frontier on (generalized cost, fare, transfers).
  final selected = frontier(healthy);

  // 3. Backfill healthy candidates up to healthyTarget (maxResults when fillToMax, else minResults),
  // preferring unseen route families and capping same first-leg variants at 3 when alternatives exist.
  final healthyTarget = fillToMax ? maxResults : minResults;
  final healthyRest = [for (final c in healthy) if (!selected.contains(c)) c];
  final seen = {for (final s in selected) ..._familyKeys(s)};
  final firstLegCounts = <String, int>{};
  for (final s in selected) {
    final k = _firstLegKey(s);
    if (k != null) firstLegCounts[k] = (firstLegCounts[k] ?? 0) + 1;
  }

  while (selected.length < healthyTarget && healthyRest.isNotEmpty) {
    final hasUncapped = healthyRest.any((c) {
      final k = _firstLegKey(c);
      return k == null || (firstLegCounts[k] ?? 0) < 3;
    });
    healthyRest.sort((a, b) {
      if (hasUncapped) {
        final ak = _firstLegKey(a);
        final bk = _firstLegKey(b);
        final aCapped = (ak != null && (firstLegCounts[ak] ?? 0) >= 3) ? 1 : 0;
        final bCapped = (bk != null && (firstLegCounts[bk] ?? 0) >= 3) ? 1 : 0;
        if (aCapped != bCapped) return aCapped - bCapped;
      }
      final na = _familyKeys(a).difference(seen).length;
      final nb = _familyKeys(b).difference(seen).length;
      if (na != nb) return nb - na;
      return compareItineraries(a, b);
    });
    final pick = healthyRest.removeAt(0);
    selected.add(pick);
    seen.addAll(_familyKeys(pick));
    final pk = _firstLegKey(pick);
    if (pk != null) firstLegCounts[pk] = (firstLegCounts[pk] ?? 0) + 1;
  }

  // 3b. Only backfill disrupted options if healthy candidates didn't even reach minResults.
  if (selected.length < minResults && disrupted.isNotEmpty) {
    final disruptedRest = [for (final c in disrupted) if (!selected.contains(c)) c];
    while (selected.length < minResults && disruptedRest.isNotEmpty) {
      disruptedRest.sort((a, b) {
        final na = _familyKeys(a).difference(seen).length;
        final nb = _familyKeys(b).difference(seen).length;
        if (na != nb) return nb - na;
        return compareItineraries(a, b);
      });
      final pick = disruptedRest.removeAt(0);
      selected.add(pick);
      seen.addAll(_familyKeys(pick));
    }
  }

  // 4. Single comparator, then cap (keeping walk-only first when short-walk rule is active).
  selected.sort(compareItineraries);
  if (directWalkFirst) {
    final walkIdx = selected.indexWhere((i) => i.transitLegCount == 0);
    if (walkIdx > 0) {
      final w = selected.removeAt(walkIdx);
      selected.insert(0, w);
    }
  }
  return selected.length > maxResults ? selected.sublist(0, maxResults) : selected;
}

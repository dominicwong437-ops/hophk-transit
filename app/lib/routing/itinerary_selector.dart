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

List<JourneyItinerary> selectItineraries(
  List<JourneyItinerary> candidates, {
  int minResults = 5,
  int maxResults = 10,
  bool directWalkFirst = false,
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

  // 3. Fill up to minResults with the candidates adding the most unseen route families.
  final rest = [for (final c in [...healthy, ...disrupted]) if (!selected.contains(c)) c];
  final seen = {for (final s in selected) ..._familyKeys(s)};
  while (selected.length < minResults && rest.isNotEmpty) {
    rest.sort((a, b) {
      final da = _disrupted(a) ? 1 : 0;
      final db = _disrupted(b) ? 1 : 0;
      if (da != db) return da - db;
      final na = _familyKeys(a).difference(seen).length;
      final nb = _familyKeys(b).difference(seen).length;
      if (na != nb) return nb - na;
      return compareItineraries(a, b);
    });
    final pick = rest.removeAt(0);
    selected.add(pick);
    seen.addAll(_familyKeys(pick));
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

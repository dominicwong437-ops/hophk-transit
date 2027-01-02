// Pure, route-agnostic itinerary filters (RC3). No route, stop or OD names appear here;
// every rule is a general predicate over evaluated itineraries. Thresholds are documented in
// docs/ROUTING_RULES.md ("Itinerary filters").

import 'dart:math' as math;

import 'routing_models.dart';

typedef LatLon = ({double lat, double lon});
typedef StopLocator = LatLon? Function(String stopUid);

int _cost(JourneyItinerary it) => it.generalizedCostSec ?? it.totalTimeSec;

String _routeSeqKey(JourneyItinerary it) => it.transitLegs
    .map((l) =>
        '${l.mode.toUpperCase()}|${l.routeCode.toUpperCase()}|${l.bound.toUpperCase()}${l.ferryVariantCode != null && l.ferryVariantCode!.isNotEmpty ? '#${l.ferryVariantCode!.toUpperCase()}' : ''}')
    .join('>');

/// 1. Keep one itinerary per transit route sequence `(mode, routeCode, direction, ferryVariant)*`
/// (lowest generalized cost). Differing only in board/alight stop or joint-op operator is NOT a
/// different option. Order of first appearance is preserved.
List<JourneyItinerary> dedupeByRouteSequence(List<JourneyItinerary> items) {
  final best = <String, JourneyItinerary>{};
  final order = <String>[];
  for (final it in items) {
    final k = _routeSeqKey(it);
    final prev = best[k];
    if (prev == null) order.add(k);
    if (prev == null || _cost(it) < _cost(prev)) best[k] = it;
  }
  return [for (final k in order) best[k]!];
}

/// 2. Drop a k-leg transfer itinerary A (k >= 2) when some transit itinerary B with fewer
/// transit legs (1 <= legs < k) has `B.time <= A.time + max(300 s, 15% of A.time)` AND
/// `B.fare <= A.fare + HK$1` AND `B.totalWalkSec <= A.totalWalkSec + 300` (a fewer-leg option
/// does not dominate a transfer if it forces > 5 min more walking).
/// Fares must both be known; an unknown fare is never used to justify dropping.
List<JourneyItinerary> dropMarginalTransfers(List<JourneyItinerary> items) {
  bool dominated(JourneyItinerary a) {
    if (a.transitLegCount < 2) return false;
    final delta = math.max(300, (0.15 * a.totalTimeSec).round());
    for (final b in items) {
      if (identical(a, b) ||
          b.transitLegCount < 1 ||
          b.transitLegCount >= a.transitLegCount) {
        continue;
      }
      if (a.totalFareCents == null || b.totalFareCents == null) continue;
      if (b.totalTimeSec <= a.totalTimeSec + delta &&
          b.totalFareCents! <= a.totalFareCents! + 100 &&
          b.totalWalkSec <= a.totalWalkSec + 300) {
        return true;
      }
    }
    return false;
  }

  return [for (final a in items) if (!dominated(a)) a];
}

double _bearingDeg(LatLon a, LatLon b) {
  final kx = math.cos(a.lat * math.pi / 180);
  final dx = (b.lon - a.lon) * kx;
  final dy = b.lat - a.lat;
  return math.atan2(dx, dy) * 180 / math.pi;
}

double _distSq(LatLon a, LatLon b) {
  final kx = math.cos(a.lat * math.pi / 180);
  final dx = (b.lon - a.lon) * kx;
  final dy = b.lat - a.lat;
  return dx * dx + dy * dy;
}

/// 3. When the direct walk takes <= 10 min (already scaled by the user's walk speed):
/// the walk-only itinerary stays first, every itinerary with >= 2 transit legs is dropped, and
/// a 1-leg itinerary survives only if it runs within 45 degrees of the origin->destination bearing
/// and does not backtrack (`dist(alight, dest) < dist(board, dest)`). Legs whose stop
/// coordinates cannot be located are kept (cannot be judged).
List<JourneyItinerary> suppressShortWalkTransfers(
  List<JourneyItinerary> items, {
  required int? directWalkSec,
  required LatLon origin,
  required LatLon destination,
  required StopLocator locate,
}) {
  if (directWalkSec == null || directWalkSec > 600) return items;
  final odBearing = _bearingDeg(origin, destination);
  final walkOnly = <JourneyItinerary>[];
  final rest = <JourneyItinerary>[];
  for (final it in items) {
    final n = it.transitLegCount;
    if (n == 0) {
      walkOnly.add(it);
    } else if (n >= 2) {
      continue;
    } else {
      final leg = it.transitLegs.first;
      final b = locate(leg.fromStopUid);
      final a = locate(leg.toStopUid);
      if (b == null || a == null) {
        rest.add(it);
        continue;
      }
      var diff = (_bearingDeg(b, a) - odBearing).abs() % 360;
      if (diff > 180) diff = 360 - diff;
      final forward = _distSq(a, destination) < _distSq(b, destination);
      if (diff <= 45 && forward) rest.add(it);
    }
  }
  return [...walkOnly, ...rest];
}

/// 4. Detour guard: threshold = min(1.8 x best, best + 30 min). If >= [minKeep] itineraries are within
/// the threshold, drop the rest; otherwise keep them but tag [ItineraryTag.detour].
List<JourneyItinerary> guardDetours(
  List<JourneyItinerary> items, {
  int minKeep = 3,
}) {
  if (items.isEmpty) return items;
  final best = items.map((i) => i.totalTimeSec).reduce(math.min);
  final threshold = math.min((1.8 * best).round(), best + 1800);
  final within = items.where((i) => i.totalTimeSec <= threshold).length;
  if (within >= minKeep) {
    return [for (final i in items) if (i.totalTimeSec <= threshold) i];
  }
  return [
    for (final i in items)
      i.totalTimeSec <= threshold ? i : i.copyWith(tags: {...i.tags, ItineraryTag.detour}),
  ];
}

/// 5. Premium-fare rule (AEL / cross-harbour / border), ported from the legacy router:
/// a premium itinerary is tagged [ItineraryTag.higherFare] when a non-premium alternative exists
/// and (same-side harbour trip using a cross-harbour leg and (non-premium close in time or strictly
/// overpriced)) or (strictly overpriced and non-premium close in time).
/// Tagging only; the selector decides whether tagged items are shown.
List<JourneyItinerary> applyPremiumFareRule(
  List<JourneyItinerary> items, {
  required bool sameSide,
  double dominantTimeRatio = 1.25,
}) {
  final nonPremium = [
    for (final i in items)
      if (!i.hasPremiumRoute && !i.effectiveTags.contains(ItineraryTag.disrupted)) i,
  ];
  if (nonPremium.isEmpty) return items;
  final fastest = nonPremium.map((i) => i.totalTimeSec).reduce(math.min);
  int? cheapest;
  for (final i in nonPremium) {
    final f = i.fareStatus == FareStatus.known ? i.totalFareCents : null;
    if (f != null && (cheapest == null || f < cheapest)) cheapest = f;
  }
  return [
    for (final i in items)
      if (!i.hasPremiumRoute || i.effectiveTags.contains(ItineraryTag.disrupted))
        i
      else if (_isPremiumDominated(i, fastest, cheapest, sameSide, dominantTimeRatio))
        i.copyWith(tags: {...i.tags, ItineraryTag.higherFare})
      else
        i,
  ];
}

bool _isPremiumDominated(JourneyItinerary i, int fastestNonPremium, int? cheapestNonPremium, bool sameSide, double ratio) {
  final usesCross = i.transitLegs.any((l) => l.routeClass == RouteClass.crossHarbour);
  final closeInTime = fastestNonPremium <= i.totalTimeSec * ratio;
  final overpriced = cheapestNonPremium != null && i.totalFareCents != null && i.totalFareCents! > cheapestNonPremium;
  return (sameSide && usesCross && (closeInTime || overpriced)) || (overpriced && closeInTime);
}

/// 6. Tag itineraries that use a suspended service [ItineraryTag.disrupted] and partition them
/// behind all non-disrupted ones (stable within each group).
List<JourneyItinerary> demoteDisrupted(List<JourneyItinerary> items) {
  final ok = <JourneyItinerary>[];
  final bad = <JourneyItinerary>[];
  for (final i in items) {
    if (i.transitLegs.any((l) => l.isSuspended) || i.effectiveTags.contains(ItineraryTag.disrupted)) {
      bad.add(i.copyWith(tags: {...i.tags, ItineraryTag.disrupted}));
    } else {
      ok.add(i);
    }
  }
  return [...ok, ...bad];
}

// Single assembly point for an itinerary's time, fare, BBI and generalized cost (RC1/RC2).
//
// The router search, the ranking and the UI must all read the numbers produced here:
//   * clocks, wait, ride and walk seconds are computed once, walking legs in order from the
//     departure time;
//   * fare + BBI are resolved once (the only consumer of the BBI applier);
//   * `generalizedCostSec` uses [RoutingCostWeights], the same constants the search objective
//     will use (Batch 1B), so the two cannot drift.
//
// Pure Dart, no I/O.

import 'dart:math' as math;

import 'routing_models.dart';
import 'schedule_and_fare.dart';
import 'walk_model.dart';

/// Shared cost weights (seconds-equivalent) used by BOTH search and ranking.
class RoutingCostWeights {
  const RoutingCostWeights({
    this.boardingInconvenienceSec = 150,
    this.waitTimeWeight = 1.5,
    this.mtrTransferPenaltySec = 210,
    this.sameSystemTransferPenaltySec = 330,
    this.crossModeTransferPenaltySec = 480,
    this.crossStreetTransferBufferSec = 90,
    this.maxBoardingPlusTransferPenaltySec = 660,
    this.fareWeightSecPerDollar = 75,
    this.walkScoreWeight = 1.5,
    this.badWeather = false,
    this.elderly = false,
  });

  factory RoutingCostWeights.fromConfig(
    RoutingConfig c, {
    bool elderly = false,
  }) =>
      RoutingCostWeights(
        boardingInconvenienceSec: c.boardingInconvenienceSec,
        waitTimeWeight: c.waitTimeWeight,
        mtrTransferPenaltySec: c.mtrTransferPenaltySec,
        sameSystemTransferPenaltySec: c.sameSystemTransferPenaltySec,
        crossModeTransferPenaltySec: c.crossModeTransferPenaltySec,
        crossStreetTransferBufferSec: c.crossStreetTransferBufferSec,
        maxBoardingPlusTransferPenaltySec: c.maxBoardingPlusTransferPenaltySec,
        fareWeightSecPerDollar: c.fareWeightSecPerDollar,
        walkScoreWeight: c.walkScoreWeight,
        badWeather: c.badWeather,
        elderly: elderly,
      );

  static const RoutingCostWeights defaults = RoutingCostWeights();

  final int boardingInconvenienceSec;
  final double waitTimeWeight;
  final int mtrTransferPenaltySec;
  final int sameSystemTransferPenaltySec;
  final int crossModeTransferPenaltySec;
  final int crossStreetTransferBufferSec;
  final int maxBoardingPlusTransferPenaltySec;
  final int fareWeightSecPerDollar;
  final double walkScoreWeight;
  final bool badWeather;
  final bool elderly;
}

/// A leg before evaluation. Times/fares on the wrapped legs are inputs, not final.
sealed class LegDraft {
  const LegDraft();
}

class WalkDraft extends LegDraft {
  const WalkDraft(this.leg);
  final WalkLeg leg;
}

class TransitDraft extends LegDraft {
  const TransitDraft(
    this.leg, {
    this.baseFareCents,
    this.extraPenaltySec = 0,
    this.waitUnknown = false,
  });

  /// Template leg (identity, stops, free-flow `inVehicleSec`, caution/disruption data).
  final TransitLeg leg;

  /// Undiscounted fare for this leg before BBI (null = unknown, never 0).
  final int? baseFareCents;

  /// Pre-evaluated inconvenience penalty (full-risk, near-last-service, disruption delay ...).
  final int extraPenaltySec;

  /// True when layered wait resolution found no honest wait/headway estimate.
  final bool waitUnknown;
}

class WaitEstimate {
  const WaitEstimate(this.waitSec, {this.estimated = true, this.unknown = false});
  final int waitSec;

  /// True when derived from headway rather than a live/timetable departure.
  final bool estimated;

  /// True when no honest estimate exists; the wait is counted as 0 and the itinerary is tagged
  /// [ItineraryTag.waitUnknown] (never a fabricated default).
  final bool unknown;
}

class BbiLegOutcome {
  const BbiLegOutcome({
    required this.fareCents,
    this.bbiAppliedCents = 0,
    this.bbiRuleId,
    this.bbiSourceId,
    this.bbiConfidence,
    this.bbiSourceUrl,
    this.concessionApplied,
    this.concessionExcluded,
  });
  final int? fareCents;
  final int bbiAppliedCents;
  final String? bbiRuleId;
  final String? bbiSourceId;
  final String? bbiConfidence;
  final String? bbiSourceUrl;
  final bool? concessionApplied;
  final bool? concessionExcluded;
}

typedef WaitResolver = WaitEstimate Function(TransitDraft leg, DateTime arriveAtStop);
typedef CongestionResolver = int Function(TransitDraft leg, DateTime boardClock);

/// Applies BBI to the ordered transit legs and returns one outcome per leg. The evaluator is
/// the only caller; Batch 1B plugs the real BBI rule engine in here.
typedef BbiApplier = List<BbiLegOutcome> Function(List<TransitDraft> legs);

List<BbiLegOutcome> noBbi(List<TransitDraft> legs) =>
    [for (final l in legs) BbiLegOutcome(fareCents: l.baseFareCents)];

WaitEstimate _useDraftWait(TransitDraft d, DateTime _) => WaitEstimate(d.leg.waitSec, estimated: d.leg.headwayEstimated);

int _noCongestion(TransitDraft d, DateTime _) => 0;

class EvaluationContext {
  const EvaluationContext({
    required this.departTime,
    this.fareProfile = FareProfile.adult,
    this.weights = RoutingCostWeights.defaults,
    this.waitResolver = _useDraftWait,
    this.congestionResolver = _noCongestion,
    this.transferBufferSec = 0,
    this.bbiApplier = noBbi,
    this.isContinuous,
    this.isCircular,
  });

  final DateTime departTime;
  final FareProfile fareProfile;
  final RoutingCostWeights weights;
  final WaitResolver waitResolver;
  final CongestionResolver congestionResolver;

  /// Extra seconds added to the wait of every transit boarding after the first transit leg.
  final int transferBufferSec;
  final BbiApplier bbiApplier;

  /// Optional override for leg continuity when stop ids differ (e.g. same stop group).
  final bool Function(String fromStopId, String toStopId)? isContinuous;

  /// Optional predicate identifying circular routes allowed to wrap `fromSeq > toSeq`.
  final bool Function(String routeUid)? isCircular;
}

class ItineraryEvaluator {
  const ItineraryEvaluator();

  /// Returns the evaluated itinerary, or null when an invariant fails (release builds).
  /// In debug/test builds a failing invariant throws an [AssertionError].
  JourneyItinerary? evaluate(List<LegDraft> legs, EvaluationContext ctx) {
    if (legs.isEmpty) return null;

    var clock = ctx.departTime;
    final built = <JourneyLeg>[];
    final transitDrafts = legs.whereType<TransitDraft>().toList();
    final bbi = transitDrafts.isEmpty ? const <BbiLegOutcome>[] : ctx.bbiApplier(transitDrafts);
    if (bbi.length != transitDrafts.length) return null;

    var walkSec = 0;
    var transferWalkSec = 0;
    var waitSec = 0;
    var rideSec = 0;
    var walkMeters = 0.0;
    var transitIdx = 0;
    var waitUnknown = false;
    var penalty = 0;
    var piecewiseWalkExtra = 0;
    TransitLeg? prevTransit;
    WalkLeg? pendingTransferWalk;

    for (final d in legs) {
      switch (d) {
        case WalkDraft(:final leg):
          built.add(leg);
          clock = clock.add(Duration(seconds: leg.durationSec));
          walkMeters += leg.distanceMeters;
          if (leg.walkResult != null && leg.walkResult!.climbPenaltySec > 0) {
            penalty += leg.walkResult!.climbPenaltySec;
          }
          piecewiseWalkExtra += piecewiseWalkPenaltySec(
            leg.durationSec,
            badWeather: ctx.weights.badWeather,
            isElderly: ctx.weights.elderly,
          );
          if (leg.isTransfer) {
            transferWalkSec += leg.durationSec;
            pendingTransferWalk = leg;
          } else {
            walkSec += leg.durationSec;
          }
        case TransitDraft():
          final w = ctx.waitResolver(d, clock);
          final isWaitUnknown = w.unknown || d.waitUnknown;
          var wait = isWaitUnknown ? 0 : math.max(0, w.waitSec);
          if (transitIdx > 0 && !isWaitUnknown) wait += ctx.transferBufferSec;
          waitUnknown |= isWaitUnknown;
          final board = clock.add(Duration(seconds: wait));
          final congestion = math.max(0, ctx.congestionResolver(d, board));
          final ride = d.leg.inVehicleSec + congestion;
          final alight = board.add(Duration(seconds: ride));
          final out = bbi[transitIdx];
          final leg = d.leg.copyWith(
            waitSec: wait,
            inVehicleSec: ride,
            fareCents: out.fareCents,
            clearFare: out.fareCents == null,
            fareKnown: out.fareCents != null,
            bbiAppliedCents: out.bbiAppliedCents,
            bbiRuleId: out.bbiRuleId,
            bbiSourceId: out.bbiSourceId,
            bbiConfidence: out.bbiConfidence,
            bbiSourceUrl: out.bbiSourceUrl,
            concessionApplied: out.concessionApplied,
            concessionExcluded: out.concessionExcluded,
            headwayEstimated: w.estimated,
            peakCongestionSec: congestion,
            boardClock: board,
            alightClock: alight,
          );
          built.add(leg);
          waitSec += wait;
          rideSec += ride;
          clock = alight;
          penalty += d.extraPenaltySec;
          penalty += _boardingPenalty(
            ctx.weights,
            prevTransit,
            leg,
            transferWalk: pendingTransferWalk,
          );
          pendingTransferWalk = null;
          prevTransit = leg;
          transitIdx++;
      }
    }

    final totalTimeSec = walkSec + transferWalkSec + waitSec + rideSec;
    final transitLegs = built.whereType<TransitLeg>().toList();

    // Fare + BBI (single resolution point).
    final allKnown = transitLegs.every((l) => l.fareCents != null);
    final undiscounted = transitDrafts.fold<int>(0, (a, d) => a + (d.baseFareCents ?? 0));
    final knownSubtotal = transitLegs.fold<int>(0, (a, l) => a + (l.fareCents ?? 0));
    final int? totalFare = allKnown ? knownSubtotal : null;
    final status = transitLegs.isEmpty || allKnown
        ? FareStatus.known
        : (transitLegs.any((l) => l.fareCents != null) ? FareStatus.partial : FareStatus.unknown);

    var cost = totalTimeSec + penalty;
    // Wait-time discomfort weighting (default 1.5x -> +0.5x on top of wall-clock wait).
    if (waitSec > 0 && ctx.weights.waitTimeWeight != 1.0) {
      cost += ((ctx.weights.waitTimeWeight - 1.0) * waitSec).round();
    }
    // Effective fare weighting (unknown legs NEVER treated as $0 in generalized cost!).
    int costFareCents = 0;
    for (final l in transitLegs) {
      if (l.fareCents != null) {
        costFareCents += l.fareCents!;
      } else {
        costFareCents += estimateUnknownFareCents(
          mode: l.mode,
          operatorCode: l.operatorCode,
          rideDistanceMeters: l.rideDistanceMeters ?? 3000.0,
        );
      }
    }
    if (costFareCents > 0 && ctx.weights.fareWeightSecPerDollar > 0) {
      cost += ((costFareCents / 100.0) * ctx.weights.fareWeightSecPerDollar).round();
    }
    // Piecewise nonlinear walking discomfort penalty (0-5m: 1.2x, 5-12m: 1.8x, >12m: 3.4x).
    cost += piecewiseWalkExtra;

    final allWalk = walkSec + transferWalkSec;
    final it = JourneyItinerary(
      legs: built,
      totalTimeSec: totalTimeSec,
      generalizedCostSec: cost,
      totalWalkMeters: walkMeters,
      totalWalkSec: allWalk,
      transfers: math.max(0, transitLegs.length - 1),
      fareStatus: status,
      fareProfile: ctx.fareProfile,
      totalFareCents: totalFare,
      knownFareSubtotalCents: knownSubtotal,
      hasPremiumRoute: transitLegs.any((l) => l.routeClass != RouteClass.regular),
      cautionBadges: {for (final l in transitLegs) ...l.cautionBadges}.toList(),
      disruptionWarnings: {for (final l in transitLegs) ...l.disruptionWarnings}.toList(),
      signature: _signature(built),
      tags: {if (waitUnknown) ItineraryTag.waitUnknown},
    );

    final hasConcession = transitLegs.any((l) => l.concessionApplied);
    final violations = checkInvariants(
      it,
      departTime: ctx.departTime,
      undiscountedCents: !hasConcession &&
              allKnown &&
              transitDrafts.every((d) => d.baseFareCents != null)
          ? undiscounted
          : null,
      isContinuous: ctx.isContinuous,
      isCircular: ctx.isCircular,
    );
    assert(violations.isEmpty, 'Itinerary invariant violation: ${violations.join('; ')}');
    if (violations.isNotEmpty) return null;
    return it;
  }

  static int _boardingPenalty(
    RoutingCostWeights w,
    TransitLeg? prev,
    TransitLeg cur, {
    WalkLeg? transferWalk,
  }) {
    if (prev == null) return w.boardingInconvenienceSec;
    final pm = prev.mode.toLowerCase();
    final cm = cur.mode.toLowerCase();
    final pop = prev.operatorCode.toUpperCase();
    final cop = cur.operatorCode.toUpperCase();
    final bothMtr = (pop == 'MTR' || pop == 'AEL') && (cop == 'MTR' || cop == 'AEL');
    if (bothMtr) {
      return math.min(w.maxBoardingPlusTransferPenaltySec, w.mtrTransferPenaltySec);
    }
    final isSameStop = transferWalk == null || transferWalk.distanceMeters <= 40.0;
    final sameMode = pm == cm;
    if (isSameStop && sameMode) {
      return math.min(w.maxBoardingPlusTransferPenaltySec, w.sameSystemTransferPenaltySec);
    }
    return math.min(
      w.maxBoardingPlusTransferPenaltySec,
      w.crossModeTransferPenaltySec + w.crossStreetTransferBufferSec,
    );
  }

  static String _signature(List<JourneyLeg> legs) => legs
      .map((l) => switch (l) {
            TransitLeg() => '${l.operatorCode}:${l.routeCode}:${l.bound}:${l.fromStopUid}>${l.toStopUid}',
            WalkLeg() => 'W:${l.fromId}>${l.toId}',
          })
      .join('|');

  /// Returns human-readable invariant violations (empty = OK).
  ///  1. total time == Σ(walk + wait + ride) == final alight/arrival clock − depart
  ///  2. Σ leg fare == total fare (when every leg fare is known)
  ///  3. Σ leg BBI == undiscounted − final fare
  ///  4. every leg starts where the previous one ended
  ///  5. every non-circular transit leg boards before it alights (`fromSeq < toSeq`)
  static List<String> checkInvariants(
    JourneyItinerary it, {
    required DateTime departTime,
    int? undiscountedCents,
    bool Function(String fromStopId, String toStopId)? isContinuous,
    bool Function(String routeUid)? isCircular,
  }) {
    final v = <String>[];
    final legSum = it.legs.fold<int>(0, (a, l) => a + l.durationSec);
    if (legSum != it.totalTimeSec) v.add('I1 total ${it.totalTimeSec} != Σlegs $legSum');

    var clock = departTime;
    for (final l in it.legs) {
      clock = clock.add(Duration(seconds: l.durationSec));
      if (l is TransitLeg && l.alightClock != null && l.alightClock != clock) {
        v.add('I1 clock mismatch on ${l.routeCode}');
      }
    }
    if (clock.difference(departTime).inSeconds != it.totalTimeSec) v.add('I1 clock drift');

    final tl = it.transitLegs;
    if (it.totalFareCents != null) {
      if (tl.any((l) => l.fareCents == null)) {
        v.add('I2 total fare set but a leg fare is unknown');
      } else {
        final s = tl.fold<int>(0, (a, l) => a + l.fareCents!);
        if (s != it.totalFareCents) v.add('I2 Σleg fare $s != total ${it.totalFareCents}');
      }
    }
    if (it.totalFareCents != null && undiscountedCents != null) {
      final bbi = tl.fold<int>(0, (a, l) => a + l.bbiAppliedCents);
      if (bbi != undiscountedCents - it.totalFareCents!) {
        v.add('I3 Σbbi $bbi != undiscounted $undiscountedCents - final ${it.totalFareCents}');
      }
    }

    String? prevEnd;
    for (final l in it.legs) {
      final (String start, String end) = switch (l) {
        TransitLeg() => (l.fromStopUid, l.toStopUid),
        WalkLeg() => (l.fromId, l.toId),
      };
      if (prevEnd != null && start != prevEnd && !(isContinuous?.call(prevEnd, start) ?? false)) {
        v.add('I4 gap $prevEnd -> $start');
      }
      prevEnd = end;
    }
    for (final l in tl) {
      if (l.fromSeq >= l.toSeq && !(isCircular?.call(l.routeUid) ?? false)) {
        v.add('I5 ${l.routeCode} fromSeq ${l.fromSeq} >= toSeq ${l.toSeq}');
      }
    }
    return v;
  }
}

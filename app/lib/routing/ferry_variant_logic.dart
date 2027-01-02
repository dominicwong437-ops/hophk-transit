import 'package:sqflite_common/sqlite_api.dart';

import 'routing_models.dart';
import 'schedule_and_fare.dart';

/// Shared ranking mode enum for Journey Planner and Ferry Variant filtering.
enum PlannerRankMode { recommended, fastest, cheapest, fewestTransfers, leastWalking }

/// Returns the exact official operator display name for a ferry vessel & class.
///
/// Examples:
/// - `ORD` + `STD` -> `普通渡輪 · 普通位`
/// - `ORD` + `DELUXE` -> `普通渡輪 · 豪華位`
/// - `FAST` + `STD` -> `高速船`
/// - Star Ferry `UPPER` -> `上層`
/// - Star Ferry `LOWER` -> `下層`
String officialFerryVariantLabel({
  required String variantCode,
  required String fareClass,
  bool isStarFerry = false,
}) {
  final vc = variantCode.trim().toUpperCase();
  final fc = fareClass.trim().toUpperCase();

  if (fc == 'UPPER') return '上層';
  if (fc == 'LOWER') return '下層';
  if (isStarFerry) return fc == 'DELUXE' ? '上層' : '下層';

  if (vc == 'FAST') {
    return fc == 'DELUXE' ? '高速船 · 豪華位' : '高速船';
  }
  return fc == 'DELUXE' ? '普通渡輪 · 豪華位' : '普通渡輪 · 普通位';
}

/// Immutable selectable ferry vessel & class option.
///
/// Fast (`FAST`) and ordinary/slow (`ORD`) sailings stay strictly separate —
/// never blend fast & slow schedules, ETAs, durations, or fares.
class FerryVariantOption {
  const FerryVariantOption({
    required this.variantCode,
    required this.fareClass,
    required this.label,
    required this.fareCents,
    required this.waitSec,
    required this.sailingSec,
    this.downstreamSec = 0,
    this.headwaySec,
    this.nextSailingLabel,
    this.concessionEligible,
  });

  final String variantCode;
  final String fareClass;
  final String label;
  final int fareCents;
  final int waitSec;
  final int sailingSec;

  /// Sum of downstream leg durations after this ferry leg so `fastest` judges
  /// strictly by earliest arrival time at destination, NOT raw boat speed.
  final int downstreamSec;
  final int? headwaySec;

  /// Vessel-specific next-sailing ETA/schedule label (never blended across vessels).
  final String? nextSailingLabel;

  /// Optional JoyYou concession eligibility (DELUXE cabins are excluded in HK).
  final bool? concessionEligible;

  String get id => '${variantCode.toUpperCase()}_${fareClass.toUpperCase()}';
  bool get isFast => variantCode.trim().toUpperCase() == 'FAST';
  int get arrivalOffsetSec => waitSec + sailingSec + downstreamSec;
  int get durationMinutes => (sailingSec / 60).round().clamp(1, 240);

  String get pillLabel =>
      '$label $durationMinutes 分 · \$${(fareCents / 100).toStringAsFixed(1)}';
}

/// v3-LKG safe loader reading official vessel/class variants from SQLite
/// `ferry_variant`. Returns `[]` safely when the table is absent.
Future<List<FerryVariantOption>> loadFerryVariantsForRoute(
  Database db, {
  required String routeCode,
  required String bound,
  required String fromStopCode,
  required String toStopCode,
  required String dayType,
  bool isStarFerry = false,
  int waitSec = 0,
  int downstreamSec = 0,
}) async {
  try {
    final tbl = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'ferry_variant' LIMIT 1",
    );
    if (tbl.isEmpty) return const [];

    final rows = await db.rawQuery(
      '''
      SELECT variant_code, fare_class, fare_full_cents, concession_eligible,
             duration_min_sec, duration_max_sec, headway_min_sec,
             first_time, last_time
      FROM ferry_variant
      WHERE route_code = ? AND bound = ? AND from_stop_code = ?
        AND to_stop_code = ? AND day_type = ?
      ORDER BY CASE variant_code WHEN 'ORD' THEN 0 ELSE 1 END,
               fare_full_cents ASC
      ''',
      [routeCode, bound, fromStopCode, toStopCode, dayType],
    );

    final out = <FerryVariantOption>[];
    for (final r in rows) {
      final vc = (r['variant_code'] as String?)?.trim() ?? 'ORD';
      final fc = (r['fare_class'] as String?)?.trim() ?? 'STD';
      final fullCents = (r['fare_full_cents'] as num?)?.toInt();
      if (fullCents == null) continue;
      final ceRaw = r['concession_eligible'];
      final bool? ce = ceRaw == null ? null : ((ceRaw as num).toInt() != 0);
      final minSec = (r['duration_min_sec'] as num?)?.toInt();
      final maxSec = (r['duration_max_sec'] as num?)?.toInt();
      final sailingSec = (minSec != null && maxSec != null)
          ? ((minSec + maxSec) ~/ 2)
          : (minSec ?? maxSec ?? 1800);
      final headwaySec = (r['headway_min_sec'] as num?)?.toInt();
      final effectiveWait = (headwaySec != null && headwaySec > 0)
          ? (headwaySec ~/ 2)
          : waitSec;
      final firstTime = (r['first_time'] as String?)?.trim();
      final lastTime = (r['last_time'] as String?)?.trim();
      String? schedLabel;
      if (headwaySec != null && headwaySec > 0) {
        schedLabel = '約 ${(headwaySec / 60).round()} 分鐘一班';
      } else if (firstTime != null &&
          firstTime.isNotEmpty &&
          lastTime != null &&
          lastTime.isNotEmpty) {
        schedLabel = '$firstTime–$lastTime';
      }
      out.add(
        FerryVariantOption(
          variantCode: vc,
          fareClass: fc,
          label: officialFerryVariantLabel(
            variantCode: vc,
            fareClass: fc,
            isStarFerry: isStarFerry,
          ),
          fareCents: fullCents,
          waitSec: effectiveWait,
          sailingSec: sailingSec,
          downstreamSec: downstreamSec,
          headwaySec: headwaySec,
          nextSailingLabel: schedLabel,
          concessionEligible: ce,
        ),
      );
    }
    return out;
  } catch (_) {
    return const [];
  }
}

/// Filters ferry vessel & class variants strictly according to [rankMode].
///
/// Rules:
/// 1. `cheapest` (`最平`): return ONLY the single cheapest class of the cheapest
///    vessel (e.g. `普通渡輪 · 普通位` only; exclude pricier classes & fast ferry).
/// 2. `fastest` (`最快`): compare strictly by earliest destination arrival time
///    (`waitSec + sailingSec + downstreamSec`, NOT raw boat speed):
///    - Slow arrives strictly earlier -> slow classes ONLY (e.g. `普通位`, `豪華位`).
///    - Fast arrives strictly earlier -> fast vessel & its classes ONLY.
///    - Exact arrival-time tie -> BOTH fast & slow vessels and all their classes.
/// 3. `recommended` (`推薦`), `fewestTransfers` (`少轉車`), & `leastWalking` (`少步行`): unrestricted (all).
List<FerryVariantOption> filterFerryVariantsForRankMode({
  required List<FerryVariantOption> options,
  required PlannerRankMode rankMode,
}) {
  if (options.isEmpty) return const [];

  switch (rankMode) {
    case PlannerRankMode.recommended:
    case PlannerRankMode.fewestTransfers:
    case PlannerRankMode.leastWalking:
      return List<FerryVariantOption>.unmodifiable(options);

    case PlannerRankMode.cheapest:
      final sorted = List<FerryVariantOption>.from(options)
        ..sort((a, b) {
          final fareCmp = a.fareCents.compareTo(b.fareCents);
          if (fareCmp != 0) return fareCmp;
          final vesselCmp = (a.isFast ? 1 : 0).compareTo(b.isFast ? 1 : 0);
          if (vesselCmp != 0) return vesselCmp;
          return a.arrivalOffsetSec.compareTo(b.arrivalOffsetSec);
        });
      return [sorted.first];

    case PlannerRankMode.fastest:
      final ordOptions = options.where((o) => !o.isFast).toList();
      final fastOptions = options.where((o) => o.isFast).toList();
      if (ordOptions.isEmpty) return List<FerryVariantOption>.unmodifiable(fastOptions);
      if (fastOptions.isEmpty) return List<FerryVariantOption>.unmodifiable(ordOptions);

      final minOrdArr = ordOptions
          .map((o) => o.arrivalOffsetSec)
          .reduce((a, b) => a < b ? a : b);
      final minFastArr = fastOptions
          .map((o) => o.arrivalOffsetSec)
          .reduce((a, b) => a < b ? a : b);

      if (minOrdArr < minFastArr) {
        return List<FerryVariantOption>.unmodifiable(ordOptions);
      } else if (minFastArr < minOrdArr) {
        return List<FerryVariantOption>.unmodifiable(fastOptions);
      } else {
        // Exact tie on destination arrival time: return BOTH vessels & all classes.
        return List<FerryVariantOption>.unmodifiable(options);
      }
  }
}

/// Applies [selected] ferry variant to [base] itinerary, recomputing leg timing,
/// downstream wall clocks, leg fare (respecting JoyYou & DELUXE exclusion), total duration,
/// total fare, and generalized cost so switching vessel/class updates both timeline & ranking.
JourneyItinerary applyFerryVariantToItinerary({
  required JourneyItinerary base,
  required int ferryLegIndex,
  required FerryVariantOption selected,
}) {
  if (ferryLegIndex < 0 || ferryLegIndex >= base.legs.length) return base;
  final target = base.legs[ferryLegIndex];
  if (target is! TransitLeg) return base;

  final isDeluxe = selected.fareClass.toUpperCase() == 'DELUXE';
  final concessionExcluded = isDeluxe || selected.concessionEligible == false;
  final effectiveFare = applyFareProfileAndBbi(
    adultFareCents: selected.fareCents,
    fareProfile: base.fareProfile,
    concessionExcluded: concessionExcluded,
  );
  final newFareCents = effectiveFare.finalFareCents ?? selected.fareCents;

  final oldDurationSec = target.durationSec;
  final newDurationSec = selected.waitSec + selected.sailingSec;
  final deltaDurationSec = newDurationSec - oldDurationSec;
  final deltaWaitSec = selected.waitSec - target.waitSec;
  final oldFareCents = target.fareCents ?? selected.fareCents;
  final deltaFareCents = newFareCents - oldFareCents;

  final DateTime? newBoardClock = target.boardClock?.add(Duration(seconds: deltaWaitSec));
  final DateTime? newAlightClock = newBoardClock?.add(Duration(seconds: selected.sailingSec));

  final updatedLeg = target.copyWith(
    waitSec: selected.waitSec,
    inVehicleSec: selected.sailingSec,
    fareCents: newFareCents,
    fareKnown: true,
    adultFareCents: selected.fareCents,
    routeFullFareCents: selected.fareCents,
    fareSource: 'ferry_variant',
    concessionApplied: effectiveFare.concessionApplied,
    concessionExcluded: effectiveFare.concessionExcluded,
    headwaySec: selected.headwaySec ?? target.headwaySec,
    ferryVariantCode: selected.variantCode.toUpperCase(),
    ferryFareClass: selected.fareClass.toUpperCase(),
    deluxeConcessionExcluded: isDeluxe,
    boardClock: newBoardClock,
    alightClock: newAlightClock,
  );

  final newLegs = List<JourneyLeg>.from(base.legs);
  newLegs[ferryLegIndex] = updatedLeg;

  // Shift downstream transit leg clocks by deltaDurationSec so timeline arrival clocks stay consistent.
  if (deltaDurationSec != 0) {
    for (int i = ferryLegIndex + 1; i < newLegs.length; i++) {
      final l = newLegs[i];
      if (l is TransitLeg && (l.boardClock != null || l.alightClock != null)) {
        newLegs[i] = l.copyWith(
          boardClock: l.boardClock?.add(Duration(seconds: deltaDurationSec)),
          alightClock: l.alightClock?.add(Duration(seconds: deltaDurationSec)),
        );
      }
    }
  }

  final newTotalTimeSec = newLegs.fold<int>(0, (sum, l) => sum + l.durationSec);
  int? newTotalFareCents;
  var knownSubtotal = 0;
  var allKnown = true;
  for (final l in newLegs) {
    if (l is TransitLeg) {
      if (l.fareKnown && l.fareCents != null) {
        knownSubtotal += l.fareCents!;
      } else {
        allKnown = false;
      }
    }
  }
  if (allKnown) {
    newTotalFareCents = knownSubtotal;
  } else if (base.totalFareCents != null && target.fareCents != null) {
    newTotalFareCents = base.totalFareCents! - target.fareCents! + newFareCents;
  }

  // Recompute generalizedCostSec incrementally using unified weights (wait 1.5x, fare 75s/HK$1).
  final int? newGenCost = base.generalizedCostSec == null
      ? null
      : (base.generalizedCostSec! +
          deltaDurationSec +
          (0.5 * deltaWaitSec).round() +
          ((deltaFareCents / 100.0) * 75.0).round());

  return JourneyItinerary(
    legs: newLegs,
    totalTimeSec: newTotalTimeSec,
    totalWalkMeters: base.totalWalkMeters,
    totalWalkSec: base.totalWalkSec,
    transfers: base.transfers,
    fareStatus: allKnown ? FareStatus.known : base.fareStatus,
    fareProfile: base.fareProfile,
    generalizedCostSec: newGenCost,
    totalFareCents: newTotalFareCents,
    knownFareSubtotalCents: knownSubtotal,
    hasPremiumRoute: base.hasPremiumRoute,
    tags: base.tags,
    backtrackPenaltySec: base.backtrackPenaltySec,
    cautionBadges: base.cautionBadges,
    disruptionWarnings: base.disruptionWarnings,
    timeLabel: base.timeLabel,
    signature: base.signature,
  );
}

/// Computes the minimum total time and minimum total fare across all active
/// (variant-adjusted) itineraries so `最快`/`最平` badges update live.
({int? minTimeSec, int? minFareCents}) computeActiveFastestCheapest(
  List<JourneyItinerary> activeItineraries,
) {
  int? minTime;
  int? minFare;
  for (final it in activeItineraries) {
    if (minTime == null || it.totalTimeSec < minTime) {
      minTime = it.totalTimeSec;
    }
    final fare = it.totalFareCents;
    if (fare != null && (minFare == null || fare < minFare)) {
      minFare = fare;
    }
  }
  return (minTimeSec: minTime, minFareCents: minFare);
}

// Pure-Dart T21 helpers:
// - Option 1 alighting display values (stop count, HKT `est. arrival HH:MM`)
// - Conservative `earliestBoardTime` catchable-ETA filter + Tight (<120s) flag
// - Stale ETA never filters; all-filtered falls back to static headway & re-queries
//   `estimateWaitAndHeadway` + `isWithinFirstLast` at updated arrival interval
// - Depart-now leg-1 live-ETA cascade (never alters offline ranking on stale/uncatchable)
// - HKT service-day dot semantics (Green / Amber <=30m to last_time / Grey ended / Red disrupted)

import '../eta/eta_models.dart';
import 'routing_graph.dart';
import 'routing_models.dart';
import 'schedule_and_fare.dart';

/// Tight connection threshold (0 <= margin < 120s).
const int kTightConnectionThresholdSec = 120;

/// Small default boarding buffer added to conservative walk time.
const int kDefaultBoardingBufferSec = 30;

/// Near-last-service amber threshold (<= 30 min to `last_time`).
const int kNearLastServiceThresholdSec = 1800;

enum ServiceDotStatus {
  inService,
  nearLastService,
  ended,
  disrupted,
}

/// Convert any [DateTime] to Hong Kong Time (UTC+8) wall-clock fields.
DateTime toHktWallClock(DateTime dt) {
  final utc = dt.toUtc();
  return utc.add(const Duration(hours: 8));
}

/// Format a [DateTime] as `HH:MM` in HKT (`UTC+8`).
String formatHktHhMm(DateTime dt) {
  final hkt = toHktWallClock(dt);
  final hh = hkt.hour.toString().padLeft(2, '0');
  final mm = hkt.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}

/// Number of stops ridden on a transit leg (`|toSeq - fromSeq|`).
int legStopCount(TransitLeg leg) {
  final diff = (leg.toSeq - leg.fromSeq).abs();
  return diff > 0 ? diff : 1;
}

/// Compute HKT service-day dot status for a transit leg at [atUtc].
///
/// Guardrails (Muse+Gemini seq 78/80):
/// - `disrupted` (Red) is strictly reserved for `DisruptionOverlay` abnormal notices/suspensions.
/// - `ended` (Grey) when outside applicable `first_last` window (incl. post-midnight >= 24:00).
/// - `nearLastService` (Amber) when `0 <= remainingSecondsUntilLastService <= 1800` (30 min).
/// - `inService` (Green) otherwise.
ServiceDotStatus computeServiceDotStatus({
  required List<RoutingFirstLast> firstLastRows,
  required DateTime atUtc,
  required bool isPublicHoliday,
  bool? prevDayIsPublicHoliday,
  required bool hasDisruption,
}) {
  if (hasDisruption) return ServiceDotStatus.disrupted;
  if (firstLastRows.isEmpty) return ServiceDotStatus.inService;

  final hkt = toHktWallClock(atUtc);
  final timeSec = hkt.hour * 3600 + hkt.minute * 60 + hkt.second;
  final serviceDate = DateTime.utc(hkt.year, hkt.month, hkt.day);

  // If early morning (e.g. 00:40 HKT), check whether previous service day's
  // overnight route (>= 24:00:00) is still running or within 30 min of ending.
  var rem = remainingSecondsUntilLastService(
    rows: firstLastRows,
    timeSec: timeSec,
    date: serviceDate,
    isPublicHoliday: isPublicHoliday,
  );
  if (rem == null && timeSec < 5 * 3600) {
    final prevDay = serviceDate.subtract(const Duration(days: 1));
    final prevRem = remainingSecondsUntilLastService(
      rows: firstLastRows,
      timeSec: timeSec + 86400,
      date: prevDay,
      isPublicHoliday: prevDayIsPublicHoliday ?? false,
    );
    if (prevRem != null) {
      rem = prevRem;
    }
  }
  if (rem == null) {
    final openToday = isWithinFirstLast(
      rows: firstLastRows,
      timeSec: timeSec,
      date: serviceDate,
      isPublicHoliday: isPublicHoliday,
    );
    var openPrev = false;
    if (!openToday && timeSec < 5 * 3600) {
      final prevDay = serviceDate.subtract(const Duration(days: 1));
      openPrev = isWithinFirstLast(
        rows: firstLastRows,
        timeSec: timeSec + 86400,
        date: prevDay,
        isPublicHoliday: prevDayIsPublicHoliday ?? false,
      );
    }
    if (!openToday && !openPrev) return ServiceDotStatus.ended;
    return ServiceDotStatus.inService;
  }
  if (rem <= kNearLastServiceThresholdSec) {
    return ServiceDotStatus.nearLastService;
  }
  return ServiceDotStatus.inService;
}

class LegEtaEvaluation {
  const LegEtaEvaluation({
    required this.earliestBoardTimeUtc,
    required this.estBoardTimeUtc,
    required this.estArrivalTimeUtc,
    required this.waitSec,
    required this.headwaySec,
    required this.usingLiveEta,
    required this.isStaleData,
    required this.isTight,
    required this.fellBackToStatic,
    required this.filteredOutCount,
    required this.catchableEntries,
    required this.nextComfortableEntry,
    required this.serviceDot,
    required this.withinServiceAtArrival,
    required this.rawEtaStatus,
  });

  final DateTime earliestBoardTimeUtc;
  final DateTime estBoardTimeUtc;
  final DateTime estArrivalTimeUtc;
  final int waitSec;
  final int? headwaySec;
  final bool usingLiveEta;
  final bool isStaleData;
  final bool isTight;
  final bool fellBackToStatic;
  final int filteredOutCount;
  final List<EtaEntry> catchableEntries;
  final EtaEntry? nextComfortableEntry;
  final ServiceDotStatus serviceDot;
  final bool withinServiceAtArrival;
  final EtaStatus? rawEtaStatus;
}

/// Evaluate catchable ETAs, Tight flags, static headway fallback re-query, and
/// depart-now leg-1 cascade across every [TransitLeg] in [itinerary].
Map<String, LegEtaEvaluation> evaluateItineraryEtas({
  required JourneyItinerary itinerary,
  required Map<String, EtaResult> legEtas,
  required String Function(TransitLeg) etaKeyFor,
  required DateTime departureTime,
  required bool isPublicHoliday,
  required bool isDepartNow,
  RoutingGraph? graph,
  RoutingConfig config = const RoutingConfig(),
  int boardingBufferSec = kDefaultBoardingBufferSec,
}) {
  final out = <String, LegEtaEvaluation>{};
  var cursorUtc = departureTime.toUtc();
  var transitIdx = 0;

  var prevWasTransit = false;
  for (final leg in itinerary.legs) {
    if (leg is WalkLeg) {
      cursorUtc = cursorUtc.add(Duration(seconds: leg.durationSec));
      prevWasTransit = false;
      continue;
    }
    final tLeg = leg as TransitLeg;
    final key = etaKeyFor(tLeg);
    final rawEta = legEtas[key];
    // Add boarding buffer (plus transfer buffer when consecutive transit legs have no explicit walk leg).
    final effectiveBufferSec =
        prevWasTransit ? (boardingBufferSec + 30) : boardingBufferSec;
    final earliestBoardUtc = cursorUtc.add(Duration(seconds: effectiveBufferSec));
    final hktBoard = toHktWallClock(earliestBoardUtc);
    final boardDate = DateTime.utc(hktBoard.year, hktBoard.month, hktBoard.day);
    final boardSec = hktBoard.hour * 3600 + hktBoard.minute * 60 + hktBoard.second;

    final firstLastRows = graph?.firstLastByRoute[tLeg.routeUid] ?? const <RoutingFirstLast>[];
    final freqRows = graph?.frequenciesByRoute[tLeg.routeUid] ?? const <RoutingFrequency>[];
    final calRows = graph?.calendarsByRoute[tLeg.routeUid] ?? const <RoutingServiceCalendar>[];
    final hasDisruption = tLeg.isSuspended || tLeg.disruptionWarnings.isNotEmpty;

    final isStale = rawEta != null &&
        (rawEta.isStale || rawEta.status == EtaStatus.stale);
    final hasLiveCandidates = rawEta != null &&
        rawEta.entries.isNotEmpty &&
        (rawEta.status == EtaStatus.live ||
            rawEta.status == EtaStatus.scheduled ||
            rawEta.status == EtaStatus.stale);

    final catchable = <EtaEntry>[];
    var filteredOut = 0;

    if (hasLiveCandidates && !isStale) {
      for (final entry in rawEta.entries) {
        final entryUtc = _resolveEntryTimeUtc(entry, rawEta.fetchedAt);
        if (entryUtc == null) continue;
        if (entryUtc.isBefore(earliestBoardUtc)) {
          filteredOut++;
        } else {
          catchable.add(entry);
        }
      }
      catchable.sort((a, b) {
        final ta = _resolveEntryTimeUtc(a, rawEta.fetchedAt) ?? earliestBoardUtc;
        final tb = _resolveEntryTimeUtc(b, rawEta.fetchedAt) ?? earliestBoardUtc;
        return ta.compareTo(tb);
      });
    } else if (hasLiveCandidates && isStale) {
      // Guardrail: stale ETAs are NEVER used to filter out departures.
      catchable.addAll(rawEta.entries);
    }

    final fellBackToStatic = hasLiveCandidates && !isStale && catchable.isEmpty;
    final usingLive = hasLiveCandidates && !isStale && catchable.isNotEmpty;

    int waitSec = tLeg.waitSec;
    int? headwaySec = tLeg.headwaySec;
    bool withinService = true;

    // Re-query schedule headway & first/last at updated earliestBoardTime whenever
    // falling back from filtered ETAs OR on leg 2+ after a depart-now cascade.
    if (graph != null && (fellBackToStatic || (isDepartNow && transitIdx > 0))) {
      final activeSvcs = activeServiceIds(
        calendars: calRows,
        exceptionsByServiceDate: graph.calendarDatesByServiceDate,
        date: boardDate,
        isPublicHoliday: isPublicHoliday,
      );
      final (qWait, _, qHeadway) = estimateWaitAndHeadway(
        frequencies: freqRows,
        activeServices: activeSvcs,
        timeSec: boardSec,
        config: config,
      );
      waitSec = qWait;
      headwaySec = qHeadway;
      withinService = isWithinFirstLast(
        rows: firstLastRows,
        timeSec: boardSec,
        date: boardDate,
        isPublicHoliday: isPublicHoliday,
      );
    } else if (firstLastRows.isNotEmpty) {
      withinService = isWithinFirstLast(
        rows: firstLastRows,
        timeSec: boardSec,
        date: boardDate,
        isPublicHoliday: isPublicHoliday,
      );
    }

    DateTime estBoardUtc;
    var isTight = false;
    EtaEntry? nextComfortable;

    if (usingLive) {
      final firstEntry = catchable.first;
      final firstUtc = _resolveEntryTimeUtc(firstEntry, rawEta.fetchedAt) ?? earliestBoardUtc;
      final marginSec = firstUtc.difference(earliestBoardUtc).inSeconds;
      isTight = marginSec >= 0 && marginSec < kTightConnectionThresholdSec;
      for (final candidate in catchable.skip(1)) {
        final cu = _resolveEntryTimeUtc(candidate, rawEta.fetchedAt);
        if (cu != null && cu.difference(earliestBoardUtc).inSeconds >= kTightConnectionThresholdSec) {
          nextComfortable = candidate;
          break;
        }
      }
      if (isDepartNow) {
        estBoardUtc = firstUtc;
        waitSec = firstUtc.difference(cursorUtc).inSeconds.clamp(0, 86400);
      } else {
        estBoardUtc = earliestBoardUtc.add(Duration(seconds: waitSec));
      }
    } else {
      estBoardUtc = earliestBoardUtc.add(Duration(seconds: waitSec));
    }

    final estArrivalUtc = estBoardUtc.add(Duration(seconds: tLeg.inVehicleSec));
    final serviceDot = computeServiceDotStatus(
      firstLastRows: firstLastRows,
      atUtc: earliestBoardUtc,
      isPublicHoliday: isPublicHoliday,
      hasDisruption: hasDisruption,
    );

    out[key] = LegEtaEvaluation(
      earliestBoardTimeUtc: earliestBoardUtc,
      estBoardTimeUtc: estBoardUtc,
      estArrivalTimeUtc: estArrivalUtc,
      waitSec: waitSec,
      headwaySec: headwaySec,
      usingLiveEta: usingLive,
      isStaleData: isStale,
      isTight: isTight,
      fellBackToStatic: fellBackToStatic,
      filteredOutCount: filteredOut,
      catchableEntries: catchable,
      nextComfortableEntry: nextComfortable,
      serviceDot: serviceDot,
      withinServiceAtArrival: withinService,
      rawEtaStatus: rawEta?.status,
    );

    cursorUtc = estArrivalUtc;
    prevWasTransit = true;
    transitIdx++;
  }

  return out;
}

DateTime? _resolveEntryTimeUtc(EtaEntry entry, DateTime fetchedAt) {
  if (entry.etaTime != null) return entry.etaTime!.toUtc();
  if (entry.minutes != null) {
    return fetchedAt.toUtc().add(Duration(minutes: entry.minutes!));
  }
  return null;
}

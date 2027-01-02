// Schedule (calendar, holiday, calendar_date, first_last, headway/2) and
// fare rules (adult-only, section fares, unknown != 0, explicit BBI, route class).

import 'dart:math' as math;

import '../service/service_calendar.dart';
import 'routing_models.dart';

/// Parse HH:MM:SS or HH:MM into seconds since service-day midnight (supports >= 24:00:00).
int? parseServiceSeconds(String? raw) =>
    parseServiceTimeSec(raw, wrapEarlyMorning: false);

String formatYyyymmdd(DateTime dt) {
  final y = dt.year.toString().padLeft(4, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  return '$y$m$d';
}

String _normalizeDateToken(String raw) => raw.replaceAll('-', '').trim();

/// Return active service_ids for a route on the given date/holiday flag.
/// If the route has NO `service_calendar` rows, returns null so caller can apply
/// `config.requireScheduleWhenMissing`.
Set<String>? activeServiceIds({
  required List<RoutingServiceCalendar> calendars,
  required Map<String, List<RoutingCalendarDate>> exceptionsByServiceDate,
  required DateTime date,
  required bool isPublicHoliday,
}) {
  if (calendars.isEmpty) return null;
  final ymd = formatYyyymmdd(date);
  final active = <String>{};
  for (final cal in calendars) {
    final start = _normalizeDateToken(cal.startDate);
    final end = _normalizeDateToken(cal.endDate);
    bool inRange = true;
    if (start.isNotEmpty && ymd.compareTo(start) < 0) inRange = false;
    if (end.isNotEmpty && ymd.compareTo(end) > 0) inRange = false;

    bool runs = inRange && _runsOnDay(cal, date.weekday, isPublicHoliday);

    final exList = exceptionsByServiceDate['${cal.serviceId}|$ymd'];
    if (exList != null) {
      for (final ex in exList) {
        if (ex.exceptionType == 1) {
          runs = true;
        } else if (ex.exceptionType == 2) {
          runs = false;
        }
      }
    }
    if (runs) {
      active.add(cal.serviceId);
    }
  }
  return active;
}

bool _runsOnDay(RoutingServiceCalendar cal, int weekday, bool isPublicHoliday) {
  if (isPublicHoliday) return cal.ph;
  return switch (weekday) {
    DateTime.monday => cal.mon,
    DateTime.tuesday => cal.tue,
    DateTime.wednesday => cal.wed,
    DateTime.thursday => cal.thu,
    DateTime.friday => cal.fri,
    DateTime.saturday => cal.sat,
    DateTime.sunday => cal.sun,
    _ => false,
  };
}

/// Hard `first_last` gate. Returns true when no `first_last` rows exist for the route,
/// or when [timeSec] lies inside an applicable `[first_time, last_time]` window
/// (including overnight post-midnight wrap when `last_time >= 24:00:00`).
bool isWithinFirstLast({
  required List<RoutingFirstLast> rows,
  required int timeSec,
  required DateTime date,
  required bool isPublicHoliday,
}) {
  if (rows.isEmpty) return true;
  final preferredTags = _dayTypePriority(date, isPublicHoliday);
  List<RoutingFirstLast> matching = [];
  for (final tag in preferredTags) {
    matching = rows.where((r) => r.dayType.trim().toUpperCase() == tag).toList(growable: false);
    if (matching.isNotEmpty) break;
  }
  if (matching.isEmpty) {
    matching = rows;
  }
  for (final r in matching) {
    final first = parseServiceSeconds(r.firstTime);
    final last = parseServiceSeconds(r.lastTime);
    if (first == null || last == null) continue;
    if (isInServiceTimeWindow(timeSec: timeSec, startSec: first, endSec: last)) {
      return true;
    }
  }
  return false;
}

List<String> _dayTypePriority(DateTime date, bool isPublicHoliday) {
  if (isPublicHoliday || date.weekday == DateTime.sunday) {
    return const ['PH', 'SUN_PH', 'HOLIDAY', 'SUNDAY', 'SUN', 'WK_SUN', 'HOL', 'ALL'];
  }
  if (date.weekday == DateTime.saturday) {
    return const ['SAT', 'SATURDAY', 'WK_SAT', 'WEEKDAY', 'WK', 'ALL'];
  }
  return const ['WK', 'WEEKDAY', 'MON_FRI', 'ALL'];
}

/// Expected wait time in seconds: `min(headway_sec / 2, maxWaitSec)`.
/// Returns `(waitSec, isFromFrequency)`.
(int, bool) estimateWaitSeconds({
  required List<RoutingFrequency> frequencies,
  required Set<String>? activeServices,
  required int timeSec,
  required RoutingConfig config,
}) {
  int? bestHeadway;
  for (final f in frequencies) {
    if (activeServices != null && !activeServices.contains(f.serviceId)) {
      continue;
    }
    if (f.headwaySec <= 0) continue;
    final start = parseServiceSeconds(f.startTime);
    final end = parseServiceSeconds(f.endTime);
    if (start == null || end == null) continue;
    final inWindow = isInServiceTimeWindow(
      timeSec: timeSec,
      startSec: start,
      endSec: end,
    );
    if (inWindow) {
      if (bestHeadway == null || f.headwaySec < bestHeadway) {
        bestHeadway = f.headwaySec;
      }
    }
  }
  if (bestHeadway == null) {
    return (math.min(config.defaultWaitSec, config.maxWaitSec), false);
  }
  final avgWait = (bestHeadway / 2.0).round();
  return (math.min(avgWait, config.maxWaitSec), true);
}

/// Same as [estimateWaitSeconds] but also returns the matched raw headway in seconds.
(int, bool, int?) estimateWaitAndHeadway({
  required List<RoutingFrequency> frequencies,
  required Set<String>? activeServices,
  required int timeSec,
  required RoutingConfig config,
}) {
  int? bestHeadway;
  for (final f in frequencies) {
    if (activeServices != null && !activeServices.contains(f.serviceId)) {
      continue;
    }
    if (f.headwaySec <= 0) continue;
    final start = parseServiceSeconds(f.startTime);
    final end = parseServiceSeconds(f.endTime);
    if (start == null || end == null) continue;
    final inWindow = isInServiceTimeWindow(
      timeSec: timeSec,
      startSec: start,
      endSec: end,
    );
    if (inWindow) {
      if (bestHeadway == null || f.headwaySec < bestHeadway) {
        bestHeadway = f.headwaySec;
      }
    }
  }
  if (bestHeadway == null) {
    return (math.min(config.defaultWaitSec, config.maxWaitSec), false, null);
  }
  final avgWait = (bestHeadway / 2.0).round();
  return (math.min(avgWait, config.maxWaitSec), true, bestHeadway);
}

/// Typical HK headway (seconds) by `(operator, mode, isPeak)` used ONLY as tier 3
/// when a route lacks active `frequency` rows. Returns `null` for unknown modes so
/// callers mark `ItineraryTag.waitUnknown` instead of fabricating 600s.
int? modeTypicalHeadwaySec({
  required String operatorCode,
  required String mode,
  required bool isPeak,
}) {
  final op = operatorCode.trim().toUpperCase();
  final m = mode.trim().toLowerCase();
  if (op == 'AEL' || m == 'ael') return 600; // 10 min
  if (op == 'MTR' || m == 'mtr') {
    return isPeak ? 240 : 360; // 4–6 min
  }
  if (op == 'LRT' || m == 'lrt') {
    return isPeak ? 420 : 540; // 7–9 min per individual LRT route
  }
  if (op == 'TRAM' || m == 'tram') return 360; // 6 min
  if (op == 'FERRY' || m == 'ferry') return 1800; // 30 min
  if (op == 'GMB' || m == 'gmb' || m == 'minibus') {
    return isPeak ? 600 : 720; // 10–12 min
  }
  if (m == 'bus' ||
      op == 'KMB' ||
      op == 'CTB' ||
      op == 'LWB' ||
      op == 'NLB' ||
      op == 'MTR_BUS' ||
      op == 'LRTFEEDER' ||
      op == 'KMB+CTB' ||
      op == 'LWB+CTB') {
    return isPeak ? 720 : 900; // 12–15 min
  }
  return null;
}

/// Conservative median adult fare (in HK cents) by mode and ride distance used ONLY
/// inside generalized-cost calculations when a route's fare is missing from the DB
/// (NEVER treat unknown fare as `$0`).
int estimateUnknownFareCents({
  required String mode,
  String operatorCode = '',
  double? rideDistanceMeters,
}) {
  final m = mode.trim().toLowerCase();
  final op = operatorCode.trim().toUpperCase();
  final distM = rideDistanceMeters ?? 4000.0;
  if (op == 'TRAM' || m == 'tram') return 330;
  if (op == 'LRT' || m == 'lrt') return distM > 4000 ? 660 : 550;
  if (op == 'AEL' || m == 'ael') return 11000;
  if (op == 'MTR' || m == 'mtr') {
    if (distM < 3000) return 550;
    if (distM < 10000) return 980;
    return 1550;
  }
  if (op == 'FERRY' || m == 'ferry') return distM > 5000 ? 1600 : 600;
  if (op == 'GMB' || m == 'gmb' || m == 'minibus') {
    return distM < 3000 ? 620 : 880;
  }
  // Franchised bus default by distance bucket
  if (distM < 3500) return 580;
  if (distM < 10000) return 820;
  return 1180;
}

/// Layered wait/headway resolver (replaces blind `defaultWaitSec = 600`):
/// 1) Live ETA wait (when within catch window),
/// 2) Active `frequency` band headway (`headway/2`, capped at `config.maxWaitSec`),
/// 3) Mode-typical headway by `(operator, mode, isPeak)` (when route is active or has `first_last`),
/// 4) Fallback: `waitSec = 0, waitUnknown = true` (tagged `ItineraryTag.waitUnknown`).
({int waitSec, bool isFromFrequency, int? headwaySec, bool waitUnknown, String source})
    resolveLayeredWait({
  required RoutingRoute route,
  required List<RoutingFrequency> frequencies,
  required Set<String>? activeServices,
  required int timeSec,
  required bool isPeak,
  required RoutingConfig config,
  int? liveEtaWaitSec,
  bool hasFirstLast = false,
}) {
  // 1) Live ETA (when caller provides a catchable live wait).
  if (liveEtaWaitSec != null && liveEtaWaitSec >= 0) {
    return (
      waitSec: math.min(liveEtaWaitSec, config.maxWaitSec),
      isFromFrequency: false,
      headwaySec: null,
      waitUnknown: false,
      source: 'live_eta',
    );
  }

  // 2) Active frequency band.
  int? bestHeadway;
  for (final f in frequencies) {
    if (activeServices != null && !activeServices.contains(f.serviceId)) {
      continue;
    }
    if (f.headwaySec <= 0) continue;
    final start = parseServiceSeconds(f.startTime);
    final end = parseServiceSeconds(f.endTime);
    if (start == null || end == null) continue;
    final inWindow = isInServiceTimeWindow(
      timeSec: timeSec,
      startSec: start,
      endSec: end,
    );
    if (inWindow) {
      if (bestHeadway == null || f.headwaySec < bestHeadway) {
        bestHeadway = f.headwaySec;
      }
    }
  }
  if (bestHeadway != null) {
    final avgWait = (bestHeadway / 2.0).round();
    return (
      waitSec: math.min(avgWait, config.maxWaitSec),
      isFromFrequency: true,
      headwaySec: bestHeadway,
      waitUnknown: false,
      source: 'frequency',
    );
  }

  // 3) Mode-typical headway (only when schedule is not explicitly missing for unknown mode).
  final typical = modeTypicalHeadwaySec(
    operatorCode: route.operatorCode,
    mode: route.mode,
    isPeak: isPeak,
  );
  if (typical != null) {
    final avgWait = (typical / 2.0).round();
    return (
      waitSec: math.min(avgWait, config.maxWaitSec),
      isFromFrequency: false,
      headwaySec: typical,
      waitUnknown: false,
      source: hasFirstLast ? 'first_last_mode_typical' : 'mode_typical',
    );
  }

  // 4) Unknown — never fabricate 600s.
  return (
    waitSec: 0,
    isFromFrequency: false,
    headwaySec: null,
    waitUnknown: true,
    source: 'unknown',
  );
}

/// True on weekday non-holiday AM 07:30-09:30 or PM 17:30-19:30 peak periods.
bool isWeekdayPeakHour(DateTime dt, {required bool isPublicHoliday}) {
  if (isPublicHoliday) return false;
  if (dt.weekday == DateTime.saturday || dt.weekday == DateTime.sunday) return false;
  final mins = dt.hour * 60 + dt.minute;
  return (mins >= 7 * 60 + 30 && mins <= 9 * 60 + 30) ||
      (mins >= 17 * 60 + 30 && mins <= 19 * 60 + 30);
}

/// True for rubber-tyred road modes subject to road traffic congestion (never rail/ferry/tram).
bool isRoadMode(String mode) {
  final m = mode.trim().toLowerCase();
  return m == 'bus' || m == 'gmb' || m == 'minibus';
}

/// Seconds remaining until the latest applicable `first_last.lastTime` at [timeSec].
/// Returns `null` when no `first_last` rows exist for the route.
int? remainingSecondsUntilLastService({
  required List<RoutingFirstLast> rows,
  required int timeSec,
  required DateTime date,
  required bool isPublicHoliday,
}) {
  if (rows.isEmpty) return null;
  final preferredTags = _dayTypePriority(date, isPublicHoliday);
  List<RoutingFirstLast> matching = [];
  for (final tag in preferredTags) {
    matching = rows.where((r) => r.dayType.trim().toUpperCase() == tag).toList(growable: false);
    if (matching.isNotEmpty) break;
  }
  if (matching.isEmpty) matching = rows;
  int? bestRemaining;
  for (final r in matching) {
    final first = parseServiceSeconds(r.firstTime);
    final last = parseServiceSeconds(r.lastTime);
    if (first == null || last == null) continue;
    int? rem;
    if (timeSec >= first && timeSec <= last) {
      rem = last - timeSec;
    } else if (last >= 86400 && (timeSec + 86400) >= first && (timeSec + 86400) <= last) {
      rem = last - (timeSec + 86400);
    }
    if (rem != null && (bestRemaining == null || rem > bestRemaining)) {
      bestRemaining = rem;
    }
  }
  return bestRemaining;
}

/// Transfer feasibility buffer from headway: `round(0.15 * headwaySec).clamp(120, 300)` (2-5 min).
int minTransferBufferSec(int headwaySec) {
  if (headwaySec <= 0) return 120;
  return (0.15 * headwaySec).round().clamp(120, 300);
}

/// Explicit 2026-04-03 HK elderly-concession ($2 / 20% off) exclusion route codes.
const Set<String> elderlyExcludedRouteCodes = {
  '848', '868', '869', '872', '872X', '887', '888', '889', '891', '893',
  'P960', 'P968',
  'H1', 'H2', 'H3', 'H4', 'HK1',
};

/// EAL stations excluded from the HK $2 / 20% off scheme (cross-boundary & Racecourse).
const Set<String> ealElderlyExcludedStationCodes = {'LOW', 'LMC', 'RAC'};

bool _stopMatchesStationCodes({
  String? stopUid,
  String? stopCode,
  required Set<String> codes,
}) {
  if (stopCode != null && codes.contains(stopCode.trim().toUpperCase())) {
    return true;
  }
  if (stopUid != null && stopUid.isNotEmpty) {
    final parts = stopUid.trim().toUpperCase().split(':');
    if (parts.isNotEmpty && codes.contains(parts.last)) {
      return true;
    }
  }
  return false;
}

/// Return true when a route/leg is excluded from HK elderly / JoyYou concessionary fares
/// (2026-04-03 rules: AEL, EAL Lo Wu/Lok Ma Chau/Racecourse, franchised bus A*/NA*,
/// Racecourse buses, P960/P968, tourist H1-H4/HK1, or DB `concession_eligible == false`).
bool isElderlyConcessionExcluded(
  RoutingRoute route, {
  String? fromStopUid,
  String? toStopUid,
  String? fromStopCode,
  String? toStopCode,
  bool? stageConcessionEligible,
}) {
  if (stageConcessionEligible == false) return true;

  final code = route.routeCode.trim().toUpperCase();
  if (elderlyExcludedRouteCodes.contains(code)) return true;

  final op = route.operatorCode.trim().toUpperCase();
  if (op == 'AEL') return true;

  final svc = route.svcType.trim().toUpperCase();
  if (op == 'MTR' && (code == 'EAL' || svc == 'LMC' || svc == 'RAC')) {
    if (_stopMatchesStationCodes(
          stopUid: fromStopUid,
          stopCode: fromStopCode,
          codes: ealElderlyExcludedStationCodes,
        ) ||
        _stopMatchesStationCodes(
          stopUid: toStopUid,
          stopCode: toStopCode,
          codes: ealElderlyExcludedStationCodes,
        )) {
      return true;
    }
  }

  if (RegExp(r'^(A|NA)\d').hasMatch(code) &&
      (op == 'LWB' ||
          op == 'CTB' ||
          op == 'LWB+CTB' ||
          op == 'NLB' ||
          op == 'KMB' ||
          op == 'KMB+CTB')) {
    return true;
  }
  return false;
}

/// Compute HK JoyYou ("兩蚊兩折", effective 2026-04-03) fare in HK cents from an
/// applicable adult Octopus fare [adultFareCents]:
/// - `F < 200`: pay `F`
/// - `200 <= F <= 1000`: pay `200` (HK$2.0)
/// - `F > 1000`: round `F * 0.2` half-up to nearest 10 cents (`((F + 25) ~/ 50) * 10`).
/// No monthly 240-trip cap applies.
int computeJoyYouFareCents(int adultFareCents) {
  if (adultFareCents < 0) return 0;
  if (adultFareCents < 200) return adultFareCents;
  if (adultFareCents <= 1000) return 200;
  return ((adultFareCents + 25) ~/ 50) * 10;
}

/// Result of applying active [FareProfile], exclusion check, and optional BBI rule.
class ComputedLegFare {
  const ComputedLegFare({
    required this.finalFareCents,
    required this.adultFareCents,
    required this.bbiAppliedCents,
    required this.concessionApplied,
    required this.concessionExcluded,
  });

  final int? finalFareCents;
  final int? adultFareCents;
  final int bbiAppliedCents;
  final bool concessionApplied;
  final bool concessionExcluded;
}

/// Apply [fareProfile] and an optional explicit BBI discount with exact TD/1823 ordering:
/// - `beforeConcession` (franchised bus / general BBI): deduct BBI from adult fare FIRST,
///   then apply the $2/20% rule to the discounted leg-2 fare.
/// - `afterConcession` (MTR-offered interchange discounts): apply the $2/20% rule FIRST,
///   then deduct MTR's interchange discount.
/// Unknown (`null`) adult fares ALWAYS stay `null` (never coerced to 0).
ComputedLegFare applyFareProfileAndBbi({
  required int? adultFareCents,
  required FareProfile fareProfile,
  required bool concessionExcluded,
  int bbiDiscountCents = 0,
  BbiDiscountOrder bbiDiscountOrder = BbiDiscountOrder.beforeConcession,
}) {
  if (adultFareCents == null) {
    return ComputedLegFare(
      finalFareCents: null,
      adultFareCents: null,
      bbiAppliedCents: 0,
      concessionApplied: false,
      concessionExcluded: concessionExcluded,
    );
  }

  final safeBbi = bbiDiscountCents > 0 ? bbiDiscountCents : 0;

  if (fareProfile == FareProfile.adult) {
    final afterBbi = adultFareCents - safeBbi;
    return ComputedLegFare(
      finalFareCents: afterBbi < 0 ? 0 : afterBbi,
      adultFareCents: adultFareCents,
      bbiAppliedCents: safeBbi,
      concessionApplied: false,
      concessionExcluded: false,
    );
  }

  // FareProfile.joyYou
  if (concessionExcluded) {
    final afterBbi = adultFareCents - safeBbi;
    return ComputedLegFare(
      finalFareCents: afterBbi < 0 ? 0 : afterBbi,
      adultFareCents: adultFareCents,
      bbiAppliedCents: safeBbi,
      concessionApplied: false,
      concessionExcluded: true,
    );
  }

  if (bbiDiscountOrder == BbiDiscountOrder.afterConcession) {
    final joyFare = computeJoyYouFareCents(adultFareCents);
    final finalFare = joyFare - safeBbi;
    return ComputedLegFare(
      finalFareCents: finalFare < 0 ? 0 : finalFare,
      adultFareCents: adultFareCents,
      bbiAppliedCents: safeBbi,
      concessionApplied: true,
      concessionExcluded: false,
    );
  }

  // Default: BbiDiscountOrder.beforeConcession (franchised bus / general BBI).
  final discountedAdult = adultFareCents - safeBbi < 0 ? 0 : adultFareCents - safeBbi;
  final joyAfterBbi = computeJoyYouFareCents(discountedAdult);
  return ComputedLegFare(
    finalFareCents: joyAfterBbi,
    adultFareCents: adultFareCents,
    bbiAppliedCents: safeBbi,
    concessionApplied: true,
    concessionExcluded: false,
  );
}

class ResolvedFare {
  const ResolvedFare({
    required this.cents,
    required this.source,
    this.bbiGroup,
    this.concessionEligible,
    this.routeFullFareCents,
  });

  /// Adult fare in HK cents; null when unknown (NEVER 0).
  final int? cents;
  final String source;
  final String? bbiGroup;

  /// Optional DB flag from `fare_stage.concession_eligible` (`null` when unpopulated).
  final bool? concessionEligible;

  /// Full-route adult fare from origin (seq=1 to terminus) in HK cents, when known.
  final int? routeFullFareCents;

  bool get known => cents != null;
}

const Set<String> _adultFareTypes = {'oct_adult', 'single_adult'};

/// Resolve adult fare for a transit leg. Strictly excludes elderly/JoyYou/child/student/PWD fares.
///
/// Section fare semantics (HK rule):
/// - **One-way section fare** (`isTwoWaySection == false`, default): boarding mid-route lowers
///   the fare (`st.fromSeq <= fromSeq`), while alighting early on cross-harbour/long routes STILL
///   charges full fare from the boarding point (`st.toSeq >= routeMaxSeq`).
/// - **Two-way section fare** (`isTwoWaySection == true`): explicit short-span fare allowed when
///   `st.fromSeq <= fromSeq && st.toSeq >= toSeq` (alighting early lowers fare).
/// - Wrapped circular segment (`fromSeq > toSeq`): uses the boarding-point stage covering
///   `[fromSeq, routeMaxSeq]` (never drops or coerces to 0).
/// Returns `cents: null` (`source: "unknown"`) when unavailable — NEVER 0.
ResolvedFare resolveLegFare({
  required RoutingRoute route,
  required String fromStopUid,
  required String toStopUid,
  required int fromSeq,
  required int toSeq,
  int? routeMaxSeq,
  required DateTime date,
  required bool isPublicHoliday,
  required Map<String, List<RoutingFareMatrixEntry>> fareMatrixByPair,
  required List<RoutingFareStage> fareStages,
  List<RoutingFareStage>? siblingFareStages,
}) {
  // 1) fare_matrix exact (from_stop_uid, to_stop_uid)
  final entries = fareMatrixByPair['$fromStopUid|$toStopUid'];
  if (entries != null && entries.isNotEmpty) {
    // Prefer oct_adult, then single_adult. Never pick elderly/child/student/joyyou/pwd.
    for (final preferred in const ['oct_adult', 'single_adult']) {
      for (final e in entries) {
        if (e.fareType == preferred &&
            (e.routeUid == null || e.routeUid!.isEmpty || e.routeUid == route.routeUid) &&
            e.cents > 0) {
          return ResolvedFare(
            cents: e.cents,
            source: 'fare_matrix:$preferred',
            bbiGroup: route.bbiSchemeId,
            routeFullFareCents: e.cents,
          );
        }
      }
    }
    assert(entries.every((e) => _adultFareTypes.contains(e.fareType) || e.cents >= 0));
  }

  ResolvedFare? matchStage(List<RoutingFareStage> stages, String prefix) {
    if (stages.isEmpty) return null;
    final dayPriority = _dayTypePriority(date, isPublicHoliday);
    final isWrapped = toSeq < fromSeq;

    // Determine true full-route fare (from_seq == 1 covering terminus) for section-fare comparison.
    int? fullFareCents;
    int fullRank = 999;
    for (final st in stages) {
      if (st.fareFullCents == null || st.fareFullCents! <= 0) continue;
      if (st.fromSeq != 1) continue;
      if (routeMaxSeq != null && st.toSeq < routeMaxSeq) continue;
      final dt = st.dayType.trim().toUpperCase();
      int rank = dayPriority.indexOf(dt);
      if (rank < 0) rank = (dt.isEmpty || dt == 'ALL') ? dayPriority.length : 100;
      if (fullFareCents == null ||
          rank < fullRank ||
          (rank == fullRank && st.fareFullCents! > fullFareCents)) {
        fullFareCents = st.fareFullCents;
        fullRank = rank;
      }
    }
    if (fullFareCents == null) {
      for (final st in stages) {
        if (st.fareFullCents == null || st.fareFullCents! <= 0) continue;
        if (fullFareCents == null || st.fareFullCents! > fullFareCents) {
          fullFareCents = st.fareFullCents;
        }
      }
    }

    RoutingFareStage? best;
    int bestRank = 999;
    int bestFare = 1 << 30;
    int bestFrom = -1;
    int bestSpan = 1 << 30;
    for (final st in stages) {
      if (st.fareFullCents == null || st.fareFullCents! <= 0) continue;

      final bool eligible;
      if (st.isTwoWaySection && !isWrapped) {
        // Explicit two-way section fare: boarding mid-route OR alighting early lowers fare.
        eligible = st.fromSeq <= fromSeq && st.toSeq >= toSeq;
      } else {
        // Default HK one-way section fare: boarding mid-route lowers fare (pick highest st.fromSeq <= fromSeq),
        // but alighting early still charges full fare to terminus (st.toSeq >= routeMaxSeq).
        eligible = st.fromSeq <= fromSeq &&
            (routeMaxSeq == null || st.toSeq >= routeMaxSeq);
      }
      if (!eligible) continue;

      final dt = st.dayType.trim().toUpperCase();
      int rank = dayPriority.indexOf(dt);
      if (rank < 0) rank = (dt.isEmpty || dt == 'ALL') ? dayPriority.length : 100;
      final span = st.toSeq - st.fromSeq;
      final fare = st.fareFullCents!;

      // Prefer exact dayType -> lowest eligible fare (e.g. valid two-way section fare beats full fare)
      // -> highest applicable boarding stage -> tightest span.
      final better = rank < bestRank ||
          (rank == bestRank && fare < bestFare) ||
          (rank == bestRank && fare == bestFare && st.fromSeq > bestFrom) ||
          (rank == bestRank && fare == bestFare && st.fromSeq == bestFrom && span < bestSpan);
      if (better) {
        best = st;
        bestRank = rank;
        bestFare = fare;
        bestFrom = st.fromSeq;
        bestSpan = span;
      }
    }
    if (best == null) return null;
    final kind = best.isTwoWaySection ? 'two_way' : 'one_way';
    return ResolvedFare(
      cents: best.fareFullCents,
      source: '$prefix:$kind:${best.dayType}',
      bbiGroup: best.bbiGroup ?? route.bbiSchemeId,
      concessionEligible: best.concessionEligible,
      routeFullFareCents: fullFareCents,
    );
  }

  // 2) fare_stage section fare (adult full fare only)
  final direct = matchStage(fareStages, 'fare_stage');
  if (direct != null) return direct;

  // 3) sibling / joint-operator direction match
  if (siblingFareStages != null && siblingFareStages.isNotEmpty) {
    final sib = matchStage(siblingFareStages, 'fare_stage_sibling');
    if (sib != null) return sib;
  }

  // 4) Unknown — NEVER coerce to 0.
  return ResolvedFare(cents: null, source: 'unknown', bbiGroup: route.bbiSchemeId);
}

/// Classify a route for same-side/short-trip premium dominance checks.
RouteClass classifyRoute(RoutingRoute route) {
  if (route.routeClassOverride != null) return route.routeClassOverride!;
  final op = route.operatorCode.toUpperCase();
  final code = route.routeCode.trim().toUpperCase();
  final svc = route.svcType.trim().toUpperCase();

  // Airport Express & airport bus services.
  if (op == 'AEL') return RouteClass.airport;
  if ((op == 'LWB' || op == 'CTB' || op == 'LWB+CTB') &&
      RegExp(r'^(A|NA|E)\d').hasMatch(code)) {
    return RouteClass.airport;
  }

  // Border / Lok Ma Chau routes.
  if (svc == 'LMC' || RegExp(r'^B\d').hasMatch(code)) {
    return RouteClass.border;
  }

  // Cross-harbour buses (joint-op or standard HK 1xx/3xx/6xx/9xx/N1xx/N6xx/N9xx series).
  final isBus = op == 'KMB' ||
      op == 'LWB' ||
      op == 'CTB' ||
      op == 'KMB+CTB' ||
      op == 'LWB+CTB';
  if (isBus &&
      (route.isJointOp ||
          RegExp(r'^(N)?(1|3|6|9)\d{2}[A-Z]?$').hasMatch(code))) {
    return RouteClass.crossHarbour;
  }
  return RouteClass.regular;
}

/// Rough Victoria Harbour latitude divider to tell whether two HK points are same-side
/// (both HK Island south vs both Kowloon/NT north). Used ONLY for cross-harbour dominance checks.
bool isLikelyHkIsland(double lat, double lon) {
  // HK Island corridor sits roughly south of 22.295 (west) -> 22.268 (east), lon 114.11..114.26.
  if (lon < 114.10 || lon > 114.27) return false;
  if (lat > 22.294) return false;
  if (lon > 114.19 && lat > 22.288) return false;
  return true;
}

bool isLikelyKowloonOrNt(double lat, double lon) {
  return lat >= 22.298 || (lon < 114.10 && lat >= 22.29);
}

bool areSameSideOfHarbour(double lat1, double lon1, double lat2, double lon2) {
  if (isLikelyHkIsland(lat1, lon1) && isLikelyHkIsland(lat2, lon2)) return true;
  if (isLikelyKowloonOrNt(lat1, lon1) && isLikelyKowloonOrNt(lat2, lon2)) return true;
  return false;
}

// Pure-Dart Route Detail service-day status indicator & copy rules (Stage 2).
//
// Strict rules locked by Doll:
// - Evaluates against service day (`營運日`), NOT raw calendar day.
//   Times between 00:00 and `serviceDayCutoffHour` (04:00) belong to the
//   previous service day (or GTFS extended hours such as 24:15:00 / 25:30:00).
// - NEVER hardcodes 05:00 or 20 min interval. Always derives from SQLite
//   `first_last` + `frequency` rows for that exact `route_uid`.
// - ZERO forbidden redundant status words:
//   「服務正常」「服務中」「延誤或部分受阻」「暫停服務或嚴重受阻」「不在服務時間」.

import '../data/models.dart';
import 'theme/hophk_theme.dart';

/// How the user navigated into Route Detail.
enum RouteDetailEntrySource {
  /// Entered from Search / Home / Favourites — ref time is current system time.
  searchRoute,

  /// Entered from Journey Planner — ref time is estimated arrival at boarding stop.
  planRoute,
}

/// Result of evaluating a route's status dot and second-line header copy.
class RouteServiceStatusResult {
  const RouteServiceStatusResult({
    required this.tone,
    required this.copy,
    this.isLastBus = false,
  });

  final ServiceStatusTone tone;
  final String copy;
  final bool isLastBus;
}

/// Default cutoff hour separating overnight service of previous `營運日`.
const int kServiceDayCutoffHour = 4;

/// Parses `HH:MM` or `HH:MM:SS` (including GTFS extended hours >= 24) to seconds
/// since service-day midnight. Returns `null` on invalid strings.
int? parseServiceTimeSec(String raw, {bool wrapEarlyMorning = true}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final parts = trimmed.split(':');
  if (parts.length < 2 || parts.length > 3) return null;
  final h = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  final s = parts.length == 3 ? int.tryParse(parts[2]) : 0;
  if (h == null || m == null || s == null) return null;
  if (h < 0 || m < 0 || m >= 60 || s < 0 || s >= 60) return null;
  var total = h * 3600 + m * 60 + s;
  if (wrapEarlyMorning && h < kServiceDayCutoffHour) {
    total += 24 * 3600;
  }
  return total;
}

/// Converts a wall-clock [DateTime] into seconds since service-day midnight.
int dateTimeToServiceSec(DateTime dt) {
  var sec = dt.hour * 3600 + dt.minute * 60 + dt.second;
  if (dt.hour < kServiceDayCutoffHour) {
    sec += 24 * 3600;
  }
  return sec;
}

/// Formats `HH:MM:SS` / `HH:MM` (wrapping `>= 24` hours cleanly) into `HH:MM`.
String formatShortHhMm(String raw) {
  final trimmed = raw.trim();
  final parts = trimmed.split(':');
  if (parts.length < 2) return trimmed;
  final h = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  if (h == null || m == null) return trimmed;
  final displayH = h % 24;
  return '${displayH.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
}

/// Picks the best matching `FirstLastInfo` row for a service day.
FirstLastInfo? selectFirstLastForDay(
  List<FirstLastInfo> rows,
  DateTime serviceDate,
) {
  if (rows.isEmpty) return null;
  // Overnight 00:00..03:59 belongs to the previous calendar day's `營運日`.
  final effDate = serviceDate.hour < kServiceDayCutoffHour
      ? serviceDate.subtract(const Duration(days: 1))
      : serviceDate;
  final wd = effDate.weekday; // 1=Mon .. 7=Sun
  final preferred = switch (wd) {
    DateTime.sunday => const ['HOLIDAY', 'SUN', 'SUN_PH', 'SAT_SUN', 'WEEKDAY', 'WK', 'DAILY'],
    DateTime.saturday => const ['SAT', 'SATURDAY', 'SAT_SUN', 'WEEKDAY', 'WK', 'DAILY'],
    _ => const ['WEEKDAY', 'WK', 'MF', 'DAILY'],
  };
  for (final key in preferred) {
    for (final row in rows) {
      if (row.dayType.toUpperCase() == key &&
          row.firstTime.trim().isNotEmpty &&
          row.lastTime.trim().isNotEmpty) {
        return row;
      }
    }
  }
  for (final row in rows) {
    if (row.firstTime.trim().isNotEmpty && row.lastTime.trim().isNotEmpty) {
      return row;
    }
  }
  return null;
}

/// Returns headway in minutes for the window matching [refSec], or the first
/// window if [preferFirst] is true (e.g. before first bus).
int? pickHeadwayMinutes(
  List<FrequencyInfo> frequencies, {
  required int refSec,
  bool preferFirst = false,
}) {
  if (frequencies.isEmpty) return null;

  final parsed = <(int start, int end, int headwaySec)>[];
  for (final f in frequencies) {
    final s = parseServiceTimeSec(f.startTime);
    final e = parseServiceTimeSec(f.endTime);
    if (s == null || e == null || f.headwaySec <= 0) continue;
    final normEnd = e < s ? e + 24 * 3600 : e;
    parsed.add((s, normEnd, f.headwaySec));
  }
  if (parsed.isEmpty) return null;
  parsed.sort((a, b) => a.$1.compareTo(b.$1));

  if (preferFirst) {
    return (parsed.first.$3 / 60.0).round().clamp(1, 240);
  }
  for (final w in parsed) {
    if (refSec >= w.$1 && refSec <= w.$2) {
      return (w.$3 / 60.0).round().clamp(1, 240);
    }
  }
  // If refSec falls between windows, return the earliest upcoming window.
  for (final w in parsed) {
    if (refSec < w.$1) {
      return (w.$3 / 60.0).round().clamp(1, 240);
    }
  }
  return null;
}

/// Computes the Route Detail second-line status indicator and dynamic copy.
///
/// Scenario 3 (Last-Bus Warning) contract:
/// When [entrySource] is [RouteDetailEntrySource.planRoute] and there is no
/// higher-severity (`red`/`amber`) [disruptionTone], this resolves to
/// [ServiceStatusTone.amber] with `isLastBus: true` if and only if:
/// - `etaMatchesRoute` holds (exact [routeUid] and [routeDirection]),
/// - [boardingStopEtaCount] `== 1`, AND
/// - [precedingStopsMaxEtaCount] is non-null and `<= 1` (every preceding stop
///   `seq < boardingSeq` has at most 1 remaining live ETA).
///
/// Entering from [RouteDetailEntrySource.searchRoute] (browse/search) never
/// triggers Scenario 3 (`isLastBus: false`).
RouteServiceStatusResult computeRouteServiceStatus({
  required String routeUid,
  required RouteDetailEntrySource entrySource,
  required DateTime referenceTime,
  required List<FirstLastInfo> firstLastRows,
  required List<FrequencyInfo> frequencies,
  ServiceStatusTone? disruptionTone,
  String? etaRouteUid,
  String? etaDirection,
  String? routeDirection,
  int? boardingStopEtaCount,
  int? precedingStopsMaxEtaCount,
}) {
  final fl = selectFirstLastForDay(firstLastRows, referenceTime);
  final refSec = dateTimeToServiceSec(referenceTime);
  final firstSec = fl != null ? parseServiceTimeSec(fl.firstTime) : null;
  final rawLastSec = fl != null ? parseServiceTimeSec(fl.lastTime) : null;
  final lastSec = (firstSec != null && rawLastSec != null && rawLastSec < firstSec)
      ? rawLastSec + 24 * 3600
      : rawLastSec;

  final firstHhMm = fl != null ? formatShortHhMm(fl.firstTime) : null;
  final lastHhMm = fl != null ? formatShortHhMm(fl.lastTime) : null;

  final matchedMin = pickHeadwayMinutes(frequencies, refSec: refSec);
  final firstMin = pickHeadwayMinutes(
    frequencies,
    refSec: refSec,
    preferFirst: true,
  );

  // Guard: last-bus detection must match exact route_uid and direction.
  final etaMatchesRoute = (etaRouteUid == null || etaRouteUid == routeUid) &&
      (etaDirection == null ||
          routeDirection == null ||
          etaDirection == routeDirection);
  final isLastBusAtBoarding = entrySource == RouteDetailEntrySource.planRoute &&
      etaMatchesRoute &&
      boardingStopEtaCount == 1 &&
      (precedingStopsMaxEtaCount != null && precedingStopsMaxEtaCount <= 1);

  // Disruption override (amber or red) with zero forbidden status prose.
  if (disruptionTone == ServiceStatusTone.red) {
    final range =
        (firstHhMm != null && lastHhMm != null) ? '$firstHhMm-$lastHhMm' : null;
    final tail = range ?? '今日';
    return RouteServiceStatusResult(
      tone: ServiceStatusTone.red,
      copy: tail,
    );
  }
  if (disruptionTone == ServiceStatusTone.amber) {
    final parts = <String>[
      if (firstHhMm != null && lastHhMm != null) '$firstHhMm-$lastHhMm',
      if (matchedMin != null) '約 $matchedMin 分鐘一班',
    ];
    return RouteServiceStatusResult(
      tone: ServiceStatusTone.amber,
      copy: parts.isEmpty ? '今日' : parts.join(' · '),
    );
  }

  // Case: Plan Route entry (ref = estimated arrival at boarding stop).
  if (entrySource == RouteDetailEntrySource.planRoute) {
    if (isLastBusAtBoarding) {
      return const RouteServiceStatusResult(
        tone: ServiceStatusTone.amber,
        copy: '尾班車',
        isLastBus: true,
      );
    }
    if (firstSec != null && refSec < firstSec) {
      final parts = <String>[
        '首班車 $firstHhMm',
        if (firstMin != null) '約 $firstMin 分鐘一班',
      ];
      return RouteServiceStatusResult(
        tone: ServiceStatusTone.grey,
        copy: parts.join(' · '),
      );
    }
    if (lastSec != null && refSec > lastSec) {
      final range =
          (firstHhMm != null && lastHhMm != null) ? '$firstHhMm-$lastHhMm · ' : '';
      return RouteServiceStatusResult(
        tone: ServiceStatusTone.grey,
        copy: '${range}本日服務完結',
      );
    }
    return RouteServiceStatusResult(
      tone: ServiceStatusTone.normal,
      copy: matchedMin != null ? '約 $matchedMin 分鐘一班' : (firstHhMm != null && lastHhMm != null ? '$firstHhMm-$lastHhMm' : ''),
    );
  }

  // Case: Search Route entry (ref = current system time).
  if (firstSec != null && refSec < firstSec) {
    final parts = <String>[
      '首班車 $firstHhMm',
      if (firstMin != null) '約 $firstMin 分鐘一班',
    ];
    return RouteServiceStatusResult(
      tone: ServiceStatusTone.grey,
      copy: parts.join(' · '),
    );
  }
  if (lastSec != null && refSec > lastSec) {
    final range =
        (firstHhMm != null && lastHhMm != null) ? '$firstHhMm-$lastHhMm · ' : '';
    return RouteServiceStatusResult(
      tone: ServiceStatusTone.grey,
      copy: '${range}本日服務完結',
    );
  }
  final parts = <String>[
    if (firstHhMm != null && lastHhMm != null) '$firstHhMm-$lastHhMm',
    if (matchedMin != null) '約 $matchedMin 分鐘一班',
  ];
  return RouteServiceStatusResult(
    tone: ServiceStatusTone.normal,
    copy: parts.join(' · '),
  );
}

/// Computes inline section-fare divider points keyed by the first stop `seq`
/// of each lower-fare segment (`seq > 1`).
Map<int, int> computeSectionFareDividers(List<SectionFareInfo> stages) {
  if (stages.isEmpty) return const {};
  final sorted = [...stages]..sort((a, b) => a.fromSeq.compareTo(b.fromSeq));
  final result = <int, int>{};
  int? prevFare;
  for (final s in sorted) {
    if (s.fareFullCents <= 0) continue;
    if (prevFare == null) {
      prevFare = s.fareFullCents;
      continue;
    }
    if (s.fareFullCents < prevFare && s.fromSeq > 1) {
      result[s.fromSeq] = s.fareFullCents;
      prevFare = s.fareFullCents;
    }
  }
  return result;
}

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
import '../routing/hk_public_holidays.dart';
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
  final preferred = isHkPublicHolidayOrSunday(effDate)
      ? const ['HOLIDAY', 'SUN', 'SUN_PH', 'SAT_SUN', 'WEEKDAY', 'WK', 'DAILY']
      : (effDate.weekday == DateTime.saturday
          ? const ['SAT', 'SATURDAY', 'SAT_SUN', 'WEEKDAY', 'WK', 'DAILY']
          : const ['WEEKDAY', 'WK', 'MF', 'DAILY']);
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

/// Canonical day-type key (`WEEKDAY`, `SAT`, `SUN_PH`) for an operating day
/// (`營運日`), respecting [kServiceDayCutoffHour] overnight rollover and HK
/// gazetted public holidays (`isHkPublicHolidayOrSunday`).
String resolveDayTypeForDate(DateTime serviceDate) {
  final effDate = serviceDate.hour < kServiceDayCutoffHour
      ? serviceDate.subtract(const Duration(days: 1))
      : serviceDate;
  if (isHkPublicHolidayOrSunday(effDate)) return 'SUN_PH';
  if (effDate.weekday == DateTime.saturday) return 'SAT';
  return 'WEEKDAY';
}

/// Human-readable Traditional Chinese label for a canonical day-type key.
String dayTypeLabelZh(String dayType) {
  switch (dayType) {
    case 'SAT':
      return '星期六';
    case 'SUN_PH':
      return '星期日及公眾假期';
    default:
      return '星期一至五';
  }
}

/// Infers canonical day type (`WEEKDAY`, `SAT`, `SUN_PH`, or `''`) from a
/// [FrequencyInfo]'s explicit [FrequencyInfo.dayType] or `serviceId`.
String inferFrequencyDayType(FrequencyInfo f) {
  final explicit = f.dayType.trim().toUpperCase();
  if (explicit == 'WEEKDAY' || explicit == 'SAT' || explicit == 'SUN_PH') {
    return explicit;
  }
  final sid = f.serviceId.trim().toUpperCase();
  if (sid.contains('SUN') || sid.contains('HOL') || sid == '448') {
    return 'SUN_PH';
  }
  if (sid.contains('SAT') || sid == '288') {
    return 'SAT';
  }
  if (sid.contains('WK') || sid.contains('MF') || sid == '31') {
    return 'WEEKDAY';
  }
  return '';
}

/// Filters [frequencies] strictly to those matching [dayType].
///
/// If explicit day-type rows exist for [dayType], returns those sorted by
/// start time. Otherwise, if rows with unspecified day type (`''`) exist,
/// returns those so legacy/test fixtures without `service_calendar` metadata
/// continue to work cleanly.
List<FrequencyInfo> filterFrequenciesForDayType(
  List<FrequencyInfo> frequencies,
  String dayType,
) {
  if (frequencies.isEmpty) return const [];
  final typed = <FrequencyInfo>[];
  final untyped = <FrequencyInfo>[];
  for (final f in frequencies) {
    if (f.headwaySec <= 0) continue;
    final dt = inferFrequencyDayType(f);
    if (dt == dayType) {
      typed.add(f);
    } else if (dt.isEmpty) {
      untyped.add(f);
    }
  }
  final chosen = typed.isNotEmpty ? typed : untyped;
  if (chosen.isEmpty) return const [];
  final sorted = [...chosen];
  sorted.sort((a, b) {
    final sa = parseServiceTimeSec(a.startTime) ?? 0;
    final sb = parseServiceTimeSec(b.startTime) ?? 0;
    return sa.compareTo(sb);
  });
  return sorted;
}

/// Groups [frequencies] into the 3 canonical day-type sections:
/// `WEEKDAY` (`星期一至五`), `SAT` (`星期六`), `SUN_PH` (`星期日及公眾假期`).
///
/// Only non-empty real headway rows are included — zero invented bands.
Map<String, List<FrequencyInfo>> groupTimetableByDayType(
  List<FrequencyInfo> frequencies,
) {
  final result = <String, List<FrequencyInfo>>{
    'WEEKDAY': [],
    'SAT': [],
    'SUN_PH': [],
  };
  final hasAnyTyped =
      frequencies.any((f) => inferFrequencyDayType(f).isNotEmpty);
  for (final f in frequencies) {
    if (f.headwaySec <= 0) continue;
    final dt = inferFrequencyDayType(f);
    if (dt == 'WEEKDAY' || dt == 'SAT' || dt == 'SUN_PH') {
      result[dt]!.add(f);
    } else if (!hasAnyTyped) {
      // Unlabeled fixtures apply across weekday default only (no fabricated sat/sun).
      result['WEEKDAY']!.add(f);
    }
  }
  for (final list in result.values) {
    list.sort((a, b) {
      final sa = parseServiceTimeSec(a.startTime) ?? 0;
      final sb = parseServiceTimeSec(b.startTime) ?? 0;
      return sa.compareTo(sb);
    });
  }
  return result;
}

/// Returns the exact [FrequencyInfo] band covering [referenceTime] for its
/// operating day type (`營運日`), handling `< 04:00` `+24h` wrap consistently.
FrequencyInfo? activeFrequencyBand(
  List<FrequencyInfo> frequencies,
  DateTime referenceTime,
) {
  if (frequencies.isEmpty) return null;
  final dayType = resolveDayTypeForDate(referenceTime);
  final candidates = filterFrequenciesForDayType(frequencies, dayType);
  if (candidates.isEmpty) return null;
  final refSec = dateTimeToServiceSec(referenceTime);
  for (final f in candidates) {
    final s = parseServiceTimeSec(f.startTime);
    final e = parseServiceTimeSec(f.endTime);
    if (s == null || e == null || f.headwaySec <= 0) continue;
    final normEnd = e < s ? e + 24 * 3600 : e;
    if (refSec >= s && refSec <= normEnd) {
      return f;
    }
    if (s >= 24 * 3600 && refSec + 24 * 3600 >= s && refSec + 24 * 3600 <= normEnd) {
      return f;
    }
  }
  return null;
}

/// Returns headway in minutes for the window matching [refSec] (and optional
/// [serviceDate] day type):
/// - Inside a window `[start, end]`: returns that window's headway.
/// - Between two windows (`prev.end < refSec < next.start`): picks the **next
///   upcoming window** (`next.headwaySec`).
/// - After the last headway window (`refSec > last.end`, even before last bus):
///   returns `null` (never carries over or fabricates).
/// - If [preferFirst] is true (e.g. before first bus): returns first window.
int? pickHeadwayMinutes(
  List<FrequencyInfo> frequencies, {
  required int refSec,
  DateTime? serviceDate,
  bool preferFirst = false,
}) {
  if (frequencies.isEmpty) return null;

  final scoped = serviceDate != null
      ? filterFrequenciesForDayType(
          frequencies,
          resolveDayTypeForDate(serviceDate),
        )
      : frequencies;
  if (scoped.isEmpty) return null;

  final parsed = <(int start, int end, int headwaySec)>[];
  for (final f in scoped) {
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

  // Normalize refSec for routes whose earliest window starts before 04:00
  // (wrapped to >= 24h) and spans across daytime.
  var evalSec = refSec;
  final earliestStart = parsed.first.$1;
  final latestEnd = parsed.map((w) => w.$2).reduce((a, b) => a > b ? a : b);
  if (earliestStart >= 24 * 3600 &&
      evalSec < earliestStart &&
      evalSec + 24 * 3600 <= latestEnd) {
    evalSec += 24 * 3600;
  }

  for (final w in parsed) {
    if (evalSec >= w.$1 && evalSec <= w.$2) {
      return (w.$3 / 60.0).round().clamp(1, 240);
    }
  }
  // Between two windows: pick the next upcoming window (never after last window).
  if (evalSec > parsed.first.$1 && evalSec < latestEnd) {
    for (final w in parsed) {
      if (evalSec < w.$1) {
        return (w.$3 / 60.0).round().clamp(1, 240);
      }
    }
  }
  return null;
}

/// Computes the Route Detail second-line status indicator and dynamic copy.
///
/// Uses [pickHeadwayMinutes] / [activeFrequencyBand] as the SINGLE shared
/// source of truth with the Route Detail `時間表` view.
RouteServiceStatusResult computeRouteServiceStatus({
  required String routeUid,
  required RouteDetailEntrySource entrySource,
  required DateTime referenceTime,
  required List<FirstLastInfo> firstLastRows,
  required List<FrequencyInfo> frequencies,
  ServiceStatusTone? disruptionTone,
  String? specialArrangementLabel,
  String? etaRouteUid,
  String? etaDirection,
  String? routeDirection,
  int? boardingStopEtaCount,
  int? precedingStopsMaxEtaCount,
  bool isTerminusBoarding = false,
}) {
  final fl = selectFirstLastForDay(firstLastRows, referenceTime);
  var refSec = dateTimeToServiceSec(referenceTime);
  final firstSec = fl != null ? parseServiceTimeSec(fl.firstTime) : null;
  final rawLastSec = fl != null ? parseServiceTimeSec(fl.lastTime) : null;
  final lastSec = (firstSec != null && rawLastSec != null && rawLastSec < firstSec)
      ? rawLastSec + 24 * 3600
      : rawLastSec;

  // Overnight/early-morning wrap: when first bus starts before 04:00 (wrapped
  // >= 24h) and spans into daytime, shift refSec +24h consistently.
  if (firstSec != null &&
      lastSec != null &&
      firstSec >= 24 * 3600 &&
      refSec < firstSec &&
      refSec + 24 * 3600 <= lastSec) {
    refSec += 24 * 3600;
  }

  final firstHhMm = fl != null ? formatShortHhMm(fl.firstTime) : null;
  final lastHhMm = fl != null ? formatShortHhMm(fl.lastTime) : null;

  final activeBand = activeFrequencyBand(frequencies, referenceTime);
  final matchedMin = activeBand != null
      ? (activeBand.headwaySec / 60.0).round().clamp(1, 240)
      : pickHeadwayMinutes(
          frequencies,
          refSec: refSec,
          serviceDate: referenceTime,
        );
  final firstMin = pickHeadwayMinutes(
    frequencies,
    refSec: refSec,
    serviceDate: referenceTime,
    preferFirst: true,
  );

  // Guard: last-bus detection must match exact route_uid and direction.
  // Supports terminus boarding (no preceding stops) as well as mid-route stops.
  final etaMatchesRoute = (etaRouteUid == null || etaRouteUid == routeUid) &&
      (etaDirection == null ||
          routeDirection == null ||
          etaDirection == routeDirection);
  final noPrecedingEtaConflict = isTerminusBoarding ||
      (precedingStopsMaxEtaCount != null && precedingStopsMaxEtaCount <= 1);
  final isLastBusAtBoarding = entrySource == RouteDetailEntrySource.planRoute &&
      etaMatchesRoute &&
      boardingStopEtaCount == 1 &&
      noPrecedingEtaConflict;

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
      if (specialArrangementLabel != null &&
          specialArrangementLabel.trim().isNotEmpty)
        specialArrangementLabel.trim(),
      if (firstHhMm != null && lastHhMm != null) '$firstHhMm-$lastHhMm',
      matchedMin != null ? '約 $matchedMin 分鐘一班' : '暫無班次資料',
    ];
    return RouteServiceStatusResult(
      tone: ServiceStatusTone.amber,
      copy: parts.join(' · '),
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
      copy: matchedMin != null ? '約 $matchedMin 分鐘一班' : '暫無班次資料',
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
    matchedMin != null ? '約 $matchedMin 分鐘一班' : '暫無班次資料',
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

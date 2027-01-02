// Single canonical service-day clock & timetable window helper (Batch 2B, RC7).
//
// Shared by UI status resolution (`service_status_resolver.dart`, `route_service_status.dart`)
// and the offline journey router (`schedule_and_fare.dart`) to eliminate duplicated +24h wrap
// logic. Pure Dart.

import '../data/models.dart';
import '../routing/hk_public_holidays.dart';

/// Default cutoff hour separating overnight service of the previous operating day (`營運日`).
const int kServiceDayCutoffHour = 4;

/// Parses `HH:MM` or `HH:MM:SS` (including GTFS extended hours `>= 24`) to seconds
/// since service-day midnight. When [wrapEarlyMorning] is true, hours `< 4` wrap `+24h`.
int? parseServiceTimeSec(String? raw, {bool wrapEarlyMorning = true}) {
  if (raw == null) return null;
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

/// Single +24h wrap window check shared by UI status and router schedule checks.
bool isInServiceTimeWindow({
  required int timeSec,
  required int startSec,
  required int endSec,
}) {
  final normEnd = endSec < startSec ? endSec + 24 * 3600 : endSec;
  if (timeSec >= startSec && timeSec <= normEnd) return true;
  if (normEnd >= 24 * 3600 &&
      (timeSec + 24 * 3600) >= startSec &&
      (timeSec + 24 * 3600) <= normEnd) {
    return true;
  }
  return false;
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

/// Alias matching Batch 2B naming.
String formatServiceClockHhMm(String raw) => formatShortHhMm(raw);

/// Formats seconds since service-day midnight (wrapping `>= 24h`) into `HH:MM`.
String formatServiceSecHhMm(int sec) {
  final norm = ((sec % 86400) + 86400) % 86400;
  final h = norm ~/ 3600;
  final m = (norm % 3600) ~/ 60;
  return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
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

/// Picks the best matching [FirstLastInfo] row for a service day.
FirstLastInfo? selectFirstLastForDay(
  List<FirstLastInfo> rows,
  DateTime serviceDate,
) {
  if (rows.isEmpty) return null;
  final effDate = serviceDate.hour < kServiceDayCutoffHour
      ? serviceDate.subtract(const Duration(days: 1))
      : serviceDate;
  final preferred = isHkPublicHolidayOrSunday(effDate)
      ? const ['HOLIDAY', 'SUN', 'SUNDAY', 'SUN_PH', 'SAT_SUN', 'WEEKDAY', 'WK', 'DAILY']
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

/// Filters [frequencies] strictly to those matching [dayType], falling back to
/// untyped rows when no explicit day-type rows exist.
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

/// Groups [frequencies] into `WEEKDAY`, `SAT`, `SUN_PH` sections.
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

/// Collapsed timetable display row representing either a single headway band or
/// a merged oscillating run (e.g. `06:00 – 09:00 · 約 7–15 分鐘一班`, Issue #1).
class DisplayFrequencyBand {
  const DisplayFrequencyBand({
    required this.startTime,
    required this.endTime,
    required this.minHeadwaySec,
    required this.maxHeadwaySec,
    required this.sourceBands,
  });

  final String startTime;
  final String endTime;
  final int minHeadwaySec;
  final int maxHeadwaySec;
  final List<FrequencyInfo> sourceBands;

  int get minMinutes => (minHeadwaySec / 60.0).round().clamp(1, 240);
  int get maxMinutes => (maxHeadwaySec / 60.0).round().clamp(1, 240);

  String get headwayLabelZh => minMinutes == maxMinutes
      ? '約 $minMinutes 分鐘一班'
      : '約 $minMinutes–$maxMinutes 分鐘一班';
}

/// Collapses adjacent identical-headway bands AND rapid alternating short-window
/// GTFS oscillations (`<= 25 min` contiguous windows oscillating across `>= 3` rows)
/// into clean human-readable headway ranges without distorting long steady bands.
List<DisplayFrequencyBand> collapseDisplayFrequencyBands(
  List<FrequencyInfo> bands,
) {
  if (bands.isEmpty) return const [];
  final sorted = [...bands]
    ..sort((a, b) {
      final sa = parseServiceTimeSec(a.startTime) ?? 0;
      final sb = parseServiceTimeSec(b.startTime) ?? 0;
      if (sa != sb) return sa.compareTo(sb);
      final ea = parseServiceTimeSec(a.endTime) ?? 0;
      final eb = parseServiceTimeSec(b.endTime) ?? 0;
      return ea.compareTo(eb);
    });

  int spanSec(FrequencyInfo f) {
    final s = parseServiceTimeSec(f.startTime);
    final e = parseServiceTimeSec(f.endTime);
    if (s == null || e == null) return 0;
    final endNorm = e < s ? e + 24 * 3600 : e;
    return endNorm - s;
  }

  bool isContiguous(String prevEnd, String nextStart) {
    final e = parseServiceTimeSec(prevEnd);
    final s = parseServiceTimeSec(nextStart);
    if (e == null || s == null) return false;
    final diff = (s - e).abs();
    return diff <= 120; // Allow <= 2 min boundary rounding.
  }

  // Pass 1: Merge adjacent contiguous bands with identical rounded minute headway.
  final merged = <DisplayFrequencyBand>[];
  for (final f in sorted) {
    if (f.headwaySec <= 0) continue;
    final mins = (f.headwaySec / 60.0).round().clamp(1, 240);
    if (merged.isNotEmpty) {
      final last = merged.last;
      if (last.minMinutes == mins &&
          last.maxMinutes == mins &&
          isContiguous(last.endTime, f.startTime)) {
        merged[merged.length - 1] = DisplayFrequencyBand(
          startTime: last.startTime,
          endTime: f.endTime,
          minHeadwaySec: last.minHeadwaySec < f.headwaySec
              ? last.minHeadwaySec
              : f.headwaySec,
          maxHeadwaySec: last.maxHeadwaySec > f.headwaySec
              ? last.maxHeadwaySec
              : f.headwaySec,
          sourceBands: [...last.sourceBands, f],
        );
        continue;
      }
    }
    merged.add(
      DisplayFrequencyBand(
        startTime: f.startTime,
        endTime: f.endTime,
        minHeadwaySec: f.headwaySec,
        maxHeadwaySec: f.headwaySec,
        sourceBands: [f],
      ),
    );
  }

  // Pass 2: Collapse runs of >= 3 contiguous short bands (each <= 25 min span)
  // that oscillate between headways into a single min–max range row.
  bool isShortBand(DisplayFrequencyBand b) {
    final s = parseServiceTimeSec(b.startTime);
    final e = parseServiceTimeSec(b.endTime);
    if (s == null || e == null) return false;
    final endNorm = e < s ? e + 24 * 3600 : e;
    return (endNorm - s) <= 25 * 60 && spanSec(b.sourceBands.first) <= 25 * 60;
  }

  final out = <DisplayFrequencyBand>[];
  var i = 0;
  while (i < merged.length) {
    if (isShortBand(merged[i])) {
      var j = i + 1;
      while (j < merged.length &&
          isShortBand(merged[j]) &&
          isContiguous(merged[j - 1].endTime, merged[j].startTime)) {
        j++;
      }
      if (j - i >= 3) {
        var minH = merged[i].minHeadwaySec;
        var maxH = merged[i].maxHeadwaySec;
        final srcs = <FrequencyInfo>[];
        for (var k = i; k < j; k++) {
          if (merged[k].minHeadwaySec < minH) minH = merged[k].minHeadwaySec;
          if (merged[k].maxHeadwaySec > maxH) maxH = merged[k].maxHeadwaySec;
          srcs.addAll(merged[k].sourceBands);
        }
        out.add(
          DisplayFrequencyBand(
            startTime: merged[i].startTime,
            endTime: merged[j - 1].endTime,
            minHeadwaySec: minH,
            maxHeadwaySec: maxH,
            sourceBands: srcs,
          ),
        );
        i = j;
        continue;
      }
    }
    out.add(merged[i]);
    i++;
  }
  return out;
}

/// Returns the exact [FrequencyInfo] band covering [referenceTime] for its operating day.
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
    if (isInServiceTimeWindow(timeSec: refSec, startSec: s, endSec: e)) {
      return f;
    }
  }
  return null;
}

/// Returns headway in minutes for the window matching [refSec] (and optional
/// [serviceDate] day type).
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
  if (evalSec > parsed.first.$1 && evalSec < latestEnd) {
    for (final w in parsed) {
      if (evalSec < w.$1) {
        return (w.$3 / 60.0).round().clamp(1, 240);
      }
    }
  }
  return null;
}

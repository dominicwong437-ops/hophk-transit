// Structured, single-source service status resolver (Batch 2B, RC7).
//
// Replaces scattered disruption→tone logic and fragile ETA-count-only heuristics.
// ZERO forbidden status words (`服務正常`, `服務中`, `正常行駛`, `運作正常`,
// `延誤或部分受阻`, `暫停服務或嚴重受阻`, `不在服務時間`).

import '../data/models.dart';
import '../disruptions/disruption_models.dart';
import '../routing/disruption_overlay.dart';
import '../ui/theme/hophk_theme.dart';
import 'service_calendar.dart';

enum ServicePhase { beforeFirst, running, lastService, ended, noSchedule }

enum ServiceDisruptionLevel { none, notice, delayed, suspended }

enum ServiceStatusEvidence { scheduleAndEta, scheduleOnly, etaOnly, disruption, none }

class ServiceStatus {
  const ServiceStatus({
    required this.phase,
    required this.disruption,
    required this.tone,
    required this.evidence,
    required this.chips,
    required this.copy,
    this.headwayMin,
    this.firstClock,
    this.lastClock,
    this.minutesToLast,
    this.reasonLabel,
    this.isPossiblyLast = false,
  });

  final ServicePhase phase;
  final ServiceDisruptionLevel disruption;
  final ServiceStatusTone tone;
  final ServiceStatusEvidence evidence;
  final int? headwayMin;
  final String? firstClock;
  final String? lastClock;
  final int? minutesToLast;
  final String? reasonLabel;
  final bool isPossiblyLast;
  final List<String> chips;
  final String copy;

  bool get isLastBus => phase == ServicePhase.lastService;
}

/// Single authoritative mapping from `(phase, disruption)` to [ServiceStatusTone].
ServiceStatusTone deriveServiceStatusTone(
  ServicePhase phase,
  ServiceDisruptionLevel disruption,
) {
  if (disruption == ServiceDisruptionLevel.suspended) {
    return ServiceStatusTone.red;
  }
  if (disruption == ServiceDisruptionLevel.delayed ||
      disruption == ServiceDisruptionLevel.notice ||
      phase == ServicePhase.lastService) {
    return ServiceStatusTone.amber;
  }
  if (phase == ServicePhase.beforeFirst ||
      phase == ServicePhase.ended ||
      phase == ServicePhase.noSchedule) {
    return ServiceStatusTone.grey;
  }
  return ServiceStatusTone.normal;
}

class ServiceStatusResolver {
  const ServiceStatusResolver._();

  /// Single disruption → `(level, reasonLabel)` mapping shared across route detail,
  /// planner legs, Home nearby, and Favourites.
  static ({ServiceDisruptionLevel level, String? reasonLabel}) resolveDisruption(
    List<TrafficIncident> incidents,
  ) {
    if (incidents.isEmpty) {
      return (level: ServiceDisruptionLevel.none, reasonLabel: null);
    }
    var level = ServiceDisruptionLevel.none;
    String? reason;
    for (final inc in incidents) {
      if (inc.severity == DisruptionSeverity.suspended) {
        level = ServiceDisruptionLevel.suspended;
        reason = _shortIncidentReason(inc, fallback: '暫停服務');
        break;
      }
      if (inc.isSpecialArrangement) {
        if (level != ServiceDisruptionLevel.delayed) {
          level = ServiceDisruptionLevel.notice;
          reason = _shortIncidentReason(inc, fallback: '特別服務安排');
        }
      } else {
        level = ServiceDisruptionLevel.delayed;
        reason ??= _shortIncidentReason(inc, fallback: '班次延誤');
      }
    }
    return (level: level, reasonLabel: reason);
  }

  static String _shortIncidentReason(
    TrafficIncident inc, {
    required String fallback,
  }) {
    final zh = inc.titleCn.trim();
    if (zh.isNotEmpty && zh.length <= 16) return zh;
    return fallback;
  }

  static ServiceStatus resolve({
    required String routeUid,
    String mode = 'bus',
    required DateTime referenceTime,
    required List<FirstLastInfo> firstLastRows,
    required List<FrequencyInfo> frequencies,
    List<FerryVariantInfo> ferryVariants = const [],
    String? ferryVariantCode,
    int? stopOffsetSec,
    int? boardingStopEtaCount,
    int? precedingStopsMaxEtaCount,
    bool isTerminusBoarding = false,
    bool isPlanEntry = false,
    bool etaMatchesRoute = true,
    bool hasActiveLiveEta = false,
    List<TrafficIncident> incidents = const [],
    ServiceStatusTone? explicitDisruptionTone,
    String? specialArrangementLabel,
  }) {
    final activeDayType = resolveDayTypeForDate(referenceTime);
    final fl = selectFirstLastForDay(firstLastRows, referenceTime);
    int? rawFirstSec = fl != null ? parseServiceTimeSec(fl.firstTime) : null;
    final parsedLastSec = fl != null ? parseServiceTimeSec(fl.lastTime) : null;
    int? rawLastSec = (rawFirstSec != null &&
            parsedLastSec != null &&
            parsedLastSec < rawFirstSec)
        ? parsedLastSec + 24 * 3600
        : parsedLastSec;

    // Separate fast vs ordinary ferry schedules so Cheung Chau (7005) fast/slow
    // sailings never cross-trigger false last-ferry warnings (New #6).
    if (mode.toLowerCase() == 'ferry' && ferryVariants.isNotEmpty) {
      final dayKeys = switch (activeDayType) {
        'SAT' => const ['SAT', 'SATURDAY', 'WEEKEND', 'SAT_SUN_PH', 'ALL', 'DAILY'],
        'SUN_PH' => const ['HOLIDAY', 'SUN', 'SUNDAY', 'SUN_PH', 'WEEKEND', 'SAT_SUN_PH', 'ALL', 'DAILY'],
        _ => const ['WEEKDAY', 'WK', 'MF', 'MON_FRI', 'ALL', 'DAILY'],
      };
      final targetVc = ferryVariantCode?.trim().toUpperCase();
      final matchedVariants = ferryVariants.where((v) {
        final dt = v.dayType.trim().toUpperCase();
        final dayOk = dt.isEmpty || dayKeys.contains(dt);
        if (!dayOk) return false;
        if (targetVc != null && targetVc.isNotEmpty) {
          return v.variantCode.trim().toUpperCase() == targetVc;
        }
        return true;
      }).toList();

      int? vMinFirst;
      int? vMaxLast;
      for (final v in matchedVariants) {
        final fRaw = v.firstTime?.trim();
        final lRaw = v.lastTime?.trim();
        if (fRaw == null || fRaw.isEmpty || lRaw == null || lRaw.isEmpty) continue;
        // Avoid wrapping early-morning first_time (< 04:00) past last_time (e.g. 01:30-24:30).
        final fNoWrap = parseServiceTimeSec(fRaw, wrapEarlyMorning: false);
        final lWrap = parseServiceTimeSec(lRaw);
        int? fSec = parseServiceTimeSec(fRaw);
        int? lSec = lWrap;
        if (fNoWrap != null && lSec != null && fSec != null && fSec > lSec && fNoWrap < lSec) {
          fSec = fNoWrap;
        }
        if (fSec != null && lSec != null && lSec < fSec) {
          lSec += 24 * 3600;
        }
        if (fSec != null && (vMinFirst == null || fSec < vMinFirst)) {
          vMinFirst = fSec;
        }
        if (lSec != null && (vMaxLast == null || lSec > vMaxLast)) {
          vMaxLast = lSec;
        }
      }
      if (targetVc != null && targetVc.isNotEmpty) {
        // Vessel-specific status uses ONLY this vessel's first/last times.
        if (vMinFirst != null) rawFirstSec = vMinFirst;
        if (vMaxLast != null) rawLastSec = vMaxLast;
      } else {
        // Route-level status uses the widest active window across all vessels + GTFS first_last.
        if (vMinFirst != null && (rawFirstSec == null || vMinFirst < rawFirstSec)) {
          rawFirstSec = vMinFirst;
        }
        if (vMaxLast != null && (rawLastSec == null || vMaxLast > rawLastSec)) {
          rawLastSec = vMaxLast;
        }
      }
    }

    // Frequency-based routes (e.g. TRAM 4003) may have first_last derived from stop_times
    // band starts (e.g. 22:35) while frequencies.txt runs until end_time (00:45 = 24:45).
    // Extend rawFirstSec / rawLastSec across active day-matching frequency bands.
    final dayFreqs = filterFrequenciesForDayType(frequencies, activeDayType);
    for (final f in dayFreqs) {
      final sSec = parseServiceTimeSec(f.startTime);
      var eSec = parseServiceTimeSec(f.endTime);
      if (sSec != null && eSec != null && eSec < sSec) {
        eSec += 24 * 3600;
      }
      if (sSec != null && (rawFirstSec == null || sSec < rawFirstSec)) {
        rawFirstSec = sSec;
      }
      if (eSec != null && (rawLastSec == null || eSec > rawLastSec)) {
        rawLastSec = eSec;
      }
    }

    final offset = stopOffsetSec ?? 0;
    final firstSec = rawFirstSec != null ? rawFirstSec + offset : null;
    final lastSec = rawLastSec != null ? rawLastSec + offset : null;
    final firstClock = firstSec != null ? formatServiceSecHhMm(firstSec) : null;
    final lastClock = lastSec != null ? formatServiceSecHhMm(lastSec) : null;
    final range =
        (firstClock != null && lastClock != null) ? '$firstClock-$lastClock' : null;

    var refSec = dateTimeToServiceSec(referenceTime);
    if (firstSec != null &&
        lastSec != null &&
        (firstSec >= 24 * 3600 || lastSec >= 24 * 3600) &&
        refSec < firstSec &&
        (refSec + 24 * 3600) <= lastSec) {
      refSec += 24 * 3600;
    }

    final matchedMin = pickHeadwayMinutes(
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

    final int? minutesToLast =
        lastSec != null ? ((lastSec - refSec) / 60.0).ceil() : null;
    final lastThresholdMin = mode.toLowerCase() == 'ferry' ? 30 : 15;
    final inScheduleLastWindow = minutesToLast != null &&
        minutesToLast >= 0 &&
        minutesToLast <= lastThresholdMin;
    final etaSaysLast = isPlanEntry &&
        etaMatchesRoute &&
        boardingStopEtaCount == 1 &&
        (isTerminusBoarding ||
            (precedingStopsMaxEtaCount != null && precedingStopsMaxEtaCount <= 1));

    // Resolve disruption level & reason.
    final fromIncidents = resolveDisruption(incidents);
    ServiceDisruptionLevel disLevel = fromIncidents.level;
    String? reason = fromIncidents.reasonLabel;
    if (explicitDisruptionTone == ServiceStatusTone.red) {
      disLevel = ServiceDisruptionLevel.suspended;
      reason ??= '暫停服務';
    } else if (explicitDisruptionTone == ServiceStatusTone.amber &&
        disLevel == ServiceDisruptionLevel.none) {
      disLevel = (specialArrangementLabel != null &&
              specialArrangementLabel.trim().isNotEmpty)
          ? ServiceDisruptionLevel.notice
          : ServiceDisruptionLevel.delayed;
      reason = (specialArrangementLabel != null &&
              specialArrangementLabel.trim().isNotEmpty)
          ? specialArrangementLabel.trim()
          : '班次延誤';
    } else if (specialArrangementLabel != null &&
        specialArrangementLabel.trim().isNotEmpty &&
        disLevel == ServiceDisruptionLevel.notice) {
      reason = specialArrangementLabel.trim();
    }

    // Resolve operating phase (schedule window first, ETA corroborating).
    final ServicePhase phase;
    var isPossiblyLast = false;
    final ServiceStatusEvidence evidence;
    if (disLevel != ServiceDisruptionLevel.none) {
      phase = ServicePhase.running;
      evidence = ServiceStatusEvidence.disruption;
    } else if (firstSec != null && refSec < firstSec) {
      phase = ServicePhase.beforeFirst;
      evidence = ServiceStatusEvidence.scheduleOnly;
    } else if (lastSec != null && refSec > lastSec) {
      phase = ServicePhase.ended;
      evidence = ServiceStatusEvidence.scheduleOnly;
    } else if (inScheduleLastWindow || etaSaysLast) {
      phase = ServicePhase.lastService;
      if (lastSec != null && etaSaysLast) {
        evidence = ServiceStatusEvidence.scheduleAndEta;
      } else if (lastSec != null) {
        evidence = ServiceStatusEvidence.scheduleOnly;
      } else {
        isPossiblyLast = true;
        evidence = ServiceStatusEvidence.etaOnly;
      }
    } else if (firstSec == null && lastSec == null && matchedMin == null) {
      if (hasActiveLiveEta) {
        phase = ServicePhase.running;
        evidence = ServiceStatusEvidence.etaOnly;
      } else {
        phase = ServicePhase.noSchedule;
        evidence = ServiceStatusEvidence.none;
      }
    } else {
      phase = ServicePhase.running;
      evidence = (firstSec != null || lastSec != null || matchedMin != null)
          ? ServiceStatusEvidence.scheduleOnly
          : ServiceStatusEvidence.none;
    }

    final tone = deriveServiceStatusTone(phase, disLevel);

    final chips = <String>[];
    String copy;
    if (disLevel == ServiceDisruptionLevel.suspended) {
      final label = reason ?? '暫停服務';
      chips.add(label);
      if (range != null) chips.add(range);
      copy = chips.join(' · ');
    } else if (disLevel == ServiceDisruptionLevel.notice ||
        disLevel == ServiceDisruptionLevel.delayed) {
      if (reason != null && reason.isNotEmpty) chips.add(reason);
      if (range != null) chips.add(range);
      chips.add(matchedMin != null ? '約 $matchedMin 分鐘一班' : '暫無班次資料');
      copy = chips.join(' · ');
    } else if (phase == ServicePhase.lastService) {
      final label = isPossiblyLast ? '可能尾班' : '尾班車';
      chips.add(label);
      if (lastClock != null) chips.add(lastClock);
      copy = label;
    } else if (phase == ServicePhase.beforeFirst) {
      if (firstClock != null) chips.add('首班車 $firstClock');
      if (firstMin != null) chips.add('約 $firstMin 分鐘一班');
      copy = chips.join(' · ');
    } else if (phase == ServicePhase.ended) {
      if (range != null) chips.add(range);
      chips.add('本日服務完結');
      copy = chips.join(' · ');
    } else if (isPlanEntry) {
      copy = matchedMin != null ? '約 $matchedMin 分鐘一班' : '暫無班次資料';
      chips.add(copy);
    } else {
      if (range != null) chips.add(range);
      chips.add(matchedMin != null ? '約 $matchedMin 分鐘一班' : '暫無班次資料');
      copy = chips.join(' · ');
    }

    return ServiceStatus(
      phase: phase,
      disruption: disLevel,
      tone: tone,
      evidence: evidence,
      chips: chips,
      copy: copy,
      headwayMin: matchedMin ?? firstMin,
      firstClock: firstClock,
      lastClock: lastClock,
      minutesToLast: minutesToLast,
      reasonLabel: reason,
      isPossiblyLast: isPossiblyLast,
    );
  }
}

/// Pure-Dart formatting and rule helpers for the expanded Journey Planner
/// timeline (UI Stage 4f).
library;

import 'package:material_ui/material_ui.dart';

import '../data/traffic_news_filter.dart';

/// Formats a rich section-fare callout comparing the section fare against the
/// route's full fare when known, or gracefully falls back to `'分段收費'`.
String formatSectionFareNote({
  required int? legFareCents,
  int? fullRouteFareCents,
}) {
  if (legFareCents != null &&
      fullRouteFareCents != null &&
      fullRouteFareCents > legFareCents) {
    final sec = (legFareCents / 100.0).toStringAsFixed(1);
    final full = (fullRouteFareCents / 100.0).toStringAsFixed(1);
    return '此站分段收費 \$$sec（本線全程 \$$full）';
  }
  return '分段收費';
}

/// Formats the 5-state next-departures fallback ladder for a transit leg:
/// 1. Catchable live ETAs (non-custom departure, `minutes >= minEta`, up to 3):
///    `下個班次 X · Y · Z 分鐘`
/// 2. Custom departure time:
///    `自訂時間 · 預計候車約 X 分鐘`
/// 3. Live ETAs exist but none catchable:
///    `約 X 分鐘（估算）` (or `超出預報範圍（抵站時班次尚未公佈）` if no headway)
/// 4. ETA checked, empty result:
///    `暫無即時班次 · 預計候車約 X 分鐘`
/// 5. Ferry timetable / schedule note (preserved verbatim when present).
String? formatNextDeparturesLabel({
  required bool isCustomDeparture,
  required bool etaChecked,
  required List<int> liveEtaMinutes,
  required int minEtaMinutes,
  required int estimatedWaitMinutes,
  int? headwayEstimateMinutes,
  String? ferryScheduleNote,
}) {
  // State 5: Ferry timetable / schedule note takes precedence for ferries.
  if (ferryScheduleNote != null && ferryScheduleNote.trim().isNotEmpty) {
    return ferryScheduleNote.trim();
  }

  // State 2: Custom departure suppresses live ETAs.
  if (isCustomDeparture) {
    final wait = estimatedWaitMinutes < 0 ? 0 : estimatedWaitMinutes;
    return '自訂時間 · 預計候車約 $wait 分鐘';
  }

  // State 1: Catchable live ETAs (up to 3).
  final catchable = liveEtaMinutes
      .where((m) => m >= minEtaMinutes)
      .take(3)
      .toList(growable: false);
  if (catchable.isNotEmpty) {
    return '下個班次 ${catchable.join(' · ')} 分鐘';
  }

  // State 3: Live ETAs exist, but none are catchable.
  if (liveEtaMinutes.isNotEmpty) {
    if (headwayEstimateMinutes != null && headwayEstimateMinutes > 0) {
      return '約 $headwayEstimateMinutes 分鐘（估算）';
    }
    return '超出預報範圍（抵站時班次尚未公佈）';
  }

  // State 4: ETA checked, empty result.
  if (etaChecked) {
    final wait = estimatedWaitMinutes < 0 ? 0 : estimatedWaitMinutes;
    return '暫無即時班次 · 預計候車約 $wait 分鐘';
  }

  // Pre-fetch fallback when headway is known.
  if (headwayEstimateMinutes != null && headwayEstimateMinutes > 0) {
    return '約 $headwayEstimateMinutes 分鐘（估算）';
  }
  return null;
}

/// Formats a transit leg fare label, explicitly returning `'轉乘免費'` when a
/// BBI rule waives the leg fare to `$0`.
String formatTransitLegFareLabel({
  required bool fareKnown,
  required int? fareCents,
  int bbiAppliedCents = 0,
}) {
  if (!fareKnown || fareCents == null) return '車費未提供';
  if (fareCents == 0 && bbiAppliedCents > 0) {
    return '轉乘免費';
  }
  return 'HK\$${(fareCents / 100.0).toStringAsFixed(1)}';
}

/// Strips GMB region prefixes (`HKI-`, `HK-`, `NT-`, `KLN-`) for display only.
/// NEVER mutates `route_uid`, DB keys, or underlying route data.
String stripGmbRegionPrefix(String operatorCode, String routeCode) {
  final code = routeCode.trim();
  if (operatorCode.trim().toUpperCase() != 'GMB') return code;
  return code.replaceFirst(
    RegExp(r'^(?:HKI|HK|NT|KLN)-', caseSensitive: false),
    '',
  );
}

/// Known Hong Kong transit operator tags that may prefix dirty stop names.
const String kKnownOperatorPrefixPattern =
    r'^\s*\[(?:CTB|KMB|NWFB|LWB|NLB|GMB|MTR|AEL|LRT|TRAM|FERRY)\]\s*';

/// Strips a leading `[OPERATOR]` tag (e.g. `[CTB] 歷山大廈` -> `歷山大廈`) for
/// display only. Does NOT mutate DB/graph stop IDs or raw stored fields, and
/// leaves non-operator bracketed text untouched.
String stripOperatorPrefix(String raw) {
  return raw
      .replaceFirst(
        RegExp(kKnownOperatorPrefixPattern, caseSensitive: false),
        '',
      )
      .trim();
}

/// Strips concession parenthetical text such as `（持有樂悠卡…）` / `(持有樂悠卡…)`
/// from destination lines (A1) and leading `[OPERATOR]` prefixes from stop names.
String stripConcessionParenthetical(String raw) {
  return stripOperatorPrefix(raw)
      .replaceAll(RegExp(r'[（(][^）)]*樂悠卡[^）)]*[）)]'), '')
      .replaceAll(RegExp(r'\s{2,}'), ' ')
      .trim();
}

/// Guards transfer wording so `'同站轉乘'` is only shown when the transfer is
/// genuinely at the exact same stop ID or same `stop_group`.
String formatTransferLabel({
  required bool isMtrInterchange,
  required bool isSameStopGroup,
  required String fromStopId,
  required String toStopId,
}) {
  if (isMtrInterchange) return '站內轉乘';
  final sameId = fromStopId.trim().isNotEmpty && fromStopId == toStopId;
  if (sameId || isSameStopGroup) return '同站轉乘';
  return '步行轉乘';
}

/// Returns `true` when the transfer wait margin is tight (`0–119s`).
bool isTightTransferWait(int? waitMarginSec) {
  if (waitMarginSec == null) return false;
  return waitMarginSec >= 0 && waitMarginSec <= 119;
}

/// Appends `（N 號月台）` next to an MTR/rail boarding stop name when live ETA
/// reports a non-empty platform number.
String formatMtrBoardingStopWithPlatform(
  String stopName, {
  String? platform,
  required bool isRail,
}) {
  if (!isRail || platform == null) return stopName;
  final trimmed = platform.trim();
  if (trimmed.isEmpty) return stopName;
  if (stopName.contains('號月台')) return stopName;
  return '$stopName（$trimmed 號月台）';
}

/// Formats a consistent walk-leg distance and penalty hint (`約 Y 米` plus
/// concise penalty labels for crossings, footbridges/subways, and slopes).
String formatWalkLegHint({
  required double distanceMeters,
  int crossingPenaltySec = 0,
  int verticalPenaltySec = 0,
  bool hardSlope = false,
}) {
  final parts = <String>[];
  final distM = distanceMeters.round();
  if (distM > 0) {
    parts.add('約 $distM 米');
  }
  if (crossingPenaltySec > 0) {
    parts.add('含過馬路');
  }
  if (verticalPenaltySec > 0) {
    parts.add('含天橋或隧道');
  }
  if (hardSlope) {
    parts.add('斜路或梯級');
  }
  return parts.join(' · ');
}

/// Returns only the CSDI/penalty tags from a walk leg (without `約 Y 米`).
List<String> walkPenaltyHintTags({
  int crossingPenaltySec = 0,
  int verticalPenaltySec = 0,
  bool hardSlope = false,
}) {
  final tags = <String>[];
  if (crossingPenaltySec > 0) tags.add('含過馬路');
  if (verticalPenaltySec > 0) tags.add('含天橋或隧道');
  if (hardSlope) tags.add('斜路或梯級');
  return tags;
}

/// Formats the consistent secondary line for ALL walk steps:
/// `步行 X 分鐘（約 Y 米）` + optional transfer label + optional CSDI hints.
String formatWalkStepLine2({
  required int durationMinutes,
  required int distanceMeters,
  String? transferLabel,
  List<String> extraHints = const [],
}) {
  final base = distanceMeters > 0
      ? '步行 $durationMinutes 分鐘（約 $distanceMeters 米）'
      : '步行 $durationMinutes 分鐘';
  final parts = <String>[base];
  final tl = transferLabel?.trim() ?? '';
  if (tl.isNotEmpty) parts.add(tl);
  for (final h in extraHints) {
    final trimmed = h.trim();
    if (trimmed.isNotEmpty) parts.add(trimmed);
  }
  return parts.join(' · ');
}

/// Maps an MTR Heavy Rail line code (e.g. `ISL`, `TWL`, `TML`) to its official
/// Traditional Chinese line name (e.g. `港島綫`, `荃灣綫`, `屯馬綫`), never
/// prefixing `港鐵`.
String? formatMtrLineName(String routeCode) {
  final upper = routeCode.trim().toUpperCase();
  for (final line in kMtrHeavyRailLines) {
    if (line.code == upper) return line.nameZh;
  }
  return null;
}

/// Formats the concise badge label used in BOTH the Colour Bar and expanded
/// timeline:
/// - MTR / AEL: official MTR line name (e.g. `港島綫`, `機場快綫`), NO `港鐵`.
/// - Light Rail / Bus / GMB / Ferry / Tram: route code ONLY, NO operator name.
String formatTransitBadgeLabel({
  required String operatorCode,
  required String routeCode,
  String mode = '',
}) {
  final op = operatorCode.trim().toUpperCase();
  final m = mode.trim().toLowerCase();
  final code = routeCode.trim();
  if (op == 'MTR' || op == 'AEL' || m == 'mtr' || m == 'ael') {
    final lineName = formatMtrLineName(code);
    if (lineName != null) return lineName;
  }
  return stripGmbRegionPrefix(op, code);
}

/// Returns the matching Material icon for a Hong Kong transit mode/operator.
IconData transitModeIcon({
  required String operatorCode,
  String mode = '',
}) {
  final op = operatorCode.trim().toUpperCase();
  final m = mode.trim().toLowerCase();
  if (op == 'MTR' || op == 'AEL' || m == 'mtr' || m == 'ael' || m == 'rail') {
    return Icons.train_rounded;
  }
  if (op == 'LRT' || m == 'lrt' || op == 'TRAM' || m == 'tram') {
    return Icons.tram_rounded;
  }
  if (op == 'FERRY' || m == 'ferry') {
    return Icons.directions_boat_rounded;
  }
  if (op == 'GMB' || m == 'gmb' || m == 'minibus') {
    return Icons.airport_shuttle_rounded;
  }
  return Icons.directions_bus_rounded;
}


// Immutable models for Tier-A live traffic & MTR disruption feeds (T17).
//
// Rules:
// - Mapped incidents (`corridorId != null` or `routeCode != null`) convert into
//   [DisruptionNotice]s with strict auto-expiry TTL (15m rail / 90m road).
// - Unmapped incidents are strictly banner-only (`toRoutingNotice()` returns null)
//   so they NEVER attach a blanket mode/operator-wide penalty to every leg.

import '../routing/disruption_overlay.dart';

class TrafficIncident {
  const TrafficIncident({
    required this.id,
    required this.titleEn,
    required this.titleCn,
    required this.contentEn,
    required this.contentCn,
    required this.statusEn,
    required this.statusCn,
    required this.observedAtUtc,
    required this.expiresAtUtc,
    required this.severity,
    required this.isRail,
    required this.isCleared,
    this.locationEn = '',
    this.locationCn = '',
    this.directionEn = '',
    this.directionCn = '',
    this.corridorId,
    this.operatorCode,
    this.routeCode,
    this.affectedRouteCodes = const [],
    this.bound,
    this.delayPenaltySec = 420,
    this.isSpecialArrangement = false,
    this.sourceId = 'td_special_traffic_news_v2_en',
  });

  final String id;
  final String titleEn;
  final String titleCn;
  final String contentEn;
  final String contentCn;
  final String statusEn;
  final String statusCn;
  final DateTime observedAtUtc;
  final DateTime expiresAtUtc;
  final DisruptionSeverity severity;
  final bool isRail;
  final bool isCleared;
  final String locationEn;
  final String locationCn;
  final String directionEn;
  final String directionCn;

  /// Explicit road corridor ID matching `defaultHkCongestionCorridors`:
  /// `{CHT, EHT, LRT_TUN, TCT, TMR, ABT, KTB}`.
  final String? corridorId;

  /// Explicit rail operator (`MTR`/`AEL`/`LRT`) and line code when mapped.
  final String? operatorCode;
  final String? routeCode;

  /// Additional rail line codes affected (e.g. festive extra service across
  /// multiple local MTR lines).
  final List<String> affectedRouteCodes;

  /// Optional direction filter (`O`/`I`) ONLY when explicitly parseable.
  final String? bound;
  final int delayPenaltySec;

  /// True for planned/festive special service arrangements (e.g. NYE extra
  /// trains, temporary ferry adjustments) rather than unplanned disruptions.
  final bool isSpecialArrangement;
  final String sourceId;

  bool get isMapped =>
      corridorId != null || routeCode != null || affectedRouteCodes.isNotEmpty;

  /// Returns true if this incident explicitly affects [lineCode].
  bool matchesRailLine(String lineCode) {
    final norm = lineCode.trim().toUpperCase();
    if (routeCode?.toUpperCase() == norm) return true;
    for (final c in affectedRouteCodes) {
      if (c.toUpperCase() == norm) return true;
    }
    return false;
  }

  bool isActiveAt(DateTime now) {
    if (isCleared) return false;
    return now.toUtc().isBefore(expiresAtUtc.toUtc());
  }

  String get displayTitle {
    if (titleEn.isNotEmpty) return titleEn;
    if (titleCn.isNotEmpty) return titleCn;
    if (locationEn.isNotEmpty) return locationEn;
    return locationCn.isNotEmpty ? locationCn : 'Traffic Notice';
  }

  String get displaySummary {
    final text = contentEn.isNotEmpty ? contentEn : contentCn;
    if (text.length <= 160) return text;
    return '${text.substring(0, 157)}...';
  }

  String get mappingLabel {
    if (routeCode != null) {
      final op = operatorCode ?? 'MTR';
      final dir = bound != null ? ' ($bound)' : '';
      return '$op $routeCode$dir';
    }
    if (corridorId != null) {
      return 'Corridor: $corridorId';
    }
    return 'Info only';
  }

  /// Converts to a routing [DisruptionNotice] ONLY when explicitly mapped to a
  /// known road corridor or rail line. Unmapped incidents and planned special
  /// arrangements (e.g. extra service) return `null` so they never inject a
  /// false delay penalty into routing.
  DisruptionNotice? toRoutingNotice() {
    if (!isMapped || isCleared || isSpecialArrangement) return null;
    final msg = displayTitle;
    if (routeCode != null) {
      return DisruptionNotice(
        id: id,
        severity: severity,
        message: msg,
        expiresAt: expiresAtUtc.toUtc(),
        operatorCode: operatorCode ?? 'MTR',
        routeCode: routeCode,
        bound: bound,
        delayPenaltySec: severity == DisruptionSeverity.delayed ? delayPenaltySec : 0,
      );
    }
    return DisruptionNotice(
      id: id,
      severity: severity,
      message: msg,
      expiresAt: expiresAtUtc.toUtc(),
      corridorId: corridorId,
      delayPenaltySec: severity == DisruptionSeverity.delayed ? delayPenaltySec : 0,
    );
  }
}

class DisruptionSnapshot {
  const DisruptionSnapshot({
    required this.fetchedAtUtc,
    this.incidents = const [],
    this.overlay = const DisruptionOverlay.empty(),
    this.isOfflineOrError = false,
    this.attributionText = defaultAttributionText,
  });

  factory DisruptionSnapshot.empty(
    DateTime nowUtc, {
    bool isOfflineOrError = false,
  }) {
    return DisruptionSnapshot(
      fetchedAtUtc: nowUtc.toUtc(),
      incidents: const [],
      overlay: const DisruptionOverlay.empty(),
      isOfflineOrError: isOfflineOrError,
    );
  }

  static const String defaultAttributionText =
      'Traffic News: Transport Department (DATA.GOV.HK)';

  final DateTime fetchedAtUtc;
  final List<TrafficIncident> incidents;
  final DisruptionOverlay overlay;
  final bool isOfflineOrError;
  final String attributionText;

  List<TrafficIncident> activeAt(DateTime now) {
    return incidents.where((i) => i.isActiveAt(now)).toList(growable: false);
  }

  int activeMappedCountAt(DateTime now) =>
      activeAt(now).where((i) => i.isMapped).length;

  int activeUnmappedCountAt(DateTime now) =>
      activeAt(now).where((i) => !i.isMapped).length;

  DisruptionSnapshot mergeWithExtraIncidents(
    List<TrafficIncident> extras,
    DateTime nowUtc,
  ) {
    if (extras.isEmpty) return this;
    final byId = <String, TrafficIncident>{
      for (final i in incidents)
        if (i.isActiveAt(nowUtc)) i.id: i,
    };
    for (final e in extras) {
      if (!e.isActiveAt(nowUtc)) continue;
      final prev = byId[e.id];
      if (prev == null || e.observedAtUtc.isAfter(prev.observedAtUtc)) {
        byId[e.id] = e;
      }
    }
    final active = byId.values.toList(growable: false);
    final notices = <DisruptionNotice>[];
    for (final i in active) {
      final n = i.toRoutingNotice();
      if (n != null) notices.add(n);
    }
    return DisruptionSnapshot(
      fetchedAtUtc: fetchedAtUtc,
      incidents: active,
      overlay: DisruptionOverlay(notices: notices),
      isOfflineOrError: isOfflineOrError,
      attributionText: attributionText,
    );
  }
}

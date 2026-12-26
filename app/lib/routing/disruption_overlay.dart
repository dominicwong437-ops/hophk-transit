// Optional direction-aware DisruptionOverlay hook for P1b -> P2 traffic & MTR disruption feeds.
// Empty by default in P1b. Enforces strict auto-expiry TTL so stale/offline incidents NEVER
// leave a line or corridor stuck blocked or penalized.

enum DisruptionSeverity { suspended, delayed }

class DisruptionNotice {
  const DisruptionNotice({
    required this.id,
    required this.severity,
    required this.message,
    required this.expiresAt,
    this.operatorCode,
    this.routeCode,
    this.bound,
    this.stopUid,
    this.corridorId,
    this.delayPenaltySec = 0,
    this.cleared = false,
  });

  /// Convenience factory for MTR/rail status notices (default 15-minute auto-expiry TTL).
  factory DisruptionNotice.mtrStatus({
    required String id,
    required DisruptionSeverity severity,
    required String message,
    required DateTime observedAt,
    Duration ttl = const Duration(minutes: 15),
    String operatorCode = 'MTR',
    String? routeCode,
    String? bound,
    String? stopUid,
    int delayPenaltySec = 300,
    bool cleared = false,
  }) {
    return DisruptionNotice(
      id: id,
      severity: severity,
      message: message,
      expiresAt: observedAt.toUtc().add(ttl),
      operatorCode: operatorCode,
      routeCode: routeCode,
      bound: bound,
      stopUid: stopUid,
      delayPenaltySec: delayPenaltySec,
      cleared: cleared,
    );
  }

  /// Convenience factory for road incident / severe congestion notices (default 90-minute TTL).
  factory DisruptionNotice.roadIncident({
    required String id,
    required String message,
    required DateTime observedAt,
    Duration ttl = const Duration(minutes: 90),
    String? operatorCode,
    String? routeCode,
    String? bound,
    String? corridorId,
    int delayPenaltySec = 420,
    bool cleared = false,
  }) {
    return DisruptionNotice(
      id: id,
      severity: DisruptionSeverity.delayed,
      message: message,
      expiresAt: observedAt.toUtc().add(ttl),
      operatorCode: operatorCode,
      routeCode: routeCode,
      bound: bound,
      corridorId: corridorId,
      delayPenaltySec: delayPenaltySec,
      cleared: cleared,
    );
  }

  final String id;
  final DisruptionSeverity severity;
  final String message;

  /// Strict auto-expiry timestamp (UTC). Once `now >= expiresAt`, notice stops applying.
  final DateTime expiresAt;
  final String? operatorCode;
  final String? routeCode;

  /// Optional direction filter ('O' or 'I'). Null matches both directions.
  final String? bound;
  final String? stopUid;
  final String? corridorId;
  final int delayPenaltySec;
  final bool cleared;

  bool isActiveAt(DateTime now) {
    if (cleared) return false;
    return now.toUtc().isBefore(expiresAt.toUtc());
  }

  bool matchesLeg({
    required String legOperator,
    required String legMode,
    required String legRouteCode,
    required String legBound,
    required String fromStopUid,
    required String toStopUid,
    required Set<String> legCorridors,
  }) {
    if (operatorCode != null && operatorCode!.isNotEmpty) {
      if (legOperator.toUpperCase() != operatorCode!.toUpperCase()) return false;
    }
    if (routeCode != null && routeCode!.isNotEmpty) {
      if (legRouteCode.toUpperCase() != routeCode!.toUpperCase()) return false;
    }
    if (bound != null && bound!.isNotEmpty) {
      if (legBound.toUpperCase() != bound!.toUpperCase()) return false;
    }
    if (stopUid != null && stopUid!.isNotEmpty) {
      if (fromStopUid != stopUid && toStopUid != stopUid) return false;
    }
    if (corridorId != null && corridorId!.isNotEmpty) {
      final modeLow = legMode.toLowerCase();
      final isRoad = modeLow == 'bus' || modeLow == 'gmb' || modeLow == 'minibus';
      if (!isRoad || !legCorridors.contains(corridorId!.toUpperCase())) return false;
    }
    return true;
  }
}

class DisruptionEvaluation {
  const DisruptionEvaluation({
    this.isSuspended = false,
    this.delayPenaltySec = 0,
    this.warnings = const [],
  });

  final bool isSuspended;
  final int delayPenaltySec;
  final List<String> warnings;
}

class DisruptionOverlay {
  const DisruptionOverlay({this.notices = const []});

  const DisruptionOverlay.empty() : notices = const [];

  final List<DisruptionNotice> notices;

  bool get isEmpty => notices.isEmpty;

  DisruptionEvaluation evaluateLeg({
    required DateTime now,
    required String legOperator,
    required String legMode,
    required String legRouteCode,
    required String legBound,
    required String fromStopUid,
    required String toStopUid,
    required Set<String> legCorridors,
  }) {
    if (notices.isEmpty) return const DisruptionEvaluation();
    var suspended = false;
    var delaySec = 0;
    final warnings = <String>[];
    for (final n in notices) {
      if (!n.isActiveAt(now)) continue;
      if (!n.matchesLeg(
        legOperator: legOperator,
        legMode: legMode,
        legRouteCode: legRouteCode,
        legBound: legBound,
        fromStopUid: fromStopUid,
        toStopUid: toStopUid,
        legCorridors: legCorridors,
      )) {
        continue;
      }
      if (n.severity == DisruptionSeverity.suspended) {
        suspended = true;
        warnings.add('Service Suspended: ${n.message}');
      } else {
        delaySec += n.delayPenaltySec;
        warnings.add(n.message);
      }
    }
    return DisruptionEvaluation(
      isSuspended: suspended,
      delayPenaltySec: delaySec,
      warnings: warnings,
    );
  }
}

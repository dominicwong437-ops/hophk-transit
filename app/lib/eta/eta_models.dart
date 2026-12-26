// Models for direct Tier-A realtime ETA queries and responses.

enum EtaStatus {
  /// Real-time live ETA (GPS / live rail telemetry).
  live,

  /// Scheduled / timetable-based ETA (not yet departed or no GPS).
  scheduled,

  /// Operator response timestamp is older than the staleness threshold.
  stale,

  /// Static-only operator/stop (`has_eta == 0`, e.g., TRAM, FERRY, LRTFeeder).
  staticOnly,

  /// Operator responded cleanly but currently reports no upcoming departures.
  noService,

  /// Request timed out, failed HTTP check, or returned invalid/error payload.
  error,
}

/// Request parameters for fetching direct ETA at a specific route stop.
class EtaQuery {
  const EtaQuery({
    required this.operatorCode,
    required this.routeCode,
    required this.bound,
    required this.stopCode,
    required this.stopUid,
    this.svcType = '1',
    this.hasEta = true,
    this.seq,
    this.origEn = '',
    this.destEn = '',
    this.origZh = '',
    this.destZh = '',
    this.nlbRouteId,
  });

  final String operatorCode;
  final String routeCode;
  final String bound; // 'O' or 'I'
  final String stopCode;
  final String stopUid;
  final String svcType; // KMB service_type or GMB numeric route_id
  final bool hasEta;
  final int? seq;
  final String origEn;
  final String destEn;
  final String origZh;
  final String destZh;

  /// Optional pre-resolved NLB numeric routeId (otherwise resolved lazily via Tier-A route list).
  final String? nlbRouteId;
}

class EtaEntry {
  const EtaEntry({
    this.etaTime,
    this.minutes,
    this.destinationEn = '',
    this.destinationZh = '',
    this.platform,
    this.trainLength,
    this.remarkEn,
    this.remarkZh,
    this.isScheduled = false,
    this.isDelayed = false,
  });

  final DateTime? etaTime;
  final int? minutes;
  final String destinationEn;
  final String destinationZh;
  final String? platform;
  final int? trainLength;
  final String? remarkEn;
  final String? remarkZh;
  final bool isScheduled;
  final bool isDelayed;

  String get formattedCountdown {
    final m = minutes;
    if (m == null) return '--';
    if (m <= 0) return 'Arriving';
    if (m == 1) return '1 min';
    return '$m min';
  }
}

class EtaResult {
  const EtaResult({
    required this.operatorCode,
    required this.status,
    required this.entries,
    required this.fetchedAt,
    this.dataTimestamp,
    this.isStale = false,
    this.errorCode,
    this.message,
  });

  final String operatorCode;
  final EtaStatus status;
  final List<EtaEntry> entries;
  final DateTime fetchedAt;
  final DateTime? dataTimestamp;
  final bool isStale;
  final String? errorCode;
  final String? message;

  bool get hasArrivals => entries.isNotEmpty;
}

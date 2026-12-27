import 'eta_models.dart';

/// Foreground-only ETA auto-refresh interval (T28 / Doll decision).
const Duration kEtaAutoRefreshInterval = Duration(seconds: 60);

/// Trust staleness threshold for visual greying (>120s old, T28).
const Duration kEtaTrustStaleThreshold = Duration(seconds: 120);

/// Elapsed age since the operator data timestamp (falling back to fetchedAt).
Duration etaAge(EtaResult res, {DateTime? now}) {
  final ref = (now ?? DateTime.now()).toUtc();
  final ts = (res.dataTimestamp ?? res.fetchedAt).toUtc();
  final diff = ref.difference(ts);
  return diff.isNegative ? Duration.zero : diff;
}

/// True when an ETA result should be visually greyed as stale (>120s or flagged stale).
bool isEtaTrustStale(EtaResult res, {DateTime? now}) {
  return res.isStale || etaAge(res, now: now) > kEtaTrustStaleThreshold;
}

/// Human-friendly relative age label (e.g. `Updated 45s ago`, `Updated 3m ago`).
String formatEtaAgeLabel(Duration age) {
  if (age.inSeconds < 60) {
    return 'Updated ${age.inSeconds}s ago';
  }
  if (age.inMinutes < 60) {
    return 'Updated ${age.inMinutes}m ago';
  }
  return 'Updated ${age.inHours}h ago';
}

/// Distinguishes live vs scheduled vs estimated ETA provenance.
String etaSourceKindLabel(EtaResult res) {
  switch (res.status) {
    case EtaStatus.live:
      return 'Live';
    case EtaStatus.stale:
      return 'Stale';
    case EtaStatus.scheduled:
    case EtaStatus.staticOnly:
      return 'Scheduled';
    case EtaStatus.noService:
      return 'No service';
    case EtaStatus.error:
      return 'Unavailable';
  }
}

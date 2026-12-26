import 'package:http/http.dart' as http;

import '../eta_adapter.dart';
import '../eta_models.dart';

/// Direct Tier-A ETA adapter for New Lantao Bus (NLB).
///
/// Endpoints (both Tier-A in `pipeline/source_register.yaml`):
/// - Route index (cached): `https://rt.data.gov.hk/v2/transport/nlb/route.php?action=list`
/// - ETA: `https://rt.data.gov.hk/v2/transport/nlb/stop.php?action=estimatedArrivals&routeId={routeId}&stopId={stopId}`
class NlbEtaAdapter extends EtaAdapter {
  NlbEtaAdapter();

  List<_NlbRouteEntry>? _cachedRoutes;

  @override
  String get adapterId => 'NLB';

  void clearCache() {
    _cachedRoutes = null;
  }

  @override
  Future<EtaResult> fetchEta(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
    required Duration staleThreshold,
    required ClockFn now,
  }) async {
    final nowUtc = now().toUtc();
    final routeId =
        query.nlbRouteId?.trim().isNotEmpty == true
        ? query.nlbRouteId!.trim()
        : await _resolveRouteId(query, client: client, timeout: timeout);
    if (routeId == null || routeId.isEmpty) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: nowUtc,
        errorCode: 'nlb_route_id_not_found',
        message: 'Could not resolve NLB routeId for route ${query.routeCode}',
      );
    }

    final uri = Uri.https(
      'rt.data.gov.hk',
      '/v2/transport/nlb/stop.php',
      {
        'action': 'estimatedArrivals',
        'routeId': routeId,
        'stopId': query.stopCode.trim(),
      },
    );

    final json = await EtaTimeHelper.getJson(client, uri, timeout: timeout);
    final rawArrivals = json['estimatedArrivals'];
    if (rawArrivals != null && rawArrivals is! List) {
      throw const FormatException('NLB ETA estimatedArrivals must be a list');
    }
    final list = (rawArrivals as List?) ?? const [];

    DateTime? latestGenTs;
    final entries = <EtaEntry>[];

    for (final item in list) {
      if (item is! Map<String, dynamic>) continue;
      final genTs = EtaTimeHelper.parseHkt(item['generateTime']);
      if (genTs != null &&
          (latestGenTs == null || genTs.isAfter(latestGenTs))) {
        latestGenTs = genTs;
      }

      final etaTime = EtaTimeHelper.parseHkt(item['estimatedArrivalTime']);
      if (etaTime == null) continue;

      final departed = _asInt(item['departed']);
      final noGps = _asInt(item['noGPS']);
      final isScheduled = departed == 0 || noGps == 1;
      final variant = (item['routeVariantName'] as String?)?.trim();

      String? rmkEn;
      if (variant != null && variant.isNotEmpty) {
        rmkEn = isScheduled ? '$variant · Scheduled' : variant;
      } else if (noGps == 1) {
        rmkEn = 'Scheduled (no GPS)';
      } else if (departed == 0) {
        rmkEn = 'Scheduled (not yet departed)';
      }

      entries.add(
        EtaEntry(
          etaTime: etaTime,
          minutes: EtaTimeHelper.minutesUntil(etaTime, nowUtc),
          destinationEn: query.destEn,
          destinationZh: query.destZh,
          remarkEn: rmkEn,
          isScheduled: isScheduled,
        ),
      );
    }

    entries.sort((a, b) {
      final at = a.etaTime;
      final bt = b.etaTime;
      if (at == null && bt == null) return 0;
      if (at == null) return 1;
      if (bt == null) return -1;
      return at.compareTo(bt);
    });

    final isStale = EtaTimeHelper.isTimestampStale(
      latestGenTs,
      nowUtc,
      staleThreshold,
    );
    final status = EtaTimeHelper.deriveStatus(
      entries: entries,
      isStale: isStale,
    );

    return EtaResult(
      operatorCode: query.operatorCode,
      status: status,
      entries: entries,
      fetchedAt: nowUtc,
      dataTimestamp: latestGenTs,
      isStale: isStale,
      message: entries.isEmpty ? 'No upcoming departures reported' : null,
    );
  }

  Future<String?> _resolveRouteId(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
  }) async {
    var routes = _cachedRoutes;
    if (routes == null) {
      final uri = Uri.parse(
        'https://rt.data.gov.hk/v2/transport/nlb/route.php?action=list',
      );
      final json = await EtaTimeHelper.getJson(client, uri, timeout: timeout);
      final rawList = json['routes'];
      if (rawList is! List) return null;
      routes = <_NlbRouteEntry>[];
      for (final r in rawList) {
        if (r is! Map<String, dynamic>) continue;
        final id = r['routeId']?.toString().trim() ?? '';
        final no = (r['routeNo']?.toString() ?? '').trim().toUpperCase();
        if (id.isEmpty || no.isEmpty) continue;
        routes.add(
          _NlbRouteEntry(
            routeId: id,
            routeNo: no,
            nameEn: (r['routeName_e'] as String?)?.trim() ?? '',
            nameZh: (r['routeName_c'] as String?)?.trim() ?? '',
          ),
        );
      }
      _cachedRoutes = routes;
    }

    final codeUp = query.routeCode.trim().toUpperCase();
    final matches = routes.where((r) => r.routeNo == codeUp).toList();
    if (matches.isEmpty) return null;
    if (matches.length == 1) return matches.first.routeId;

    // Match by origin/destination text when available.
    String norm(String s) =>
        s.toLowerCase().replaceAll(RegExp(r'[\s>]+'), '');
    final wantEn = norm('${query.origEn}${query.destEn}');
    final wantZh = norm('${query.origZh}${query.destZh}');
    for (final m in matches) {
      if (wantEn.isNotEmpty && norm(m.nameEn) == wantEn) return m.routeId;
      if (wantZh.isNotEmpty && norm(m.nameZh) == wantZh) return m.routeId;
    }
    // Fallback by numeric routeId order: O -> lowest, I -> second.
    matches.sort(
      (a, b) => (int.tryParse(a.routeId) ?? 0).compareTo(
        int.tryParse(b.routeId) ?? 0,
      ),
    );
    return query.bound.toUpperCase() == 'I'
        ? matches.last.routeId
        : matches.first.routeId;
  }

  static int? _asInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }
}

class _NlbRouteEntry {
  const _NlbRouteEntry({
    required this.routeId,
    required this.routeNo,
    required this.nameEn,
    required this.nameZh,
  });

  final String routeId;
  final String routeNo;
  final String nameEn;
  final String nameZh;
}

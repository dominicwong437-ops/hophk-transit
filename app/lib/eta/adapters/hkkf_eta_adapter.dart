import 'package:http/http.dart' as http;

import '../eta_adapter.dart';
import '../eta_models.dart';
import '../tram_ferry_mappings.dart';

/// Direct Tier-A HKKF ETA adapter (`data.gov.hk` dataset `hkkf-hkkfdata-hkkf-eta-data`).
///
/// Official spec: `HKKF_ETA_Data_Dictionary.pdf` v1.3 (2026-03-23), §2.4 ETA:
/// Endpoint: `https://www.hkkfeta.com/opendata/eta/{route_id}/{outbound|inbound}`
/// - Unmapped ferry routes/piers fail closed to [EtaStatus.staticOnly] with zero network calls.
/// - Short bounded in-memory cache (45s) matches 1-minute server refresh interval.
class HkkfEtaAdapter extends EtaAdapter {
  HkkfEtaAdapter({this.cacheTtl = const Duration(seconds: 45)});

  final Duration cacheTtl;
  final Map<String, (DateTime, EtaResult)> _cache = {};

  @override
  String get adapterId => 'hkkf_eta';

  @override
  Future<EtaResult> fetchEta(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
    required Duration staleThreshold,
    required ClockFn now,
  }) async {
    final nowUtc = now().toUtc();
    final mapping = lookupHkkfMapping(
      query.routeCode,
      query.bound,
      stopCode: query.stopCode,
    );
    if (mapping == null) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.staticOnly,
        entries: const [],
        fetchedAt: nowUtc,
        message: 'Static schedule only — no Tier-A live ETA for ${query.routeCode}',
      );
    }

    final cacheKey = '${mapping.routeId}:${mapping.direction}';
    final cached = _cache[cacheKey];
    if (cached != null && nowUtc.difference(cached.$1) <= cacheTtl) {
      return cached.$2;
    }

    final uri = Uri.https(
      'www.hkkfeta.com',
      '/opendata/eta/${mapping.routeId}/${mapping.direction}',
    );
    final json = await EtaTimeHelper.getJson(client, uri, timeout: timeout);

    final dataTs = EtaTimeHelper.parseHkt(json['generated_timestamp']);
    final isStale = EtaTimeHelper.isTimestampStale(dataTs, nowUtc, staleThreshold);
    final rawList = json['data'];
    if (rawList is! List) {
      throw const FormatException('HKKF ETA missing data list');
    }

    final entries = <EtaEntry>[];
    for (final item in rawList) {
      if (item is! Map<String, dynamic>) continue;
      // Official Data Dictionary v1.3 shows uppercase "ETA" (handle lowercase "eta" defensively).
      final rawEta = (item['ETA'] ?? item['eta'])?.toString().trim();
      final sessionStr = (item['session_time'] as String?)?.trim();
      final etaTime = EtaTimeHelper.parseHkt(rawEta);
      if (etaTime == null) continue;
      final mins = EtaTimeHelper.minutesUntil(etaTime, nowUtc);
      final remarkEn = (sessionStr != null && sessionStr.isNotEmpty)
          ? 'Sailing $sessionStr'
          : null;
      entries.add(
        EtaEntry(
          etaTime: etaTime,
          minutes: mins,
          destinationEn: mapping.destinationEn,
          destinationZh: mapping.destinationZh,
          remarkEn: remarkEn,
          isScheduled: false,
        ),
      );
    }

    final result = EtaResult(
      operatorCode: query.operatorCode,
      status: EtaTimeHelper.deriveStatus(entries: entries, isStale: isStale),
      entries: entries,
      fetchedAt: nowUtc,
      dataTimestamp: dataTs,
      isStale: isStale,
      message: entries.isEmpty
          ? 'No upcoming HKKF departures reported (DATA.GOV.HK)'
          : 'ETA via HKKF (DATA.GOV.HK)',
    );
    _cache[cacheKey] = (nowUtc, result);
    if (_cache.length > 32) {
      _cache.remove(_cache.keys.first);
    }
    return result;
  }
}

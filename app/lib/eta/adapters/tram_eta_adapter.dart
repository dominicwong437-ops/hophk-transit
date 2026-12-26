import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../config/app_config.dart';
import '../eta_adapter.dart';
import '../eta_models.dart';
import '../tram_ferry_mappings.dart';

/// Isolated host guard for the Doll-approved HK Tramways `operator_web` ETA exception (T20, seq 66).
/// Kept strictly separate from [TierAEtaGuard.allowedEtaHosts] so Tier-A enforcement stays pure.
class TramExceptionEtaGuard {
  TramExceptionEtaGuard._();

  static const Set<String> allowedHosts = {'api.hktramways.com'};

  static Uri assertAllowed(Uri uri) {
    if (uri.scheme != 'https' || !allowedHosts.contains(uri.host.toLowerCase())) {
      throw StateError('Blocked non-approved Tram ETA host: $uri');
    }
    return uri;
  }
}

/// HK Tramways live ETA adapter (isolated `B_eta_exception`, NO hardcoded API keys).
///
/// Endpoint: `https://api.hktramways.com/api/v1/tram-eta/{stationCode}/{eastbound|westbound}`
/// - Unmapped `stopCode` fails closed to [EtaStatus.staticOnly] with zero network calls.
/// - Includes a short bounded in-memory cache (45s) to avoid hammering the operator web API.
/// - Clearly distinguishes `ACTUAL` (live) vs `SCHEDULED` (scheduled).
class TramEtaAdapter extends EtaAdapter {
  TramEtaAdapter({this.cacheTtl = const Duration(seconds: 45)});

  final Duration cacheTtl;
  final Map<String, (DateTime, EtaResult)> _cache = {};

  @override
  String get adapterId => 'hktramways_eta';

  @override
  Future<EtaResult> fetchEta(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
    required Duration staleThreshold,
    required ClockFn now,
  }) async {
    final nowUtc = now().toUtc();
    final mapping = kTramStopCodeMap[query.stopCode.trim()];
    if (mapping == null) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.staticOnly,
        entries: const [],
        fetchedAt: nowUtc,
        message: 'Static schedule only — unmapped tram stop ${query.stopCode}',
      );
    }

    final cacheKey = '${mapping.stationCode}:${mapping.direction}';
    final cached = _cache[cacheKey];
    if (cached != null && nowUtc.difference(cached.$1) <= cacheTtl) {
      return cached.$2;
    }

    final uri = TramExceptionEtaGuard.assertAllowed(
      Uri.https(
        'api.hktramways.com',
        '/api/v1/tram-eta/${Uri.encodeComponent(mapping.stationCode)}/${mapping.direction}',
      ),
    );

    final resp = await client
        .get(
          uri,
          headers: const {
            'Accept': 'application/json',
            'User-Agent': 'HopHK-Transit/${AppConfig.appVersion}',
          },
        )
        .timeout(timeout);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw HttpException('HTTP ${resp.statusCode}', uri: uri);
    }
    final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    if (decoded is! Map<String, dynamic> || decoded['success'] != true) {
      throw const FormatException('Unexpected HK Tramways ETA payload');
    }

    final data = decoded['data'];
    final rawEtas = data is Map<String, dynamic> ? data['etas'] : null;
    if (rawEtas is! List) {
      throw const FormatException('Missing data.etas array');
    }

    final entries = <EtaEntry>[];
    for (final item in rawEtas) {
      if (item is! Map<String, dynamic>) continue;
      final minsRaw = item['arriving_in'];
      final mins = minsRaw is int
          ? minsRaw
          : int.tryParse(minsRaw?.toString().trim() ?? '');
      final etaType = (item['eta_type'] as String? ?? '').trim().toUpperCase();
      final isScheduled = etaType != 'ACTUAL';
      final destEn = (item['destination'] as String? ?? '').trim();
      final destCode = (item['destination_code'] as String? ?? '').trim();
      final remark = isScheduled
          ? 'Scheduled (HK Tramways operator web)'
          : 'Live (HK Tramways operator web)';
      entries.add(
        EtaEntry(
          etaTime: mins == null ? null : nowUtc.add(Duration(minutes: mins)),
          minutes: mins,
          destinationEn: destEn.isNotEmpty ? destEn : destCode,
          remarkEn: remark,
          isScheduled: isScheduled,
        ),
      );
    }

    entries.sort((a, b) => (a.minutes ?? 9999).compareTo(b.minutes ?? 9999));

    final result = EtaResult(
      operatorCode: query.operatorCode,
      status: EtaTimeHelper.deriveStatus(entries: entries, isStale: false),
      entries: entries,
      fetchedAt: nowUtc,
      dataTimestamp: nowUtc,
      isStale: false,
      message: 'ETA via HK Tramways (operator web, estimated)',
    );
    _cache[cacheKey] = (nowUtc, result);
    if (_cache.length > 64) {
      _cache.remove(_cache.keys.first);
    }
    return result;
  }
}

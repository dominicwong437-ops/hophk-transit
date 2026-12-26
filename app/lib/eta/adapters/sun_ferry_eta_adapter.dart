import 'package:http/http.dart' as http;

import '../eta_adapter.dart';
import '../eta_models.dart';
import '../tram_ferry_mappings.dart';

/// Direct Tier-A Sun Ferry ETA adapter (`data.gov.hk` dataset `sunferry-eta-eta`).
///
/// Endpoint: `https://www.sunferry.com.hk/eta/?route={route_code}`
/// - Unmapped ferry routes fail closed to [EtaStatus.staticOnly] with zero network calls.
/// - Short bounded in-memory cache (45s) matches 1-minute server refresh interval.
class SunFerryEtaAdapter extends EtaAdapter {
  SunFerryEtaAdapter({this.cacheTtl = const Duration(seconds: 45)});

  final Duration cacheTtl;
  final Map<String, (DateTime, EtaResult)> _cache = {};

  @override
  String get adapterId => 'sunferry_eta';

  @override
  Future<EtaResult> fetchEta(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
    required Duration staleThreshold,
    required ClockFn now,
  }) async {
    final nowUtc = now().toUtc();
    final key = '${query.routeCode.trim()}:${query.bound.trim().toUpperCase()}';
    final sfCode = kSunFerryRouteCodeMap[key];
    if (sfCode == null) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.staticOnly,
        entries: const [],
        fetchedAt: nowUtc,
        message: 'Static schedule only — no Tier-A live ETA for ${query.routeCode}',
      );
    }

    final cached = _cache[sfCode];
    if (cached != null && nowUtc.difference(cached.$1) <= cacheTtl) {
      return cached.$2;
    }

    final uri = Uri.https('www.sunferry.com.hk', '/eta/', {'route': sfCode});
    final json = await EtaTimeHelper.getJson(client, uri, timeout: timeout);

    final dataTs = EtaTimeHelper.parseHkt(json['generated_timestamp']);
    final isStale = EtaTimeHelper.isTimestampStale(dataTs, nowUtc, staleThreshold);
    final rawList = json['data'];
    if (rawList is! List) {
      throw const FormatException('Sun Ferry ETA missing data list');
    }

    final entries = <EtaEntry>[];
    for (final item in rawList) {
      if (item is! Map<String, dynamic>) continue;
      final rmkEn = (item['rmk_en'] as String?)?.trim();
      final rmkTc = (item['rmk_tc'] as String?)?.trim();
      final depStr = (item['depart_time'] as String?)?.trim();
      final etaStr = (item['eta'] as String?)?.trim();
      final routeEn = (item['route_en'] as String? ?? '').trim();
      final routeTc = (item['route_tc'] as String? ?? '').trim();

      final etaTime = _parseSunFerryTime(etaStr, dataTs ?? nowUtc);
      final depTime = _parseSunFerryTime(depStr, dataTs ?? nowUtc);
      final chosenTime = etaTime ?? depTime;
      if (chosenTime == null && (rmkEn == null || rmkEn.isEmpty)) {
        continue;
      }

      final isScheduled = etaTime == null && depTime != null;
      final mins = EtaTimeHelper.minutesUntil(chosenTime, nowUtc);
      final remarkParts = <String>[
        if (isScheduled && depStr != null && depStr.isNotEmpty) 'Dep $depStr (scheduled)',
        if (rmkEn != null && rmkEn.isNotEmpty) rmkEn,
      ];
      entries.add(
        EtaEntry(
          etaTime: chosenTime,
          minutes: mins,
          destinationEn: routeEn,
          destinationZh: routeTc,
          remarkEn: remarkParts.isEmpty ? null : remarkParts.join(' · '),
          remarkZh: rmkTc,
          isScheduled: isScheduled || EtaTimeHelper.isScheduledRemark(rmkEn, rmkTc),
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
          ? 'No upcoming Sun Ferry departures reported (DATA.GOV.HK)'
          : 'ETA via Sun Ferry (DATA.GOV.HK)',
    );
    _cache[sfCode] = (nowUtc, result);
    if (_cache.length > 32) {
      _cache.remove(_cache.keys.first);
    }
    return result;
  }

  /// Sun Ferry returns either full ISO/HKT timestamps or bare `HH:mm` times in HKT.
  static DateTime? _parseSunFerryTime(String? raw, DateTime refUtc) {
    if (raw == null || raw.isEmpty || raw == 'null' || raw == '-') return null;
    final direct = EtaTimeHelper.parseHkt(raw);
    if (direct != null) return direct;
    final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(raw);
    if (m == null) return null;
    final h = int.parse(m.group(1)!);
    final min = int.parse(m.group(2)!);
    if (h < 0 || h > 23 || min < 0 || min > 59) return null;
    final refHkt = refUtc.toUtc().add(const Duration(hours: 8));
    var candidateHkt = DateTime.utc(refHkt.year, refHkt.month, refHkt.day, h, min);
    // Roll forward to next day if clock wrapped past midnight (e.g. 23:55 -> 00:10).
    if (candidateHkt.isBefore(refHkt.subtract(const Duration(hours: 2)))) {
      candidateHkt = candidateHkt.add(const Duration(days: 1));
    }
    return candidateHkt.subtract(const Duration(hours: 8));
  }
}

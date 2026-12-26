import 'package:http/http.dart' as http;

import '../eta_adapter.dart';
import '../eta_models.dart';

/// Direct Tier-A ETA adapter for MTR Light Rail (LRT).
///
/// Endpoint: `https://rt.data.gov.hk/v1/transport/mtr/lrt/getSchedule?station_id={station_id}&with_special=1`
class LrtEtaAdapter extends EtaAdapter {
  const LrtEtaAdapter();

  @override
  String get adapterId => 'LRT';

  @override
  Future<EtaResult> fetchEta(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
    required Duration staleThreshold,
    required ClockFn now,
  }) async {
    final nowUtc = now().toUtc();
    final stationId = query.stopCode.trim();
    final uri = Uri.https(
      'rt.data.gov.hk',
      '/v1/transport/mtr/lrt/getSchedule',
      {'station_id': stationId, 'with_special': '1'},
    );

    final json = await EtaTimeHelper.getJson(client, uri, timeout: timeout);
    final apiStatus = json['status'];
    if (apiStatus != 1 && apiStatus != '1') {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: nowUtc,
        errorCode: 'lrt_status_$apiStatus',
        message: 'Light Rail schedule currently unavailable',
      );
    }

    final sysTs = EtaTimeHelper.parseHkt(json['system_time']);
    final platforms = json['platform_list'];
    if (platforms != null && platforms is! List) {
      throw const FormatException('LRT platform_list must be a list');
    }

    final wantRoute = query.routeCode.trim().toUpperCase();
    final entries = <EtaEntry>[];

    for (final plat in (platforms as List?) ?? const []) {
      if (plat is! Map<String, dynamic>) continue;
      final platId = plat['platform_id']?.toString().trim();
      final routeList = plat['route_list'];
      if (routeList is! List) continue;

      for (final item in routeList) {
        if (item is! Map<String, dynamic>) continue;
        final routeNo = (item['route_no']?.toString() ?? '').trim().toUpperCase();
        if (wantRoute.isNotEmpty && routeNo != wantRoute) continue;

        final stopped = item['stop'] == 1 || item['stop'] == '1';
        final timeEn = (item['time_en'] as String?)?.trim() ?? '';
        final timeCh = (item['time_ch'] as String?)?.trim() ?? '';
        final minutes = _parseLrtMinutes(timeEn);
        if (stopped && minutes == null) continue;

        final rmkEn = (item['routeRemarkEng2'] as String?)?.trim();
        final rmkZh = (item['routeRemarkChi2'] as String?)?.trim();
        final trainLen = item['train_length'] is int
            ? item['train_length'] as int
            : int.tryParse(item['train_length']?.toString() ?? '');

        entries.add(
          EtaEntry(
            etaTime: (sysTs != null && minutes != null)
                ? sysTs.add(Duration(minutes: minutes))
                : null,
            minutes: minutes,
            destinationEn: (item['dest_en'] as String?)?.trim() ?? query.destEn,
            destinationZh: (item['dest_ch'] as String?)?.trim() ?? query.destZh,
            platform: platId?.isNotEmpty == true ? platId : null,
            trainLength: trainLen,
            remarkEn: rmkEn?.isNotEmpty == true
                ? rmkEn
                : (timeEn.isNotEmpty && minutes == null ? timeEn : null),
            remarkZh: rmkZh?.isNotEmpty == true
                ? rmkZh
                : (timeCh.isNotEmpty && minutes == null ? timeCh : null),
          ),
        );
      }
    }

    entries.sort((a, b) {
      final am = a.minutes ?? 999999;
      final bm = b.minutes ?? 999999;
      return am.compareTo(bm);
    });

    final isStale = EtaTimeHelper.isTimestampStale(
      sysTs,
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
      dataTimestamp: sysTs,
      isStale: isStale,
      message: entries.isEmpty
          ? 'No upcoming Light Rail departures for route $wantRoute'
          : null,
    );
  }

  static int? _parseLrtMinutes(String timeEn) {
    final lower = timeEn.trim().toLowerCase();
    if (lower.isEmpty || lower == '-') return null;
    if (lower.contains('arriving') || lower.contains('departing')) return 0;
    final m = RegExp(r'^(\d+)\s*min').firstMatch(lower);
    if (m != null) return int.tryParse(m.group(1)!);
    return int.tryParse(lower);
  }
}

import 'package:http/http.dart' as http;

import '../eta_adapter.dart';
import '../eta_models.dart';

/// Direct Tier-A ETA adapter for MTR Heavy Rail and Airport Express (AEL).
///
/// Endpoint: `https://rt.data.gov.hk/v1/transport/mtr/getSchedule.php?line={line}&sta={sta}`
/// DB mapping: `routeCode` == `{line}`, `stopCode` == `{sta}`, `bound` 'O' -> UP, 'I' -> DOWN.
class MtrEtaAdapter extends EtaAdapter {
  const MtrEtaAdapter();

  @override
  String get adapterId => 'MTR/AEL';

  @override
  Future<EtaResult> fetchEta(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
    required Duration staleThreshold,
    required ClockFn now,
  }) async {
    final nowUtc = now().toUtc();
    final line = query.routeCode.trim().toUpperCase();
    final sta = query.stopCode.trim().toUpperCase();
    final uri = Uri.https(
      'rt.data.gov.hk',
      '/v1/transport/mtr/getSchedule.php',
      {'line': line, 'sta': sta},
    );

    final json = await EtaTimeHelper.getJson(client, uri, timeout: timeout);
    final apiStatus = json['status'];
    if (apiStatus != 1 && apiStatus != '1') {
      final msg = (json['message'] as String?)?.trim();
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: nowUtc,
        errorCode: 'mtr_status_$apiStatus',
        message: msg?.isNotEmpty == true
            ? msg
            : 'MTR Next Train service alert or unavailable',
      );
    }

    final isDelay =
        (json['isdelay']?.toString() ?? '').trim().toUpperCase() == 'Y';
    final dataMap = json['data'];
    if (dataMap is! Map<String, dynamic>) {
      throw const FormatException('MTR ETA missing data object');
    }

    final key = '$line-$sta';
    final stationBlock =
        (dataMap[key] as Map<String, dynamic>?) ??
        (dataMap.values.isNotEmpty && dataMap.values.first is Map<String, dynamic>
            ? dataMap.values.first as Map<String, dynamic>
            : null);

    final currTs =
        EtaTimeHelper.parseHkt(stationBlock?['curr_time']) ??
        EtaTimeHelper.parseHkt(json['curr_time']) ??
        EtaTimeHelper.parseHkt(json['sys_time']);

    final dirKey = query.bound.trim().toUpperCase() == 'I' ? 'DOWN' : 'UP';
    final rawTrains = stationBlock?[dirKey];
    final entries = <EtaEntry>[];

    if (rawTrains is List) {
      for (final item in rawTrains) {
        if (item is! Map<String, dynamic>) continue;
        final valid = (item['valid']?.toString() ?? 'Y').trim().toUpperCase();
        if (valid == 'N') continue;

        final etaTime = EtaTimeHelper.parseHkt(item['time']);
        final ttntMin = int.tryParse((item['ttnt']?.toString() ?? '').trim());
        final minutes = ttntMin ?? EtaTimeHelper.minutesUntil(etaTime, nowUtc);
        final destCode = (item['dest']?.toString() ?? '').trim();
        final plat = (item['plat']?.toString() ?? '').trim();

        entries.add(
          EtaEntry(
            etaTime: etaTime,
            minutes: minutes != null && minutes < 0 ? 0 : minutes,
            destinationEn: destCode.isNotEmpty ? destCode : query.destEn,
            destinationZh: query.destZh,
            platform: plat.isNotEmpty ? plat : null,
            remarkEn: isDelay ? 'Train service delayed' : null,
            isDelayed: isDelay,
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
      currTs,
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
      dataTimestamp: currTs,
      isStale: isStale,
      message: entries.isEmpty
          ? 'No upcoming $dirKey trains reported'
          : (isDelay ? 'Service delayed on $line' : null),
    );
  }
}

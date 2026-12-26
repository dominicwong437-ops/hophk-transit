import 'package:http/http.dart' as http;

import '../eta_adapter.dart';
import '../eta_models.dart';

/// Direct Tier-A ETA adapter for MTR Bus (`MTR_BUS`).
///
/// Endpoint: `POST https://rt.data.gov.hk/v1/transport/mtr/bus/getSchedule`
/// Body: `{"language":"en","routeName":"<routeCode>"}`
class MtrBusEtaAdapter extends EtaAdapter {
  const MtrBusEtaAdapter();

  static const int _naSentinelSeconds = 86400; // MTR Bus uses "108000" for N/A.

  @override
  String get adapterId => 'MTR_BUS';

  @override
  Future<EtaResult> fetchEta(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
    required Duration staleThreshold,
    required ClockFn now,
  }) async {
    final nowUtc = now().toUtc();
    final routeName = query.routeCode.trim().toUpperCase();
    final uri = Uri.parse(
      'https://rt.data.gov.hk/v1/transport/mtr/bus/getSchedule',
    );

    final json = await EtaTimeHelper.postJson(
      client,
      uri,
      body: {'language': 'en', 'routeName': routeName},
      timeout: timeout,
    );

    final statusTs = EtaTimeHelper.parseHkt(json['routeStatusTime']);
    final busStops = json['busStop'];
    if (busStops != null && busStops is! List) {
      throw const FormatException('MTR Bus response busStop must be a list');
    }

    final wantStopId = query.stopCode.trim().toUpperCase();
    final entries = <EtaEntry>[];
    String? suspendedMsg;

    for (final stopObj in (busStops as List?) ?? const []) {
      if (stopObj is! Map<String, dynamic>) continue;
      final bsId = (stopObj['busStopId']?.toString() ?? '').trim().toUpperCase();
      if (wantStopId.isNotEmpty && bsId != wantStopId) continue;

      if (stopObj['isSuspended']?.toString() == '1') {
        suspendedMsg =
            (stopObj['busStopStatusRemarkTitle'] as String?)?.trim() ??
            'Stop temporarily suspended';
        continue;
      }

      final buses = stopObj['bus'];
      if (buses is! List) continue;
      for (final b in buses) {
        if (b is! Map<String, dynamic>) continue;
        final arrSec = _validSeconds(b['arrivalTimeInSecond']);
        final depSec = _validSeconds(b['departureTimeInSecond']);
        final chosenSec = arrSec ?? depSec;
        if (chosenSec == null) continue;

        final minutes = (chosenSec / 60).floor();
        final isScheduled = b['isScheduled']?.toString() == '1';
        final isDelayed = b['isDelayed']?.toString() == '1';
        final remark = (b['busRemark'] as String?)?.trim();
        final baseTime = statusTs ?? nowUtc;

        entries.add(
          EtaEntry(
            etaTime: baseTime.add(Duration(seconds: chosenSec)),
            minutes: minutes < 0 ? 0 : minutes,
            destinationEn: query.destEn,
            destinationZh: query.destZh,
            remarkEn: remark?.isNotEmpty == true
                ? remark
                : (isScheduled ? 'Scheduled' : null),
            isScheduled: isScheduled,
            isDelayed: isDelayed,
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
      statusTs,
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
      dataTimestamp: statusTs,
      isStale: isStale,
      message: entries.isEmpty
          ? (suspendedMsg ?? 'No upcoming MTR Bus departures reported')
          : null,
    );
  }

  static int? _validSeconds(Object? raw) {
    final v = raw is int ? raw : int.tryParse(raw?.toString().trim() ?? '');
    if (v == null || v < 0 || v >= _naSentinelSeconds) return null;
    return v;
  }
}

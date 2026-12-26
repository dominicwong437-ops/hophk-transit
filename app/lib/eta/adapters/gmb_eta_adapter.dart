import 'package:http/http.dart' as http;

import '../eta_adapter.dart';
import '../eta_models.dart';

/// Direct Tier-A ETA adapter for Green Minibus (GMB).
///
/// Endpoint: `https://data.etagmb.gov.hk/eta/route-stop/{route_id}/{stop_id}`
/// DB mapping: `svcType` == numeric GMB `route_id`; `bound` 'O' -> route_seq 1, 'I' -> route_seq 2.
class GmbEtaAdapter extends EtaAdapter {
  const GmbEtaAdapter();

  @override
  String get adapterId => 'GMB';

  @override
  Future<EtaResult> fetchEta(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
    required Duration staleThreshold,
    required ClockFn now,
  }) async {
    final nowUtc = now().toUtc();
    final routeId = query.svcType.trim();
    final stopId = query.stopCode.trim();
    if (routeId.isEmpty || stopId.isEmpty) {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: nowUtc,
        errorCode: 'gmb_invalid_params',
        message: 'GMB ETA requires numeric route_id and stop_id',
      );
    }

    final uri = Uri.parse(
      'https://data.etagmb.gov.hk/eta/route-stop/'
      '${Uri.encodeComponent(routeId)}/${Uri.encodeComponent(stopId)}',
    );
    final json = await EtaTimeHelper.getJson(client, uri, timeout: timeout);
    final generatedAt = EtaTimeHelper.parseHkt(json['generated_timestamp']);
    final rawData = json['data'];
    if (rawData is! List) {
      throw const FormatException('GMB ETA missing data list');
    }

    final wantRouteSeq = query.bound.trim().toUpperCase() == 'I' ? 2 : 1;
    final entries = <EtaEntry>[];
    String? disabledMsg;

    for (final block in rawData) {
      if (block is! Map<String, dynamic>) continue;
      final rSeq = _asInt(block['route_seq']);
      if (rSeq != null && rSeq != wantRouteSeq) continue;

      if (block['enabled'] == false) {
        final desc = (block['description_en'] as String?)?.trim();
        disabledMsg ??= desc?.isNotEmpty == true
            ? desc
            : 'ETA temporarily disabled for this stop';
        continue;
      }

      final etaList = block['eta'];
      if (etaList is! List) continue;
      for (final item in etaList) {
        if (item is! Map<String, dynamic>) continue;
        final ts = EtaTimeHelper.parseHkt(item['timestamp']);
        final diffMin = _asInt(item['diff']);
        final minutes = diffMin ?? EtaTimeHelper.minutesUntil(ts, nowUtc);
        if (ts == null && minutes == null) continue;

        final rmkEn = (item['remarks_en'] as String?)?.trim();
        final rmkTc = (item['remarks_tc'] as String?)?.trim();
        final isScheduled = EtaTimeHelper.isScheduledRemark(rmkEn, rmkTc);

        entries.add(
          EtaEntry(
            etaTime: ts,
            minutes: minutes != null && minutes < 0 ? 0 : minutes,
            destinationEn: query.destEn,
            destinationZh: query.destZh,
            remarkEn: rmkEn?.isEmpty == true ? null : rmkEn,
            remarkZh: rmkTc?.isEmpty == true ? null : rmkTc,
            isScheduled: isScheduled,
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
      generatedAt,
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
      dataTimestamp: generatedAt,
      isStale: isStale,
      message: entries.isEmpty
          ? (disabledMsg ?? 'No upcoming departures reported')
          : null,
    );
  }

  static int? _asInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }
}

import 'package:http/http.dart' as http;

import '../eta_adapter.dart';
import '../eta_models.dart';

/// Direct Tier-A ETA adapter for Citybus (CTB) and CTB stops on joint-op routes.
///
/// Endpoint: `https://rt.data.gov.hk/v2/transport/citybus/eta/CTB/{stop_id}/{route}`
class CtbEtaAdapter extends EtaAdapter {
  const CtbEtaAdapter();

  @override
  String get adapterId => 'CTB';

  @override
  Future<EtaResult> fetchEta(
    EtaQuery query, {
    required http.Client client,
    required Duration timeout,
    required Duration staleThreshold,
    required ClockFn now,
  }) async {
    final nowUtc = now().toUtc();
    final stopId = Uri.encodeComponent(query.stopCode.trim());
    final route = Uri.encodeComponent(query.routeCode.trim().toUpperCase());
    final uri = Uri.parse(
      'https://rt.data.gov.hk/v2/transport/citybus/eta/CTB/$stopId/$route',
    );

    final json = await EtaTimeHelper.getJson(client, uri, timeout: timeout);
    final generatedAt = EtaTimeHelper.parseHkt(json['generated_timestamp']);
    final rawData = json['data'];
    if (rawData is! List) {
      throw const FormatException('CTB ETA missing data list');
    }

    final wantBound = query.bound.trim().toUpperCase();
    DateTime? latestDataTs = generatedAt;
    final entries = <EtaEntry>[];
    final seenTimes = <String>{};
    String? fallbackRemark;

    for (final item in rawData) {
      if (item is! Map<String, dynamic>) continue;
      final dir = (item['dir']?.toString() ?? '').trim().toUpperCase();
      if (wantBound.isNotEmpty && dir.isNotEmpty && dir != wantBound) {
        continue;
      }
      final itemTs = EtaTimeHelper.parseHkt(item['data_timestamp']);
      if (itemTs != null &&
          (latestDataTs == null || itemTs.isAfter(latestDataTs))) {
        latestDataTs = itemTs;
      }

      final rmkEn = (item['rmk_en'] as String?)?.trim();
      final rmkTc = (item['rmk_tc'] as String?)?.trim();
      final etaRaw = item['eta'] as String?;
      final etaTime = EtaTimeHelper.parseHkt(etaRaw);
      if (etaTime == null) {
        if ((rmkEn ?? '').isNotEmpty || (rmkTc ?? '').isNotEmpty) {
          fallbackRemark ??= (rmkEn?.isNotEmpty == true ? rmkEn : rmkTc);
        }
        continue;
      }

      // Deduplicate repeated CTB ETA rows on circular/overlapping sequences.
      final dedupeKey = '${etaTime.toIso8601String()}|${item['eta_seq']}';
      if (!seenTimes.add(dedupeKey)) continue;

      final isScheduled = EtaTimeHelper.isScheduledRemark(rmkEn, rmkTc);
      entries.add(
        EtaEntry(
          etaTime: etaTime,
          minutes: EtaTimeHelper.minutesUntil(etaTime, nowUtc),
          destinationEn: (item['dest_en'] as String?)?.trim() ?? query.destEn,
          destinationZh: (item['dest_tc'] as String?)?.trim() ?? query.destZh,
          remarkEn: rmkEn?.isEmpty == true ? null : rmkEn,
          remarkZh: rmkTc?.isEmpty == true ? null : rmkTc,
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
      latestDataTs,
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
      dataTimestamp: latestDataTs,
      isStale: isStale,
      message: entries.isEmpty
          ? (fallbackRemark ?? 'No upcoming departures reported')
          : null,
    );
  }
}

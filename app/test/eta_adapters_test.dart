import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:hophk_transit/eta/eta_adapter.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';

String _readRawFixture(String name) =>
    File('../pipeline/fixtures/raw/$name').readAsStringSync();

void main() {
  // Reference clock aligned with the raw fixtures (2026-12-26 10:22:30 HKT = 02:22:30Z).
  final baseNowUtc = DateTime.utc(2026, 12, 26, 2, 22, 30);

  group('Direct Tier-A ETA adapter fixture tests (all 7 live operators)', () {
    test('KMB/LWB parses live, scheduled, and empty fixture payloads', () async {
      final kmbLivePayload = jsonEncode({
        'type': 'ETA',
        'version': '1.0',
        'generated_timestamp': '2026-12-26T10:22:10+08:00',
        'data': [
          {
            'co': 'KMB',
            'route': '1A',
            'dir': 'O',
            'service_type': 1,
            'seq': 1,
            'dest_tc': '秀茂坪',
            'dest_en': 'SAU MAU PING',
            'eta_seq': 1,
            'eta': '2026-12-26T10:26:30+08:00',
            'rmk_tc': '',
            'rmk_en': '',
            'data_timestamp': '2026-12-26T10:22:05+08:00',
          },
          {
            'co': 'KMB',
            'route': '1A',
            'dir': 'O',
            'service_type': 1,
            'seq': 1,
            'dest_tc': '秀茂坪',
            'dest_en': 'SAU MAU PING',
            'eta_seq': 2,
            'eta': '2026-12-26T10:36:30+08:00',
            'rmk_tc': '原定班次',
            'rmk_en': 'Scheduled Bus',
            'data_timestamp': '2026-12-26T10:22:05+08:00',
          },
          {
            'co': 'KMB',
            'route': '1A',
            'dir': 'I',
            'service_type': 1,
            'seq': 1,
            'dest_tc': '尖沙咀碼頭',
            'dest_en': 'STAR FERRY',
            'eta_seq': 1,
            'eta': '2026-12-26T10:25:00+08:00',
            'rmk_tc': '',
            'rmk_en': '',
            'data_timestamp': '2026-12-26T10:22:05+08:00',
          },
        ],
      });

      final client = MockClient((req) async {
        if (req.url.path.contains('/1A/')) {
          return http.Response(
            kmbLivePayload,
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          _readRawFixture('kmb_eta.json'),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);

      final live = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'KMB',
          routeCode: '1A',
          bound: 'O',
          stopCode: 'KMB_S1',
          stopUid: 'KMB:KMB_S1',
        ),
      );
      expect(live.status, equals(EtaStatus.live));
      expect(live.entries.length, equals(2));
      expect(live.entries.first.minutes, equals(4));
      expect(live.entries.first.isScheduled, isFalse);
      expect(live.entries[1].isScheduled, isTrue);

      final emptyLwb = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'LWB',
          routeCode: 'A31',
          bound: 'O',
          stopCode: 'LWB_S3',
          stopUid: 'KMB:LWB_S3',
        ),
      );
      expect(emptyLwb.status, equals(EtaStatus.noService));
      expect(emptyLwb.entries, isEmpty);
    });

    test('CTB parses raw fixture with direction filter and supports joint-op routing', () async {
      final ctbRaw = _readRawFixture('ctb_eta.json');
      Uri? seenUri;
      final client = MockClient((req) async {
        seenUri = req.url;
        return http.Response(
          ctbRaw,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);

      final res = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'CTB',
          routeCode: '1',
          bound: 'I',
          stopCode: '001027',
          stopUid: 'CTB:001027',
        ),
      );
      expect(seenUri?.host, equals('rt.data.gov.hk'));
      expect(res.status, equals(EtaStatus.live));
      expect(res.entries.length, equals(3));
      expect(res.entries.first.destinationEn, equals('Central (Macao Ferry)'));
      expect(res.entries.first.minutes, equals(6));

      // Joint-op KMB+CTB with CTB stop routes to CTB adapter.
      final joint = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'KMB+CTB',
          routeCode: '101',
          bound: 'I',
          stopCode: '001027',
          stopUid: 'CTB:001027',
        ),
      );
      expect(joint.status, equals(EtaStatus.live));
      expect(seenUri?.path, contains('/citybus/eta/CTB/001027/101'));
    });

    test('NLB resolves routeId via Tier-A route list and labels departed=0 as scheduled', () async {
      final nlbRoutes = _readRawFixture('nlb_route.json');
      final nlbEta = _readRawFixture('nlb_eta.json');
      String? requestedRouteId;
      final client = MockClient((req) async {
        if (req.url.path.endsWith('route.php')) {
          return http.Response(
            nlbRoutes,
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        requestedRouteId = req.url.queryParameters['routeId'];
        return http.Response(
          nlbEta,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      // Align clock with nlb_eta.json generateTime (2026-12-26 10:57:52 HKT = 02:57:52Z).
      final nlbNow = DateTime.utc(2026, 12, 26, 2, 58, 0);
      final coord = EtaCoordinator(httpClient: client, clock: () => nlbNow);
      final res = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'NLB',
          routeCode: '1',
          bound: 'O',
          stopCode: '2',
          stopUid: 'NLB:2',
          origEn: 'Mui Wo Ferry Pier',
          destEn: 'Tai O',
        ),
      );
      expect(requestedRouteId, equals('1'));
      expect(res.status, equals(EtaStatus.scheduled));
      expect(res.entries.length, equals(2));
      expect(res.entries.first.minutes, equals(2));
      expect(res.entries.first.isScheduled, isTrue);
      expect(res.entries.first.remarkEn, contains('Mui Wo Old Town'));
    });

    test('GMB parses raw fixture by route_seq (O=1 scheduled, I=2 live)', () async {
      final gmbRaw = _readRawFixture('gmb_eta.json');
      final client = MockClient(
        (_) async => http.Response(
          gmbRaw,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);

      final outbound = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'GMB',
          routeCode: 'HKI-1',
          bound: 'O',
          svcType: '2006408',
          stopCode: '20000001',
          stopUid: 'GMB:20000001',
        ),
      );
      expect(outbound.status, equals(EtaStatus.scheduled));
      expect(outbound.entries.length, equals(3));
      expect(outbound.entries.first.minutes, equals(6));
      expect(outbound.entries.first.isScheduled, isTrue);

      final inbound = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'GMB',
          routeCode: 'HKI-1',
          bound: 'I',
          svcType: '2006408',
          stopCode: '20000001',
          stopUid: 'GMB:20000001',
        ),
      );
      expect(inbound.status, equals(EtaStatus.live));
      expect(inbound.entries.first.minutes, equals(4));
      expect(inbound.entries.first.isScheduled, isFalse);
    });

    test('MTR/AEL parses raw Next Train fixture with platform and ttnt', () async {
      final mtrRaw = _readRawFixture('mtr_next_train.json');
      final client = MockClient(
        (_) async => http.Response(
          mtrRaw,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);

      final res = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'MTR',
          routeCode: 'TWL',
          bound: 'O',
          stopCode: 'CEN',
          stopUid: 'MTR:CEN',
        ),
      );
      expect(res.status, equals(EtaStatus.live));
      expect(res.entries.length, equals(4));
      expect(res.entries.first.minutes, equals(2));
      expect(res.entries.first.platform, equals('1'));
      expect(res.entries.first.destinationEn, equals('TSW'));
    });

    test('LRT parses raw schedule fixture filtering by route_no and platform', () async {
      final lrtRaw = _readRawFixture('lrt_schedule.json');
      final client = MockClient(
        (_) async => http.Response(
          lrtRaw,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);

      final res = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'LRT',
          routeCode: '507',
          bound: 'O',
          stopCode: '1',
          stopUid: 'LRT:1',
        ),
      );
      expect(res.status, equals(EtaStatus.live));
      expect(res.entries.length, equals(2));
      expect(res.entries.first.minutes, equals(8));
      expect(res.entries.first.platform, equals('2'));
      expect(res.entries.first.trainLength, equals(2));
      expect(res.entries.first.destinationEn, equals('Tin King'));
    });

    test('MTR_BUS sends POST JSON, handles 108000 sentinel, and labels scheduled buses', () async {
      final busRaw = _readRawFixture('mtr_bus_schedule.json');
      String? method;
      Map<String, dynamic>? sentBody;
      final client = MockClient((req) async {
        method = req.method;
        sentBody = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
          busRaw,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);

      final res = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'MTR_BUS',
          routeCode: '506',
          bound: 'I',
          stopCode: '506-D010',
          stopUid: 'MTR_BUS:506-D010',
        ),
      );
      expect(method, equals('POST'));
      expect(sentBody?['routeName'], equals('506'));
      expect(res.status, equals(EtaStatus.scheduled));
      expect(res.entries.length, equals(4));
      expect(res.entries.first.minutes, equals(7));
      expect(res.entries.first.isScheduled, isTrue);
    });
  });

  group('Tier-A static-only guard, staleness, timeouts, and fault isolation', () {
    test('TRAM, FERRY, and LRTFeeder make ZERO HTTP calls and return staticOnly', () async {
      var httpCalls = 0;
      final client = MockClient((_) async {
        httpCalls++;
        return http.Response('{}', 200);
      });
      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);

      for (final op in ['TRAM', 'FERRY', 'LRTFeeder']) {
        final res = await coord.fetchEta(
          EtaQuery(
            operatorCode: op,
            routeCode: 'E',
            bound: 'O',
            stopCode: 'S1',
            stopUid: '$op:S1',
            hasEta: false,
          ),
        );
        expect(res.status, equals(EtaStatus.staticOnly));
      }
      expect(httpCalls, equals(0));
    });

    test('TierAEtaGuard allows verified Tier-A ferry hosts and blocks non-Tier-A/gap/HTTP hosts', () {
      expect(
        () => TierAEtaGuard.assertTierAUri(
          Uri.parse('https://www.hkkfeta.com/opendata/eta/1/outbound'),
        ),
        returnsNormally,
      );
      expect(
        () => TierAEtaGuard.assertTierAUri(
          Uri.parse('https://www.sunferry.com.hk/eta/?route=CECC'),
        ),
        returnsNormally,
      );
      // Isolated B_eta_exception tram host, WAF-gap Fortune, Star Ferry, and plaintext HTTP stay blocked
      expect(
        () => TierAEtaGuard.assertTierAUri(
          Uri.parse('https://api.hktramways.com/api/v1/tram-eta/66W/westbound'),
        ),
        throwsStateError,
      );
      expect(
        () => TierAEtaGuard.assertTierAUri(
          Uri.parse('https://www.hongkongwatertaxi.com.hk/eta/?route=CEHH'),
        ),
        throwsStateError,
      );
      expect(
        () => TierAEtaGuard.assertTierAUri(
          Uri.parse('http://rt.data.gov.hk/v1/transport/mtr/getSchedule.php'),
        ),
        throwsStateError,
      );
    });

    test('marks responses older than staleThreshold as EtaStatus.stale', () async {
      final ctbRaw = _readRawFixture('ctb_eta.json'); // 10:21:56+08:00
      final staleClock = DateTime.utc(2026, 12, 26, 2, 40, 0); // 10:40:00 HKT (>18m old)
      final client = MockClient(
        (_) async => http.Response(
          ctbRaw,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      final coord = EtaCoordinator(httpClient: client, clock: () => staleClock);
      final res = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'CTB',
          routeCode: '1',
          bound: 'I',
          stopCode: '001027',
          stopUid: 'CTB:001027',
        ),
      );
      expect(res.isStale, isTrue);
      expect(res.status, equals(EtaStatus.stale));
      expect(res.entries, isNotEmpty);
    });

    test('isolates per-operator timeout, HTTP 500, and malformed JSON during concurrent batch', () async {
      final ctbRaw = _readRawFixture('ctb_eta.json');
      final mtrRaw = _readRawFixture('mtr_next_train.json');
      final client = MockClient((req) async {
        if (req.url.host == 'data.etabus.gov.hk') {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          return http.Response('{}', 200);
        }
        if (req.url.host == 'data.etagmb.gov.hk') {
          return http.Response('Internal Server Error', 500);
        }
        if (req.url.path.contains('/lrt/')) {
          return http.Response('not-valid-json{{{', 200);
        }
        if (req.url.path.contains('/citybus/')) {
          return http.Response(
            ctbRaw,
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          mtrRaw,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final coord = EtaCoordinator(
        httpClient: client,
        timeout: const Duration(milliseconds: 60),
        clock: () => baseNowUtc,
      );

      final results = await coord.fetchBatch(const [
        EtaQuery(
          operatorCode: 'KMB',
          routeCode: '1A',
          bound: 'O',
          stopCode: 'KMB_S1',
          stopUid: 'KMB:KMB_S1',
        ),
        EtaQuery(
          operatorCode: 'GMB',
          routeCode: 'HKI-1',
          bound: 'O',
          svcType: '2006408',
          stopCode: '20000001',
          stopUid: 'GMB:20000001',
        ),
        EtaQuery(
          operatorCode: 'LRT',
          routeCode: '507',
          bound: 'O',
          stopCode: '1',
          stopUid: 'LRT:1',
        ),
        EtaQuery(
          operatorCode: 'CTB',
          routeCode: '1',
          bound: 'I',
          stopCode: '001027',
          stopUid: 'CTB:001027',
        ),
        EtaQuery(
          operatorCode: 'MTR',
          routeCode: 'TWL',
          bound: 'O',
          stopCode: 'CEN',
          stopUid: 'MTR:CEN',
        ),
      ]);

      expect(results[0].status, equals(EtaStatus.error));
      expect(results[0].errorCode, equals('timeout'));
      expect(results[1].status, equals(EtaStatus.error));
      expect(results[1].errorCode, equals('http_error'));
      expect(results[2].status, equals(EtaStatus.error));
      expect(results[2].errorCode, equals('invalid_payload'));
      // Healthy operators remain completely unaffected.
      expect(results[3].status, equals(EtaStatus.live));
      expect(results[4].status, equals(EtaStatus.live));
    });
  });
}

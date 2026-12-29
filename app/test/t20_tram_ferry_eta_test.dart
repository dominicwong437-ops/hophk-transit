// T20 offline fixture tests: HK Tramways (B_eta_exception, 117/117 poles) and
// Sun Ferry (Tier-A DATA.GOV.HK, 8/104 directed routes) ETA adapters, host guards,
// fail-closed unmapped static-only short-circuit, caching, staleness, fault isolation,
// and unified RouteDetailScreen live tram inline ETA rendering.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/adapters/tram_eta_adapter.dart';
import 'package:hophk_transit/eta/eta_adapter.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/eta/tram_ferry_mappings.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/theme.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  final baseNowUtc = DateTime.utc(2026, 12, 26, 21, 55, 0); // 2026-12-27 05:55 HKT

  group('Tram & Ferry mapping tables', () {
    test('covers 117/117 TRAM poles and 8 directed Sun Ferry routes', () {
      expect(kTramStopCodeMap.length, equals(117));
      for (final entry in kTramStopCodeMap.entries) {
        expect(entry.key, isNotEmpty);
        expect(entry.value.stationCode, isNotEmpty);
        expect(entry.value.direction, anyOf('eastbound', 'westbound'));
      }
      expect(kSunFerryRouteCodeMap.length, equals(8));
      expect(kHkkfRouteMap.length, equals(8));
      expect(isSunFerryEtaSupported('7005', 'O'), isTrue);
      expect(isSunFerryEtaSupported('7005', 'I'), isTrue);
      expect(isSunFerryEtaSupported('7006', 'O'), isTrue);
      expect(isSunFerryEtaSupported('7019', 'O'), isTrue);
      expect(isSunFerryEtaSupported('7020', 'I'), isTrue);
      // HKKF verified routes (7007/7008/7009 + 7014 pier-guarded on Peng Chau 101109 / Hei Ling Chau 101324)
      expect(isHkkfEtaSupported('7008', 'O'), isTrue);
      expect(isHkkfEtaSupported('7009', 'I'), isTrue);
      expect(isHkkfEtaSupported('7007', 'O'), isTrue);
      expect(isHkkfEtaSupported('7014', 'O', stopCode: '101109'), isTrue);
      expect(isHkkfEtaSupported('7014', 'O', stopCode: '101108'), isFalse); // Central Pier 6 fail-closed
      expect(isHkkfEtaSupported('7014', 'I', stopCode: '101324'), isTrue);
      expect(isHkkfEtaSupported('7014', 'I', stopCode: '101109'), isFalse);
      expect(isFerryEtaSupported('7005', 'O'), isTrue);
      expect(isFerryEtaSupported('7008', 'O'), isTrue);
      // Star Ferry (7030) and Fortune (7021) fail closed to static only
      expect(isFerryEtaSupported('7030', 'O'), isFalse);
      expect(isFerryEtaSupported('7021', 'O'), isFalse);
      expect(isSunFerryEtaSupported('7008', 'O'), isFalse);
    });
  });

  group('HkkfEtaAdapter (Tier-A DATA.GOV.HK)', () {
    test('parses uppercase ETA ISO-8601, caches 45s, and handles empty data list as noService', () async {
      var calls = 0;
      Uri? lastUri;
      final client = MockClient((req) async {
        calls++;
        lastUri = req.url;
        if (req.url.path == '/opendata/eta/3/inbound') {
          return http.Response(
            jsonEncode({
              'type': 'ETA',
              'version': '1.2',
              'generated_timestamp': '2026-12-27T05:55:00+08:00',
              'data': [
                {
                  'route_id': 3,
                  'direction': 'inbound',
                  'date': '2026-12-27',
                  'session_time': '06:00:00',
                  'ETA': '2026-12-27T06:07:00+08:00',
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          jsonEncode({
            'type': 'ETA',
            'version': '1.2',
            'generated_timestamp': '2026-12-27T05:55:00+08:00',
            'data': [],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);
      addTearDown(coord.dispose);

      const qLive = EtaQuery(
        operatorCode: 'FERRY',
        routeCode: '7007',
        bound: 'I',
        stopCode: '101109',
        stopUid: 'FERRY:101109',
        hasEta: false,
      );
      final r1 = await coord.fetchEta(qLive);
      final r2 = await coord.fetchEta(qLive);
      expect(calls, equals(1)); // 45s cache hit
      expect(lastUri.toString(), equals('https://www.hkkfeta.com/opendata/eta/3/inbound'));
      expect(r1.status, equals(EtaStatus.live));
      expect(r1.entries.length, equals(1));
      expect(r1.entries.first.minutes, equals(12));
      expect(r1.entries.first.remarkEn, equals('Sailing 06:00:00'));
      expect(r1.message, contains('HKKF (DATA.GOV.HK)'));
      expect(r2.entries.first.minutes, equals(12));

      // Off-service empty data list -> noService
      const qEmpty = EtaQuery(
        operatorCode: 'FERRY',
        routeCode: '7008',
        bound: 'O',
        stopCode: '101126',
        stopUid: 'FERRY:101126',
        hasEta: false,
      );
      final rEmpty = await coord.fetchEta(qEmpty);
      expect(rEmpty.status, equals(EtaStatus.noService));
      expect(rEmpty.entries, isEmpty);
      expect(rEmpty.message, contains('No upcoming HKKF'));

      // 7014 outbound from Central Pier 6 (101108) fails closed with ZERO extra calls
      final callsBeforeGuard = calls;
      const qCentral7014 = EtaQuery(
        operatorCode: 'FERRY',
        routeCode: '7014',
        bound: 'O',
        stopCode: '101108',
        stopUid: 'FERRY:101108',
        hasEta: false,
      );
      final rGuarded = await coord.fetchEta(qCentral7014);
      expect(calls, equals(callsBeforeGuard));
      expect(rGuarded.status, equals(EtaStatus.staticOnly));
    });
  });

  group('TramEtaAdapter (B_eta_exception)', () {
    test('parses ACTUAL & SCHEDULED, sorts, caches 45s, and isolates unmapped stops', () async {
      var calls = 0;
      Uri? lastUri;
      final client = MockClient((req) async {
        calls++;
        lastUri = req.url;
        return http.Response(
          jsonEncode({
            'success': true,
            'data': {
              'current_station': '66W',
              'direction': 'westbound',
              'etas': [
                {
                  'destination_code': 'KTT',
                  'destination': 'Kennedy Town',
                  'arriving_in': '12',
                  'eta_type': 'SCHEDULED',
                },
                {
                  'destination_code': 'KTT',
                  'destination': 'Kennedy Town',
                  'arriving_in': '5',
                  'eta_type': 'ACTUAL',
                },
              ],
            },
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);
      const query = EtaQuery(
        operatorCode: 'TRAM',
        routeCode: '4007',
        bound: 'O',
        stopCode: '99134', // mapped WB stop
        stopUid: 'TRAM:99134',
        hasEta: false, // DB static flag 0 still resolves via mapping
      );

      final r1 = await coord.fetchEta(query);
      expect(calls, equals(1));
      expect(lastUri?.host, equals('api.hktramways.com'));
      expect(lastUri?.path, contains('/api/v1/tram-eta/'));
      expect(r1.status, equals(EtaStatus.live));
      expect(r1.entries.length, equals(2));
      expect(r1.entries[0].minutes, equals(5));
      expect(r1.entries[0].isScheduled, isFalse);
      expect(r1.entries[1].minutes, equals(12));
      expect(r1.entries[1].isScheduled, isTrue);
      expect(r1.message, contains('HK Tramways'));

      // Cache hit within 45s
      final r2 = await coord.fetchEta(query);
      expect(calls, equals(1));
      expect(r2.entries.length, equals(2));

      // Unmapped tram stop fails closed with zero HTTP calls
      final unmapped = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'TRAM',
          routeCode: '4007',
          bound: 'O',
          stopCode: 'UNKNOWN_999',
          stopUid: 'TRAM:UNKNOWN_999',
          hasEta: false,
        ),
      );
      expect(calls, equals(1));
      expect(unmapped.status, equals(EtaStatus.staticOnly));
    });

    test('host guards keep TierAEtaGuard pure and isolate TramExceptionEtaGuard', () {
      expect(
        () => TierAEtaGuard.assertTierAUri(Uri.parse('https://api.hktramways.com/api/v1/tram-eta/66W/westbound')),
        throwsStateError,
      );
      expect(
        () => TramExceptionEtaGuard.assertAllowed(Uri.parse('http://api.hktramways.com/api/v1/tram-eta/66W/westbound')),
        throwsStateError,
      );
      expect(
        () => TramExceptionEtaGuard.assertAllowed(Uri.parse('https://evil.example.com/')),
        throwsStateError,
      );
      expect(
        TierAEtaGuard.assertTierAUri(Uri.parse('https://www.sunferry.com.hk/eta/?route=CECC')).host,
        equals('www.sunferry.com.hk'),
      );
    });
  });

  group('SunFerryEtaAdapter (Tier-A DATA.GOV.HK)', () {
    test('parses live/scheduled HH:mm, handles stale & noService, caches 45s, blocks unmapped', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        final rc = req.url.queryParameters['route'];
        if (rc == 'NPHH') {
          return http.Response(
            jsonEncode({
              'type': 'ETA',
              'version': '1.1',
              'generated_timestamp': '2026-12-27T05:54:50+08:00',
              'data': [
                {
                  'routecode': 'NPHH',
                  'route_en': 'North Point - Hung Hom',
                  'route_tc': '北角 - 紅磡',
                  'depart_time': '06:10',
                  'eta': null,
                  'rmk_en': null,
                  'rmk_tc': null,
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          jsonEncode({
            'type': 'ETA',
            'version': '1.1',
            'generated_timestamp': '2026-12-27T05:40:00+08:00', // 15 min stale!
            'data': [
              {
                'routecode': 'CECCH',
                'route_en': 'Central - Cheung Chau',
                'route_tc': '中環 - 長洲',
                'depart_time': null,
                'eta': null,
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);
      final nphh = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'FERRY',
          routeCode: '7019',
          bound: 'O',
          stopCode: '101110',
          stopUid: 'FERRY:101110',
          hasEta: false,
        ),
      );
      expect(calls, equals(1));
      expect(nphh.status, equals(EtaStatus.scheduled));
      expect(nphh.entries.length, equals(1));
      expect(nphh.entries[0].minutes, equals(15));
      expect(nphh.message, contains('DATA.GOV.HK'));

      // Cache hit
      await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'FERRY',
          routeCode: '7019',
          bound: 'O',
          stopCode: '101110',
          stopUid: 'FERRY:101110',
          hasEta: false,
        ),
      );
      expect(calls, equals(1));

      // Stale response with empty departures
      final stale = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'FERRY',
          routeCode: '7005',
          bound: 'O',
          stopCode: '101102',
          stopUid: 'FERRY:101102',
          hasEta: false,
        ),
      );
      expect(stale.isStale, isTrue);
      expect(stale.status, equals(EtaStatus.stale));
      expect(stale.entries, isEmpty);

      // Star Ferry (7030) audited-none -> ZERO HTTP calls
      final callsBeforeStar = calls;
      final star = await coord.fetchEta(
        const EtaQuery(
          operatorCode: 'FERRY',
          routeCode: '7030',
          bound: 'O',
          stopCode: 'STAR1',
          stopUid: 'FERRY:STAR1',
          hasEta: false,
        ),
      );
      expect(calls, equals(callsBeforeStar));
      expect(star.status, equals(EtaStatus.staticOnly));
    });
  });

  group('RouteDetailScreen tram inline ETA widget test', () {
    testWidgets('shows live HK Tramways inline ETA on unified RouteDetailScreen', (tester) async {
      final client = MockClient((_) async {
        return http.Response(
          jsonEncode({
            'success': true,
            'data': {
              'current_station': '66W',
              'direction': 'westbound',
              'etas': [
                {
                  'destination_code': 'KTT',
                  'destination': 'Kennedy Town',
                  'arriving_in': '4',
                  'eta_type': 'ACTUAL',
                },
              ],
            },
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final coord = EtaCoordinator(httpClient: client, clock: () => baseNowUtc);
      addTearDown(coord.dispose);

      const route = TransitRoute(
        routeUid: 'TRAM:4007:O:1',
        operatorCode: 'TRAM',
        mode: 'tram',
        routeCode: '4007',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '筲箕灣',
        origEn: 'Shau Kei Wan',
        destZh: '堅尼地城',
        destEn: 'Kennedy Town',
      );
      const stopEntry = RouteStopEntry(
        routeUid: 'TRAM:4007:O:1',
        seq: 1,
        hasEta: false,
        stop: TransitStop(
          stopUid: 'TRAM:99134',
          operatorCode: 'TRAM',
          mode: 'tram',
          stopCode: '99134',
          nameZh: '中環',
          nameEn: 'Central',
          lat: 22.2819,
          lon: 114.1583,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: route.routeUid,
            repository: TransitRepository(DatabaseManager()),
            etaCoordinator: coord,
            initialDetail: const RouteDetail(
              route: route,
              stops: [stopEntry],
              firstLast: [],
              siblingDirections: [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('route_detail_inline_eta_1')), findsOneWidget);
      expect(find.text('4 分'), findsOneWidget);
    });
  });
}

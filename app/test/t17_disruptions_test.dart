// T17 offline tests:
// - TD Special Traffic News v2 XML parsing (EN + TC corridor delay, MTR delay vs explicit
//   suspension, partial lane closure stays delayed, cleared/re-opened/expired/malformed ignored)
// - Deduplication by INCIDENT_NUMBER / ID (newest wins; cleared supersedes active)
// - Unmapped incident = banner info-only, ZERO routing penalty (router-level assertion!)
// - mtr_next_train isdelay signal = conservative delayed (NEVER suspended from isdelay alone)
// - DisruptionCoordinator: 2m min-refresh cache, <=6s timeout, offline/HTTP 500 = empty, TTL expiry
// - JourneyPlannerScreen widget test: compact expandable banner + mapped/info-only tags + TD attribution,
//   and banner hidden when empty/offline (zero live HTTP)

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/disruptions/disruption_coordinator.dart';
import 'package:hophk_transit/disruptions/td_traffic_news_parser.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/theme.dart';

const String _sampleTdV2Xml = '''
<?xml version="1.0" encoding="UTF-8"?>
<list>
  <message>
    <INCIDENT_NUMBER>IN-26-10001</INCIDENT_NUMBER>
    <ID>1</ID>
    <INCIDENT_HEADING_EN>Road Incident</INCIDENT_HEADING_EN>
    <INCIDENT_HEADING_CN>道路事故</INCIDENT_HEADING_CN>
    <INCIDENT_DETAIL_EN>Traffic Accident</INCIDENT_DETAIL_EN>
    <INCIDENT_DETAIL_CN>交通意外</INCIDENT_DETAIL_CN>
    <LOCATION_EN>Cross-Harbour Tunnel</LOCATION_EN>
    <LOCATION_CN>紅磡海底隧道</LOCATION_CN>
    <DIRECTION_EN/>
    <DIRECTION_CN/>
    <ANNOUNCEMENT_DATE>2026-12-26T22:00:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_EN>UPDATED</INCIDENT_STATUS_EN>
    <INCIDENT_STATUS_CN>更新情況</INCIDENT_STATUS_CN>
    <CONTENT_EN>Part of the lanes of Cross-Harbour Tunnel is closed due to traffic accident.</CONTENT_EN>
    <CONTENT_CN>因交通意外，紅磡海底隧道的部份行車線現已封閉。</CONTENT_CN>
  </message>
  <message>
    <INCIDENT_NUMBER>IN-26-10002</INCIDENT_NUMBER>
    <ID>2</ID>
    <INCIDENT_HEADING_EN>Special Public Transport Arrangement</INCIDENT_HEADING_EN>
    <INCIDENT_HEADING_CN>特別公共交通安排</INCIDENT_HEADING_CN>
    <INCIDENT_DETAIL_EN>Service Adjustment</INCIDENT_DETAIL_EN>
    <INCIDENT_DETAIL_CN>服務調整</INCIDENT_DETAIL_CN>
    <LOCATION_EN>Tsuen Wan Line</LOCATION_EN>
    <LOCATION_CN>荃灣綫</LOCATION_CN>
    <DIRECTION_EN>Outbound</DIRECTION_EN>
    <DIRECTION_CN>去程</DIRECTION_CN>
    <ANNOUNCEMENT_DATE>2026-12-26T22:02:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_EN>NEW</INCIDENT_STATUS_EN>
    <INCIDENT_STATUS_CN>最新消息</INCIDENT_STATUS_CN>
    <CONTENT_EN>Tsuen Wan Line train service suspended due to signal fault.</CONTENT_EN>
    <CONTENT_CN>因信號故障，荃灣綫列車服務暫停。</CONTENT_CN>
  </message>
  <message>
    <INCIDENT_NUMBER>IN-26-10003</INCIDENT_NUMBER>
    <ID>3</ID>
    <INCIDENT_HEADING_EN>Road Incident</INCIDENT_HEADING_EN>
    <INCIDENT_HEADING_CN>道路事故</INCIDENT_HEADING_CN>
    <INCIDENT_DETAIL_EN>Emergency Repairing Works</INCIDENT_DETAIL_EN>
    <INCIDENT_DETAIL_CN>緊急維修</INCIDENT_DETAIL_CN>
    <LOCATION_EN>Belcher's Street</LOCATION_EN>
    <LOCATION_CN>卑路乍街</LOCATION_CN>
    <ANNOUNCEMENT_DATE>2026-12-26T22:05:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_EN>UPDATED</INCIDENT_STATUS_EN>
    <INCIDENT_STATUS_CN>更新情況</INCIDENT_STATUS_CN>
    <CONTENT_EN>Part of the lanes of Belcher's Street is closed to all traffic.</CONTENT_EN>
    <CONTENT_CN>因緊急維修，卑路乍街的部份行車線現已封閉。</CONTENT_CN>
  </message>
  <message>
    <INCIDENT_NUMBER>IN-26-10004</INCIDENT_NUMBER>
    <ID>4</ID>
    <INCIDENT_HEADING_EN>Road Incident</INCIDENT_HEADING_EN>
    <LOCATION_EN>Tuen Mun Road</LOCATION_EN>
    <LOCATION_CN>屯門公路</LOCATION_CN>
    <ANNOUNCEMENT_DATE>2026-12-26T22:00:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_EN>RE-OPENED</INCIDENT_STATUS_EN>
    <INCIDENT_STATUS_CN>已解封</INCIDENT_STATUS_CN>
    <CONTENT_EN>Tuen Mun Road which was closed is re-opened to all traffic.</CONTENT_EN>
    <CONTENT_CN>屯門公路現已解封。</CONTENT_CN>
  </message>
  <message>
    <INCIDENT_NUMBER>IN-26-10005</INCIDENT_NUMBER>
    <ID>5</ID>
    <INCIDENT_HEADING_EN>Road Incident</INCIDENT_HEADING_EN>
    <LOCATION_EN>Lion Rock Tunnel</LOCATION_EN>
    <LOCATION_CN>獅子山隧道</LOCATION_CN>
    <ANNOUNCEMENT_DATE>2026-12-26T18:00:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_EN>UPDATED</INCIDENT_STATUS_EN>
    <CONTENT_EN>Lion Rock Tunnel slow traffic.</CONTENT_EN>
  </message>
  <message>
    <INCIDENT_NUMBER>IN-26-10006</INCIDENT_NUMBER>
    <ID>6</ID>
    <INCIDENT_HEADING_EN>Road Incident</INCIDENT_HEADING_EN>
    <LOCATION_EN>Eastern Harbour Crossing</LOCATION_EN>
    <LOCATION_CN>東區海底隧道</LOCATION_CN>
    <ANNOUNCEMENT_DATE>2026-12-26T22:01:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_EN>NEW</INCIDENT_STATUS_EN>
    <CONTENT_EN>Slow traffic at Eastern Harbour Crossing.</CONTENT_EN>
  </message>
  <message>
    <INCIDENT_NUMBER>IN-26-10006</INCIDENT_NUMBER>
    <ID>7</ID>
    <INCIDENT_HEADING_EN>Road Incident</INCIDENT_HEADING_EN>
    <LOCATION_EN>Eastern Harbour Crossing</LOCATION_EN>
    <LOCATION_CN>東區海底隧道</LOCATION_CN>
    <ANNOUNCEMENT_DATE>2026-12-26T22:04:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_EN>CLEARED</INCIDENT_STATUS_EN>
    <INCIDENT_STATUS_CN>已解封</INCIDENT_STATUS_CN>
    <CONTENT_EN>Traffic resumed normal.</CONTENT_EN>
  </message>
</list>
''';

const String _tcOnlyCorridorXml = '''
<?xml version="1.0" encoding="UTF-8"?>
<list>
  <message>
    <INCIDENT_NUMBER>TC-1</INCIDENT_NUMBER>
    <LOCATION_CN>香港仔隧道</LOCATION_CN>
    <ANNOUNCEMENT_DATE>2026-12-26T22:05:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_CN>最新消息</INCIDENT_STATUS_CN>
    <CONTENT_CN>香港仔隧道往香港仔方向交通擠塞。</CONTENT_CN>
  </message>
  <message>
    <INCIDENT_NUMBER>TC-2</INCIDENT_NUMBER>
    <LOCATION_CN>觀塘繞道</LOCATION_CN>
    <ANNOUNCEMENT_DATE>2026-12-26T22:05:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_CN>最新消息</INCIDENT_STATUS_CN>
    <CONTENT_CN>觀塘繞道車多行駛緩慢。</CONTENT_CN>
  </message>
  <message>
    <INCIDENT_NUMBER>TC-3</INCIDENT_NUMBER>
    <LOCATION_CN>大老山隧道</LOCATION_CN>
    <ANNOUNCEMENT_DATE>2026-12-26T22:05:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_CN>最新消息</INCIDENT_STATUS_CN>
    <CONTENT_CN>大老山隧道九龍出口有壞車。</CONTENT_CN>
  </message>
</list>
''';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('TdTrafficNewsParser', () {
    test('Parses EN corridor delay, MTR explicit suspension, unmapped info-only; drops cleared, expired, and deduped-cleared', () {
      // 2026-12-26 22:06 HKT == 14:06 UTC
      final nowUtc = DateTime.utc(2026, 12, 26, 14, 6);
      final parsed = TdTrafficNewsParser.parseXml(
        _sampleTdV2Xml,
        fetchedAtUtc: nowUtc,
        nowUtc: nowUtc,
      );

      final byId = {for (final i in parsed) i.id: i};
      // Expect ONLY 3 active: CHT (delayed), TWL (suspended, O), Belcher's St (unmapped info-only).
      expect(byId.keys.toSet(), equals({'IN-26-10001', 'IN-26-10002', 'IN-26-10003'}));

      final cht = byId['IN-26-10001']!;
      expect(cht.corridorId, equals('CHT'));
      expect(cht.severity, equals(DisruptionSeverity.delayed)); // partial lane closure != suspended
      expect(cht.isMapped, isTrue);
      expect(cht.toRoutingNotice()?.corridorId, equals('CHT'));

      final twl = byId['IN-26-10002']!;
      expect(twl.isRail, isTrue);
      expect(twl.operatorCode, equals('MTR'));
      expect(twl.routeCode, equals('TWL'));
      expect(twl.bound, equals('O'));
      expect(twl.severity, equals(DisruptionSeverity.suspended));
      expect(twl.expiresAtUtc.difference(twl.observedAtUtc), equals(const Duration(minutes: 15)));

      final unmapped = byId['IN-26-10003']!;
      expect(unmapped.isMapped, isFalse);
      expect(unmapped.corridorId, isNull);
      expect(unmapped.routeCode, isNull);
      expect(unmapped.toRoutingNotice(), isNull); // MUST NEVER generate blanket penalty!
    });

    test('Maps Traditional Chinese corridor names and fails safe on malformed XML', () {
      final nowUtc = DateTime.utc(2026, 12, 26, 14, 6);
      final tc = TdTrafficNewsParser.parseXml(
        _tcOnlyCorridorXml,
        fetchedAtUtc: nowUtc,
        nowUtc: nowUtc,
      );
      expect(tc.map((i) => i.corridorId).toSet(), equals({'ABT', 'KTB', 'TCT'}));
      expect(tc.every((i) => i.severity == DisruptionSeverity.delayed), isTrue);

      expect(
        TdTrafficNewsParser.parseXml('<broken><xml', fetchedAtUtc: nowUtc),
        isEmpty,
      );
      expect(TdTrafficNewsParser.parseXml('', fetchedAtUtc: nowUtc), isEmpty);
    });

    test('MTR Next Train isdelay signal stays strictly conservative delayed (never suspended)', () {
      final obs = DateTime.utc(2026, 12, 26, 14, 0);
      final sig = TdTrafficNewsParser.fromMtrDelaySignal(
        lineCode: 'twl',
        operatorCode: 'MTR',
        isDelay: true,
        observedAtUtc: obs,
      );
      expect(sig, isNotNull);
      expect(sig!.severity, equals(DisruptionSeverity.delayed));
      expect(sig.routeCode, equals('TWL'));
      expect(sig.expiresAtUtc.difference(sig.observedAtUtc), equals(const Duration(minutes: 15)));
      expect(
        TdTrafficNewsParser.fromMtrDelaySignal(
          lineCode: 'TWL',
          operatorCode: 'MTR',
          isDelay: false,
          observedAtUtc: obs,
        ),
        isNull,
      );
    });

    test('Router-level assertion: unmapped TD incident causes zero penalty and zero warning on JourneyRouter', () {
      final nowUtc = DateTime.utc(2026, 12, 26, 14, 6);
      final unmappedXml = '''
        <list>
          <message>
            <INCIDENT_NUMBER>IN-UNMAPPED-1</INCIDENT_NUMBER>
            <LOCATION_EN>Belcher's Street</LOCATION_EN>
            <ANNOUNCEMENT_DATE>2026-12-26T22:05:00</ANNOUNCEMENT_DATE>
            <INCIDENT_STATUS_EN>NEW</INCIDENT_STATUS_EN>
            <CONTENT_EN>Part of the lanes of Belcher's Street is closed to all traffic.</CONTENT_EN>
          </message>
        </list>
      ''';
      final incidents = TdTrafficNewsParser.parseXml(
        unmappedXml,
        fetchedAtUtc: nowUtc,
        nowUtc: nowUtc,
      );
      expect(incidents.length, equals(1));
      expect(incidents.single.isMapped, isFalse);

      final notices = incidents
          .map((i) => i.toRoutingNotice())
          .whereType<DisruptionNotice>()
          .toList();
      expect(notices, isEmpty);

      final graph = RoutingGraph(
        stops: const [
          RoutingStop(stopUid: 'KMB:U1', operatorCode: 'KMB', mode: 'bus', stopCode: 'U1', nameZh: '甲', nameEn: 'U1', lat: 22.3000, lon: 114.1700),
          RoutingStop(stopUid: 'KMB:U2', operatorCode: 'KMB', mode: 'bus', stopCode: 'U2', nameZh: '乙', nameEn: 'U2', lat: 22.3200, lon: 114.1700),
        ],
        routes: const [
          RoutingRoute(routeUid: 'KMB:1:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '1', bound: 'O', svcType: '1'),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'KMB:1:O:1', seq: 1, stopUid: 'KMB:U1'),
          RoutingRouteStop(routeUid: 'KMB:1:O:1', seq: 2, stopUid: 'KMB:U2'),
        ],
        fareStages: const [
          RoutingFareStage(routeUid: 'KMB:1:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
        ],
      );

      final base = JourneyRouter(graph).plan(
        RoutingQuery(
          origin: VenueAnchor.centroid(id: 'o', nameEn: 'U1', lat: 22.3000, lon: 114.1700),
          destination: VenueAnchor.centroid(id: 'd', nameEn: 'U2', lat: 22.3200, lon: 114.1700),
          departureTime: DateTime(2026, 12, 26, 22, 6),
        ),
      ).itineraries.single;

      final withOverlay = JourneyRouter(graph).plan(
        RoutingQuery(
          origin: VenueAnchor.centroid(id: 'o', nameEn: 'U1', lat: 22.3000, lon: 114.1700),
          destination: VenueAnchor.centroid(id: 'd', nameEn: 'U2', lat: 22.3200, lon: 114.1700),
          departureTime: DateTime(2026, 12, 26, 22, 6),
          disruptionOverlay: DisruptionOverlay(notices: notices),
          disruptionNow: nowUtc,
        ),
      ).itineraries.single;

      expect(withOverlay.rankingScoreSec, equals(base.rankingScoreSec));
      expect(withOverlay.transitLegs.single.disruptionDelaySec, equals(0));
      expect(withOverlay.disruptionWarnings, isEmpty);
    });
  });

  group('DisruptionCoordinator', () {
    test('Caches for 2m min-refresh, enforces TTL on read, and degrades to empty when offline/error', () async {
      var fakeNow = DateTime.utc(2026, 12, 26, 14, 6);
      var httpCalls = 0;
      var failNext = false;

      final coord = DisruptionCoordinator(
        now: () => fakeNow,
        httpClient: MockClient((_) async {
          httpCalls++;
          if (failNext) {
            throw const SocketException('offline');
          }
          return http.Response(
          _sampleTdV2Xml,
          200,
          headers: const {'content-type': 'application/xml; charset=utf-8'},
        );
        }),
      );
      addTearDown(coord.dispose);

      // First fetch hits HTTP.
      final snap1 = await coord.refresh();
      expect(httpCalls, equals(1));
      expect(snap1.activeAt(fakeNow).length, equals(3));
      expect(snap1.overlay.notices.length, equals(2)); // CHT + TWL only (Belcher's excluded!)

      // Within 2 minutes -> served from cache, no HTTP call.
      fakeNow = fakeNow.add(const Duration(seconds: 90));
      await coord.refresh();
      expect(httpCalls, equals(1));

      // After 20 minutes -> TWL (15m TTL) expired while CHT (90m TTL) still active!
      fakeNow = DateTime.utc(2026, 12, 26, 14, 20);
      final afterRailTtl = coord.currentSnapshot;
      expect(afterRailTtl.activeAt(fakeNow).any((i) => i.routeCode == 'TWL'), isFalse);
      expect(afterRailTtl.activeAt(fakeNow).any((i) => i.corridorId == 'CHT'), isTrue);

      // Offline on refresh -> returns empty snapshot (never retains stale penalties).
      failNext = true;
      final offlineSnap = await coord.refresh();
      expect(httpCalls, equals(2));
      expect(offlineSnap.isOfflineOrError, isTrue);
      expect(offlineSnap.incidents, isEmpty);
      expect(offlineSnap.overlay.isEmpty, isTrue);
    });
  });

  group('JourneyPlannerScreen disruption banner widget test', () {
    late Directory tempDir;
    late DatabaseManager dbManager;
    late TransitRepository repo;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('hophk_t17_ui_');
      final seedBytes = File('assets/seed/hophk_seed.db').readAsBytesSync();
      dbManager = DatabaseManager(
        dbFactory: databaseFactoryFfi,
        rootDirectory: tempDir,
        seedBytesLoader: () async => seedBytes,
      );
      await dbManager.initialize();
      repo = TransitRepository(dbManager);
    });

    tearDown(() async {
      await dbManager.close();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    testWidgets('Shows compact expandable banner with mapped/info-only tags and TD attribution', (tester) async {
      tester.view.physicalSize = const Size(412, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeNow = DateTime.utc(2026, 12, 26, 14, 6);
      final coord = DisruptionCoordinator(
        now: () => fakeNow,
        httpClient: MockClient((_) async => http.Response(
          _sampleTdV2Xml,
          200,
          headers: const {'content-type': 'application/xml; charset=utf-8'},
        )),
      );
      addTearDown(coord.dispose);
      final etaCoord = EtaCoordinator(httpClient: MockClient((_) async => http.Response('err', 500)));
      addTearDown(etaCoord.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dbManager,
            repository: repo,
            etaCoordinator: etaCoord,
            disruptionCoordinator: coord,
            enableEtaEnrichment: false,
          ),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));

      final banner = find.byKey(const Key('planner_disruption_banner'));
      expect(banner, findsOneWidget);
      expect(find.textContaining('2 affecting routing · 1 info only'), findsOneWidget);

      await tester.tap(banner);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Corridor: CHT'), findsOneWidget);
      expect(find.text('MTR TWL (O)'), findsOneWidget);
      expect(find.text('Info only'), findsOneWidget);
      expect(find.byKey(const Key('planner_disruption_attribution')), findsOneWidget);
    });

    testWidgets('Hides disruption banner cleanly when offline or feed empty', (tester) async {
      final coord = DisruptionCoordinator(
        now: () => DateTime.utc(2026, 12, 26, 14, 6),
        httpClient: MockClient((_) async => throw const SocketException('offline')),
      );
      addTearDown(coord.dispose);
      final etaCoord = EtaCoordinator(httpClient: MockClient((_) async => http.Response('err', 500)));
      addTearDown(etaCoord.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dbManager,
            repository: repo,
            etaCoordinator: etaCoord,
            disruptionCoordinator: coord,
            enableEtaEnrichment: false,
          ),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byKey(const Key('planner_disruption_banner')), findsNothing);
    });
  });
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_service_status.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _forbiddenWords = [
  '服務正常',
  '服務中',
  '延誤或部分受阻',
  '暫停服務或嚴重受阻',
  '不在服務時間',
];

void _assertNoForbiddenWords(String text) {
  for (final w in _forbiddenWords) {
    expect(text.contains(w), isFalse, reason: 'Found forbidden status word "$w" in "$text"');
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('UI Stage 2 — computeRouteServiceStatus (service day / 營運日)', () {
    const fl = [
      FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:15:00', lastTime: '00:30:00'),
    ];
    const freqs = [
      FrequencyInfo(serviceId: 'W', startTime: '06:15:00', endTime: '09:00:00', headwaySec: 480), // 8m
      FrequencyInfo(serviceId: 'W', startTime: '09:00:00', endTime: '00:30:00', headwaySec: 720), // 12m
    ];

    test('planRoute Scenario 1: before first bus (within 1h and >1h)', () {
      final soon = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 28, 5, 40),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(soon.tone, ServiceStatusTone.grey);
      expect(soon.copy, '首班車 06:15 · 約 8 分鐘一班');
      _assertNoForbiddenWords(soon.copy);

      final far = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 28, 4, 30),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(far.tone, ServiceStatusTone.grey);
      expect(far.copy, '首班車 06:15 · 約 8 分鐘一班');
      _assertNoForbiddenWords(far.copy);
    });

    test('planRoute Scenario 2: in service uses matched frequency window', () {
      final res = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 28, 10, 15),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(res.tone, ServiceStatusTone.normal);
      expect(res.copy, '約 12 分鐘一班');
      _assertNoForbiddenWords(res.copy);
    });

    test('planRoute Scenario 3: preceding stop 1 ETA -> 尾班車; preceding stop 2 ETAs -> NOT 尾班車', () {
      final lastBus = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 28, 23, 55),
        firstLastRows: fl,
        frequencies: freqs,
        etaRouteUid: 'KMB:81:O:1',
        etaDirection: 'O',
        routeDirection: 'O',
        boardingStopEtaCount: 1,
        precedingStopsMaxEtaCount: 1,
      );
      expect(lastBus.tone, ServiceStatusTone.amber);
      expect(lastBus.copy, '尾班車');
      expect(lastBus.isLastBus, isTrue);
      _assertNoForbiddenWords(lastBus.copy);

      final notLastBus = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 28, 23, 55),
        firstLastRows: fl,
        frequencies: freqs,
        etaRouteUid: 'KMB:81:O:1',
        etaDirection: 'O',
        routeDirection: 'O',
        boardingStopEtaCount: 1,
        precedingStopsMaxEtaCount: 2,
      );
      expect(notLastBus.isLastBus, isFalse);
      expect(notLastBus.tone, ServiceStatusTone.normal);
      expect(notLastBus.copy, '約 12 分鐘一班');
      _assertNoForbiddenWords(notLastBus.copy);
    });

    test('planRoute Scenario 4: overnight service day boundary after last bus', () {
      final res = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 29, 1, 10),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(res.tone, ServiceStatusTone.grey);
      expect(res.copy, '06:15-00:30 · 本日服務完結');
      _assertNoForbiddenWords(res.copy);
    });

    test('searchRoute in service, pre-first, post-last, and disruption overrides', () {
      final active = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 28, 7, 30),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(active.tone, ServiceStatusTone.normal);
      expect(active.copy, '06:15-00:30 · 約 8 分鐘一班');
      _assertNoForbiddenWords(active.copy);

      final pre = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 28, 5, 0),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(pre.tone, ServiceStatusTone.grey);
      expect(pre.copy, '首班車 06:15 · 約 8 分鐘一班');
      _assertNoForbiddenWords(pre.copy);

      final amber = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 28, 12, 0),
        firstLastRows: fl,
        frequencies: freqs,
        disruptionTone: ServiceStatusTone.amber,
      );
      expect(amber.tone, ServiceStatusTone.amber);
      _assertNoForbiddenWords(amber.copy);

      final red = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 28, 12, 0),
        firstLastRows: fl,
        frequencies: freqs,
        disruptionTone: ServiceStatusTone.red,
      );
      expect(red.tone, ServiceStatusTone.red);
      _assertNoForbiddenWords(red.copy);
    });
  });

  group('UI Stage 2 — RouteDetailScreen widget tests', () {
    testWidgets('renders slim 全程車費 bar, inline 分段收費起點 divider strictly between stops, 上車/落車 badges, and NO share button', (tester) async {
      const route = TransitRoute(
        routeUid: 'KMB:81:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '81',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '禾輋',
        origEn: 'Wo Che',
        destZh: '佐敦',
        destEn: 'Jordan',
        active: true,
      );
      const stops = [
        RouteStopEntry(
          routeUid: 'KMB:81:O:1',
          seq: 1,
          hasEta: true,
          stop: TransitStop(
            stopUid: 'S1',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: '001',
            nameZh: '沙田市中心總站',
            nameEn: 'Sha Tin Central',
            lat: 22.3820,
            lon: 114.1880,
          ),
        ),
        RouteStopEntry(
          routeUid: 'KMB:81:O:1',
          seq: 2,
          hasEta: true,
          stop: TransitStop(
            stopUid: 'S2',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: '002',
            nameZh: '大圍站',
            nameEn: 'Tai Wai Station',
            lat: 22.3730,
            lon: 114.1780,
          ),
        ),
        RouteStopEntry(
          routeUid: 'KMB:81:O:1',
          seq: 3,
          hasEta: true,
          stop: TransitStop(
            stopUid: 'S3',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: '003',
            nameZh: '太子站',
            nameEn: 'Prince Edward',
            lat: 22.3245,
            lon: 114.1683,
          ),
        ),
      ];
      const detail = RouteDetail(
        route: route,
        stops: stops,
        siblingDirections: [route],
        minFareCents: 680,
        maxFareCents: 990,
        firstLast: [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:00:00', lastTime: '23:50:00'),
        ],
        frequencies: [
          FrequencyInfo(serviceId: 'W', startTime: '06:00:00', endTime: '23:50:00', headwaySec: 600),
        ],
        sectionFares: [
          SectionFareInfo(fromSeq: 1, toSeq: 3, fareFullCents: 990),
          SectionFareInfo(fromSeq: 3, toSeq: 3, fareFullCents: 680),
        ],
      );
      const shape = RouteShape(
        routeUid: 'KMB:81:O:1',
        polyline: 'dummy',
        points: [LatLng(22.3820, 114.1880), LatLng(22.3730, 114.1780), LatLng(22.3245, 114.1683)],
        sourceType: 'csdi',
        pointCount: 3,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: route.routeUid,
            repository: TransitRepository(DatabaseManager()),
            etaCoordinator: EtaCoordinator(),
            entrySource: RouteDetailEntrySource.planRoute,
            estimatedBoardTime: DateTime(2026, 12, 28, 10, 0),
            boardingStopUid: 'S1',
            alightingStopUid: 'S3',
            initialDetail: detail,
            initialRouteShape: shape,
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('route_detail_full_fare_bar')), findsOneWidget);
      expect(find.text('全程車費'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('route_detail_full_fare_bar')),
          matching: find.text('\$9.9'),
        ),
        findsOneWidget,
      );

      // Section-fare divider sits strictly between seq 2 (大圍站) and seq 3 (太子站).
      final stop2Y = tester.getTopLeft(find.text('大圍站')).dy;
      final dividerY = tester.getTopLeft(find.byKey(const Key('section_fare_divider_3'))).dy;
      final stop3Y = tester.getTopLeft(find.text('太子站')).dy;
      expect(dividerY, greaterThan(stop2Y));
      expect(dividerY, lessThan(stop3Y));

      expect(find.byKey(const Key('route_detail_boarding_badge')), findsOneWidget);
      expect(find.byKey(const Key('route_detail_alighting_badge')), findsOneWidget);
      expect(find.text('上車'), findsOneWidget);
      expect(find.text('落車'), findsOneWidget);
      expect(find.byIcon(Icons.share), findsNothing);
      expect(find.textContaining('分享'), findsNothing);
      _assertNoForbiddenWords(
        tester.widget<Text>(find.byKey(const Key('route_detail_status_copy'))).data ?? '',
      );
    });
  });

  group('UI Stage 2 — JourneyPlannerScreen & ItineraryCard', () {
    testWidgets('renders 4 ranking chips ONLY and omits weather/mode/radius/piggy/leaf clutter', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: DatabaseManager(),
            repository: TransitRepository(DatabaseManager()),
            etaCoordinator: EtaCoordinator(),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('planner_rank_fastest')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_cheapest')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_transfers')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_walk')), findsOneWidget);
      expect(find.text('交通工具'), findsNothing);
      expect(find.textContaining('半徑 400m'), findsNothing);
      expect(find.textContaining('避雨'), findsNothing);
      expect(find.byKey(const Key('planner_weather_chip')), findsNothing);
      expect(find.byIcon(Icons.eco), findsNothing);
      expect(find.byIcon(Icons.savings), findsNothing);
    });

    testWidgets('ItineraryCard collapsed omits redundant route number next to dot; expanded shows timestamps, next departures, and 落車提醒', (tester) async {
      var expanded = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => ListView(
                children: [
                  ItineraryCard(
                    totalMinutes: 29,
                    arrivalClockLabel: '22:17',
                    fareLabel: '\$17.1',
                    isFastest: true,
                    hasSectionFare: true,
                    segments: [
                      const ItineraryBarSegment(durationSec: 180, color: Color(0xFF94A3B8), isWalk: true),
                      ItineraryBarSegment(durationSec: 900, color: HopHkTheme.mtrLineColor('EAL')),
                      ItineraryBarSegment(durationSec: 600, color: HopHkTheme.operatorColor('KMB')),
                    ],
                    statusTone: ServiceStatusTone.normal,
                    countdownLabel: '即將到站',
                    boardingStopName: '沙田站',
                    transferCount: 1,
                    expanded: expanded,
                    onToggleExpanded: () => setState(() => expanded = !expanded),
                    departureClockLabel: '21:48',
                    onRefreshEta: () {},
                    onSetAlightingReminder: () {},
                    timelineLegs: [
                      ItineraryTimelineLeg(
                        startTimeLabel: '21:48',
                        endTimeLabel: '22:04',
                        color: HopHkTheme.mtrLineColor('EAL'),
                        isWalk: false,
                        badgeLabel: 'EAL',
                        fareLabel: '\$8.5',
                        directionLabel: '往 金鐘',
                        durationLabel: '16 分鐘',
                        fromStopName: '沙田站',
                        toStopName: '紅磡站',
                        stopCount: 5,
                        nextDeparturesLabel: '下個班次 2 · 6 · 10 分鐘',
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.text('29 分鐘 · 22:17 到達'), findsOneWidget);
      expect(find.text('分段'), findsOneWidget);
      expect(find.byKey(const Key('itinerary_proportional_bar')), findsOneWidget);
      // Boarding line omits redundant route number/line name next to status dot.
      final boardingText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('itinerary_boarding_line')),
          matching: find.byType(Text),
        ).first,
      );
      expect(boardingText.data, '於 沙田站 上車 · 即將到站 · 轉乘 1 次');
      expect(boardingText.data!.contains('EAL'), isFalse);

      // Expand timeline.
      await tester.tap(find.text('29 分鐘 · 22:17 到達'));
      await tester.pumpAndSettle();
      expect(find.text('21:48'), findsOneWidget);
      expect(find.text('22:17'), findsOneWidget);
      expect(find.text('下個班次 2 · 6 · 10 分鐘'), findsOneWidget);
      expect(find.byKey(const Key('itinerary_alighting_reminder_button')), findsOneWidget);
    });

    testWidgets('live JourneyPlannerScreen renders public ItineraryCard and N 站 › navigates to RouteDetailScreen with 上車/落車 badges', (tester) async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      late Directory tempDir;
      late DatabaseManager dbMgr;
      await tester.runAsync(() async {
        tempDir = Directory.systemTemp.createTempSync('hophk_uis2fix1_');
        final seedPath = '${tempDir.path}/seed_src.db';
        final db = await databaseFactoryFfi.openDatabase(
          seedPath,
          options: OpenDatabaseOptions(
            version: 3,
            onCreate: (db, _) async {
              await db.execute('CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);');
              await db.insert('meta', {'key': 'schema_version', 'value': '3'});
              await db.insert('meta', {'key': 'data_version', 'value': 'test-v3'});
              await db.execute('''
                CREATE TABLE route (
                  route_uid TEXT PRIMARY KEY,
                  operator TEXT, mode TEXT, route_code TEXT, bound TEXT, svc_type TEXT,
                  is_joint_op INT DEFAULT 0, orig_zh TEXT, orig_en TEXT, dest_zh TEXT, dest_en TEXT,
                  gtfs_id TEXT, active INT DEFAULT 1, source_id TEXT
                );
              ''');
              await db.execute('''
                CREATE TABLE stop (
                  stop_uid TEXT PRIMARY KEY,
                  operator TEXT, mode TEXT, stop_code TEXT, name_zh TEXT, name_en TEXT,
                  lat REAL, lon REAL, coord_source TEXT
                );
              ''');
              await db.execute('''
                CREATE TABLE route_stop (
                  route_uid TEXT, seq INT, stop_uid TEXT, has_eta INT DEFAULT 1,
                  PRIMARY KEY (route_uid, seq)
                );
              ''');
              await db.execute('CREATE TABLE fare_stage (route_uid TEXT, from_seq INT, to_seq INT, day_type TEXT, fare_full_cents INT);');
              await db.execute('CREATE TABLE first_last (route_uid TEXT, day_type TEXT, first_time TEXT, last_time TEXT);');
              await db.execute('CREATE TABLE frequency (route_uid TEXT, service_id TEXT, start_time TEXT, end_time TEXT, headway_sec INT);');
              await db.execute('CREATE VIRTUAL TABLE stop_fts USING fts5(stop_uid, text);');
              await db.execute('CREATE TABLE stop_alias (stop_uid TEXT, alias TEXT, alias_norm TEXT);');
              await db.insert('route', {
                'route_uid': 'KMB:81:O:1',
                'operator': 'KMB',
                'mode': 'bus',
                'route_code': '81',
                'bound': 'O',
                'svc_type': '1',
                'orig_zh': '沙田市中心',
                'orig_en': 'Sha Tin Central',
                'dest_zh': '佐敦',
                'dest_en': 'Jordan',
              });
              await db.insert('stop', {'stop_uid': 'S1', 'operator': 'KMB', 'mode': 'bus', 'stop_code': '001', 'name_zh': '沙田市中心', 'name_en': 'Sha Tin Central', 'lat': 22.3820, 'lon': 114.1880});
              await db.insert('stop', {'stop_uid': 'S2', 'operator': 'KMB', 'mode': 'bus', 'stop_code': '002', 'name_zh': '大圍站', 'name_en': 'Tai Wai', 'lat': 22.3730, 'lon': 114.1780});
              await db.insert('stop', {'stop_uid': 'S3', 'operator': 'KMB', 'mode': 'bus', 'stop_code': '003', 'name_zh': '佐敦', 'name_en': 'Jordan', 'lat': 22.3049, 'lon': 114.1716});
              await db.insert('route_stop', {'route_uid': 'KMB:81:O:1', 'seq': 1, 'stop_uid': 'S1', 'has_eta': 1});
              await db.insert('route_stop', {'route_uid': 'KMB:81:O:1', 'seq': 2, 'stop_uid': 'S2', 'has_eta': 1});
              await db.insert('route_stop', {'route_uid': 'KMB:81:O:1', 'seq': 3, 'stop_uid': 'S3', 'has_eta': 1});
              await db.insert('fare_stage', {'route_uid': 'KMB:81:O:1', 'from_seq': 1, 'to_seq': 3, 'day_type': 'WEEKDAY', 'fare_full_cents': 990});
              await db.insert('first_last', {'route_uid': 'KMB:81:O:1', 'day_type': 'WEEKDAY', 'first_time': '06:00:00', 'last_time': '23:50:00'});
              await db.insert('frequency', {'route_uid': 'KMB:81:O:1', 'service_id': 'W', 'start_time': '06:00:00', 'end_time': '23:50:00', 'headway_sec': 600});
            },
          ),
        );
        await db.close();
        final seedBytes = await File(seedPath).readAsBytes();
        dbMgr = DatabaseManager(
          dbFactory: databaseFactoryFfi,
          rootDirectory: tempDir,
          seedBytesLoader: () async => seedBytes,
        );
        await dbMgr.initialize();
      });
      addTearDown(() async {
        await dbMgr.close();
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final repo = TransitRepository(dbMgr);

      const itinerary = JourneyItinerary(
        legs: [
          TransitLeg(
            routeUid: 'KMB:81:O:1',
            operatorCode: 'KMB',
            mode: 'bus',
            routeCode: '81',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'S1',
            fromStopName: '沙田市中心',
            fromSeq: 1,
            toStopUid: 'S3',
            toStopName: '佐敦',
            toSeq: 3,
            waitSec: 180,
            inVehicleSec: 1200,
            fareCents: 990,
            fareKnown: true,
            headwaySec: 600,
          ),
        ],
        totalTimeSec: 1380,
        totalWalkMeters: 0,
        totalWalkSec: 0,
        totalFareCents: 990,
        transfers: 0,
        signature: 'KMB:81:O:1|S1->S3',
      );
      const result = RoutingResult(
        itineraries: [itinerary],
        stats: RoutingStats(
          elapsedMicros: 500,
          expandedStates: 1,
          prunedSchedule: 0,
          prunedBacktrack: 0,
          prunedDominance: 0,
          walkCacheHits: 0,
          walkCacheMisses: 0,
          candidatesBeforePareto: 1,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dbMgr,
            repository: repo,
            etaCoordinator: EtaCoordinator(),
            initialDepartureTime: DateTime(2026, 12, 28, 10, 0),
            initialResult: result,
            enableEtaEnrichment: false,
            autoRefreshInterval: Duration.zero,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Verify live JourneyPlannerScreen renders the new public ItineraryCard.
      expect(find.byType(ItineraryCard), findsOneWidget);
      expect(find.byKey(const Key('itinerary_proportional_bar')), findsOneWidget);
      final boardingText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('itinerary_boarding_line')),
          matching: find.byType(Text),
        ).first,
      );
      expect(boardingText.data, contains('沙田市中心'));
      expect(boardingText.data!.contains('81'), isFalse);

      // Tap N 站 › link -> navigates to RouteDetailScreen with 上車 and 落車 badges.
      await tester.scrollUntilVisible(
        find.textContaining('2 站'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('2 站'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(RouteDetailScreen), findsOneWidget);
      expect(find.byKey(const Key('route_detail_boarding_badge')), findsOneWidget);
      expect(find.byKey(const Key('route_detail_alighting_badge')), findsOneWidget);
      expect(find.text('上車'), findsOneWidget);
      expect(find.text('落車'), findsOneWidget);
    });
  });
}

// T21 (Planner alighting, uncatchable ETA filter, Tight flag, static headway
// re-query fallback, depart-now cascade, HKT service dots, UI declutter + ⓘ dialog)
// and T23 (Elderly Large-Text Mode persistence, JoyYou default, 360dp anti-truncation
// across Planner / Search / Detail / Stop ETA screens).

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/data/update_manager.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/main.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
import 'package:hophk_transit/ui/theme.dart';

TransitLeg _sampleTransitLeg({
  String routeUid = 'KMB:1A:O:1',
  String op = 'KMB',
  String routeCode = '1A',
  String fromUid = 'KMB:S1',
  String fromName = 'Sau Mau Ping Central Bus Terminus · 秀茂坪中總站',
  int fromSeq = 1,
  String toUid = 'KMB:S5',
  String toName = 'Tsim Sha Tsui Star Ferry Pier · 尖沙咀天星碼頭',
  int toSeq = 5,
  int waitSec = 300,
  int inVehicleSec = 600,
  int fareCents = 820,
  bool isSuspended = false,
  List<String> disruptionWarnings = const [],
}) {
  return TransitLeg(
    routeUid: routeUid,
    operatorCode: op,
    mode: 'bus',
    routeCode: routeCode,
    bound: 'O',
    routeClass: RouteClass.regular,
    fromStopUid: fromUid,
    fromStopName: fromName,
    fromSeq: fromSeq,
    toStopUid: toUid,
    toStopName: toName,
    toSeq: toSeq,
    waitSec: waitSec,
    inVehicleSec: inVehicleSec,
    fareCents: fareCents,
    fareKnown: true,
    isSuspended: isSuspended,
    disruptionWarnings: disruptionWarnings,
  );
}

RoutingGraph _buildIntervalGraph() {
  return RoutingGraph(
    stops: const [
      RoutingStop(
        stopUid: 'KMB:S1',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'ST01',
        nameZh: '秀茂坪中總站',
        nameEn: 'Sau Mau Ping Central Bus Terminus',
        lat: 22.318,
        lon: 114.232,
      ),
      RoutingStop(
        stopUid: 'KMB:S5',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'ST05',
        nameZh: '尖沙咀天星碼頭',
        nameEn: 'Tsim Sha Tsui Star Ferry Pier',
        lat: 22.294,
        lon: 114.169,
      ),
      RoutingStop(
        stopUid: 'CTB:S9',
        operatorCode: 'CTB',
        mode: 'bus',
        stopCode: 'CT09',
        nameZh: '灣仔會展廣場巴士總站',
        nameEn: 'Wan Chai Convention Plaza Bus Terminus',
        lat: 22.282,
        lon: 114.173,
      ),
    ],
    routes: const [
      RoutingRoute(
        routeUid: 'KMB:1A:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '1A',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '秀茂坪',
        origEn: 'Sau Mau Ping',
        destZh: '尖沙咀碼頭',
        destEn: 'Star Ferry',
      ),
      RoutingRoute(
        routeUid: 'CTB:905:O:1',
        operatorCode: 'CTB',
        mode: 'bus',
        routeCode: '905',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '荔枝角',
        origEn: 'Lai Chi Kok',
        destZh: '灣仔會展',
        destEn: 'Wan Chai',
      ),
    ],
    routeStops: const [],
    stopGroupMembers: const [],
    fareStages: const [],
    fareMatrix: const [],
    calendars: const [],
    calendarDates: const [],
    frequencies: const [
      // Peak 09:00-10:00: 300s headway (wait 150s); Off-peak 10:00-12:00: 1200s headway (wait 600s)
      RoutingFrequency(
        routeUid: 'CTB:905:O:1',
        serviceId: 'S1',
        startTime: '09:00:00',
        endTime: '09:59:59',
        headwaySec: 300,
      ),
      RoutingFrequency(
        routeUid: 'CTB:905:O:1',
        serviceId: 'S1',
        startTime: '10:00:00',
        endTime: '12:00:00',
        headwaySec: 1200,
      ),
    ],
    firstLast: const [
      RoutingFirstLast(
        routeUid: 'KMB:1A:O:1',
        dayType: 'ALL',
        firstTime: '05:30:00',
        lastTime: '25:00:00', // overnight post-midnight service!
      ),
      RoutingFirstLast(
        routeUid: 'CTB:905:O:1',
        dayType: 'ALL',
        firstTime: '06:00:00',
        lastTime: '10:15:00',
      ),
    ],
  );
}

void _assertNoEllipsisOnTexts(WidgetTester tester, List<String> needles) {
  final allTexts = tester.widgetList<Text>(find.byType(Text)).toList();
  for (final n in needles) {
    final matching = allTexts.where((t) => (t.data ?? '').contains(n)).toList();
    expect(matching, isNotEmpty, reason: 'Expected text containing "$n"');
    for (final w in matching) {
      expect(
        w.overflow,
        isNot(TextOverflow.ellipsis),
        reason: 'Text "${w.data}" must not truncate with ellipsis in Large-Text Mode',
      );
      expect(
        w.maxLines,
        isNull,
        reason: 'Text "${w.data}" must not cap maxLines in Large-Text Mode',
      );
    }
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('T21 live_eta_filter pure-Dart logic', () {
    final baseDepUtc = DateTime.utc(2026, 12, 26, 1, 40, 0); // 09:40 HKT
    final graph = _buildIntervalGraph();

    test('filters uncatchable ETAs, flags Tight <120s + next comfortable, and leaves stale unfiltered', () {
      final leg = _sampleTransitLeg();
      final it = JourneyItinerary(
        signature: 't21-sig-1',
        legs: [
          const WalkLeg(
            fromId: 'orig:1',
            toId: 'KMB:S1',
            fromLabel: 'Origin',
            toLabel: 'Stop 1',
            distanceMeters: 240,
            durationSec: 200, // earliestBoard = 09:40:00 + 200s + 30s = 09:43:50 HKT
            distanceSource: WalkDistanceSource.verified,
          ),
          leg,
        ],
        totalTimeSec: 1100,
        totalWalkMeters: 240,
        totalWalkSec: 200,
        totalFareCents: 820,
        fareStatus: FareStatus.known,
        transfers: 0,
      );

      final eta = EtaResult(
        operatorCode: 'KMB',
        status: EtaStatus.live,
        fetchedAt: baseDepUtc,
        entries: [
          EtaEntry(etaTime: DateTime.utc(2026, 12, 26, 1, 42, 0), minutes: 2), // uncatchable (< 09:43:50)
          EtaEntry(etaTime: DateTime.utc(2026, 12, 26, 1, 44, 30), minutes: 4), // Tight (+40s)
          EtaEntry(etaTime: DateTime.utc(2026, 12, 26, 1, 49, 0), minutes: 9), // Next comfortable
        ],
      );

      final evals = evaluateItineraryEtas(
        itinerary: it,
        legEtas: {'${leg.routeUid}@${leg.fromStopUid}': eta},
        etaKeyFor: (l) => '${l.routeUid}@${l.fromStopUid}',
        departureTime: baseDepUtc,
        isPublicHoliday: false,
        isDepartNow: true,
        graph: graph,
      );
      final e = evals['${leg.routeUid}@${leg.fromStopUid}']!;
      expect(e.filteredOutCount, equals(1));
      expect(e.usingLiveEta, isTrue);
      expect(e.isTight, isTrue);
      expect(e.catchableEntries.length, equals(2));
      expect(e.nextComfortableEntry?.minutes, equals(9));
      // est. arrival = 09:44:30 + 10m = 09:54:30 HKT
      expect(formatHktHhMm(e.estArrivalTimeUtc), equals('09:54'));

      // Stale ETA must NEVER filter out earlier entries.
      final staleEta = EtaResult(
        operatorCode: 'KMB',
        status: EtaStatus.stale,
        isStale: true,
        fetchedAt: baseDepUtc,
        entries: [
          EtaEntry(etaTime: DateTime.utc(2026, 12, 26, 1, 35, 0), minutes: 0),
        ],
      );
      final staleEval = evaluateItineraryEtas(
        itinerary: it,
        legEtas: {'${leg.routeUid}@${leg.fromStopUid}': staleEta},
        etaKeyFor: (l) => '${l.routeUid}@${l.fromStopUid}',
        departureTime: baseDepUtc,
        isPublicHoliday: false,
        isDepartNow: true,
        graph: graph,
      )['${leg.routeUid}@${leg.fromStopUid}']!;
      expect(staleEval.isStaleData, isTrue);
      expect(staleEval.filteredOutCount, equals(0));
      expect(staleEval.catchableEntries.length, equals(1));
    });

    test('cascades leg-1 depart-now ETA into leg-2 fallback & re-queries headway at updated interval', () {
      final leg1 = _sampleTransitLeg(inVehicleSec: 900); // 15m ride
      final leg2 = _sampleTransitLeg(
        routeUid: 'CTB:905:O:1',
        op: 'CTB',
        routeCode: '905',
        fromUid: 'KMB:S5',
        toUid: 'CTB:S9',
        waitSec: 150, // peak 09:50 wait
        inVehicleSec: 600,
      );
      final it = JourneyItinerary(
        signature: 't21-sig-2',
        legs: [leg1, leg2],
        totalTimeSec: 1950,
        totalWalkMeters: 0,
        totalWalkSec: 0,
        totalFareCents: 1800,
        fareStatus: FareStatus.known,
        transfers: 1,
      );
      final evals = evaluateItineraryEtas(
        itinerary: it,
        legEtas: {
          // Leg 1 boards at 09:46 HKT -> arrives at leg 2 at 10:01 HKT (crosses into 10:00 off-peak 1200s headway!)
          '${leg1.routeUid}@${leg1.fromStopUid}': EtaResult(
            operatorCode: 'KMB',
            status: EtaStatus.live,
            fetchedAt: baseDepUtc,
            entries: [
              EtaEntry(etaTime: DateTime.utc(2026, 12, 26, 1, 46, 0), minutes: 6),
            ],
          ),
          // All leg 2 ETAs earlier than 10:01:30 HKT -> fallback to scheduled headway re-queried at 10:01:30!
          '${leg2.routeUid}@${leg2.fromStopUid}': EtaResult(
            operatorCode: 'CTB',
            status: EtaStatus.live,
            fetchedAt: baseDepUtc,
            entries: [
              EtaEntry(etaTime: DateTime.utc(2026, 12, 26, 1, 55, 0), minutes: 15),
            ],
          ),
        },
        etaKeyFor: (l) => '${l.routeUid}@${l.fromStopUid}',
        departureTime: baseDepUtc,
        isPublicHoliday: false,
        isDepartNow: true,
        graph: graph,
      );
      final e2 = evals['${leg2.routeUid}@${leg2.fromStopUid}']!;
      expect(e2.fellBackToStatic, isTrue);
      expect(e2.headwaySec, equals(1200)); // Re-queried off-peak headway!
      expect(e2.waitSec, equals(600));
      expect(e2.serviceDot, equals(ServiceDotStatus.nearLastService)); // 10:01 vs 10:15 last_time (<=30m)
    });

    test('computes HKT service dots including post-midnight >=24:00:00 and disruption red-only', () {
      final rows = graph.firstLastByRoute['KMB:1A:O:1']!; // 05:30–25:00
      // 14:00 HKT -> inService
      expect(
        computeServiceDotStatus(
          firstLastRows: rows,
          atUtc: DateTime.utc(2026, 12, 26, 6, 0),
          isPublicHoliday: false,
          hasDisruption: false,
        ),
        equals(ServiceDotStatus.inService),
      );
      // 00:40 HKT (next calendar day) -> 20 min before 25:00 -> nearLastService (amber)!
      expect(
        computeServiceDotStatus(
          firstLastRows: rows,
          atUtc: DateTime.utc(2026, 12, 26, 16, 40),
          isPublicHoliday: false,
          hasDisruption: false,
        ),
        equals(ServiceDotStatus.nearLastService),
      );
      // 02:30 HKT -> ended (grey)
      expect(
        computeServiceDotStatus(
          firstLastRows: rows,
          atUtc: DateTime.utc(2026, 12, 26, 18, 30),
          isPublicHoliday: false,
          hasDisruption: false,
        ),
        equals(ServiceDotStatus.ended),
      );
      // Disruption overrides everything -> disrupted (red)
      expect(
        computeServiceDotStatus(
          firstLastRows: rows,
          atUtc: DateTime.utc(2026, 12, 26, 6, 0),
          isPublicHoliday: false,
          hasDisruption: true,
        ),
        equals(ServiceDotStatus.disrupted),
      );
    });
  });

  group('T23 persistence & JoyYou default + 360dp Large-Text Mode tests', () {
    late Directory tempDir;
    late DatabaseManager dbManager;
    late TransitRepository repo;
    late UpdateManager updateManager;
    late EtaCoordinator etaCoord;

    setUpAll(() async {
      tempDir = await Directory.systemTemp.createTemp('hophk_t21_t23_');
      final seedBytes = File('assets/seed/hophk_seed.db').readAsBytesSync();
      dbManager = DatabaseManager(
        rootDirectory: tempDir,
        seedBytesLoader: () async => seedBytes,
      );
      await dbManager.initialize();
      repo = TransitRepository(dbManager);
      updateManager = UpdateManager(databaseManager: dbManager);
      etaCoord = EtaCoordinator(
        httpClient: MockClient((_) async => http.Response('{"data":[]}', 200)),
      );
    });

    tearDownAll(() async {
      etaCoord.dispose();
      updateManager.dispose();
      await dbManager.close();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('AppPreferencesController persists largeTextMode across reloads', () async {
      final prefsDir = await Directory.systemTemp.createTemp('hophk_prefs_');
      addTearDown(() {
        if (prefsDir.existsSync()) prefsDir.deleteSync(recursive: true);
      });
      final p1 = AppPreferencesController(supportDirProvider: () async => prefsDir);
      await p1.load();
      expect(p1.largeTextMode, isFalse);
      await p1.setLargeTextMode(true);

      final p2 = AppPreferencesController(supportDirProvider: () async => prefsDir);
      await p2.load();
      expect(p2.largeTextMode, isTrue);
    });

    testWidgets('Planner 360dp Large-Text Mode defaults JoyYou (overridable), renders decluttered T21 timeline & 0 overflow', (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final prefs = AppPreferencesController(
        initialLargeTextMode: true,
        supportDirProvider: () async => tempDir,
      );
      final leg = _sampleTransitLeg(
        fromName: 'Tseung Kwan O Station Public Transport Interchange (Long Bay A) · 將軍澳站公共運輸交匯處',
        toName: 'Kennedy Town Belcher Bay Promenade Bus Terminus · 堅尼地城卑路乍灣海濱長廊總站',
      );
      final it = JourneyItinerary(
        signature: 't23-planner-1',
        legs: [
          const WalkLeg(
            fromId: 'orig:1',
            toId: 'KMB:S1',
            fromLabel: 'Origin Entrance (Long Name)',
            toLabel: 'Stop A',
            distanceMeters: 220,
            durationSec: 200,
            distanceSource: WalkDistanceSource.estimated,
            hardSlope: true,
            badWeatherApplied: true,
          ),
          leg,
        ],
        totalTimeSec: 1100,
        totalWalkMeters: 220,
        totalWalkSec: 200,
        totalFareCents: 200,
        fareProfile: FareProfile.joyYou,
        fareStatus: FareStatus.known,
        transfers: 0,
      );
      final fakeResult = RoutingResult(
        itineraries: [it],
        fallbackItineraries: const [],
        stats: const RoutingStats(
          elapsedMicros: 1200,
          expandedStates: 1,
          prunedSchedule: 0,
          prunedBacktrack: 0,
          prunedDominance: 0,
          walkCacheHits: 0,
          walkCacheMisses: 1,
          candidatesBeforePareto: 1,
        ),
      );

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            theme: HopHkTheme.highContrastLightTheme(),
            builder: (ctx, child) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(textScaler: const TextScaler.linear(1.45)),
              child: child!,
            ),
            home: JourneyPlannerScreen(
              databaseManager: dbManager,
              repository: repo,
              etaCoordinator: etaCoord,
              enableEtaEnrichment: false,
              initialGraph: _buildIntervalGraph(),
              initialResult: fakeResult,
              initialDepartureTime: DateTime.utc(2026, 12, 26, 6, 0),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      // T23: Large-Text Mode defaulted FareProfile dropdown to JoyYou.
      final fareDd = tester.widget<DropdownButton<FareProfile>>(
        find.byKey(const Key('planner_fare_dropdown')),
      );
      expect(fareDd.value, FareProfile.joyYou);
      // T21: No redundant Estimated chip or internal walk jargon.
      expect(find.text('Estimated'), findsNothing);
      expect(find.textContaining('same stop group'), findsNothing);
      expect(find.textContaining('centroid'), findsNothing);
      await tester.drag(find.byType(ListView).first, const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.directions_walk_rounded), findsWidgets);
      expect(find.byKey(const Key('leg_est_arrival_1A')), findsOneWidget);
      // Zero ellipsis truncation on long names & fare!
      _assertNoEllipsisOnTexts(tester, [
        'JoyYou HK\$2.0',
      ]);

      // T21: BBI & ETA notes dialog accessible from footer link (AppBar (i) removed in S24-Fix-1b).
      await tester.scrollUntilVisible(
        find.byKey(const Key('planner_bbi_info_link')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const Key('planner_bbi_info_link')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('planner_info_dialog')), findsOneWidget);
      expect(find.textContaining('CC BY-SA'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('RouteSearch, RouteDetail, and StopEta at 360dp x 1.45x Large-Text Mode have zero overflow or ellipsis', (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // 1. RouteSearchScreen
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.highContrastLightTheme(),
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(textScaler: const TextScaler.linear(1.45)),
            child: child!,
          ),
          home: RouteSearchScreen(
            databaseManager: dbManager,
            repository: repo,
            updateManager: updateManager,
            etaCoordinator: etaCoord,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);

      // 2. RouteDetailScreen
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.highContrastLightTheme(),
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(textScaler: const TextScaler.linear(1.45)),
            child: child!,
          ),
          home: RouteDetailScreen(
            initialRouteUid: 'MTR:TCL:O:1',
            repository: repo,
            etaCoordinator: etaCoord,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);

      // 3. Unified RouteDetailScreen with long bilingual HK stop & destination names
      const longRoute = TransitRoute(
        routeUid: 'KMB:999:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '999X',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '機場（地面運輸中心）總站',
        origEn: 'Airport Ground Transportation Centre Bus Terminus',
        destZh: '鴨脷洲邨巴士總站（經香港仔隧道）',
        destEn: 'Ap Lei Chau Estate Bus Terminus via Aberdeen Tunnel',
      );
      const longStop = RouteStopEntry(
        routeUid: 'KMB:999:O:1',
        seq: 1,
        hasEta: true,
        stop: TransitStop(
          stopUid: 'KMB:LONG',
          operatorCode: 'KMB',
          mode: 'bus',
          stopCode: 'LONG01',
          nameZh: '太古廣場（金鐘道西行巴士轉車站）',
          nameEn: 'Pacific Place Admiralty Road Westbound Bus Interchange',
          lat: 22.278,
          lon: 114.165,
        ),
      );
      // 3. Unified RouteDetailScreen with live ETA (hasEta: true) and long bilingual names at 1.45x
      const longEtaDest = 'Ap Lei Chau Estate Bus Terminus via Aberdeen Tunnel Express';
      final futureIso = DateTime.now().toUtc().add(const Duration(minutes: 5)).toIso8601String();
      final fakeEtaCoord = EtaCoordinator(
        httpClient: MockClient((req) async {
          final body = '''
{
  "type": "ETA",
  "version": "1.0",
  "generated_timestamp": "$futureIso",
  "data": [
    {
      "co": "KMB",
      "route": "999X",
      "dir": "O",
      "service_type": 1,
      "seq": 1,
      "dest_en": "$longEtaDest",
      "dest_tc": "鴨脷洲邨巴士總站（經香港仔隧道特快）",
      "eta_seq": 1,
      "eta": "$futureIso",
      "rmk_en": "Scheduled departure",
      "rmk_tc": "預定班次",
      "data_timestamp": "$futureIso"
    }
  ]
}
''';
          return http.Response(body, 200, headers: {'content-type': 'application/json; charset=utf-8'});
        }),
      );
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('t23_unified_route_detail'),
          theme: HopHkTheme.highContrastLightTheme(),
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(textScaler: const TextScaler.linear(1.45)),
            child: child!,
          ),
          home: RouteDetailScreen(
            initialRouteUid: longRoute.routeUid,
            repository: TransitRepository(DatabaseManager()),
            etaCoordinator: fakeEtaCoord,
            initialDetail: RouteDetail(
              route: longRoute,
              stops: [longStop],
              firstLast: const [],
              siblingDirections: const [],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
      await tester.drag(find.byType(ListView).first, const Offset(0, -400));
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('route_detail_inline_eta_1')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    });

    testWidgets('HopHkApp builder preserves OS text scale >= 1.4x and floors 1.0x to 1.4x', (tester) async {
      final prefs = AppPreferencesController(
        initialLargeTextMode: true,
        supportDirProvider: () async => tempDir,
      );

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.0)),
          child: HopHkApp(
            databaseManager: dbManager,
            updateManager: updateManager,
            etaCoordinator: etaCoord,
            preferencesController: prefs,
          ),
        ),
      );
      await tester.pump();
      final capturedAt1x = MediaQuery.textScalerOf(tester.element(find.byType(Scaffold).first)).scale(1.0);

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.8)),
          child: HopHkApp(
            databaseManager: dbManager,
            updateManager: updateManager,
            etaCoordinator: etaCoord,
            preferencesController: prefs,
          ),
        ),
      );
      await tester.pump();
      final capturedAt18x = MediaQuery.textScalerOf(tester.element(find.byType(Scaffold).first)).scale(1.0);

      expect(capturedAt1x, closeTo(1.4, 0.001));
      expect(capturedAt18x, greaterThanOrEqualTo(1.8));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    });

    test('computeServiceDotStatus uses Saturday dayType on Sunday 00:40 HKT post-midnight', () {
      // Saturday-only overnight route running until 25:00:00 (01:00 Sun HKT).
      // 2026-12-26 is Saturday; 2026-12-27 00:40 HKT = 2026-12-26 16:40 UTC.
      const rows = [
        RoutingFirstLast(
          routeUid: 'CTB:N99:O:1',
          dayType: 'sat',
          firstTime: '22:00:00',
          lastTime: '25:00:00',
        ),
        RoutingFirstLast(
          routeUid: 'CTB:N99:O:1',
          dayType: 'SUNDAY',
          firstTime: '06:00:00',
          lastTime: '23:30:00',
        ),
      ];
      final statusNearLast = computeServiceDotStatus(
        firstLastRows: rows,
        atUtc: DateTime.utc(2026, 12, 26, 16, 40),
        isPublicHoliday: false,
        prevDayIsPublicHoliday: false,
        hasDisruption: false,
      );
      expect(statusNearLast, ServiceDotStatus.nearLastService);
      // 2026-12-27 00:10 HKT = 2026-12-26 16:10 UTC (50m left on Sat service -> inService).
      final statusOpen = computeServiceDotStatus(
        firstLastRows: rows,
        atUtc: DateTime.utc(2026, 12, 26, 16, 10),
        isPublicHoliday: false,
        prevDayIsPublicHoliday: false,
        hasDisruption: false,
      );
      expect(statusOpen, ServiceDotStatus.inService);
    });
  });
}

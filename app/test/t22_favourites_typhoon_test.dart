// T22-fix1: Persisted favourites (exact stopUid pole binding, routes, Home shortcut),
// Tier-A HKO warnsum (actionCode == CANCEL + unavailable-on-error), real-screen
// RouteDetailScreen/JourneyPlannerScreen integration, and T8+ typhoon return golden test.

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
import 'package:hophk_transit/disruptions/typhoon_warning_service.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/main.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
import 'package:hophk_transit/ui/theme.dart';

JourneyItinerary _makeItinerary({
  required String signature,
  required List<JourneyLeg> legs,
}) {
  final walkSec = legs.whereType<WalkLeg>().fold<int>(0, (a, l) => a + l.durationSec);
  final walkMeters = legs.whereType<WalkLeg>().fold<double>(0, (a, l) => a + l.distanceMeters);
  final totalSec = legs.fold<int>(0, (a, l) => a + l.durationSec);
  return JourneyItinerary(
    signature: signature,
    legs: legs,
    totalTimeSec: totalSec,
    totalWalkSec: walkSec,
    totalWalkMeters: walkMeters,
    transfers: 0,
    totalFareCents: 1200,
  );
}

RoutingGraph _buildTyphoonGraph() {
  const pier6 = RoutingStop(
    stopUid: 'FERRY:PIER6',
    operatorCode: 'FERRY',
    mode: 'ferry',
    stopCode: 'PIER6',
    nameEn: 'Central Pier 6',
    nameZh: '中環六號碼頭',
    lat: 22.286,
    lon: 114.161,
  );
  const pc = RoutingStop(
    stopUid: 'FERRY:PC',
    operatorCode: 'FERRY',
    mode: 'ferry',
    stopCode: 'PC',
    nameEn: 'Peng Chau Pier',
    nameZh: '坪洲碼頭',
    lat: 22.284,
    lon: 114.039,
  );
  const hok = RoutingStop(
    stopUid: 'MTR:HOK',
    operatorCode: 'MTR',
    mode: 'rail',
    stopCode: 'HOK',
    nameEn: 'Hong Kong',
    nameZh: '香港',
    lat: 22.285,
    lon: 114.158,
  );
  const tuc = RoutingStop(
    stopUid: 'MTR:TUC',
    operatorCode: 'MTR',
    mode: 'rail',
    stopCode: 'TUC',
    nameEn: 'Tung Chung',
    nameZh: '東涌',
    lat: 22.289,
    lon: 113.941,
  );
  return RoutingGraph(
    stops: const [pier6, pc, hok, tuc],
    routes: const [
      RoutingRoute(
        routeUid: 'FERRY:7007:O:1',
        operatorCode: 'FERRY',
        mode: 'ferry',
        routeCode: 'CE-PC',
        bound: 'O',
        svcType: '1',
        origZh: '中環',
        origEn: 'Central',
        destZh: '坪洲',
        destEn: 'Peng Chau',
        isJointOp: false,
      ),
    ],
    routeStops: const [],
    firstLast: const [
      RoutingFirstLast(
        routeUid: 'FERRY:7007:O:1',
        dayType: 'ALL',
        firstTime: '07:00:00',
        lastTime: '19:30:00',
      ),
    ],
  );
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('T22 Favourites & Home shortcut persistence', () {
    test('persists Home stop, favourite routes, and distinct same-name poles by stopUid', () async {
      final dir = await Directory.systemTemp.createTemp('hophk_favs_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });

      final p1 = AppPreferencesController(supportDirProvider: () async => dir);
      await p1.load();

      const poleEast = FavouriteStop(
        stopUid: 'KMB:POLE_E',
        nameEn: 'Central Ferry Pier 6',
        nameZh: '中環六號碼頭',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'CE01',
      );
      const poleWest = FavouriteStop(
        stopUid: 'KMB:POLE_W',
        nameEn: 'Central Ferry Pier 6',
        nameZh: '中環六號碼頭',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'CE02',
      );
      const favRoute = FavouriteRoute(
        routeUid: 'FERRY:7007:O:1',
        operatorCode: 'FERRY',
        routeCode: 'CE-PC',
        destEn: 'Peng Chau',
        destZh: '坪洲',
      );

      await p1.setHomeStop(poleEast);
      await p1.toggleFavouriteStop(poleEast);
      await p1.toggleFavouriteStop(poleWest);
      await p1.toggleFavouriteRoute(favRoute);

      expect(p1.favouriteStops.length, 2);
      expect(p1.isFavouriteStop('KMB:POLE_E'), isTrue);
      expect(p1.isFavouriteStop('KMB:POLE_W'), isTrue);

      final p2 = AppPreferencesController(supportDirProvider: () async => dir);
      await p2.load();
      expect(p2.homeStop?.stopUid, 'KMB:POLE_E');
      expect(p2.favouriteStops.map((s) => s.stopUid).toSet(), {'KMB:POLE_E', 'KMB:POLE_W'});
      expect(p2.favouriteRoutes.map((r) => r.routeUid).toList(), ['FERRY:7007:O:1']);

      await p2.toggleFavouriteStop(poleEast);
      expect(p2.isFavouriteStop('KMB:POLE_E'), isFalse);
      expect(p2.isFavouriteStop('KMB:POLE_W'), isTrue);
    });
  });

  group('T22 TyphoonWarningService (Tier-A HKO warnsum)', () {
    test('parses TC8NE, WRAINR, actionCode==CANCEL, caches TTL, and returns unavailable on error/no cache', () async {
      var calls = 0;
      var body = '''
{
  "WTCSGNL": {"name": "No. 8 Northeast Gale or Storm Signal", "code": "TC8NE", "actionCode": "ISSUE"},
  "WRAIN": {"name": "Red Rainstorm Warning Signal", "code": "WRAINR", "actionCode": "ISSUE"}
}
''';
      var now = DateTime.utc(2026, 12, 26, 8, 0);

      final svc = TyphoonWarningService(
        clock: () => now,
        httpClient: MockClient((req) async {
          calls++;
          expect(req.url.host, 'data.weather.gov.hk');
          return http.Response(body, 200);
        }),
      );

      final s1 = await svc.fetchWarningSummary();
      expect(s1.isT8OrAbove, isTrue);
      expect(s1.isRainstormActive, isTrue);
      expect(s1.isUnavailable, isFalse);
      expect(calls, 1);

      now = now.add(const Duration(minutes: 2));
      final s2 = await svc.fetchWarningSummary();
      expect(s2.isFromCache, isTrue);
      expect(s2.isT8OrAbove, isTrue);
      expect(calls, 1);

      // HKO real-world cancellation payload: code stays TC8NE / WRAINR while actionCode == CANCEL.
      body = '''
{
  "WTCSGNL": {"name": "No. 8 Northeast Gale or Storm Signal", "code": "TC8NE", "actionCode": "CANCEL"},
  "WRAIN": {"name": "Red Rainstorm Warning Signal", "code": "WRAINR", "actionCode": "CANCEL"}
}
''';
      now = now.add(const Duration(minutes: 5));
      final s3 = await svc.fetchWarningSummary();
      expect(s3.isT8OrAbove, isFalse);
      expect(s3.isTyphoonSignalActive, isFalse);
      expect(s3.isRainstormActive, isFalse);
      expect(s3.isUnavailable, isFalse);
      expect(calls, 2);

      // Error with no cache returns explicit unavailable (never fake clear).
      final failingSvc = TyphoonWarningService(
        httpClient: MockClient((_) async => http.Response('err', 500)),
      );
      final sErr = await failingSvc.fetchWarningSummary();
      expect(sErr.isUnavailable, isTrue);
      expect(sErr.hasAnyAdvisory, isFalse);
      expect(sErr.shortLabel, contains('unavailable'));
    });
  });

  group('T22 real-screen widget & golden tests', () {
    late Directory tempDir;
    late DatabaseManager dbManager;
    late TransitRepository repo;
    late EtaCoordinator etaCoord;

    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      tempDir = await Directory.systemTemp.createTemp('hophk_t22_ui_');
      dbManager = DatabaseManager(rootDirectory: tempDir);
      await dbManager.initialize();
      repo = TransitRepository(dbManager);
      etaCoord = EtaCoordinator(
        httpClient: MockClient((_) async => http.Response('{}', 500)),
      );
    });

    tearDownAll(() async {
      await dbManager.close();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    testWidgets('RouteDetailScreen toggles exact-pole and route favourite stars', (tester) async {
      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      const route = TransitRoute(
        routeUid: 'FERRY:7007:O:1',
        operatorCode: 'FERRY',
        mode: 'ferry',
        routeCode: 'CE-PC',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '中環',
        origEn: 'Central',
        destZh: '坪洲',
        destEn: 'Peng Chau',
      );
      const stopEntry = RouteStopEntry(
        routeUid: 'FERRY:7007:O:1',
        seq: 1,
        hasEta: false,
        stop: TransitStop(
          stopUid: 'FERRY:PIER6',
          operatorCode: 'FERRY',
          mode: 'ferry',
          stopCode: 'PIER6',
          nameZh: '中環六號碼頭',
          nameEn: 'Central Pier 6',
          lat: 22.286,
          lon: 114.161,
        ),
      );

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            theme: HopHkTheme.lightTheme(),
            home: RouteDetailScreen(
              initialRouteUid: route.routeUid,
              selectedStopUid: 'FERRY:PIER6',
              repository: TransitRepository(DatabaseManager()),
              etaCoordinator: etaCoord,
              initialDetail: const RouteDetail(
                route: route,
                stops: [stopEntry],
                firstLast: [],
                siblingDirections: [],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('route_detail_fav_stop_1')));
      await tester.tap(find.byKey(const Key('route_detail_fav_button')));
      await tester.pumpAndSettle();

      expect(prefs.isFavouriteStop('FERRY:PIER6'), isTrue);
      expect(prefs.isFavouriteRoute('FERRY:7007:O:1'), isTrue);
    });

    testWidgets('JourneyPlannerScreen T8+ typhoon return: Home chip, banner, ferry demotion, last-sailing & golden', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      await tester.runAsync(() async {
        await prefs.setHomeStop(
          const FavouriteStop(
            stopUid: 'FERRY:PC',
            nameEn: 'Peng Chau Pier',
            nameZh: '坪洲碼頭',
            operatorCode: 'FERRY',
            mode: 'ferry',
          ),
        );
      });

      final ferryItin = _makeItinerary(
        signature: 'ferry_return',
        legs: const [
          TransitLeg(
            routeUid: 'FERRY:7007:O:1',
            operatorCode: 'FERRY',
            routeCode: 'CE-PC',
            mode: 'ferry',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'FERRY:PIER6',
            fromStopName: 'Central Pier 6',
            fromSeq: 1,
            toStopUid: 'FERRY:PC',
            toStopName: 'Peng Chau Pier',
            toSeq: 2,
            waitSec: 300,
            inVehicleSec: 1800,
            fareCents: 1980,
            fareKnown: true,
          ),
        ],
      );
      final mtrFallback = _makeItinerary(
        signature: 'mtr_sheltered',
        legs: const [
          TransitLeg(
            routeUid: 'MTR:TCL:O:1',
            operatorCode: 'MTR',
            routeCode: 'TCL',
            mode: 'rail',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'MTR:HOK',
            fromStopName: 'Hong Kong',
            fromSeq: 1,
            toStopUid: 'MTR:TUC',
            toStopName: 'Tung Chung',
            toSeq: 6,
            waitSec: 240,
            inVehicleSec: 1620,
            fareCents: 2350,
            fareKnown: true,
          ),
        ],
      );

      final result = RoutingResult(
        itineraries: [ferryItin, mtrFallback],
        fallbackItineraries: const [],
        stats: const RoutingStats(
          elapsedMicros: 5000,
          expandedStates: 10,
          candidatesBeforePareto: 2,
          prunedBacktrack: 0,
          prunedDominance: 0,
          prunedSchedule: 0,
          walkCacheHits: 0,
          walkCacheMisses: 0,
        ),
      );

      const t8 = TyphoonWarningState(
        isT8OrAbove: true,
        isTyphoonSignalActive: true,
        isRainstormActive: false,
        typhoonCode: 'TC8NE',
        typhoonName: 'Signal No. 8 NE',
      );

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            theme: HopHkTheme.lightTheme(),
            home: JourneyPlannerScreen(
              databaseManager: dbManager,
              repository: repo,
              etaCoordinator: etaCoord,
              enableEtaEnrichment: false,
              initialGraph: _buildTyphoonGraph(),
              initialResult: result,
              initialTyphoonWarning: t8,
              initialDepartureTime: DateTime.utc(2026, 12, 26, 6, 0),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('planner_home_chip')), findsOneWidget);
      expect(find.byKey(const Key('planner_typhoon_banner')), findsOneWidget);
      expect(find.text('替代路線（避開渡輪）'), findsOneWidget);

      await expectLater(
        find.byType(Scaffold),
        matchesGoldenFile('goldens/typhoon_island_return.png'),
      );

      await tester.drag(find.byType(ListView).first, const Offset(0, -650));
      await tester.pumpAndSettle();
      expect(find.text('渡輪受天氣影響'), findsOneWidget);
      expect(find.textContaining('Last sailing: 19:30 HKT'), findsOneWidget);
      expect(find.textContaining('live ferry status unavailable'), findsOneWidget);
    });

    testWidgets('HopHkApp injects TyphoonWarningService into JourneyPlannerScreen', (tester) async {
      var hkoCalls = 0;
      final typhoonSvc = TyphoonWarningService(
        httpClient: MockClient((req) async {
          hkoCalls++;
          return http.Response(
            '{"WTCSGNL":{"name":"No. 8 Northeast Gale","code":"TC8NE","actionCode":"ISSUE"}}',
            200,
          );
        }),
      );
      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      final updateMgr = UpdateManager(databaseManager: dbManager);

      await tester.pumpWidget(
        HopHkApp(
          databaseManager: dbManager,
          updateManager: updateMgr,
          etaCoordinator: etaCoord,
          typhoonWarningService: typhoonSvc,
          preferencesController: prefs,
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump(const Duration(milliseconds: 50));
        if (find.byType(JourneyPlannerScreen, skipOffstage: false).evaluate().isNotEmpty &&
            hkoCalls >= 1) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(JourneyPlannerScreen, skipOffstage: false), findsOneWidget);
      expect(hkoCalls, greaterThanOrEqualTo(1));
      await tester.tap(find.text('規劃'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const Key('planner_typhoon_banner')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    });

    testWidgets('Home tap without initialGraph uses persisted coords and guards legacy entries missing lat/lon', (tester) async {
      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      await tester.runAsync(() async {
        await prefs.setHomeStop(
          const FavouriteStop(
            stopUid: 'FERRY:LEGACY',
            nameEn: 'Legacy Pier',
            nameZh: '舊碼頭',
            operatorCode: 'FERRY',
            mode: 'ferry',
          ),
        );
      });

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            theme: HopHkTheme.lightTheme(),
            home: JourneyPlannerScreen(
              databaseManager: dbManager,
              repository: repo,
              etaCoordinator: etaCoord,
              enableEtaEnrichment: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('planner_home_chip')));
      await tester.pumpAndSettle();
      expect(find.textContaining('缺少座標'), findsOneWidget);

      await tester.runAsync(() async {
        await prefs.setHomeStop(
          const FavouriteStop(
            stopUid: 'FERRY:PC',
            nameEn: 'Peng Chau Pier',
            nameZh: '坪洲碼頭',
            operatorCode: 'FERRY',
            mode: 'ferry',
            lat: 22.284,
            lon: 114.039,
          ),
        );
      });
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('planner_home_chip')));
      await tester.pumpAndSettle();
      expect(find.textContaining('missing coordinates'), findsNothing);
      expect(find.textContaining('Peng Chau Pier'), findsWidgets);
    });

    testWidgets('RouteSearchScreen renders search_fav_routes_bar at 360dp x 1.45x and opens RouteDetailScreen', (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      await tester.runAsync(() async {
        await prefs.toggleFavouriteRoute(
          const FavouriteRoute(
            routeUid: 'FERRY:7007:O:1',
            operatorCode: 'FERRY',
            routeCode: 'CE-PC',
            destEn: 'Peng Chau',
            destZh: '坪洲',
          ),
        );
      });
      final updateMgr = UpdateManager(databaseManager: dbManager);

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            theme: HopHkTheme.highContrastLightTheme(),
            builder: (ctx, child) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(textScaler: const TextScaler.linear(1.45)),
              child: child!,
            ),
            home: RouteSearchScreen(
              databaseManager: dbManager,
              repository: repo,
              updateManager: updateMgr,
              etaCoordinator: etaCoord,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('search_fav_routes_bar')), findsOneWidget);

      await tester.tap(find.byKey(const Key('search_fav_route_FERRY:7007:O:1')));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(RouteDetailScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    });
  });
}

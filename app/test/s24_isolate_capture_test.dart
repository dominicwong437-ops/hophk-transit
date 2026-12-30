import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/nearby_map_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _EmptyDatabase implements Database {
  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) async => const [];

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async => const [];

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDbManager extends DatabaseManager {
  _FakeDbManager() : super(dbFactory: databaseFactoryFfi);

  final Database _emptyDb = _EmptyDatabase();

  @override
  bool get isInitialized => true;

  @override
  Database get database => _emptyDb;

  @override
  DatabaseVersionInfo get currentVersionInfo => const DatabaseVersionInfo(
    dataVersion: 'test-isolate-v3',
    path: '/tmp/test.db',
    sha256: 'abc',
    isSeed: false,
    hasLastKnownGood: false,
    activatedAt: '2026-12-27T00:00:00Z',
  );

  @override
  Future<void> close() async {}
}

RoutingGraph _buildLargeGraph({int stopCount = 220}) {
  final stops = List.generate(
    stopCount,
    (i) => RoutingStop(
      stopUid: 'KMB:S$i',
      operatorCode: 'KMB',
      mode: 'BUS',
      stopCode: 'S$i',
      nameZh: '站 $i',
      nameEn: 'Stop $i',
      lat: 22.3700 + i * 0.009,
      lon: 114.1100 + (i % 5) * 0.0005,
    ),
  );
  const routeUid = 'KMB:30X:O:1';
  const route = RoutingRoute(
    routeUid: routeUid,
    operatorCode: 'KMB',
    mode: 'BUS',
    routeCode: '30X',
    bound: 'O',
    svcType: '1',
    origZh: '荃威花園',
    origEn: 'Tsuen Wai Garden',
    destZh: '黃埔花園',
    destEn: 'Whampoa Garden',
  );
  return RoutingGraph(
    stops: stops,
    routes: const [route],
    routeStops: const [
      RoutingRouteStop(routeUid: routeUid, seq: 1, stopUid: 'KMB:S0'),
      RoutingRouteStop(routeUid: routeUid, seq: 2, stopUid: 'KMB:S1'),
      RoutingRouteStop(routeUid: routeUid, seq: 3, stopUid: 'KMB:S2'),
    ],
    fareMatrix: const [
      RoutingFareMatrixEntry(
        routeUid: routeUid,
        fromStopUid: 'KMB:S0',
        toStopUid: 'KMB:S2',
        fareType: 'adult_octopus',
        cents: 990,
      ),
    ],
    firstLast: const [
      RoutingFirstLast(
        routeUid: routeUid,
        dayType: 'WEEKDAY',
        firstTime: '06:00',
        lastTime: '23:55',
      ),
    ],
  );
}

void main() {
  sqfliteFfiInit();

  test('planInIsolate executes on >200-stop graph and returns itinerary', () async {
    final graph = _buildLargeGraph(stopCount: 220);
    expect(graph.stops.length, greaterThan(200));
    final s0 = graph.stops['KMB:S0']!;
    final s2 = graph.stops['KMB:S2']!;

    final query = RoutingQuery(
      origin: VenueAnchor.centroid(
        id: 'orig_s0',
        nameEn: s0.nameEn,
        lat: s0.lat,
        lon: s0.lon,
      ),
      destination: VenueAnchor.centroid(
        id: 'dest_s2',
        nameEn: s2.nameEn,
        lat: s2.lat,
        lon: s2.lon,
      ),
      departureTime: DateTime(2026, 12, 28, 9, 0),
    );

    final res = await planInIsolate((graph, query, const {}, const {}));
    expect(res.itineraries, isNotEmpty);
  });

  test('clusterStopsInIsolate executes on >2000 stops without closure capture', () async {
    final stops = List.generate(
      2050,
      (i) => TransitStop(
        stopUid: 'KMB:M$i',
        operatorCode: 'KMB',
        mode: 'BUS',
        stopCode: 'M$i',
        nameZh: '站$i',
        nameEn: 'Stop $i',
        lat: 22.30 + (i % 50) * 0.001,
        lon: 114.15 + (i ~/ 50) * 0.001,
      ),
    );
    final clusters = await clusterStopsInIsolate((stops, 13.0));
    expect(clusters, isNotEmpty);
  });

  testWidgets(
    'JourneyPlannerScreen plans through real isolate path (>200 stops) with zero error',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('hophk_iso_ui_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final graph = _buildLargeGraph(stopCount: 220);
      final s0 = graph.stops['KMB:S0']!;
      final s2 = graph.stops['KMB:S2']!;
      final db = _FakeDbManager();
      final repo = TransitRepository(db);
      final prefs = AppPreferencesController(
        supportDirProvider: () async => tempDir,
      );

      final origin = TransitStop(
        stopUid: s0.stopUid,
        operatorCode: s0.operatorCode,
        mode: s0.mode,
        stopCode: s0.stopCode,
        nameZh: s0.nameZh,
        nameEn: s0.nameEn,
        lat: s0.lat,
        lon: s0.lon,
      );
      final dest = TransitStop(
        stopUid: s2.stopUid,
        operatorCode: s2.operatorCode,
        mode: s2.mode,
        stopCode: s2.stopCode,
        nameZh: s2.nameZh,
        nameEn: s2.nameEn,
        lat: s2.lat,
        lon: s2.lon,
      );

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            home: JourneyPlannerScreen(
              databaseManager: db,
              repository: repo,
              etaCoordinator: EtaCoordinator(),
              initialGraph: graph,
              initialDepartureTime: DateTime(2026, 12, 28, 9, 0),
              enableEtaEnrichment: false,
              externalOrigin: origin,
              externalDestination: dest,
              externalEndpointSeq: 1,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('planner_go_button')));
      await tester.pump();

      // Let the real Isolate.run call finish without hanging fake-async.
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        if (find.textContaining('30X').evaluate().isNotEmpty ||
            find.byKey(const Key('planner_error_banner')).evaluate().isNotEmpty) {
          break;
        }
      }

      expect(find.byKey(const Key('planner_error_banner')), findsNothing);
      expect(find.textContaining('30X'), findsWidgets);
    },
  );
}

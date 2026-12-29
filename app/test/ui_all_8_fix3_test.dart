import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/data/update_manager.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/map/offline_pmtiles_theme.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';
import 'package:hophk_transit/ui/widgets/operator_badge.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeDbManager extends DatabaseManager {
  @override
  DatabaseVersionInfo get currentVersionInfo => const DatabaseVersionInfo(
        dataVersion: '20261227T111112Z',
        path: '/tmp/test.db',
        sha256: 'abc123',
        isSeed: false,
        hasLastKnownGood: false,
      );
}

class _FakeRouteRepo extends TransitRepository {
  _FakeRouteRepo(DatabaseManager db, this.routes) : super(db);

  final List<TransitRoute> routes;

  @override
  Future<List<TransitRoute>> searchRoutes({
    String query = '',
    String? operatorFilter,
    int limit = 60,
  }) async {
    return routes;
  }

  @override
  Future<Map<String, double>> findNearestStopDistancesForRoutes(
    List<String> routeUids,
    double userLat,
    double userLon,
  ) async =>
      const {};
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('UI-ALL-8-fix3 / fix4 verification tests', () {
    test('Item 1 & 2: PMTiles overzoom z10-z18 (tile maxZoom 15) and progressive label declutter (Light + Dark)', () {
      expect(kOfflineMapMinZoom, 10.0);
      expect(kOfflineMapTileMinZoom, 10);
      expect(kOfflineMapTileMaxZoom, 15);
      expect(kOfflineMapMaxZoom, 18.0);
      expect(clampOfflineMapZoom(8.0), 10.0);
      expect(clampOfflineMapZoom(14.5), 14.5);
      expect(clampOfflineMapZoom(20.0), 18.0);

      final styleJson = buildHopHkLightStyleJson();
      final layers = (styleJson['layers'] as List).cast<Map<String, Object?>>();
      final styleById = {for (final l in layers) l['id'] as String: l};

      expect(styleJson.containsKey('glyphs'), isFalse);
      expect(styleById.containsKey('pois'), isFalse);
      expect((styleById['roads_labels_minor']!['minzoom'] as num).toDouble(), 17.0);
      expect((styleById['roads_labels_major']!['minzoom'] as num).toDouble(), 12.0);
      expect((styleById['places_locality']!['minzoom'] as num).toDouble(), 10.0);
      expect((styleById['places_subplace']!['minzoom'] as num).toDouble(), 12.0);

      for (final id in ['places_locality', 'places_subplace', 'water_label_ocean']) {
        final layout = styleById[id]!['layout'] as Map<String, Object?>;
        expect(layout['text-rotation-alignment'], 'viewport');
        expect(layout['text-allow-overlap'], isFalse);
        expect(layout['text-field'].toString(), contains('name:zh-Hant'));
      }
      for (final id in ['roads_labels_major', 'roads_labels_minor']) {
        final paint = styleById[id]!['paint'] as Map<String, Object?>;
        final layout = styleById[id]!['layout'] as Map<String, Object?>;
        expect(paint['text-halo-blur'], 0);
        expect(layout['text-allow-overlap'], isFalse);
        expect(layout['text-field'].toString(), contains('name:zh-Hant'));
      }

      for (final brightness in [Brightness.light, Brightness.dark]) {
        final theme = buildDeclutteredProtomapsTheme(brightness: brightness);
        final byId = {for (final l in theme.layers) l.id: l};

        expect(byId.containsKey('places_locality'), isTrue);
        expect(byId.containsKey('places_subplace'), isTrue);
        expect(byId.containsKey('roads_labels_major'), isTrue);
        expect(byId.containsKey('roads_labels_minor'), isTrue);
        expect(byId.containsKey('pois'), isFalse);

        final loc = byId['places_locality']!;
        final major = byId['roads_labels_major']!;
        final minor = byId['roads_labels_minor']!;

        expect(loc.minzoom, isNotNull);
        expect(major.minzoom, isNotNull);
        expect(minor.minzoom, isNotNull);
        expect(loc.minzoom!, lessThanOrEqualTo(major.minzoom!));
        expect(major.minzoom!, lessThan(minor.minzoom!));
        expect(minor.minzoom!, greaterThanOrEqualTo(17.0));
      }
    });

    testWidgets('Item 4: OperatorRouteBadge renders 6 distinct CustomPainter mode pictograms without operator abbreviations', (tester) async {
      final cases = <(String, String, TransitModePictogram, String)>[
        ('KMB', '60X', TransitModePictogram.doubleDeckerBus, '60X'),
        ('GMB', '43M', TransitModePictogram.minibus, '43M'),
        ('MTR', 'TWL', TransitModePictogram.mtrTrain, '荃灣綫'),
        ('AEL', 'AEL', TransitModePictogram.mtrTrain, '機場快綫'),
        ('LRT', '505', TransitModePictogram.lrt, '505'),
        ('TRAM', 'E', TransitModePictogram.tram, 'E'),
        ('FERRY', '7005', TransitModePictogram.ferry, '7005'),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: Wrap(
              children: [
                for (final c in cases)
                  OperatorRouteBadge(
                    operatorCode: c.$1,
                    routeCode: c.$2,
                    compact: true,
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      for (final c in cases) {
        expect(
          find.byKey(Key('mode_pictogram_${c.$3.name}')),
          findsWidgets,
          reason: 'Missing CustomPainter pictogram for ${c.$1} ${c.$2}',
        );
        expect(find.text(c.$4), findsOneWidget);
      }

      expect(find.text('KMB'), findsNothing);
      expect(find.text('GMB'), findsNothing);
      expect(find.text('CTB'), findsNothing);
      expect(find.text('TRAM'), findsNothing);
      expect(find.textContaining('港鐵'), findsNothing);
    });

    test('Item 5: operatorsForSearchFilter includes Airport Express (AEL) under MTR and all bus operators under BUS', () {
      expect(
        TransitRepository.operatorsForSearchFilter('MTR'),
        containsAll(['MTR', 'AEL']),
      );
      expect(
        TransitRepository.operatorsForSearchFilter('BUS'),
        containsAll(['KMB', 'LWB', 'CTB', 'NLB', 'MTR_BUS', 'LRTFeeder']),
      );
      expect(TransitRepository.operatorsForSearchFilter('GMB'), ['GMB']);
      expect(TransitRepository.operatorsForSearchFilter('LRT'), ['LRT']);
      expect(TransitRepository.operatorsForSearchFilter('TRAM'), ['TRAM']);
      expect(TransitRepository.operatorsForSearchFilter('FERRY'), ['FERRY']);
    });

    testWidgets('Item 6 (Real RouteSearchScreen): Long destination name at 390x844 has zero overflow', (tester) async {
      tester.view.physicalSize = const Size(390 * 2, 844 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final dbMgr = _FakeDbManager();
      final repo = _FakeRouteRepo(dbMgr, const [
        TransitRoute(
          routeUid: 'AEL:AEL:O:1',
          operatorCode: 'AEL',
          mode: 'rail',
          routeCode: 'AEL',
          bound: 'O',
          svcType: '1',
          isJointOp: false,
          origZh: '香港國際機場客運大樓及亞洲國際博覽館總站',
          origEn: 'Hong Kong International Airport Passenger Terminal & AsiaWorld-Expo',
          destZh: '屯門碼頭湖翠路公共交通交匯處',
          destEn: 'Tuen Mun Ferry Pier Wu Chui Road Public Transport Interchange',
          active: true,
          sourceId: 'test',
        ),
      ]);
      final etaCoord = EtaCoordinator();
      addTearDown(etaCoord.dispose);
      final updateMgr = UpdateManager(databaseManager: dbMgr);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteSearchScreen(
            databaseManager: dbMgr,
            repository: repo,
            updateManager: updateMgr,
            etaCoordinator: etaCoord,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(RouteSearchScreen), findsOneWidget);
      expect(
        find.textContaining('香港國際機場客運大樓及亞洲國際博覽館'),
        findsOneWidget,
      );
      expect(find.text('機場快綫'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Item 7 (Real JourneyPlannerScreen): English leg labels resolve to Chinese graph stop names', (tester) async {
      late Directory tempDir;
      late DatabaseManager dbMgr;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('hophk_fix4_');
        final seedPath = '${tempDir.path}/seed.db';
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
                  route_uid TEXT PRIMARY KEY, operator TEXT, mode TEXT,
                  route_code TEXT, bound TEXT, svc_type TEXT,
                  is_joint_op INT DEFAULT 0, orig_zh TEXT, orig_en TEXT,
                  dest_zh TEXT, dest_en TEXT, gtfs_id TEXT,
                  active INT DEFAULT 1, source_id TEXT
                );
              ''');
              await db.execute('''
                CREATE TABLE stop (
                  stop_uid TEXT PRIMARY KEY, operator TEXT, mode TEXT,
                  stop_code TEXT, name_zh TEXT, name_en TEXT,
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
              await db.insert('route_stop', {
                'route_uid': 'KMB:81:O:1',
                'seq': 1,
                'stop_uid': 'S1',
                'has_eta': 1,
              });
              await db.insert('stop', {
                'stop_uid': 'S1',
                'operator': 'KMB',
                'mode': 'bus',
                'stop_code': '001',
                'name_zh': '沙田市中心',
                'name_en': 'Sha Tin Central',
                'lat': 22.3820,
                'lon': 114.1880,
              });
              await db.insert('stop', {
                'stop_uid': 'S2',
                'operator': 'KMB',
                'mode': 'bus',
                'stop_code': '002',
                'name_zh': '大圍站',
                'name_en': 'Tai Wai',
                'lat': 22.3730,
                'lon': 114.1780,
              });
              await db.insert('stop', {
                'stop_uid': 'S3',
                'operator': 'KMB',
                'mode': 'bus',
                'stop_code': '003',
                'name_zh': '佐敦',
                'name_en': 'Jordan',
                'lat': 22.3049,
                'lon': 114.1716,
              });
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
      final graph = RoutingGraph(
        stops: const [
          RoutingStop(
            stopUid: 'S1',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: '001',
            nameZh: '沙田市中心',
            nameEn: 'Sha Tin Central',
            lat: 22.3820,
            lon: 114.1880,
          ),
          RoutingStop(
            stopUid: 'S2',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: '002',
            nameZh: '大圍站',
            nameEn: 'Tai Wai',
            lat: 22.3730,
            lon: 114.1780,
          ),
          RoutingStop(
            stopUid: 'S3',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: '003',
            nameZh: '佐敦',
            nameEn: 'Jordan',
            lat: 22.3049,
            lon: 114.1716,
          ),
        ],
        routes: const [],
        routeStops: const [],
      );

      // Deliberately populate ALL legs with English labels to prove _zhStopLabel resolves nameZh.
      const itinerary = JourneyItinerary(
        legs: [
          WalkLeg(
            fromId: 'ORIG_EN',
            fromLabel: 'English Walk Origin',
            toId: 'S1',
            toLabel: 'Sha Tin Central',
            distanceMeters: 180,
            durationSec: 150,
            distanceSource: WalkDistanceSource.estimated,
          ),
          TransitLeg(
            routeUid: 'KMB:81:O:1',
            operatorCode: 'KMB',
            mode: 'bus',
            routeCode: '81',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'S1',
            fromStopName: 'Sha Tin Central',
            fromSeq: 1,
            toStopUid: 'S2',
            toStopName: 'Tai Wai',
            toSeq: 2,
            waitSec: 180,
            inVehicleSec: 600,
            fareCents: 680,
            fareKnown: true,
            headwaySec: 600,
          ),
          TransitLeg(
            routeUid: 'KMB:81A:O:1',
            operatorCode: 'KMB',
            mode: 'bus',
            routeCode: '81A',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'S2',
            fromStopName: 'Tai Wai',
            fromSeq: 1,
            toStopUid: 'S3',
            toStopName: 'Jordan',
            toSeq: 2,
            waitSec: 240,
            inVehicleSec: 900,
            fareCents: 990,
            fareKnown: true,
            headwaySec: 600,
          ),
        ],
        totalTimeSec: 2070,
        totalWalkMeters: 180,
        totalWalkSec: 150,
        totalFareCents: 1670,
        transfers: 1,
        signature: 'fix4_zh_test',
      );
      const result = RoutingResult(
        itineraries: [itinerary],
        stats: RoutingStats(
          elapsedMicros: 400,
          expandedStates: 2,
          prunedSchedule: 0,
          prunedBacktrack: 0,
          prunedDominance: 0,
          walkCacheHits: 0,
          walkCacheMisses: 0,
          candidatesBeforePareto: 1,
        ),
      );

      final etaCoord = EtaCoordinator();
      addTearDown(etaCoord.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dbMgr,
            repository: repo,
            etaCoordinator: etaCoord,
            initialGraph: graph,
            initialDepartureTime: DateTime(2026, 12, 28, 10, 0),
            initialResult: result,
            enableEtaEnrichment: false,
            autoRefreshInterval: Duration.zero,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ItineraryCard), findsOneWidget);
      // Chinese walk/transfer stop names MUST appear.
      expect(find.textContaining('沙田市中心'), findsWidgets);
      expect(find.textContaining('大圍站'), findsWidgets);
      expect(find.textContaining('佐敦'), findsWidgets);
      // English walk/stop labels MUST NOT reach the rendered timeline.
      expect(find.textContaining('Sha Tin Central'), findsNothing);
      expect(find.textContaining('Tai Wai'), findsNothing);
      expect(find.textContaining('Jordan'), findsNothing);
    });
  });
}

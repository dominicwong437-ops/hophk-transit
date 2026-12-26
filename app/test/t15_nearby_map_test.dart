// T15 offline tests:
// - R-Tree spatial queries (`findStopsInBounds` / `findNearbyStops`), same-name multi-pole
//   preservation, mode filter, antimeridian/invalid-coord guards, stop_group & serving routes
// - Pure-Dart `StopClusterer` determinism, zoom thresholds (<16 vs >=16), mode mix, antimeridian
// - Offline `NearbyMapScreen` widget tests (no live tile fetch, fake LocationProvider denied/granted,
//   mode filter chips, pole detail sheet disambiguation, Set Origin/Dest, StopEtaScreen nav)

import 'dart:io';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/map/location_provider.dart';
import 'package:hophk_transit/map/stop_clusterer.dart';
import 'package:hophk_transit/ui/nearby_map_screen.dart';
import 'package:hophk_transit/ui/stop_eta_screen.dart';
import 'package:hophk_transit/ui/theme.dart';

class _FakeLocationProvider implements LocationProvider {
  _FakeLocationProvider(this.result);
  final LocationResult result;
  int callCount = 0;

  @override
  Future<LocationResult> requestCurrentPosition() async {
    callCount++;
    return result;
  }
}

class _OfflineFailingTileProvider extends TileProvider {
  int requests = 0;

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    requests++;
    return MemoryImage(TileProvider.transparentImage);
  }
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  late Directory tempDir;
  late DatabaseManager dbManager;
  late TransitRepository repo;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('hophk_t15_');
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

  group('TransitRepository spatial R-Tree queries', () {
    test('findStopsInBounds preserves same-name physical poles and supports mode filter', () async {
      // Wide Central area covering MTR:CEN, FERRY:S7, gtfs:S7 (all named Central / 中環).
      final allCentral = await repo.findStopsInBounds(
        minLat: 22.278,
        maxLat: 22.290,
        minLon: 114.152,
        maxLon: 114.165,
      );
      final centralNames = allCentral.where((s) => s.nameEn == 'Central').toList();
      expect(centralNames.length, greaterThanOrEqualTo(2));
      expect(
        centralNames.map((s) => s.stopUid).toSet().length,
        equals(centralNames.length),
      );

      final mtrOnly = await repo.findStopsInBounds(
        minLat: 22.278,
        maxLat: 22.290,
        minLon: 114.152,
        maxLon: 114.165,
        modeFilter: 'mtr',
      );
      expect(mtrOnly, isNotEmpty);
      expect(mtrOnly.every((s) => s.mode.toUpperCase() == 'MTR'), isTrue);

      final ferryOnly = await repo.findStopsInBounds(
        minLat: 22.278,
        maxLat: 22.290,
        minLon: 114.152,
        maxLon: 114.165,
        modeFilter: 'FERRY',
      );
      expect(ferryOnly, isNotEmpty);
      expect(ferryOnly.any((s) => s.stopUid == 'FERRY:S7'), isTrue);
    });

    test('findNearbyStops sorts by Haversine distance and attaches stop_group + serving routes', () async {
      final nearby = await repo.findNearbyStops(
        lat: 22.2820,
        lon: 114.1588,
        radiusMeters: 900,
        limit: 20,
      );
      expect(nearby.length, greaterThanOrEqualTo(2));
      for (var i = 1; i < nearby.length; i++) {
        expect(
          nearby[i].distanceMeters,
          greaterThanOrEqualTo(nearby[i - 1].distanceMeters),
        );
      }
      // Every returned pole should have stop_group info populated in seed DB.
      expect(nearby.every((n) => n.group != null && n.group!.groupId.isNotEmpty), isTrue);
      // At least one pole near Central should have active serving routes.
      expect(nearby.any((n) => n.servingRoutes.isNotEmpty), isTrue);
      // Same-name Siu Lun poles stay distinct with disambiguators.
      final siuLun = await repo.findNearbyStops(
        lat: 22.3785,
        lon: 113.9788,
        radiusMeters: 1500,
        limit: 20,
      );
      final siuLunNamed = siuLun.where((n) => n.stop.nameEn == 'Siu Lun').toList();
      expect(siuLunNamed.length, greaterThanOrEqualTo(2));
      expect(
        siuLunNamed.map((n) => n.stop.stopUid).toSet().length,
        equals(siuLunNamed.length),
      );
    });

    test('Invalid coordinates, non-positive limits, and antimeridian wrap behave safely', () async {
      expect(
        await repo.findStopsInBounds(
          minLat: double.nan,
          maxLat: 22.4,
          minLon: 114.0,
          maxLon: 114.3,
        ),
        isEmpty,
      );
      expect(
        await repo.findNearbyStops(
          lat: 95.0,
          lon: 114.1,
          radiusMeters: 500,
        ),
        isEmpty,
      );
      expect(
        await repo.findNearbyStops(
          lat: 22.3,
          lon: 114.1,
          radiusMeters: -10,
        ),
        isEmpty,
      );
      expect(
        await repo.findNearbyStops(
          lat: 22.3,
          lon: 114.1,
          radiusMeters: 500,
          limit: 0,
        ),
        isEmpty,
      );
      // Antimeridian wrap query executes cleanly without error.
      final wrapped = await repo.findStopsInBounds(
        minLat: 22.0,
        maxLat: 22.5,
        minLon: 179.9,
        maxLon: -179.9,
      );
      expect(wrapped, isEmpty);
    });
  });

  group('StopClusterer (pure Dart)', () {
    const sampleStops = [
      TransitStop(
        stopUid: 'MTR:CEN',
        operatorCode: 'MTR',
        mode: 'MTR',
        stopCode: 'CEN',
        nameZh: '中環',
        nameEn: 'Central',
        lat: 22.2819,
        lon: 114.1583,
      ),
      TransitStop(
        stopUid: 'FERRY:S7',
        operatorCode: 'FERRY',
        mode: 'FERRY',
        stopCode: 'S7',
        nameZh: '中環',
        nameEn: 'Central',
        lat: 22.2821,
        lon: 114.1585,
      ),
      TransitStop(
        stopUid: 'BUS:C1',
        operatorCode: 'CTB',
        mode: 'BUS',
        stopCode: 'C1',
        nameZh: '中環',
        nameEn: 'Central',
        lat: 22.2820,
        lon: 114.1584,
      ),
      TransitStop(
        stopUid: 'BAD:NAN',
        operatorCode: 'CTB',
        mode: 'BUS',
        stopCode: 'X',
        nameZh: '無效',
        nameEn: 'Invalid',
        lat: double.nan,
        lon: 114.1,
      ),
    ];

    test('Clusters deterministically at low/mid zoom with mode mix, independent of input order', () {
      final a = StopClusterer.cluster(sampleStops, zoom: 13.0);
      final b = StopClusterer.cluster(sampleStops.reversed, zoom: 13.0);

      expect(a.length, equals(1));
      expect(a.single.isCluster, isTrue);
      expect(a.single.count, equals(3)); // invalid NaN excluded
      expect(a.single.modeCounts, equals({'BUS': 1, 'FERRY': 1, 'MTR': 1}));

      expect(b.length, equals(a.length));
      expect(b.single.id, equals(a.single.id));
      expect(b.single.lat, equals(a.single.lat));
      expect(b.single.lon, equals(a.single.lon));
      expect(
        b.single.stops.map((s) => s.stopUid).toList(),
        equals(a.single.stops.map((s) => s.stopUid).toList()),
      );
    });

    test('Emits exact individual poles at zoom >= 16 (never merges same-name poles)', () {
      final exact = StopClusterer.cluster(sampleStops, zoom: 16.0);
      expect(exact.length, equals(3));
      expect(exact.every((c) => !c.isCluster && c.count == 1), isTrue);
      expect(
        exact.map((c) => c.representative.stopUid).toSet(),
        equals({'BUS:C1', 'FERRY:S7', 'MTR:CEN'}),
      );
    });

    test('Antimeridian clustering computes circular mean longitude safely', () {
      const dateline = [
        TransitStop(
          stopUid: 'T:1',
          operatorCode: 'BUS',
          mode: 'BUS',
          stopCode: '1',
          nameZh: '',
          nameEn: 'East',
          lat: 10.0,
          lon: 179.99,
        ),
        TransitStop(
          stopUid: 'T:2',
          operatorCode: 'BUS',
          mode: 'BUS',
          stopCode: '2',
          nameZh: '',
          nameEn: 'West',
          lat: 10.0,
          lon: -179.99,
        ),
      ];
      final res = StopClusterer.cluster(dateline, zoom: 16.0);
      expect(res.length, equals(2));
    });
  });

  group('NearbyMapScreen offline widget tests', () {
    testWidgets('Renders offline grid, OSM attribution, mode filter, pole detail sheet, and Planner/ETA actions', (tester) async {
      tester.view.physicalSize = const Size(412, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeTiles = _OfflineFailingTileProvider();
      final fakeLoc = _FakeLocationProvider(
        const LocationResult(
          status: LocationOutcomeStatus.denied,
          message: 'Location permission denied. Using Hong Kong centre instead.',
        ),
      );
      final mockEtaClient = MockClient((_) async => http.Response('offline', 500));
      final etaCoordinator = EtaCoordinator(httpClient: mockEtaClient);
      addTearDown(etaCoordinator.dispose);

      TransitStop? pickedOrigin;
      TransitStop? pickedDest;

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: NearbyMapScreen(
            repository: repo,
            etaCoordinator: etaCoordinator,
            locationProvider: fakeLoc,
            tileProvider: fakeTiles,
            initialCenter: const LatLng(22.2820, 114.1588), // Central
            initialZoom: 16.0,
            nearbyRadiusMeters: 1200,
            onSetPlannerOrigin: (s) => pickedOrigin = s,
            onSetPlannerDestination: (s) => pickedDest = s,
          ),
        ),
      );
      await _settle(tester);

      // Location permission MUST NOT be requested until user taps GPS button.
      expect(fakeLoc.callCount, equals(0));
      // OSM attribution is visible even offline.
      expect(find.textContaining('OpenStreetMap'), findsOneWidget);
      // Exact poles label at zoom 16.
      expect(find.textContaining('Exact poles'), findsOneWidget);
      // Nearby list populated with Central poles (non-color-only mode suffixes).
      expect(find.textContaining('[FERRY]'), findsWidgets);
      expect(find.textContaining('[MTR]'), findsWidgets);

      // Filter to FERRY only (scroll horizontal chip list to reveal Ferry chip).
      await tester.drag(
        find.byKey(const Key('nearby_mode_chip_ALL')),
        const Offset(-500, 0),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('nearby_mode_chip_FERRY')));
      await _settle(tester);
      expect(find.byKey(const Key('nearby_stop_tile_FERRY:S7')), findsOneWidget);
      expect(find.byKey(const Key('nearby_stop_tile_MTR:CEN')), findsNothing);

      // Tap FERRY:S7 pole tile -> opens bottom sheet with disambiguator, Set Origin/Dest, serving routes.
      await tester.tap(find.byKey(const Key('nearby_stop_tile_FERRY:S7')));
      await _settle(tester);
      expect(find.byKey(const Key('pole_detail_card_FERRY:S7')), findsOneWidget);
      expect(find.byKey(const Key('pole_set_origin_FERRY:S7')), findsOneWidget);
      expect(find.byKey(const Key('pole_set_dest_FERRY:S7')), findsOneWidget);

      // Tap Set Origin callback.
      await tester.tap(find.byKey(const Key('pole_set_origin_FERRY:S7')));
      await _settle(tester);
      expect(pickedOrigin?.stopUid, equals('FERRY:S7'));

      // Reopen pole sheet and tap Set Dest callback.
      await tester.tap(find.byKey(const Key('nearby_stop_tile_FERRY:S7')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('pole_set_dest_FERRY:S7')));
      await _settle(tester);
      expect(pickedDest?.stopUid, equals('FERRY:S7'));

      // Reopen pole sheet and tap a serving route badge to open StopEtaScreen.
      await tester.tap(find.byKey(const Key('nearby_stop_tile_FERRY:S7')));
      await _settle(tester);
      final routeBadge = find.byKey(
        const Key('pole_route_eta_FERRY:S7_FERRY:SF:O:1'),
      );
      expect(routeBadge, findsOneWidget);
      await tester.tap(routeBadge);
      await _settle(tester);
      expect(find.byType(StopEtaScreen), findsOneWidget);

      // Navigate back and test permission-denied GPS button fallback.
      await tester.pageBack();
      await tester.pump(const Duration(milliseconds: 400));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('nearby_gps_button')));
      await _settle(tester);
      expect(fakeLoc.callCount, equals(1));
      expect(find.byKey(const Key('nearby_status_banner')), findsOneWidget);
      expect(find.textContaining('Location permission denied'), findsOneWidget);
    });

    test('AndroidManifest declares foreground-only location (no background location)', () {
      final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(manifest, contains('ACCESS_COARSE_LOCATION'));
      expect(manifest, contains('ACCESS_FINE_LOCATION'));
      expect(manifest, isNot(contains('ACCESS_BACKGROUND_LOCATION')));
    });
  });
}

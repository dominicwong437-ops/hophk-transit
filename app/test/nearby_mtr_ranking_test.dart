import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<DatabaseManager> _buildFixtureManager({
  required Directory dir,
  required int busPoleCount,
  required double centerLat,
  required double centerLon,
  required String mtrStopUid,
  required String mtrStopCode,
  required String mtrNameZh,
  required String mtrNameEn,
  required String mtrRouteCode,
  required double mtrOffsetMetersNorth,
  bool sharePhysicalGroupWithNearestBus = false,
  bool includeLrtAt250m = false,
}) async {
  final dbPath = '${dir.path}/nearby_mtr_fixture.db';
  File('assets/seed/hophk_seed.db').copySync(dbPath);
  final db = await databaseFactoryFfi.openDatabase(dbPath);
  final maxRows =
      await db.rawQuery('SELECT COALESCE(MAX(rowid), 0) AS m FROM stop_rowid_map;');
  var rowid = ((maxRows.first['m'] as int?) ?? 0) + 1;

  final batch = db.batch();

  // Add MTR station ~150m north of center.
  final mtrLat = centerLat + (mtrOffsetMetersNorth / 111320.0);
  final mtrLon = centerLon;
  final mtrGroupId = 'grp_test_mtr_$mtrStopCode';
  batch.insert('stop', {
    'stop_uid': mtrStopUid,
    'operator': 'MTR',
    'mode': 'MTR',
    'stop_code': mtrStopCode,
    'name_zh': mtrNameZh,
    'name_en': mtrNameEn,
    'lat': mtrLat,
    'lon': mtrLon,
    'active': 1,
    'coord_source': 'test_fixture',
  });
  batch.insert('stop_rowid_map', {'rowid': rowid, 'stop_uid': mtrStopUid});
  batch.rawInsert(
    'INSERT INTO stop_rtree (id, min_lat, max_lat, min_lon, max_lon) VALUES (?, ?, ?, ?, ?);',
    [rowid, mtrLat, mtrLat, mtrLon, mtrLon],
  );
  rowid++;

  batch.insert('stop_group', {
    'group_id': mtrGroupId,
    'group_type': 'station',
    'name_zh': mtrNameZh,
    'name_en': mtrNameEn,
    'disambiguator_zh': '',
    'disambiguator_en': '',
    'method': 'test',
  });
  batch.insert('physical_stop_group', {
    'group_id': mtrGroupId,
    'stop_uid': mtrStopUid,
  });

  // Add both bounds of the MTR line (e.g. TML O/I).
  for (final bound in ['O', 'I']) {
    final routeUid = 'MTR:$mtrRouteCode:$bound:1';
    batch.insert('route', {
      'route_uid': routeUid,
      'operator': 'MTR',
      'mode': 'MTR',
      'route_code': mtrRouteCode,
      'bound': bound,
      'svc_type': '1',
      'is_joint_op': 0,
      'orig_zh': mtrNameZh,
      'orig_en': mtrNameEn,
      'dest_zh': bound == 'O' ? '烏溪沙' : '屯門',
      'dest_en': bound == 'O' ? 'Wu Kai Sha' : 'Tuen Mun',
      'active': 1,
    });
    batch.insert('route_stop', {
      'route_uid': routeUid,
      'seq': 1,
      'stop_uid': mtrStopUid,
      'has_eta': 1,
    });
  }

  // Optional LRT station ~250m east (outside top-N bus groups).
  if (includeLrtAt250m) {
    final lrtLat = centerLat;
    final lrtLon = centerLon + (250.0 / 103000.0);
    const lrtUid = 'LRT:TEST_295';
    batch.insert('stop', {
      'stop_uid': lrtUid,
      'operator': 'LRT',
      'mode': 'LRT',
      'stop_code': '295',
      'name_zh': '屯門',
      'name_en': 'Tuen Mun LRT',
      'lat': lrtLat,
      'lon': lrtLon,
      'active': 1,
      'coord_source': 'test_fixture',
    });
    batch.insert('stop_rowid_map', {'rowid': rowid, 'stop_uid': lrtUid});
    batch.rawInsert(
      'INSERT INTO stop_rtree (id, min_lat, max_lat, min_lon, max_lon) VALUES (?, ?, ?, ?, ?);',
      [rowid, lrtLat, lrtLat, lrtLon, lrtLon],
    );
    rowid++;
  }

  // Add [busPoleCount] distinct bus poles nearer than the MTR station (10m..120m).
  for (var i = 0; i < busPoleCount; i++) {
    final distM = 10.0 + (i * (110.0 / busPoleCount));
    final busLat = centerLat + (distM / 111320.0);
    // Spread longitude so distinct groups remain >50m apart when ungrouped.
    final busLon = centerLon + ((i % 10) * 0.0006) - 0.0027;
    final busUid = 'KMB:FIX_${i.toString().padLeft(3, '0')}';
    final routeUid = 'KMB:B${i + 1}:O:1';

    batch.insert('stop', {
      'stop_uid': busUid,
      'operator': 'KMB/LWB',
      'mode': 'BUS',
      'stop_code': 'B$i',
      'name_zh': '測試巴士站 $i',
      'name_en': 'Fixture Bus Stop $i',
      'lat': busLat,
      'lon': busLon,
      'active': 1,
      'coord_source': 'test_fixture',
    });
    batch.insert('stop_rowid_map', {'rowid': rowid, 'stop_uid': busUid});
    batch.rawInsert(
      'INSERT INTO stop_rtree (id, min_lat, max_lat, min_lon, max_lon) VALUES (?, ?, ?, ?, ?);',
      [rowid, busLat, busLat, busLon, busLon],
    );
    rowid++;

    if (sharePhysicalGroupWithNearestBus && i == 0) {
      batch.insert('physical_stop_group', {
        'group_id': mtrGroupId,
        'stop_uid': busUid,
      });
    } else {
      final busGroupId = 'grp_test_bus_${i.toString().padLeft(3, '0')}';
      batch.insert('stop_group', {
        'group_id': busGroupId,
        'group_type': 'bus_stop',
        'name_zh': '測試巴士站 $i',
        'name_en': 'Fixture Bus Stop $i',
        'disambiguator_zh': '',
        'disambiguator_en': '',
        'method': 'test',
      });
      batch.insert('physical_stop_group', {
        'group_id': busGroupId,
        'stop_uid': busUid,
      });
    }

    batch.insert('route', {
      'route_uid': routeUid,
      'operator': 'KMB/LWB',
      'mode': 'BUS',
      'route_code': 'B${i + 1}',
      'bound': 'O',
      'svc_type': '1',
      'is_joint_op': 0,
      'orig_zh': '屯門',
      'orig_en': 'Tuen Mun',
      'dest_zh': '荃灣',
      'dest_en': 'Tsuen Wan',
      'active': 1,
    });
    batch.insert('route_stop', {
      'route_uid': routeUid,
      'seq': 1,
      'stop_uid': busUid,
      'has_eta': 1,
    });
  }

  await batch.commit(noResult: true);
  await db.close();

  final bytes = File(dbPath).readAsBytesSync();
  final mgr = DatabaseManager(
    dbFactory: databaseFactoryFfi,
    rootDirectory: Directory('${dir.path}/app'),
    seedBytesLoader: () async => bytes,
  );
  await mgr.initialize();
  return mgr;
}

void main() {
  sqfliteFfiInit();

  test(
    'Fixture interchange: 30 bus poles nearer than MTR at 150m still returns MTR row in nearby departures',
    () async {
      final dir = Directory.systemTemp.createTempSync('hophk_nearby_mtr_30_');
      const centerLat = 22.4500;
      const centerLon = 114.0500;
      final mgr = await _buildFixtureManager(
        dir: dir,
        busPoleCount: 30,
        centerLat: centerLat,
        centerLon: centerLon,
        mtrStopUid: 'MTR:FIX_CEN',
        mtrStopCode: 'FCN',
        mtrNameZh: '測試港鐵站',
        mtrNameEn: 'Fixture MTR Station',
        mtrRouteCode: 'FTW',
        mtrOffsetMetersNorth: 150.0,
        includeLrtAt250m: true,
      );
      try {
        final repo = TransitRepository(mgr);
        // Even with limit: 5 (well below 30 bus poles), MTR and LRT MUST be guaranteed.
        final nearby = await repo.findNearbyStops(
          lat: centerLat,
          lon: centerLon,
          radiusMeters: 600,
          limit: 5,
          includeRoutes: true,
        );
        expect(nearby.any((s) => s.stop.stopUid == 'MTR:FIX_CEN'), isTrue);
        expect(nearby.any((s) => s.stop.stopUid == 'LRT:TEST_295'), isTrue);
        final mtrInfo = nearby.firstWhere((s) => s.stop.stopUid == 'MTR:FIX_CEN');
        expect(mtrInfo.servingRoutes.any((r) => r.routeCode == 'FTW'), isTrue);
      } finally {
        await mgr.close();
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    },
  );

  testWidgets(
    'Tuen Mun live-shape regression: centre offset 150m from MTR:TUM shows TML row in HomeMapFirstScreen',
    (tester) async {
      late Directory dir;
      late DatabaseManager mgr;
      const centerLat = 22.3939;
      const centerLon = 113.9731;
      await tester.runAsync(() async {
        dir = Directory.systemTemp.createTempSync('hophk_nearby_tum_');
        mgr = await _buildFixtureManager(
          dir: dir,
          busPoleCount: 35,
          centerLat: centerLat,
          centerLon: centerLon,
          mtrStopUid: 'MTR:TUM',
          mtrStopCode: 'TUM',
          mtrNameZh: '屯門',
          mtrNameEn: 'Tuen Mun',
          mtrRouteCode: 'TML',
          mtrOffsetMetersNorth: 150.0,
          sharePhysicalGroupWithNearestBus: true,
        );
      });
      addTearDown(() async {
        await mgr.close();
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });

      final repo = TransitRepository(mgr);
      // Verify repository level directly first.
      final nearby = await tester.runAsync(
        () => repo.findNearbyStops(
          lat: centerLat,
          lon: centerLon,
          radiusMeters: 600,
          limit: 30,
          includeRoutes: true,
        ),
      );
      expect(nearby, isNotNull);
      expect(nearby!.any((s) => s.stop.stopUid == 'MTR:TUM'), isTrue);
      final tum = nearby.firstWhere((s) => s.stop.stopUid == 'MTR:TUM');
      expect(tum.servingRoutes.any((r) => r.routeCode == 'TML'), isTrue);

      final prevCenter = HomeMapFirstScreen.lastViewedCenter;
      HomeMapFirstScreen.lastViewedCenter = const LatLng(centerLat, centerLon);
      addTearDown(() => HomeMapFirstScreen.lastViewedCenter = prevCenter);

      await tester.pumpWidget(
        MaterialApp(
          home: HomeMapFirstScreen(
            repository: repo,
            etaCoordinator: EtaCoordinator(),
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenOfflineMap: () {},
          ),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 500)));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.textContaining('屯馬綫'),
        150,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('屯馬綫'), findsWidgets);
    },
  );
}

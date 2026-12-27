import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/journey_router.dart';
import 'package:hophk_transit/routing/routing_graph.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/sqlite_routing_loader.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<Database> _openMinimalDb({required bool includeSchedOffset}) async {
  final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
  await db.execute('''
    CREATE TABLE stop (
      stop_uid TEXT PRIMARY KEY,
      operator TEXT, mode TEXT, stop_code TEXT,
      name_zh TEXT, name_en TEXT,
      lat REAL, lon REAL, active INTEGER, coord_source TEXT
    )
  ''');
  await db.execute('''
    CREATE TABLE route (
      route_uid TEXT PRIMARY KEY,
      operator TEXT, mode TEXT, route_code TEXT, bound TEXT, svc_type TEXT,
      is_joint_op INTEGER, orig_zh TEXT, orig_en TEXT, dest_zh TEXT, dest_en TEXT,
      active INTEGER, bbi_scheme_id TEXT
    )
  ''');
  await db.execute(
    includeSchedOffset
        ? '''
          CREATE TABLE route_stop (
            route_uid TEXT, seq INTEGER, stop_uid TEXT, has_eta INTEGER,
            sched_offset_sec INTEGER, PRIMARY KEY (route_uid, seq)
          )
        '''
        : '''
          CREATE TABLE route_stop (
            route_uid TEXT, seq INTEGER, stop_uid TEXT, has_eta INTEGER,
            PRIMARY KEY (route_uid, seq)
          )
        ''',
  );
  await db.execute('CREATE TABLE physical_stop_group (group_id TEXT, stop_uid TEXT)');
  await db.execute('''
    CREATE TABLE fare_stage (
      route_uid TEXT, from_seq INTEGER, to_seq INTEGER, day_type TEXT,
      fare_full_cents INTEGER, fare_half_cents INTEGER,
      concession_eligible INTEGER, bbi_group TEXT
    )
  ''');
  await db.execute('''
    CREATE TABLE fare_matrix (
      from_stop_uid TEXT, to_stop_uid TEXT, fare_type TEXT,
      cents INTEGER, operator TEXT, route_uid TEXT
    )
  ''');
  await db.execute('''
    CREATE TABLE service_calendar (
      route_uid TEXT, service_id TEXT,
      mon INTEGER, tue INTEGER, wed INTEGER, thu INTEGER, fri INTEGER, sat INTEGER, sun INTEGER, ph INTEGER,
      start_date TEXT, end_date TEXT, special_tag TEXT
    )
  ''');
  await db.execute('CREATE TABLE calendar_date (service_id TEXT, date TEXT, exception_type INTEGER)');
  await db.execute('''
    CREATE TABLE frequency (
      route_uid TEXT, service_id TEXT, start_time TEXT, end_time TEXT, headway_sec INTEGER
    )
  ''');
  await db.execute('CREATE TABLE first_last (route_uid TEXT, day_type TEXT, first_time TEXT, last_time TEXT)');

  await db.insert('stop', {
    'stop_uid': 'FERRY:CEN5',
    'operator': 'FERRY',
    'mode': 'FERRY',
    'stop_code': 'CEN5',
    'name_zh': '中環5號碼頭',
    'name_en': 'Central Pier No. 5',
    'lat': 22.2869,
    'lon': 114.1592,
    'active': 1,
    'coord_source': 'td_gtfs',
  });
  await db.insert('stop', {
    'stop_uid': 'FERRY:CCW',
    'operator': 'FERRY',
    'mode': 'FERRY',
    'stop_code': 'CCW',
    'name_zh': '長洲碼頭',
    'name_en': 'Cheung Chau Pier',
    'lat': 22.2089,
    'lon': 114.0282,
    'active': 1,
    'coord_source': 'td_gtfs',
  });
  await db.insert('route', {
    'route_uid': 'FERRY:7005:O:1',
    'operator': 'FERRY',
    'mode': 'FERRY',
    'route_code': '7005',
    'bound': 'O',
    'svc_type': '1',
    'is_joint_op': 0,
    'orig_zh': '中環',
    'orig_en': 'Central',
    'dest_zh': '長洲',
    'dest_en': 'Cheung Chau',
    'active': 1,
    'bbi_scheme_id': null,
  });
  await db.insert('route_stop', {
    'route_uid': 'FERRY:7005:O:1',
    'seq': 1,
    'stop_uid': 'FERRY:CEN5',
    'has_eta': 0,
    if (includeSchedOffset) 'sched_offset_sec': 0,
  });
  await db.insert('route_stop', {
    'route_uid': 'FERRY:7005:O:1',
    'seq': 2,
    'stop_uid': 'FERRY:CCW',
    'has_eta': 0,
    if (includeSchedOffset) 'sched_offset_sec': 3300,
  });
  await db.insert('fare_stage', {
    'route_uid': 'FERRY:7005:O:1',
    'from_seq': 1,
    'to_seq': 2,
    'day_type': 'ALL',
    'fare_full_cents': 1480,
  });
  await db.insert('first_last', {
    'route_uid': 'FERRY:7005:O:1',
    'day_type': 'WEEKDAY',
    'first_time': '06:00:00',
    'last_time': '23:30:00',
  });
  return db;
}

void main() {
  sqfliteFfiInit();

  test('loader supports v3 sched_offset_sec and v2 LKG without column', () async {
    final v3 = await _openMinimalDb(includeSchedOffset: true);
    final g3 = await loadRoutingGraphFromDb(v3);
    final rs3 = g3.routeStopsByRoute['FERRY:7005:O:1']!;
    expect(rs3.map((r) => r.schedOffsetSec).toList(), [0, 3300]);
    await v3.close();

    final v2 = await _openMinimalDb(includeSchedOffset: false);
    final g2 = await loadRoutingGraphFromDb(v2);
    final rs2 = g2.routeStopsByRoute['FERRY:7005:O:1']!;
    expect(rs2.map((r) => r.schedOffsetSec).toList(), [null, null]);
    await v2.close();
  });

  test('router uses schedOffsetSec diff and falls back to 5.8 m/s when null', () {
    final origin = VenueAnchor.centroid(
      id: 'CEN5',
      nameEn: 'Central Pier No. 5',
      lat: 22.2869,
      lon: 114.1592,
    );
    final dest = VenueAnchor.centroid(
      id: 'CCW',
      nameEn: 'Cheung Chau Pier',
      lat: 22.2089,
      lon: 114.0282,
    );
    final stops = [
      const RoutingStop(
        stopUid: 'FERRY:CEN5',
        operatorCode: 'FERRY',
        mode: 'FERRY',
        stopCode: 'CEN5',
        nameZh: '中環5號碼頭',
        nameEn: 'Central Pier No. 5',
        lat: 22.2869,
        lon: 114.1592,
      ),
      const RoutingStop(
        stopUid: 'FERRY:CCW',
        operatorCode: 'FERRY',
        mode: 'FERRY',
        stopCode: 'CCW',
        nameZh: '長洲碼頭',
        nameEn: 'Cheung Chau Pier',
        lat: 22.2089,
        lon: 114.0282,
      ),
    ];
    final routes = [
      const RoutingRoute(
        routeUid: 'FERRY:7005:O:1',
        operatorCode: 'FERRY',
        mode: 'FERRY',
        routeCode: '7005',
        bound: 'O',
        svcType: '1',
        origZh: '中環',
        origEn: 'Central',
        destZh: '長洲',
        destEn: 'Cheung Chau',
      ),
    ];

    final gSched = RoutingGraph(
      stops: stops,
      routes: routes,
      routeStops: const [
        RoutingRouteStop(routeUid: 'FERRY:7005:O:1', seq: 1, stopUid: 'FERRY:CEN5', schedOffsetSec: 0),
        RoutingRouteStop(routeUid: 'FERRY:7005:O:1', seq: 2, stopUid: 'FERRY:CCW', schedOffsetSec: 3300),
      ],
    );
    final resSched = JourneyRouter(gSched).plan(RoutingQuery(
      origin: origin,
      destination: dest,
      departureTime: DateTime(2026, 12, 28, 10, 0),
    ));
    expect(resSched.itineraries, isNotEmpty);
    final legSched = resSched.itineraries.first.legs.whereType<TransitLeg>().first;
    expect(legSched.inVehicleSec, 3300);

    final gFallback = RoutingGraph(
      stops: stops,
      routes: routes,
      routeStops: const [
        RoutingRouteStop(routeUid: 'FERRY:7005:O:1', seq: 1, stopUid: 'FERRY:CEN5'),
        RoutingRouteStop(routeUid: 'FERRY:7005:O:1', seq: 2, stopUid: 'FERRY:CCW'),
      ],
    );
    final resFb = JourneyRouter(gFallback).plan(RoutingQuery(
      origin: origin,
      destination: dest,
      departureTime: DateTime(2026, 12, 28, 10, 0),
    ));
    expect(resFb.itineraries, isNotEmpty);
    final legFb = resFb.itineraries.first.legs.whereType<TransitLeg>().first;
    // Speed-based fallback (~16km / 5.8 m/s ≈ 2760s) must differ from scheduled 3300s
    expect(legFb.inVehicleSec, isNot(3300));
    expect(legFb.inVehicleSec, greaterThan(2000));
  });
}

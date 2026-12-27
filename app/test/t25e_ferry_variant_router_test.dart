import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/journey_router.dart';
import 'package:hophk_transit/routing/routing_graph.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/sqlite_routing_loader.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<Database> _openDb({required bool includeFerryVariant}) async {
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
  await db.execute('''
    CREATE TABLE route_stop (
      route_uid TEXT, seq INTEGER, stop_uid TEXT, has_eta INTEGER,
      sched_offset_sec INTEGER, PRIMARY KEY (route_uid, seq)
    )
  ''');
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
  if (includeFerryVariant) {
    await db.execute('''
      CREATE TABLE ferry_variant (
        route_code TEXT, bound TEXT, from_stop_code TEXT, to_stop_code TEXT,
        variant_code TEXT, fare_class TEXT, day_type TEXT,
        fare_full_cents INTEGER, fare_half_cents INTEGER, concession_eligible INTEGER,
        duration_min_sec INTEGER, duration_max_sec INTEGER, headway_min_sec INTEGER,
        first_time TEXT, last_time TEXT, notes TEXT
      )
    ''');
    await db.insert('ferry_variant', {
      'route_code': '7005', 'bound': 'O', 'from_stop_code': '101102', 'to_stop_code': '101101',
      'variant_code': 'ORD', 'fare_class': 'STD', 'day_type': 'WEEKDAY',
      'fare_full_cents': 1670, 'fare_half_cents': 830, 'concession_eligible': 1,
      'duration_min_sec': 3300, 'duration_max_sec': 3600,
      'first_time': '06:10:00', 'last_time': '23:30:00',
    });
    await db.insert('ferry_variant', {
      'route_code': '7005', 'bound': 'O', 'from_stop_code': '101102', 'to_stop_code': '101101',
      'variant_code': 'ORD', 'fare_class': 'DELUXE', 'day_type': 'WEEKDAY',
      'fare_full_cents': 2610, 'fare_half_cents': 1300, 'concession_eligible': 0,
      'duration_min_sec': 3300, 'duration_max_sec': 3600,
      'first_time': '06:10:00', 'last_time': '23:30:00',
    });
    await db.insert('ferry_variant', {
      'route_code': '7005', 'bound': 'O', 'from_stop_code': '101102', 'to_stop_code': '101101',
      'variant_code': 'FAST', 'fare_class': 'STD', 'day_type': 'WEEKDAY',
      'fare_full_cents': 3290, 'fare_half_cents': 1640, 'concession_eligible': 1,
      'duration_min_sec': 2100, 'duration_max_sec': 2400,
      'first_time': '01:30:00', 'last_time': '24:30:00',
    });
  }

  await db.insert('stop', {
    'stop_uid': 'FERRY:101102', 'operator': 'FERRY', 'mode': 'FERRY',
    'stop_code': '101102', 'name_zh': '中環5號碼頭', 'name_en': 'Central Pier 5',
    'lat': 22.2869, 'lon': 114.1592, 'active': 1, 'coord_source': 'td_gtfs',
  });
  await db.insert('stop', {
    'stop_uid': 'FERRY:101101', 'operator': 'FERRY', 'mode': 'FERRY',
    'stop_code': '101101', 'name_zh': '長洲碼頭', 'name_en': 'Cheung Chau Pier',
    'lat': 22.2089, 'lon': 114.0282, 'active': 1, 'coord_source': 'td_gtfs',
  });
  await db.insert('route', {
    'route_uid': 'FERRY:7005:O:1', 'operator': 'FERRY', 'mode': 'FERRY',
    'route_code': '7005', 'bound': 'O', 'svc_type': '1', 'is_joint_op': 0,
    'orig_zh': '中環', 'orig_en': 'Central', 'dest_zh': '長洲', 'dest_en': 'Cheung Chau',
    'active': 1, 'bbi_scheme_id': null,
  });
  await db.insert('route_stop', {
    'route_uid': 'FERRY:7005:O:1', 'seq': 1, 'stop_uid': 'FERRY:101102', 'has_eta': 0, 'sched_offset_sec': 0,
  });
  await db.insert('route_stop', {
    'route_uid': 'FERRY:7005:O:1', 'seq': 2, 'stop_uid': 'FERRY:101101', 'has_eta': 0, 'sched_offset_sec': 3600,
  });
  await db.insert('fare_stage', {
    'route_uid': 'FERRY:7005:O:1', 'from_seq': 1, 'to_seq': 2, 'day_type': 'ALL', 'fare_full_cents': 1670,
  });
  await db.insert('first_last', {
    'route_uid': 'FERRY:7005:O:1', 'day_type': 'WEEKDAY', 'first_time': '01:30:00', 'last_time': '24:30:00',
  });
  return db;
}

void main() {
  sqfliteFfiInit();

  test('CC 7005 emits competing ORD (cheapest w/ DELUXE excluded) and FAST (fastest)', () async {
    final db = await _openDb(includeFerryVariant: true);
    final graph = await loadRoutingGraphFromDb(db);
    await db.close();

    final origin = VenueAnchor.centroid(id: 'CEN5', nameEn: 'Central Pier 5', lat: 22.2869, lon: 114.1592);
    final dest = VenueAnchor.centroid(id: 'CCW', nameEn: 'Cheung Chau Pier', lat: 22.2089, lon: 114.0282);

    final res = JourneyRouter(graph).plan(RoutingQuery(
      origin: origin,
      destination: dest,
      departureTime: DateTime(2026, 12, 28, 10, 0), // Monday
    ));
    final legs = res.itineraries
        .map((it) => it.legs.whereType<TransitLeg>().first)
        .toList();
    final ordLeg = legs.firstWhere((l) => l.ferryVariantCode == 'ORD');
    final fastLeg = legs.firstWhere((l) => l.ferryVariantCode == 'FAST');

    expect(ordLeg.adultFareCents, 1670);
    expect(ordLeg.deluxeFareCents, 2610);
    expect(ordLeg.deluxeConcessionExcluded, isTrue);
    expect(ordLeg.inVehicleSec, 3450); // midpoint of 3300..3600

    expect(fastLeg.adultFareCents, 3290);
    expect(fastLeg.deluxeFareCents, isNull);
    expect(fastLeg.inVehicleSec, 2250); // midpoint of 2100..2400

    expect(ordLeg.adultFareCents!, lessThan(fastLeg.adultFareCents!));
    expect(fastLeg.inVehicleSec, lessThan(ordLeg.inVehicleSec));
  });

  test('v2 LKG DB without ferry_variant table falls back cleanly to GTFS fare/offset', () async {
    final db = await _openDb(includeFerryVariant: false);
    final graph = await loadRoutingGraphFromDb(db);
    await db.close();

    expect(graph.ferryVariantsBySegment, isEmpty);
    final origin = VenueAnchor.centroid(id: 'CEN5', nameEn: 'Central Pier 5', lat: 22.2869, lon: 114.1592);
    final dest = VenueAnchor.centroid(id: 'CCW', nameEn: 'Cheung Chau Pier', lat: 22.2089, lon: 114.0282);
    final res = JourneyRouter(graph).plan(RoutingQuery(
      origin: origin,
      destination: dest,
      departureTime: DateTime(2026, 12, 28, 10, 0),
    ));
    expect(res.itineraries, hasLength(1));
    final leg = res.itineraries.first.legs.whereType<TransitLeg>().first;
    expect(leg.ferryVariantCode, isNull);
    expect(leg.adultFareCents, 1670);
    expect(leg.inVehicleSec, 3600);
  });

  test('7014 segment guard: PC<->HLC (101109->101324) matches; Central->HLC (101108->101324) does not', () {
    final graph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'FERRY:101108', operatorCode: 'FERRY', mode: 'FERRY', stopCode: '101108', nameZh: '中環6號碼頭', nameEn: 'Central Pier 6', lat: 22.2868, lon: 114.1590),
        RoutingStop(stopUid: 'FERRY:101109', operatorCode: 'FERRY', mode: 'FERRY', stopCode: '101109', nameZh: '坪洲碼頭', nameEn: 'Peng Chau Pier', lat: 22.2855, lon: 114.0390),
        RoutingStop(stopUid: 'FERRY:101324', operatorCode: 'FERRY', mode: 'FERRY', stopCode: '101324', nameZh: '喜靈洲碼頭', nameEn: 'Hei Ling Chau Pier', lat: 22.2560, lon: 114.0270),
      ],
      routes: const [
        RoutingRoute(routeUid: 'FERRY:7014:O:1', operatorCode: 'FERRY', mode: 'FERRY', routeCode: '7014', bound: 'O', svcType: '1', origZh: '中環', origEn: 'Central', destZh: '喜靈洲', destEn: 'Hei Ling Chau'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'FERRY:7014:O:1', seq: 1, stopUid: 'FERRY:101108', schedOffsetSec: 0),
        RoutingRouteStop(routeUid: 'FERRY:7014:O:1', seq: 2, stopUid: 'FERRY:101109'),
        RoutingRouteStop(routeUid: 'FERRY:7014:O:1', seq: 3, stopUid: 'FERRY:101324', schedOffsetSec: 2580),
      ],
      ferryVariants: const [
        RoutingFerryVariant(
          routeCode: '7014', bound: 'O', fromStopCode: '101109', toStopCode: '101324',
          variantCode: 'ORD', fareClass: 'STD', dayType: 'WEEKDAY', fareFullCents: 2100,
        ),
      ],
    );

    final resPc = JourneyRouter(graph).plan(RoutingQuery(
      origin: VenueAnchor.centroid(id: 'PC', nameEn: 'Peng Chau', lat: 22.2855, lon: 114.0390),
      destination: VenueAnchor.centroid(id: 'HLC', nameEn: 'Hei Ling Chau', lat: 22.2560, lon: 114.0270),
      departureTime: DateTime(2026, 12, 28, 10, 0),
    ));
    final pcLeg = resPc.itineraries.first.legs.whereType<TransitLeg>().first;
    expect(pcLeg.ferryVariantCode, 'ORD');
    expect(pcLeg.adultFareCents, 2100);

    final resCen = JourneyRouter(graph).plan(RoutingQuery(
      origin: VenueAnchor.centroid(id: 'CEN6', nameEn: 'Central Pier 6', lat: 22.2868, lon: 114.1590),
      destination: VenueAnchor.centroid(id: 'HLC', nameEn: 'Hei Ling Chau', lat: 22.2560, lon: 114.0270),
      departureTime: DateTime(2026, 12, 28, 10, 0),
    ));
    final cenLeg = resCen.itineraries.first.legs.whereType<TransitLeg>().first;
    expect(cenLeg.ferryVariantCode, isNull);
    expect(cenLeg.adultFareCents, isNull); // must NOT misapply PC-HLC $21 fare to Central-HLC
  });

  test('Star Ferry 7030 uses LOWER cheapest + UPPER line; 7031 Wan Chai uses UPPER single fare', () {
    final graph = RoutingGraph(
      stops: const [
        RoutingStop(stopUid: 'FERRY:101119', operatorCode: 'FERRY', mode: 'FERRY', stopCode: '101119', nameZh: '尖沙咀天星碼頭', nameEn: 'TST Star Ferry Pier', lat: 22.2938, lon: 114.1686),
        RoutingStop(stopUid: 'FERRY:101339', operatorCode: 'FERRY', mode: 'FERRY', stopCode: '101339', nameZh: '中環7號碼頭', nameEn: 'Central Pier 7', lat: 22.2870, lon: 114.1612),
        RoutingStop(stopUid: 'FERRY:101118', operatorCode: 'FERRY', mode: 'FERRY', stopCode: '101118', nameZh: '灣仔碼頭', nameEn: 'Wan Chai Pier', lat: 22.2830, lon: 114.1750),
      ],
      routes: const [
        RoutingRoute(routeUid: 'FERRY:7030:O:1', operatorCode: 'FERRY', mode: 'FERRY', routeCode: '7030', bound: 'O', svcType: '1', origZh: '尖沙咀', origEn: 'Tsim Sha Tsui', destZh: '中環', destEn: 'Central'),
        RoutingRoute(routeUid: 'FERRY:7031:O:1', operatorCode: 'FERRY', mode: 'FERRY', routeCode: '7031', bound: 'O', svcType: '1', origZh: '尖沙咀', origEn: 'Tsim Sha Tsui', destZh: '灣仔', destEn: 'Wan Chai'),
      ],
      routeStops: const [
        RoutingRouteStop(routeUid: 'FERRY:7030:O:1', seq: 1, stopUid: 'FERRY:101119', schedOffsetSec: 0),
        RoutingRouteStop(routeUid: 'FERRY:7030:O:1', seq: 2, stopUid: 'FERRY:101339', schedOffsetSec: 540),
        RoutingRouteStop(routeUid: 'FERRY:7031:O:1', seq: 1, stopUid: 'FERRY:101119', schedOffsetSec: 0),
        RoutingRouteStop(routeUid: 'FERRY:7031:O:1', seq: 2, stopUid: 'FERRY:101118', schedOffsetSec: 480),
      ],
      ferryVariants: const [
        RoutingFerryVariant(routeCode: '7030', bound: 'O', fromStopCode: '101119', toStopCode: '101339', variantCode: 'ORD', fareClass: 'UPPER', dayType: 'WEEKDAY', fareFullCents: 500, concessionEligible: true, durationMinSec: 540, durationMaxSec: 540),
        RoutingFerryVariant(routeCode: '7030', bound: 'O', fromStopCode: '101119', toStopCode: '101339', variantCode: 'ORD', fareClass: 'LOWER', dayType: 'WEEKDAY', fareFullCents: 400, concessionEligible: true, durationMinSec: 540, durationMaxSec: 540),
        RoutingFerryVariant(routeCode: '7031', bound: 'O', fromStopCode: '101119', toStopCode: '101118', variantCode: 'ORD', fareClass: 'UPPER', dayType: 'WEEKDAY', fareFullCents: 500, concessionEligible: true, durationMinSec: 480, durationMaxSec: 480),
      ],
    );

    final resCen = JourneyRouter(graph).plan(RoutingQuery(
      origin: VenueAnchor.centroid(id: 'TST', nameEn: 'TST', lat: 22.2938, lon: 114.1686),
      destination: VenueAnchor.centroid(id: 'CEN7', nameEn: 'Central Pier 7', lat: 22.2870, lon: 114.1612),
      departureTime: DateTime(2026, 12, 28, 10, 0),
    ));
    final legCen = resCen.itineraries.first.legs.whereType<TransitLeg>().first;
    expect(legCen.adultFareCents, 400); // LOWER cheapest
    expect(legCen.upperDeckFareCents, 500); // UPPER shown as fare-class line
    expect(legCen.inVehicleSec, 540);

    final resWc = JourneyRouter(graph).plan(RoutingQuery(
      origin: VenueAnchor.centroid(id: 'TST', nameEn: 'TST', lat: 22.2938, lon: 114.1686),
      destination: VenueAnchor.centroid(id: 'WC', nameEn: 'Wan Chai Pier', lat: 22.2830, lon: 114.1750),
      departureTime: DateTime(2026, 12, 28, 10, 0),
    ));
    final legWc = resWc.itineraries.first.legs.whereType<TransitLeg>().first;
    expect(legWc.adultFareCents, 500); // UPPER single fare
    expect(legWc.upperDeckFareCents, isNull); // no duplicate line
    expect(legWc.inVehicleSec, 480);
  });
}

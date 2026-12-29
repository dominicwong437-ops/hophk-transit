import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/places/place_models.dart';
import 'package:hophk_transit/places/place_search_service.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/unified_place_stop_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeDbManager extends Fake implements DatabaseManager {
  _FakeDbManager(this._db);
  final Database _db;

  @override
  Database get database => _db;

  @override
  Future<void> close() => _db.close();
}

class _FakePlaceSearchService extends PlaceSearchService {
  _FakePlaceSearchService(this._places);

  final List<PlaceResult> _places;

  @override
  int get minQueryLength => 2;

  @override
  void cancelPending() {}

  @override
  void scheduleSearch(
    String query, {
    required void Function(PlaceSearchResponse response) onResult,
  }) {
    final q = query.trim().toLowerCase();
    final hits = _places
        .where((p) =>
            p.nameZh.toLowerCase().contains(q) ||
            p.nameEn.toLowerCase().contains(q))
        .toList(growable: false);
    onResult(PlaceSearchResponse(status: PlaceSearchStatus.ok, results: hits));
  }
}

PlaceResult _place(String id, String zh, String en, double lat, double lon) {
  return PlaceResult(
    id: id,
    nameEn: en,
    nameZh: zh,
    addressEn: en,
    addressZh: zh,
    districtEn: 'Hong Kong',
    districtZh: '香港',
    lat: lat,
    lon: lon,
    sourceId: 'landsd_location_search',
    sourceLabel: '地政總署',
  );
}

Future<DatabaseManager> _openInMemoryStopDb() async {
  final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
  await db.execute('''
    CREATE TABLE stop (
      stop_uid TEXT PRIMARY KEY,
      operator TEXT,
      mode TEXT,
      stop_code TEXT,
      name_zh TEXT,
      name_en TEXT,
      lat REAL,
      lon REAL,
      coord_source TEXT,
      active INTEGER DEFAULT 1
    );
  ''');
  await db.execute('''
    CREATE TABLE stop_alias (
      stop_uid TEXT,
      alias_norm TEXT
    );
  ''');
  await db.execute('''
    CREATE TABLE physical_stop_group (
      stop_uid TEXT PRIMARY KEY,
      group_id TEXT
    );
  ''');
  await db.execute('''
    CREATE TABLE stop_group (
      group_id TEXT PRIMARY KEY,
      disambiguator_en TEXT,
      disambiguator_zh TEXT
    );
  ''');

  final seedStops = [
    ('MTR:CEN', 'MTR', 'MTR', 'CEN', '中環', 'Central', 22.2819, 114.1581),
    ('AEL:HKG', 'AEL', 'AEL', 'HKG', '機場', 'Airport', 22.3156, 113.9369),
    ('LRT:100', 'LRT', 'LRT', '100', '屯門碼頭', 'Tuen Mun Ferry Pier', 22.3717, 113.9665),
    ('KMB:B01', 'KMB/LWB', 'BUS', 'B01', '旺角雅蘭中心巴士站', 'Grand Plaza Bus Stop', 22.3186, 114.1694),
    ('GMB:G01', 'GMB', 'GMB', 'G01', '西貢專線小巴站', 'Sai Kung GMB Stop', 22.3812, 114.2731),
    ('TRAM:T01', 'TRAM', 'TRAM', 'T01', '銅鑼灣電車總站', 'Causeway Bay Tram Terminus', 22.2801, 114.1852),
    ('FERRY:F01', 'FERRY', 'FERRY', 'F01', '中環六號碼頭', 'Central Pier 6', 22.2870, 114.1605),
    ('TD_GTFS:M01', 'TD_GTFS', 'MULTI', 'M01', '深水埗路邊站', 'Sham Shui Po Pole', 22.3302, 114.1620),
  ];
  for (final s in seedStops) {
    await db.insert('stop', {
      'stop_uid': s.$1,
      'operator': s.$2,
      'mode': s.$3,
      'stop_code': s.$4,
      'name_zh': s.$5,
      'name_en': s.$6,
      'lat': s.$7,
      'lon': s.$8,
      'coord_source': 'test',
      'active': 1,
    });
  }
  return _FakeDbManager(db);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Batch H: Repository placesOnly filter', () {
    late DatabaseManager dbManager;
    late TransitRepository repo;

    setUp(() async {
      dbManager = await _openInMemoryStopDb();
      repo = TransitRepository(dbManager);
    });

    tearDown(() async {
      await dbManager.close();
    });

    test('placesOnly=true excludes bus, GMB, tram, ferry, and TD_GTFS stops', () async {
      expect(await repo.searchStops(query: '旺角雅蘭中心巴士站', placesOnly: true), isEmpty);
      expect(await repo.searchStops(query: '西貢專線小巴站', placesOnly: true), isEmpty);
      expect(await repo.searchStops(query: '銅鑼灣電車總站', placesOnly: true), isEmpty);
      expect(await repo.searchStops(query: '中環六號碼頭', placesOnly: true), isEmpty);
      expect(await repo.searchStops(query: '深水埗路邊站', placesOnly: true), isEmpty);

      expect(
        await repo.searchStopsGrouped(query: '旺角雅蘭中心巴士站', placesOnly: true),
        isEmpty,
      );
    });

    test('placesOnly=true retains MTR, AEL, and LRT stations', () async {
      final mtr = await repo.searchStops(query: '中環', placesOnly: true);
      expect(mtr.map((s) => s.stopUid), ['MTR:CEN']);

      final ael = await repo.searchStops(query: '機場', placesOnly: true);
      expect(ael.map((s) => s.stopUid), ['AEL:HKG']);

      final lrt = await repo.searchStops(query: '屯門碼頭', placesOnly: true);
      expect(lrt.map((s) => s.stopUid), ['LRT:100']);
    });

    test('default placesOnly=false (route search) still returns bus/GMB/tram/ferry stops', () async {
      final bus = await repo.searchStops(query: '旺角雅蘭中心巴士站');
      expect(bus.map((s) => s.stopUid), ['KMB:B01']);

      final gmb = await repo.searchStops(query: '西貢專線小巴站');
      expect(gmb.map((s) => s.stopUid), ['GMB:G01']);

      final tram = await repo.searchStops(query: '銅鑼灣電車總站');
      expect(tram.map((s) => s.stopUid), ['TRAM:T01']);

      final ferry = await repo.searchStops(query: '中環六號碼頭');
      expect(ferry.map((s) => s.stopUid), ['FERRY:F01']);
    });
  });

  group('Batch H: UnifiedPlaceStopPickerSheet placesOnly UX & kind labels', () {
    late DatabaseManager dbManager;
    late TransitRepository repo;

    setUp(() async {
      dbManager = await _openInMemoryStopDb();
      repo = TransitRepository(dbManager);
    });

    tearDown(() async {
      await dbManager.close();
    });

    test('kind label helpers classify MTR, LRT, estate, building, gov facility, place', () {
      expect(stopKindLabelZh('MTR'), '港鐵站');
      expect(stopKindLabelZh('LRT'), '輕鐵站');
      expect(stopKindLabelZh('AEL'), '機場快綫站');

      expect(placeKindLabelZh(_place('1', '愉景新城', 'Discovery Park', 22.371, 114.112)), '屋苑');
      expect(placeKindLabelZh(_place('2', '瑪麗醫院', 'Queen Mary Hospital', 22.270, 114.131)), '政府設施');
      expect(placeKindLabelZh(_place('3', '朗豪坊大廈', 'Langham Place Office Tower', 22.318, 114.168)), '建築物');
      expect(placeKindLabelZh(_place('4', '中環海濱', 'Central Harbourfront', 22.283, 114.161)), '地點');
    });

    testWidgets('planner picker filters out bus stop, shows estate + MTR with kind labels and distance+walk',
        (tester) async {
      final placeSvc = _FakePlaceSearchService([
        _place('est_1', '愉景新城', 'Discovery Park', 22.371, 114.112),
        _place('bld_1', '國際金融中心', 'IFC Tower', 22.285, 114.158),
      ]);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: UnifiedPlaceStopPickerSheet(
              repository: _DelegatingRepo(repo),
              placeSearchService: placeSvc,
              title: '選擇起點或地點',
              placesOnly: true,
              userLat: 22.2819,
              userLon: 114.1581,
            ),
          ),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();

      // Initially lists rail stations only (no bus/GMB/tram/ferry), with Chinese primary + kind pill + walk.
      expect(find.byKey(const Key('picker_stop_tile_MTR:CEN')), findsOneWidget);
      expect(find.byKey(const Key('picker_stop_tile_KMB:B01')), findsNothing);
      expect(find.text('港鐵站'), findsWidgets);
      expect(find.textContaining('步行約'), findsWidgets);

      // Bus-stop-only query returns zero stop results.
      await tester.enterText(
        find.byKey(const Key('stop_picker_search_field')),
        '旺角雅蘭中心巴士站',
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      expect(find.byKey(const Key('picker_stop_tile_KMB:B01')), findsNothing);
      expect(find.textContaining('找不到相符鐵路站'), findsOneWidget);

      // Estate name returns with 屋苑 label.
      await tester.enterText(
        find.byKey(const Key('stop_picker_search_field')),
        '愉景新城',
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      expect(find.byKey(const Key('picker_place_tile_est_1')), findsOneWidget);
      expect(find.text('屋苑'), findsOneWidget);

      // MTR station query returns MTR station with 港鐵站 label.
      await tester.enterText(
        find.byKey(const Key('stop_picker_search_field')),
        '中環',
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      expect(find.byKey(const Key('picker_stop_tile_MTR:CEN')), findsOneWidget);
      expect(find.byKey(const Key('picker_stop_tile_FERRY:F01')), findsNothing);
    });
  });
}

class _DelegatingRepo extends Fake implements TransitRepository {
  _DelegatingRepo(this._inner);
  final TransitRepository _inner;

  @override
  Future<List<StopSearchGroup>> searchStopsGrouped({
    String query = '',
    int limit = 40,
    StopSearchMode searchMode = StopSearchMode.all,
    bool placesOnly = false,
  }) =>
      _inner.searchStopsGrouped(
        query: query,
        limit: limit,
        searchMode: searchMode,
        placesOnly: placesOnly,
      );
}

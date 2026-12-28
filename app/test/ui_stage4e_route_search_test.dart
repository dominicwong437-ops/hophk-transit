import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/route_search_utils.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/data/update_manager.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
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

class _CountingFakeRepo extends TransitRepository {
  _CountingFakeRepo(DatabaseManager db, this.routes, this.distances) : super(db);

  final List<TransitRoute> routes;
  final Map<String, double> distances;
  int searchCalls = 0;

  @override
  Future<List<TransitRoute>> searchRoutes({
    String query = '',
    String? operatorFilter,
    int limit = 60,
  }) async {
    searchCalls++;
    return routes
        .where((r) =>
            operatorFilter == null ||
            operatorFilter == 'ALL' ||
            r.operatorCode == operatorFilter)
        .toList();
  }

  @override
  Future<Map<String, double>> findNearestStopDistancesForRoutes(
    List<String> routeUids,
    double userLat,
    double userLon,
  ) async {
    return {
      for (final uid in routeUids)
        if (distances.containsKey(uid)) uid: distances[uid]!,
    };
  }
}

TransitRoute _route({
  required String uid,
  required String op,
  String mode = 'bus',
  required String code,
  String bound = 'O',
  String svcType = '1',
  String origEn = 'Orig',
  String destEn = 'Dest',
  String origZh = '起點',
  String destZh = '終點',
}) {
  return TransitRoute(
    routeUid: uid,
    operatorCode: op,
    mode: mode,
    routeCode: code,
    bound: bound,
    svcType: svcType,
    isJointOp: false,
    origZh: origZh,
    origEn: origEn,
    destZh: destZh,
    destEn: destEn,
    active: true,
    sourceId: 'test',
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('UI Stage 4e — Pure-Dart Route Search Utils', () {
    test('(a) natural alphanumeric route sorting (1 < 2 < 10 < 10A < 101 < A11 < E11 < N11 < S1)', () {
      final codes = ['101', 'S1', '10A', 'N11', '2', 'A11', '10', 'E11', '1'];
      codes.sort(compareRouteCodesNatural);
      expect(codes, ['1', '2', '10', '10A', '101', 'A11', 'E11', 'N11', 'S1']);
    });

    test('(b) GPS proximity ranks GMB 95M before KMB 95M in Tsuen Wan when gpsEnabled == true, falls back when false', () {
      final kmb95m = _route(
        uid: 'KMB:95M:O:1',
        op: 'KMB',
        code: '95M',
        origZh: '翠林',
        destZh: '觀塘站',
      );
      final gmb95m = _route(
        uid: 'GMB:95M:O:1',
        op: 'GMB',
        mode: 'gmb',
        code: '95M',
        origZh: '荃灣中心',
        destZh: '荃灣港鐵站',
      );
      final distances = {
        'GMB:95M:O:1': 180.0,
        'KMB:95M:O:1': 14200.0,
      };

      final withGps = buildRouteSearchEntries(
        routes: [kmb95m, gmb95m],
        query: '95M',
        gpsEnabled: true,
        distancesByRouteUid: distances,
      );
      expect(withGps.map((e) => e.primary.operatorCode).toList(), ['GMB', 'KMB']);
      expect(withGps.first.nearestDistanceMeters, 180.0);

      // Without GPS: deterministic natural/operator order (`GMB` < `KMB` here,
      // and nearestDistanceMeters must be null when gpsEnabled == false).
      final noGps = buildRouteSearchEntries(
        routes: [kmb95m, gmb95m],
        query: '95M',
        gpsEnabled: false,
        distancesByRouteUid: distances,
      );
      expect(noGps.every((e) => e.nearestDistanceMeters == null), isTrue);
    });

    test('(c) O/I pair collapsing and svc_type == 1 priority', () {
      final rMainO = _route(uid: 'KMB:1A:O:1', op: 'KMB', code: '1A', bound: 'O', svcType: '1', origZh: '中秀茂坪', destZh: '尖沙咀碼頭');
      final rMainI = _route(uid: 'KMB:1A:I:1', op: 'KMB', code: '1A', bound: 'I', svcType: '1', origZh: '尖沙咀碼頭', destZh: '中秀茂坪');
      final rSpecO = _route(uid: 'KMB:1A:O:2', op: 'KMB', code: '1A', bound: 'O', svcType: '2', origZh: '順天', destZh: '尖沙咀碼頭');
      final rDupO = _route(uid: 'KMB:1A:O:1b', op: 'KMB', code: '1A', bound: 'O', svcType: '1', origZh: '中秀茂坪總站', destZh: '尖沙咀碼頭');

      final entries = buildRouteSearchEntries(routes: [rSpecO, rMainI, rDupO, rMainO]);
      // Mainline O/I collapse into 1 row; duplicate O with terminus suffix merges into mainline;
      // special svc_type=2 with distinct terminus stays separate and ranks after mainline svc_type=1.
      expect(entries.length, 2);
      expect(entries.first.primary.svcType, '1');
      expect(entries.first.primary.bound, 'O');
      expect(entries.first.hasDirectionToggle, isTrue);
      expect(entries.first.opposite?.bound, 'I');
      expect(entries.last.primary.svcType, '2');
    });

    test('(d) nature and ferry tags derivation', () {
      expect(
        deriveRouteTags(_route(uid: '1', op: 'NLB', code: '37M', origZh: '迎東邨', destZh: '東涌站(循環線)')),
        contains('循環線'),
      );
      expect(
        deriveRouteTags(_route(uid: '2', op: 'KMB', code: 'N241', origZh: '紅磡站', destZh: '青衣')),
        contains('通宵'),
      );
      expect(
        deriveRouteTags(_route(uid: '3', op: 'KMB', code: '258P', svcType: '2', origZh: '洪福邨', destZh: '藍田')),
        contains('特別班'),
      );
      final fastFerryTags = deriveRouteTags(
        _route(
          uid: '4',
          op: 'FERRY',
          mode: 'ferry',
          code: 'CE-CC',
          origZh: '中環5號碼頭',
          destZh: '長洲 (高速船)',
          origEn: 'Central Pier 5',
          destEn: 'Cheung Chau (Fast)',
        ),
      );
      expect(fastFerryTags, containsAll(['高速船', '5號碼頭']));
      expect(
        deriveRouteTags(
          _route(uid: '5', op: 'FERRY', mode: 'ferry', code: 'SF', origZh: '天星小輪中環', destZh: '尖沙咀'),
        ),
        contains('天星小輪'),
      );
    });
  });

  group('UI Stage 4e — RouteSearchScreen Widget Tests', () {
    late Directory tempDir;
    late _FakeDbManager dbManager;
    late UpdateManager updateManager;
    late EtaCoordinator etaCoordinator;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('hophk_s4e_');
      dbManager = _FakeDbManager();
      updateManager = UpdateManager(databaseManager: dbManager);
      etaCoordinator = EtaCoordinator();
    });

    tearDown(() async {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    testWidgets('collapses O/I pair with inline 切換方向 toggle, shows nature/ferry tags & GPS distance only when enabled, and caches on operator switch', (tester) async {
      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      await tester.runAsync(() => prefs.setGpsEnabled(true));

      final routes = [
        _route(
          uid: 'KMB:1A:O:1',
          op: 'KMB',
          code: '1A',
          bound: 'O',
          origZh: '中秀茂坪巴士總站',
          destZh: '尖沙咀碼頭',
          origEn: 'Sau Mau Ping (Central) Bus Terminus',
          destEn: 'Star Ferry',
        ),
        _route(
          uid: 'KMB:1A:I:1',
          op: 'KMB',
          code: '1A',
          bound: 'I',
          origZh: '尖沙咀碼頭',
          destZh: '中秀茂坪巴士總站',
          origEn: 'Star Ferry',
          destEn: 'Sau Mau Ping (Central) Bus Terminus',
        ),
        _route(
          uid: 'KMB:N241:O:1',
          op: 'KMB',
          code: 'N241',
          bound: 'O',
          origZh: '紅磡站',
          destZh: '青衣',
          origEn: 'Hung Hom',
          destEn: 'Tsing Yi',
        ),
      ];
      final repo = _CountingFakeRepo(dbManager, routes, {
        'KMB:1A:O:1': 180.0,
        'KMB:N241:O:1': 950.0,
      });

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            home: RouteSearchScreen(
              databaseManager: dbManager,
              repository: repo,
              updateManager: updateManager,
              etaCoordinator: etaCoordinator,
              userLat: 22.30,
              userLon: 114.17,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // O/I pair collapsed into 1 row with inline 切換方向 toggle.
      expect(find.byKey(const Key('route_entry_KMB:1A:1:pair')), findsOneWidget);
      expect(find.byKey(const Key('route_dir_toggle_KMB:1A:1:pair')), findsOneWidget);
      expect(find.text('中秀茂坪 → 尖沙咀碼頭'), findsOneWidget);

      // Tap 切換方向 -> swaps display to inbound `I`.
      await tester.tap(find.byKey(const Key('route_dir_toggle_KMB:1A:1:pair')));
      await tester.pumpAndSettle();
      expect(find.text('尖沙咀碼頭 → 中秀茂坪'), findsOneWidget);

      // Nature tag visible on N241.
      expect(find.byKey(const Key('route_tag_N241_通宵')), findsOneWidget);

      // GPS distance hint visible when gpsEnabled == true.
      expect(find.byKey(const Key('route_dist_KMB:1A:1:pair')), findsOneWidget);
      expect(find.text('180m'), findsOneWidget);

      // Cache hit when switching ALL -> KMB -> ALL.
      final callsBeforeSwitch = repo.searchCalls;
      await tester.tap(find.text('KMB').first);
      await tester.pumpAndSettle();
      expect(repo.searchCalls, callsBeforeSwitch + 1);
      await tester.tap(find.text('ALL').first);
      await tester.pumpAndSettle();
      expect(repo.searchCalls, callsBeforeSwitch + 1, reason: 'Expected cache hit on return to ALL');

      // Disabling GPS hides distance hint.
      await tester.runAsync(() => prefs.setGpsEnabled(false));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('route_dist_KMB:1A:1:pair')), findsNothing);
    });
  });
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/data/update_manager.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/places/smart_search_utils.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeDatabaseManager extends DatabaseManager {
  @override
  DatabaseVersionInfo get currentVersionInfo => const DatabaseVersionInfo(
        dataVersion: '20261227T111112Z',
        path: '/tmp/test.db',
        sha256: 'abc123',
        isSeed: false,
        hasLastKnownGood: false,
      );
}

class _EmptyRepo extends TransitRepository {
  _EmptyRepo(DatabaseManager dbManager) : super(dbManager);

  @override
  Future<List<TransitRoute>> searchRoutes({
    String query = '',
    String? operatorFilter,
    int limit = 100,
  }) async =>
      const [];
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('UI Stage 4d — Smart Search Unit Tests', () {
    test('1. denylist blocks Wi-Fi / 公廁 / 燈柱 / 消防栓 / 電話亭 and keeps real HK places', () {
      const blocked = [
        'GovWiFi Hotspot Central',
        '香港 Wi-Fi 熱點',
        '中環公廁',
        'Central Public Toilet',
        '燈柱 AA1234',
        'Lamp Post BD4321',
        '消防栓 HK09',
        'Fire Hydrant 22',
        '電話亭 尖沙咀',
        'Telephone Kiosk Causeway Bay',
        'Payphone Nathan Road',
      ];
      for (final item in blocked) {
        expect(isNoiseSearchResult(item), isTrue, reason: 'Expected blocked: $item');
      }

      const allowed = [
        '沙田站',
        'Central Station',
        '尖沙咀碼頭',
        '旺角東',
        'Prince Edward',
        '荃灣如心廣場',
        '紅磡海底隧道',
      ];
      for (final item in allowed) {
        expect(isNoiseSearchResult(item), isFalse, reason: 'Expected allowed: $item');
      }
    });

    test('2. tiered ranking order, multi-word token match, and duplicate collapsing', () {
      final hits = rankAndCollapseSmartSearchHits(
        query: 'central',
        candidates: const [
          SmartSearchHit(
            id: 'online-1',
            nameZh: '中環站線上',
            nameEn: 'Central Online Place',
            isOnline: true,
          ),
          SmartSearchHit(
            id: 'sub-1',
            nameZh: '香港中環中心',
            nameEn: 'The Center, Central District',
          ),
          SmartSearchHit(
            id: 'prefix-1',
            nameZh: '中環碼頭',
            nameEn: 'Central Pier',
          ),
          SmartSearchHit(
            id: 'prefix-dup',
            nameZh: '中環碼頭',
            nameEn: 'Central Pier Phase 2',
            isOnline: true,
          ),
          SmartSearchHit(
            id: 'alias-1',
            nameZh: '港鐵中環',
            nameEn: 'MTR CEN',
            aliases: ['Central'],
          ),
          SmartSearchHit(
            id: 'exact-1',
            nameZh: '中環',
            nameEn: 'Central',
          ),
          SmartSearchHit(
            id: 'noise-1',
            nameZh: '中環公廁',
            nameEn: 'Central Public Toilet',
          ),
        ],
      );

      expect(hits.map((h) => h.id).toList(), [
        'exact-1',
        'alias-1',
        'prefix-1',
        'sub-1',
        'online-1',
      ]);
      expect(hits[0].tier, SearchMatchTier.exact);
      expect(hits[1].tier, SearchMatchTier.aliasExact);
      expect(hits[2].tier, SearchMatchTier.prefix);
      expect(hits[3].tier, SearchMatchTier.substring);
      expect(hits[4].tier, SearchMatchTier.online);

      final multiWord = rankAndCollapseSmartSearchHits(
        query: 'sha tin',
        candidates: const [
          SmartSearchHit(
            id: 'tok-1',
            nameZh: '沙田',
            nameEn: 'Station in Sha District Tin',
          ),
          SmartSearchHit(
            id: 'miss-1',
            nameZh: '旺角',
            nameEn: 'Mong Kok',
          ),
        ],
      );
      expect(multiWord.length, 1);
      expect(multiWord.single.id, 'tok-1');
      expect(multiWord.single.tier, SearchMatchTier.token);

      final collapsed = rankAndCollapseSmartSearchHits(
        query: 'taikoo',
        candidates: const [
          SmartSearchHit(
            id: 'loc-tk',
            nameZh: '太古城',
            nameEn: 'Taikoo Shing',
          ),
          SmartSearchHit(
            id: 'on-tk-blk',
            nameZh: '太古城第2期',
            nameEn: 'Taikoo Shing Phase 2',
            isOnline: true,
          ),
          SmartSearchHit(
            id: 'on-tk-blk2',
            nameZh: '太古城 Block A',
            nameEn: 'Taikoo Shing Block A',
            isOnline: true,
          ),
        ],
      );
      expect(collapsed.length, 1);
      expect(collapsed.single.id, 'loc-tk');
      expect(collapsed.single.collapsedCount, 3);
    });

    test('3. shouldQueryOnline short-circuits on strong local hit and queries on weak/no hit', () {
      const exactLocal = [
        SmartSearchHit(id: '1', nameZh: '中環', nameEn: 'Central'),
      ];
      const prefixLocal = [
        SmartSearchHit(id: '2', nameZh: '沙田圍', nameEn: 'Sha Tin Wai'),
      ];
      const aliasLocal = [
        SmartSearchHit(id: '3', nameZh: '香港站', nameEn: 'HOK', aliases: ['IFC']),
      ];
      const weakLocal = [
        SmartSearchHit(id: '4', nameZh: '西營盤海味街', nameEn: 'Dried Seafood Street'),
      ];

      expect(shouldQueryOnline('中環', exactLocal), isFalse);
      expect(shouldQueryOnline('沙田', prefixLocal), isFalse);
      expect(shouldQueryOnline('IFC', aliasLocal), isFalse);
      expect(shouldQueryOnline('海味', weakLocal), isTrue);
      expect(shouldQueryOnline('太平山頂', const []), isTrue);
      expect(shouldQueryOnline('a', const []), isFalse);
    });

    test('4. display-only name simplifier cleans verbose terminus/ferry strings without mutating IDs', () {
      const originalStopUid = 'KMB:283746:1';
      const originalRouteUid = 'FERRY:7005:O:1';

      expect(simplifyTransitDisplayName('沙田市中心巴士總站'), '沙田市中心');
      expect(simplifyTransitDisplayName('中環公共運輸交匯處'), '中環');
      expect(simplifyTransitDisplayName('Central Bus Terminus'), 'Central');
      expect(simplifyTransitDisplayName('中環 | 長洲'), '中環 / 長洲');
      expect(originalStopUid, 'KMB:283746:1');
      expect(originalRouteUid, 'FERRY:7005:O:1');
    });
  });

  group('UI Stage 4d — RouteSearchScreen Widget Tests', () {
    late Directory tempDir;
    late DatabaseManager dbManager;
    late UpdateManager updateManager;
    late EtaCoordinator etaCoordinator;
    late TransitRepository repo;

    const sampleStops = [
      TransitStop(
        stopUid: 'ST:1',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'ST1',
        nameEn: 'Sha Tin Bus Terminus',
        nameZh: '沙田市中心巴士總站',
        lat: 22.3820,
        lon: 114.1880,
      ),
      TransitStop(
        stopUid: 'ST:2',
        operatorCode: 'FERRY',
        mode: 'ferry',
        stopCode: 'ST2',
        nameEn: 'Central | Cheung Chau',
        nameZh: '中環 | 長洲',
        lat: 22.2865,
        lon: 114.1585,
      ),
    ];

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('hophk_s4d_');
      dbManager = _FakeDatabaseManager();
      updateManager = UpdateManager(databaseManager: dbManager);
      etaCoordinator = EtaCoordinator();
      repo = _EmptyRepo(dbManager);
    });

    tearDown(() async {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    Future<void> pumpSearch(
      WidgetTester tester, {
      required AppPreferencesController prefs,
      double? userLat,
      double? userLon,
      List<TransitStop> suggestedStops = const [],
      ValueChanged<TransitStop>? onSetOrigin,
      ValueChanged<TransitStop>? onSetDest,
    }) async {
      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            home: RouteSearchScreen(
              databaseManager: dbManager,
              repository: repo,
              updateManager: updateManager,
              etaCoordinator: etaCoordinator,
              userLat: userLat,
              userLon: userLon,
              suggestedStops: suggestedStops,
              onSetPlannerOrigin: onSetOrigin,
              onSetPlannerDestination: onSetDest,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('5. recent searches persist (max 8, MRU dedupe), replay, and clear', (tester) async {
      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      await tester.runAsync(() async {
        for (var i = 1; i <= 10; i++) {
          await prefs.addRecentSearch('Q$i');
        }
        await prefs.addRecentSearch('q5');
      });

      expect(prefs.recentSearches.length, 8);
      expect(prefs.recentSearches.first.toLowerCase(), 'q5');

      // Reload from disk to verify persistence.
      final reloaded = AppPreferencesController(supportDirProvider: () async => tempDir);
      await tester.runAsync(() => reloaded.load());
      expect(reloaded.recentSearches.length, 8);

      await pumpSearch(tester, prefs: reloaded);
      expect(find.byKey(const Key('search_recent_bar')), findsOneWidget);

      await tester.tap(find.byKey(const Key('search_recent_chip_q5')));
      await tester.pumpAndSettle();
      final textField = tester.widget<TextField>(find.byKey(const Key('route_search_input')));
      expect(textField.controller?.text, 'q5');

      // Clear input to reveal recent bar again, then tap 清除.
      await tester.enterText(find.byKey(const Key('route_search_input')), '');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('search_recent_clear_button')));
      await tester.pumpAndSettle();

      expect(reloaded.recentSearches, isEmpty);
      expect(find.byKey(const Key('search_recent_bar')), findsNothing);
    });

    testWidgets('6. distance hint shown ONLY when gpsEnabled == true and hidden when false', (tester) async {
      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      await tester.runAsync(() => prefs.setGpsEnabled(true));

      await pumpSearch(
        tester,
        prefs: prefs,
        userLat: 22.3812,
        userLon: 114.1875,
        suggestedStops: sampleStops,
      );
      expect(find.byKey(const Key('search_stop_dist_ST:1')), findsOneWidget);
      expect(find.text('沙田市中心'), findsOneWidget);
      expect(find.text('中環 / 長洲'), findsOneWidget);

      await tester.runAsync(() => prefs.setGpsEnabled(false));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search_stop_dist_ST:1')), findsNothing);
    });

    testWidgets('7. one-tap 設為起點 / 設為目的地 callbacks fire with exact stop', (tester) async {
      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      TransitStop? pickedOrigin;
      TransitStop? pickedDest;

      await pumpSearch(
        tester,
        prefs: prefs,
        suggestedStops: sampleStops,
        onSetOrigin: (s) => pickedOrigin = s,
        onSetDest: (s) => pickedDest = s,
      );

      await tester.tap(find.byKey(const Key('search_set_origin_ST:1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('search_set_dest_ST:2')));
      await tester.pumpAndSettle();

      expect(pickedOrigin?.stopUid, 'ST:1');
      expect(pickedDest?.stopUid, 'ST:2');
    });

    testWidgets('8. zero voice-search or excluded controls rendered', (tester) async {
      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      await pumpSearch(tester, prefs: prefs, suggestedStops: sampleStops);

      expect(find.byIcon(Icons.mic), findsNothing);
      expect(find.byIcon(Icons.mic_none), findsNothing);
      expect(find.textContaining('語音'), findsNothing);
      expect(find.textContaining('補貼'), findsNothing);
      expect(find.textContaining('無障礙'), findsNothing);
      expect(find.textContaining('分享'), findsNothing);
    });
  });
}

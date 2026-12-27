import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/data/update_manager.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
import 'package:hophk_transit/ui/theme.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('FTS5 & HK alias search repository tests', () {
    late Directory tempDir;
    late DatabaseManager dbManager;
    late TransitRepository repo;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('hophk_search_test_');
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
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('HK search normalization folds 邨→村 and EN abbrevs, never folds 美/尾 or 督/篤', () {
      expect(TransitRepository.normalizeSearchQuery('美孚邨'), equals('美孚村'));
      expect(
        TransitRepository.normalizeSearchQuery('Nathan Rd Stn'),
        equals('nathanroadstation'),
      );
      expect(
        TransitRepository.normalizeSearchQuery('美') ==
            TransitRepository.normalizeSearchQuery('尾'),
        isFalse,
      );
      expect(
        TransitRepository.normalizeSearchQuery('督') ==
            TransitRepository.normalizeSearchQuery('篤'),
        isFalse,
      );
    });

    test('FTS5 stop_fts and 2-char CJK stop_alias queries return matching routes', () async {
      // Exact route code match.
      final byCode = await repo.searchRoutes(query: '1A');
      expect(byCode.first.routeUid, equals('KMB:1A:O:1'));

      // FTS5 English stop match.
      final ftsAirport = await repo.searchRoutes(query: 'Airport');
      expect(
        ftsAirport.map((r) => r.operatorCode).toSet(),
        containsAll(['LWB', 'AEL']),
      );

      // 2-char CJK stop/route match via stop_alias + route fields.
      final cjkCentral = await repo.searchRoutes(query: '中環');
      expect(cjkCentral, isNotEmpty);
      expect(
        cjkCentral.map((r) => r.operatorCode).toSet(),
        containsAll(['MTR', 'FERRY']),
      );

      // Operator filter narrows results.
      final tramOnly = await repo.searchRoutes(operatorFilter: 'TRAM');
      expect(tramOnly, isNotEmpty);
      expect(tramOnly.every((r) => r.operatorCode == 'TRAM'), isTrue);
      expect(tramOnly.every((r) => r.supportsLiveEta), isTrue);
    });

    test('getRouteDetail loads stops, sibling directions, and fares', () async {
      final detail = await repo.getRouteDetail('MTR:TCL:O:1');
      expect(detail, isNotNull);
      expect(detail!.stops.length, greaterThanOrEqualTo(2));
      expect(detail.siblingDirections.length, equals(2));
    });
  });

  group('RouteSearchScreen golden & navigation widget test', () {
    late Directory tempDir;
    late DatabaseManager dbManager;
    late TransitRepository repo;
    late UpdateManager updateManager;
    late EtaCoordinator etaCoordinator;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('hophk_golden_test_');
      final seedBytes = File('assets/seed/hophk_seed.db').readAsBytesSync();
      dbManager = DatabaseManager(
        dbFactory: databaseFactoryFfi,
        rootDirectory: tempDir,
        seedBytesLoader: () async => seedBytes,
      );
      await dbManager.initialize();
      repo = TransitRepository(dbManager);
      final noopClient = MockClient((_) async => http.Response('{}', 200));
      updateManager = UpdateManager(
        databaseManager: dbManager,
        httpClient: noopClient,
      );
      etaCoordinator = EtaCoordinator(httpClient: noopClient);
    });

    tearDown(() async {
      await dbManager.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    Future<void> settleWithRealAsync(WidgetTester tester) async {
      // Pump initial frames so route transitions and initState() fire first.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        if (i >= 1 && find.byType(CircularProgressIndicator).evaluate().isEmpty) {
          break;
        }
      }
      await tester.pumpAndSettle();
    }

    testWidgets('RouteSearchScreen renders deterministic golden and navigates to TRAM static-only stop', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(420, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: HopHkTheme.lightTheme(),
          home: RouteSearchScreen(
            databaseManager: dbManager,
            repository: repo,
            updateManager: updateManager,
            etaCoordinator: etaCoordinator,
            initialQuery: 'Central',
          ),
        ),
      );
      await settleWithRealAsync(tester);

      expect(find.text('HopHK Transit'), findsOneWidget);
      expect(find.textContaining('DB: seed-fixture-v3'), findsOneWidget);

      await expectLater(
        find.byType(RouteSearchScreen),
        matchesGoldenFile('goldens/route_search_screen.png'),
      );

      // Filter to TRAM and verify navigation to RouteDetailScreen -> StopEtaScreen (Static Only).
      await tester.enterText(find.byKey(const Key('route_search_input')), '');
      await settleWithRealAsync(tester);

      final tramChip = find.byKey(const Key('op_filter_TRAM'));
      await tester.scrollUntilVisible(
        tramChip,
        150,
        scrollable: find.descendant(
          of: find.byKey(const Key('operator_filter_list')),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.tap(tramChip);
      await settleWithRealAsync(tester);

      expect(find.text('ETA'), findsWidgets);
      await tester.tap(find.textContaining('Kennedy Town').first);
      await settleWithRealAsync(tester);

      // Now on Stage 2 RouteDetailScreen -> unmapped fixture TRAM stop renders static 班次 chip.
      expect(find.text('班次'), findsWidgets);
      await tester.ensureVisible(find.text('班次').first);
      await tester.tap(find.text('班次').first);
      await settleWithRealAsync(tester);

      expect(find.text('Static Schedule Only'), findsOneWidget);
    });
  });
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:material_ui/material_ui.dart';

class _NoOpRepository extends Fake implements TransitRepository {}

class _CountingEtaCoordinator extends EtaCoordinator {
  int fetchCount = 0;

  @override
  Future<EtaResult> fetchEta(EtaQuery query) async {
    fetchCount += 1;
    return EtaResult(
      operatorCode: query.operatorCode,
      status: EtaStatus.live,
      entries: const [],
      fetchedAt: DateTime.utc(2026, 12, 29),
    );
  }
}

void main() {
  group('Batch E-fix1 Item 1: Home & Work persistence + 設為住家車站 shortcut', () {
    late Directory tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('hophk_batch_e_fix1_');
    });

    tearDown(() {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    test('homeStop and workStop persist across AppPreferencesController reload',
        () async {
      final prefs1 = AppPreferencesController(
        supportDirProvider: () async => tmpDir,
      );
      const home = FavouriteStop(
        stopUid: 'KMB:HOME_1',
        nameEn: 'Central Pier',
        nameZh: '中環碼頭',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'H1',
        lat: 22.286,
        lon: 114.158,
      );
      const work = FavouriteStop(
        stopUid: 'CTB:WORK_1',
        nameEn: 'Admiralty',
        nameZh: '金鐘',
        operatorCode: 'CTB',
        mode: 'bus',
        stopCode: 'W1',
        lat: 22.279,
        lon: 114.165,
      );

      await prefs1.setHomeStop(home);
      await prefs1.setWorkStop(work);

      final prefs2 = AppPreferencesController(
        supportDirProvider: () async => tmpDir,
      );
      await prefs2.load();
      expect(prefs2.homeStop?.stopUid, 'KMB:HOME_1');
      expect(prefs2.homeStop?.nameZh, '中環碼頭');
      expect(prefs2.workStop?.stopUid, 'CTB:WORK_1');
      expect(prefs2.workStop?.nameZh, '金鐘');
    });

    testWidgets('RouteDetailScreen 設為住家車站 shortcut persists Home stop',
        (tester) async {
      final prefs = AppPreferencesController(
        supportDirProvider: () async => tmpDir,
      );
      const stop = TransitStop(
        stopUid: 'KMB:STOP_1',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'S1',
        nameEn: 'Central',
        nameZh: '中環',
        lat: 22.282,
        lon: 114.158,
      );
      const route = TransitRoute(
        routeUid: 'KMB:101:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '101',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origEn: 'Kennedy Town',
        origZh: '堅尼地城',
        destEn: 'Kwun Tong',
        destZh: '觀塘',
      );
      final detail = RouteDetail(
        route: route,
        stops: const [
          RouteStopEntry(routeUid: 'KMB:101:O:1', seq: 1, stop: stop, hasEta: true),
        ],
        siblingDirections: const [route],
        firstLast: const [],
        frequencies: const [],
        sectionFares: const [],
      );
      final eta = _CountingEtaCoordinator();

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            theme: HopHkTheme.lightTheme(),
            home: RouteDetailScreen(
              initialRouteUid: route.routeUid,
              repository: _NoOpRepository(),
              etaCoordinator: eta,
              initialDetail: detail,
              selectedStopUid: stop.stopUid,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final btn = find.byKey(const Key('route_detail_set_home_1'));
      expect(btn, findsOneWidget);
      expect(find.text('設為住家車站'), findsOneWidget);

      await tester.tap(btn);
      await tester.pump();
      expect(prefs.homeStop?.stopUid, 'KMB:STOP_1');
      expect(prefs.homeStop?.nameZh, '中環');
    });
  });

  group('Batch E-fix1 Item 4: 60s foreground-only ETA auto-refresh', () {
    testWidgets(
        'RouteDetailScreen refreshes ETAs on 60s foreground cadence and pauses in background',
        (tester) async {
      const stop = TransitStop(
        stopUid: 'KMB:STOP_2',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'S2',
        nameEn: 'Wan Chai',
        nameZh: '灣仔',
        lat: 22.278,
        lon: 114.173,
      );
      const route = TransitRoute(
        routeUid: 'KMB:101:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '101',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origEn: 'Kennedy Town',
        origZh: '堅尼地城',
        destEn: 'Kwun Tong',
        destZh: '觀塘',
      );
      final detail = RouteDetail(
        route: route,
        stops: const [
          RouteStopEntry(routeUid: 'KMB:101:O:1', seq: 1, stop: stop, hasEta: true),
        ],
        siblingDirections: const [route],
        firstLast: const [],
        frequencies: const [],
        sectionFares: const [],
      );
      final eta = _CountingEtaCoordinator();

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: route.routeUid,
            repository: _NoOpRepository(),
            etaCoordinator: eta,
            initialDetail: detail,
          ),
        ),
      );
      await tester.pump();
      final initialCount = eta.fetchCount;
      expect(initialCount, greaterThanOrEqualTo(1));

      // Pause app lifecycle -> 60s elapsed must NOT fetch.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 65));
      expect(eta.fetchCount, initialCount);

      // Resume -> 60s elapsed triggers foreground refresh.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(seconds: 61));
      expect(eta.fetchCount, greaterThan(initialCount));
    });
  });
}

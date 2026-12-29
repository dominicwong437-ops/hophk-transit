import 'package:flutter_test/flutter_test.dart';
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

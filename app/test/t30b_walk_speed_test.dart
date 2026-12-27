import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/reminders/journey_reminder_service.dart';
import 'package:hophk_transit/routing/mtr_exit_recommender.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/walk_model.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('AppPreferencesController persists walkSpeedMps, clamps 0.6-2.0, and large-text never overrides silently', () async {
    final tempDir = Directory.systemTemp.createTempSync('hophk_t30b_');
    try {
      final prefs1 = AppPreferencesController(supportDirProvider: () async => tempDir);
      expect(prefs1.walkSpeedMps, 1.2); // default

      await prefs1.setWalkSpeedMps(0.2);
      expect(prefs1.walkSpeedMps, 0.6); // clamped low
      await prefs1.setWalkSpeedMps(3.5);
      expect(prefs1.walkSpeedMps, 2.0); // clamped high
      await prefs1.setWalkSpeedMps(1.6);
      expect(prefs1.walkSpeedMps, 1.6);

      // Toggling elderly large-text mode MUST NOT override user's walk speed.
      await prefs1.setLargeTextMode(true);
      expect(prefs1.walkSpeedMps, 1.6);

      // Reload from disk -> persisted.
      final prefs2 = AppPreferencesController(supportDirProvider: () async => tempDir);
      await prefs2.load();
      expect(prefs2.walkSpeedMps, 1.6);
      expect(prefs2.largeTextMode, isTrue);
    } finally {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('nearby stop walk minutes halve at 1.6 m/s vs 0.8 m/s', () {
    final slowMin = AppPreferencesController.estimateWalkMinutes(400, 0.8);
    final fastMin = AppPreferencesController.estimateWalkMinutes(400, 1.6);
    expect(slowMin, 11); // 400*1.3/0.8 = 650s -> 11m
    expect(fastMin, 6); // 400*1.3/1.6 = 325s -> 6m
    expect(fastMin, lessThan(slowMin));
  });

  test('MTR exit recommendation walk time halves at 1.6 m/s vs 0.8 m/s', () {
    const exits = [
      MtrExitPoint(stationCode: 'CEN', exitCode: 'E', lat: 22.2825, lon: 114.1592),
    ];
    final slow = recommendMtrExit(
      targetLat: 22.2860,
      targetLon: 114.1620,
      centroidLat: 22.2819,
      centroidLon: 114.1585,
      exits: exits,
      walkSpeedMps: 0.8,
    );
    final fast = recommendMtrExit(
      targetLat: 22.2860,
      targetLon: 114.1620,
      centroidLat: 22.2819,
      centroidLon: 114.1585,
      exits: exits,
      walkSpeedMps: 1.6,
    );
    expect(fast.walkSec, lessThan(slow.walkSec));
    expect((slow.walkSec / fast.walkSec).round(), 2);
  });

  test('WalkModel scales walk duration with speed (0.8 vs 1.6 m/s halves)', () {
    final modelSlow = WalkModel(const RoutingConfig(walkSpeedMps: 0.8));
    final modelFast = WalkModel(const RoutingConfig(walkSpeedMps: 1.6));
    final slow = modelSlow.estimate(
      fromId: 'A',
      fromLat: 22.2819,
      fromLon: 114.1580,
      toId: 'B',
      toLat: 22.2855,
      toLon: 114.1610,
    );
    final fast = modelFast.estimate(
      fromId: 'A',
      fromLat: 22.2819,
      fromLon: 114.1580,
      toId: 'B',
      toLat: 22.2855,
      toLon: 114.1610,
    );
    expect(fast.durationSec, lessThan(slow.durationSec));
    expect((slow.durationSec / fast.durationSec).round(), 2);
  });

  test('leave-by plan shifts earlier for slower walkToStop', () {
    final dep = DateTime.utc(2026, 12, 27, 8, 30, 0);
    final slowLeave = computeLeaveBy(
      departureTime: dep,
      walkToStop: Duration(
        minutes: AppPreferencesController.estimateWalkMinutes(400, 0.8),
      ),
      buffer: const Duration(minutes: 3),
    );
    final fastLeave = computeLeaveBy(
      departureTime: dep,
      walkToStop: Duration(
        minutes: AppPreferencesController.estimateWalkMinutes(400, 1.6),
      ),
      buffer: const Duration(minutes: 3),
    );
    expect(slowLeave.latestLeaveTime.isBefore(fastLeave.latestLeaveTime), isTrue);
  });

  testWidgets('JourneyPlannerScreen syncs walkSpeedMps from prefs and updates prefs on change', (tester) async {
    final tempDir = Directory.systemTemp.createTempSync('hophk_t30b_widget_');
    try {
      final prefs = AppPreferencesController(supportDirProvider: () async => tempDir);
      await tester.runAsync(() => prefs.setWalkSpeedMps(0.8));

      final dm = DatabaseManager();
      final repo = TransitRepository(dm);

      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            home: JourneyPlannerScreen(
              databaseManager: dm,
              repository: repo,
              etaCoordinator: EtaCoordinator(),
              enableEtaEnrichment: false,
              autoRefreshInterval: Duration.zero,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final dropdownFinder = find.byKey(const Key('planner_walk_speed_dropdown'));
      expect(dropdownFinder, findsOneWidget);
      expect(tester.widget<DropdownButton<double>>(dropdownFinder).value, 0.8);

      // Change dropdown to 1.6 m/s -> UI updates and persists to prefs.
      await tester.ensureVisible(dropdownFinder);
      await tester.tap(dropdownFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.text('1.6 m/s').last);
      await tester.pumpAndSettle();

      expect(tester.widget<DropdownButton<double>>(dropdownFinder).value, 1.6);
      expect(prefs.walkSpeedMps, 1.6);
    } finally {
      tempDir.deleteSync(recursive: true);
    }
  });
}

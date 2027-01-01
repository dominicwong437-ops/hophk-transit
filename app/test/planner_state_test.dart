import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/planner_state.dart';
import 'package:path/path.dart' as p;

void main() {
  group('PlannerEndpoint & PlannerStateStore', () {
    test('PlannerEndpoint round-trips JSON and handles isGps displayLabel', () {
      const gps = PlannerEndpoint(
        label: 'Central GPS',
        lat: 22.2819,
        lng: 114.1581,
        isGps: true,
      );
      expect(gps.displayLabel, '目前位置');
      final decodedGps = PlannerEndpoint.tryFromJson(gps.toJson());
      expect(decodedGps, isNotNull);
      expect(decodedGps!.isGps, isTrue);
      expect(decodedGps.label, '目前位置');
      expect(decodedGps.displayLabel, '目前位置');
      expect(decodedGps.lat, 22.2819);
      expect(decodedGps.lng, 114.1581);

      const stop = PlannerEndpoint(
        label: '中環',
        lat: 22.282,
        lng: 114.158,
        stopId: 'MTR:CEN',
      );
      final decodedStop = PlannerEndpoint.tryFromJson(stop.toJson());
      expect(decodedStop, stop);
      expect(decodedStop!.stopId, 'MTR:CEN');

      expect(PlannerEndpoint.tryFromJson({'label': 'bad'}), isNull);
      expect(
        PlannerEndpoint.tryFromJson(
          {'label': 'nan', 'lat': double.nan, 'lng': 114.1},
        ),
        isNull,
      );
    });

    test('addHistory dedupes OD, moves to top, caps at 10 FIFO, and clears', () {
      final store = PlannerStateStore();
      PlannerEndpoint ep(int i) => PlannerEndpoint(
            label: 'S$i',
            lat: 22.2 + i * 0.001,
            lng: 114.1 + i * 0.001,
            stopId: 'STOP:$i',
          );

      for (var i = 0; i < 12; i++) {
        store.addHistory(ep(i), ep(i + 100), usedAtMs: 1000 + i);
      }
      expect(store.history.length, 10);
      // Oldest 0 and 1 evicted; newest 11 is at index 0.
      expect(store.history.first.origin.stopId, 'STOP:11');
      expect(store.history.last.origin.stopId, 'STOP:2');

      // Re-adding an existing OD moves it to index 0 without duplicating.
      store.addHistory(ep(5), ep(105), usedAtMs: 9999);
      expect(store.history.length, 10);
      expect(store.history.first.origin.stopId, 'STOP:5');
      expect(store.history.first.usedAtMs, 9999);
      expect(
        store.history.where((e) => e.origin.stopId == 'STOP:5').length,
        1,
      );

      // JSON round-trip preserves endpoints, settings, and history.
      store.saveLastEndpoints(ep(5), ep(105));
      store.saveSettings(
        const PlannerSettings(
          fareProfile: 'joyYou',
          departMode: 'custom',
          rankingMode: 'cheapest',
        ),
      );
      final restored = PlannerStateStore()..loadFromJson(store.toJson());
      expect(restored.lastOrigin, ep(5));
      expect(restored.lastDest, ep(105));
      expect(restored.settings.fareProfile, 'joyYou');
      expect(restored.settings.departMode, 'custom');
      expect(restored.settings.rankingMode, 'cheapest');
      expect(restored.history.length, 10);
      expect(restored.history.first.origin.stopId, 'STOP:5');

      restored.clearHistory();
      expect(restored.history, isEmpty);
    });
  });

  group('AppPreferencesController planner delegation', () {
    late Directory tmpDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('planner_state_test_');
    });

    tearDown(() async {
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('persists endpoints, settings, history and clears cleanly', () async {
      final prefs = AppPreferencesController(
        supportDirProvider: () async => tmpDir,
      );
      await prefs.load();

      const orig = PlannerEndpoint(
        label: 'GPS',
        lat: 22.31,
        lng: 114.17,
        isGps: true,
      );
      const dest = PlannerEndpoint(
        label: '尖沙咀',
        lat: 22.297,
        lng: 114.172,
        stopId: 'MTR:TST',
      );
      await prefs.savePlannerEndpoints(orig, dest);
      await prefs.savePlannerSettings(
        const PlannerSettings(
          fareProfile: 'joyYou',
          departMode: 'custom',
          rankingMode: 'leastWalking',
        ),
      );
      await prefs.recordPlannerHistory(orig, dest, usedAtMs: 12345);

      final reloaded = AppPreferencesController(
        supportDirProvider: () async => tmpDir,
      );
      await reloaded.load();
      expect(reloaded.plannerState.lastOrigin?.displayLabel, '目前位置');
      expect(reloaded.plannerState.lastDest?.stopId, 'MTR:TST');
      expect(reloaded.plannerFareProfile, 'joyYou');
      expect(reloaded.plannerDepartMode, 'custom');
      expect(reloaded.plannerRankingFilter, 'leastWalking');
      expect(reloaded.plannerState.history.length, 1);

      await reloaded.clearPlannerHistory();
      final reloadedAfterClear = AppPreferencesController(
        supportDirProvider: () async => tmpDir,
      );
      await reloadedAfterClear.load();
      expect(reloadedAfterClear.plannerState.history, isEmpty);
    });

    test('loads legacy flat-key JSON without plannerState object', () async {
      final file = File(p.join(tmpDir.path, 'app_preferences.json'));
      await file.writeAsString(
        jsonEncode({
          'plannerOriginLabel': '沙田',
          'plannerDestLabel': '中環',
          'plannerDepartMode': 'custom',
          'plannerFareProfile': 'joyYou',
          'plannerRankingFilter': 'fewestTransfers',
        }),
      );
      final prefs = AppPreferencesController(
        supportDirProvider: () async => tmpDir,
      );
      await prefs.load();
      expect(prefs.plannerOriginLabel, '沙田');
      expect(prefs.plannerDestLabel, '中環');
      expect(prefs.plannerDepartMode, 'custom');
      expect(prefs.plannerFareProfile, 'joyYou');
      expect(prefs.plannerRankingFilter, 'fewestTransfers');
    });
  });
}

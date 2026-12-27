import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/traffic_news_filter.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/disruptions/disruption_models.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/map/location_provider.dart';
import 'package:hophk_transit/reminders/journey_reminder_service.dart';
import 'package:hophk_transit/routing/disruption_overlay.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/settings_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/traffic_news_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakePermSource implements NotificationPermissionSource {
  int requestCalls = 0;

  @override
  Future<NotificationPermissionStatus> getNotificationPermissionStatus() async =>
      NotificationPermissionStatus.denied;

  @override
  Future<ReminderPermissionResult> requestNotificationPermission() async {
    requestCalls++;
    return ReminderPermissionResult.granted;
  }

  @override
  Future<bool> canScheduleExactAlarms() async => true;

  @override
  Future<void> openAppSettings() async {}

  @override
  Future<void> openExactAlarmSettings() async {}
}

void main() {
  group('UI Stage 4 — isExcludedMainlandOrHsrNews', () {
    test('blocks HSR / XRL / Mainland / cross-boundary keywords (TC/SC/EN)', () {
      final blockedSamples = [
        '高鐵香港段服務調整',
        '廣深港高速鐵路延誤',
        '西九龍高鐵站特別安排',
        'XRL service advisory today',
        'High Speed Rail suspended',
        '往返內地口岸交通消息',
        '大陆旅客特别安排',
        '深圳灣口岸擠塞',
        '廣州南站列車延誤',
        '珠海拱北關閘輪候',
        '蓮塘口岸特別交通安排',
        '皇崗口岸巴士改道',
        '福田口岸人潮管制',
        'Cross-boundary Mainland coach delay',
      ];
      for (final sample in blockedSamples) {
        expect(
          isExcludedMainlandOrHsrNews(sample),
          isTrue,
          reason: 'Expected blocked: $sample',
        );
      }
    });

    test('allows genuine Hong Kong local transit and road news', () {
      final allowedSamples = [
        '紅磡海底隧道九龍入口車多',
        '彌敦道往尖沙咀方向交通擠塞',
        '東鐵綫信號故障',
        '九巴 81 號線改道行駛',
        '屯門公路往九龍方向意外',
        'Island Line train service delayed',
      ];
      for (final sample in allowedSamples) {
        expect(
          isExcludedMainlandOrHsrNews(sample),
          isFalse,
          reason: 'Expected allowed: $sample',
        );
      }
    });
  });

  group('UI Stage 4 — TrafficNewsScreen', () {
    testWidgets('renders exact 10 MTR heavy rail lines (no 高鐵), zero 服務正常 prose, and filtered HK-only TD news', (tester) async {
      final nowUtc = DateTime.utc(2026, 12, 28, 3, 0);
      final snap = DisruptionSnapshot(
        fetchedAtUtc: nowUtc,
        incidents: [
          TrafficIncident(
            id: 'hk-1',
            titleEn: 'Cross-Harbour Tunnel traffic slow',
            titleCn: '紅磡海底隧道交通繁忙',
            contentEn: 'Heavy traffic towards Hong Kong Island.',
            contentCn: '往港島方向車多行車緩慢。',
            statusEn: 'ACTIVE',
            statusCn: '生效',
            observedAtUtc: nowUtc.subtract(const Duration(minutes: 12)),
            expiresAtUtc: nowUtc.add(const Duration(minutes: 60)),
            severity: DisruptionSeverity.delayed,
            isRail: false,
            isCleared: false,
            corridorId: 'CHT',
          ),
          TrafficIncident(
            id: 'hsr-blocked',
            titleEn: 'High Speed Rail (XRL) delay',
            titleCn: '廣深港高鐵列車延誤',
            contentEn: 'XRL services to Shenzhen North affected.',
            contentCn: '往深圳北高鐵班次受影響。',
            statusEn: 'ACTIVE',
            statusCn: '生效',
            observedAtUtc: nowUtc.subtract(const Duration(minutes: 5)),
            expiresAtUtc: nowUtc.add(const Duration(minutes: 60)),
            severity: DisruptionSeverity.delayed,
            isRail: true,
            isCleared: false,
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: TrafficNewsScreen(
            initialSnapshot: snap,
            nowFn: () => nowUtc,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Exact 10 heavy rail lines rendered.
      expect(kMtrHeavyRailLines.length, 10);
      for (final line in kMtrHeavyRailLines) {
        expect(find.byKey(Key('mtr_line_card_${line.code}')), findsOneWidget);
        expect(find.text(line.nameZh), findsOneWidget);
      }

      // Strictly NO 高鐵 / 城際 / 輕鐵 or redundant status prose.
      expect(find.textContaining('高鐵'), findsNothing);
      expect(find.textContaining('城際'), findsNothing);
      expect(find.textContaining('輕鐵'), findsNothing);
      expect(find.textContaining('服務正常'), findsNothing);
      expect(find.textContaining('服務中'), findsNothing);

      // HK-local TD news shown; HSR/Shenzhen news excluded.
      await tester.scrollUntilVisible(
        find.byKey(const Key('traffic_news_card_hk-1')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('紅磡海底隧道交通繁忙'), findsOneWidget);
      expect(find.byKey(const Key('traffic_news_card_hsr-blocked')), findsNothing);
    });
  });

  group('UI Stage 4 — Settings Upgrades', () {
    testWidgets('notification Switch, font-size selector, theme mode switcher, and 還原規劃預設值 work cleanly', (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('hophk_uis4_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final prefs = AppPreferencesController(
        supportDirProvider: () async => tempDir,
      );
      await tester.runAsync(() async {
        await prefs.setPlannerState(
          originLabel: '沙田站',
          destLabel: '中環',
          departMode: 'scheduled',
          fareProfile: 'joyYou',
          rankingFilter: 'cheapest',
        );
      });
      final perms = _FakePermSource();

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: AnimatedBuilder(
            animation: prefs,
            builder: (context, _) => MaterialApp(
              theme: HopHkTheme.lightTheme(),
              darkTheme: HopHkTheme.darkTheme(),
              themeMode: prefs.themeMode,
              home: SettingsScreen(permissionSource: perms),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Interactive notification Switch triggers OS permission request.
      final switchFinder = find.byKey(const Key('settings_notif_switch'));
      expect(switchFinder, findsOneWidget);
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(perms.requestCalls, 1);

      // Font size selector persists 1.3x.
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings_font_size_selector')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('特大 (1.3x)'));
      await tester.pumpAndSettle();
      expect(prefs.fontScale, closeTo(1.3, 1e-6));

      // Theme mode selector switches light -> dark -> system.
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings_theme_mode_selector')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('深色'));
      await tester.pumpAndSettle();
      expect(prefs.themeMode, ThemeMode.dark);
      await tester.tap(find.text('跟隨系統'));
      await tester.pumpAndSettle();
      expect(prefs.themeMode, ThemeMode.system);

      // Reset planner defaults genuinely clears saved origin/dest/depart/fare/ranking.
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings_reset_planner_button')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings_reset_planner_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings_reset_planner_confirm')));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(prefs.plannerOriginLabel, isNull);
      expect(prefs.plannerDestLabel, isNull);
      expect(prefs.plannerDepartMode, 'now');
      expect(prefs.plannerFareProfile, 'adult');
      expect(prefs.plannerRankingFilter, 'fastest');
      expect(prefs.plannerResetSeq, 1);
      expect(find.text('已還原規劃預設值'), findsOneWidget);
    });
  });

  group('UI Stage 4b — Auto-Update/GPS Toggles & Locate Buttons', () {
    testWidgets('自動更新資料 and 開啟 GPS 定位 switches persist state', (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('hophk_uis4b_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final prefs = AppPreferencesController(
        supportDirProvider: () async => tempDir,
      );
      final fakeLoc = _FakeLocationProvider();

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            theme: HopHkTheme.lightTheme(),
            home: SettingsScreen(
              permissionSource: _FakePermSource(),
              locationProvider: fakeLoc,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const Key('settings_auto_update_switch')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(prefs.autoUpdateData, isTrue);
      await tester.tap(find.byKey(const Key('settings_auto_update_switch')));
      await tester.pumpAndSettle();
      expect(prefs.autoUpdateData, isFalse);

      await tester.scrollUntilVisible(
        find.byKey(const Key('settings_gps_switch')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(prefs.gpsEnabled, isTrue);
      await tester.tap(find.byKey(const Key('settings_gps_switch')));
      await tester.pumpAndSettle();
      expect(prefs.gpsEnabled, isFalse);
      await tester.tap(find.byKey(const Key('settings_gps_switch')));
      await tester.pumpAndSettle();
      expect(prefs.gpsEnabled, isTrue);
      expect(fakeLoc.calls, 1);
    });

    testWidgets('home_map_locate_button exists on HomeMapFirstScreen and triggers locate callback', (tester) async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      var tapped = false;
      final fakeLoc = _FakeLocationProvider();
      final repo = TransitRepository(DatabaseManager());

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: HomeMapFirstScreen(
              repository: repo,
              etaCoordinator: EtaCoordinator(),
              onOpenSearch: () {},
              onOpenSettings: () {},
              onOpenOfflineMap: () {},
              locationProvider: fakeLoc,
              onLocatePressed: () => tapped = true,
              initialDepartures: const [],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('home_map_locate_button')), findsOneWidget);
      await tester.tap(find.byKey(const Key('home_map_locate_button')));
      await tester.pumpAndSettle();
      expect(tapped, isTrue);
      expect(fakeLoc.calls, 1);
    });

    testWidgets('planner_origin_locate_button exists on JourneyPlannerScreen and populates Origin from GPS', (tester) async {
      final fakeLoc = _FakeLocationProvider();
      final dm = DatabaseManager();
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dm,
            repository: TransitRepository(dm),
            etaCoordinator: EtaCoordinator(),
            locationProvider: fakeLoc,
            enableEtaEnrichment: false,
            autoRefreshInterval: Duration.zero,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('planner_origin_locate_button')), findsOneWidget);
      await tester.tap(find.byKey(const Key('planner_origin_locate_button')));
      await tester.pumpAndSettle();
      expect(fakeLoc.calls, 1);
      expect(find.textContaining('目前位置'), findsOneWidget);
    });
  });
}

class _FakeLocationProvider implements LocationProvider {
  int calls = 0;

  @override
  Future<LocationResult> requestCurrentPosition() async {
    calls++;
    return const LocationResult.granted(lat: 22.3049, lon: 114.1716);
  }
}

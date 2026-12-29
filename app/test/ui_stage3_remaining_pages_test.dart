import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/reminders/journey_reminder_service.dart';
import 'package:hophk_transit/ui/favourites_placeholder_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/settings_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeEtaCoordinator extends EtaCoordinator {
  _FakeEtaCoordinator(this._result);
  final EtaResult _result;

  @override
  Future<EtaResult> fetchEta(EtaQuery query) async => _result;
}

class _FakePermissionSource implements NotificationPermissionSource {
  @override
  Future<NotificationPermissionStatus> getNotificationPermissionStatus() async =>
      NotificationPermissionStatus.denied;

  @override
  Future<ReminderPermissionResult> requestNotificationPermission() async =>
      ReminderPermissionResult.granted;

  @override
  Future<bool> canScheduleExactAlarms() async => false;

  @override
  Future<void> openAppSettings() async {}

  @override
  Future<void> openExactAlarmSettings() async {}
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  const forbiddenStatusWords = [
    '服務正常',
    '服務中',
    '延誤或部分受阻',
    '暫停服務或嚴重受阻',
    '不在服務時間',
  ];

  group('UI Stage 3 — Stop ETA', () {
    testWidgets('renders clean header with walk tag, official badge, multi-ETA minutes, dot-only status, and NO share button', (tester) async {
      final now = DateTime.utc(2026, 12, 28, 2, 0);
      final fakeRes = EtaResult(
        operatorCode: 'KMB',
        status: EtaStatus.live,
        fetchedAt: now,
        dataTimestamp: now,
        entries: [
          EtaEntry(
            etaTime: now.add(const Duration(minutes: 3)),
            minutes: 3,
            destinationEn: 'Jordan',
            destinationZh: '佐敦',
          ),
          EtaEntry(
            etaTime: now.add(const Duration(minutes: 11)),
            minutes: 11,
            destinationEn: 'Jordan',
            destinationZh: '佐敦',
          ),
          EtaEntry(
            etaTime: now.add(const Duration(minutes: 20)),
            minutes: 20,
            destinationEn: 'Jordan',
            destinationZh: '佐敦',
          ),
        ],
      );

      const route = TransitRoute(
        routeUid: 'KMB:81:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '81',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '禾輋',
        origEn: 'Wo Che',
        destZh: '佐敦',
        destEn: 'Jordan',
        active: true,
      );
      const stopEntry = RouteStopEntry(
        routeUid: 'KMB:81:O:1',
        seq: 1,
        hasEta: true,
        stop: TransitStop(
          stopUid: 'KMB:ST01',
          operatorCode: 'KMB',
          mode: 'bus',
          stopCode: 'ST01',
          nameZh: '沙田市中心',
          nameEn: 'Sha Tin Central',
          lat: 22.3820,
          lon: 114.1880,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: route.routeUid,
            selectedStopUid: 'KMB:ST01',
            repository: TransitRepository(DatabaseManager()),
            etaCoordinator: _FakeEtaCoordinator(fakeRes),
            nowFn: () => now,
            initialDetail: const RouteDetail(
              route: route,
              stops: [stopEntry],
              firstLast: [],
              siblingDirections: [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('沙田市中心'), findsOneWidget);
      expect(find.text('81'), findsOneWidget);
      expect(find.text('KMB'), findsNothing);
      expect(find.byKey(const Key('route_detail_inline_eta_1')), findsOneWidget);
      expect(find.text('3 · 11 · 20 分'), findsOneWidget);
      expect(find.byType(ServiceStatusIndicator), findsOneWidget);
      expect(find.byIcon(Icons.share), findsNothing);
      for (final word in forbiddenStatusWords) {
        expect(find.textContaining(word), findsNothing);
      }
    });
  });

  group('UI Stage 3 — Favourites', () {
    testWidgets('renders side-by-side 屋企/公司 prompt cards and pinned rows with operator badge & status dot', (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('hophk_uis3_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final prefs = AppPreferencesController(
        supportDirProvider: () async => tempDir,
      );
      await tester.runAsync(() async {
        await prefs.toggleFavouriteRoute(
          const FavouriteRoute(
            routeUid: 'KMB:81:O:1',
            operatorCode: 'KMB',
            routeCode: '81',
            destEn: 'Jordan',
            destZh: '佐敦',
          ),
        );
        await prefs.toggleFavouriteStop(
          const FavouriteStop(
            stopUid: 'KMB:ST01',
            nameEn: 'Sha Tin Central',
            nameZh: '沙田市中心',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: 'ST01',
            lat: 22.3820,
            lon: 114.1880,
          ),
        );
      });

      final repo = TransitRepository(DatabaseManager());
      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            theme: HopHkTheme.lightTheme(),
            home: FavouritesTabScreen(
              repository: repo,
              etaCoordinator: EtaCoordinator(),
              onOpenPlanner: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('favourites_home_card')), findsOneWidget);
      expect(find.byKey(const Key('favourites_work_card')), findsOneWidget);
      expect(find.text('屋企'), findsOneWidget);
      expect(find.text('公司'), findsOneWidget);
      expect(find.text('點擊設定'), findsNWidgets(2));
      expect(find.byKey(const Key('fav_route_KMB:81:O:1')), findsOneWidget);
      expect(find.byKey(const Key('fav_stop_KMB:ST01')), findsOneWidget);
      expect(find.text('81'), findsOneWidget);
      expect(find.text('往 佐敦'), findsOneWidget);
      expect(find.text('沙田市中心'), findsOneWidget);
      expect(find.byType(ServiceStatusIndicator), findsNWidgets(2));
    });
  });

  group('UI Stage 3 — Unified Settings Hub', () {
    testWidgets('nests Reminders, Offline Map & Data Manager, permissions, walk speed/theme, About/Licences, and zero excluded features', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: SettingsScreen(
            permissionSource: _FakePermissionSource(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Section headers and key entries.
      expect(find.text('通知與提醒'), findsOneWidget);
      expect(find.text('提醒管理'), findsOneWidget);
      expect(find.byKey(const Key('settings_notif_status')), findsOneWidget);
      expect(find.byKey(const Key('settings_exact_alarm_status')), findsNothing);
      expect(find.text('離線地圖及資料'), findsWidgets);

      // Scroll to lower grouped sections.
      await tester.scrollUntilVisible(
        find.text('步行速度'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('步行與顯示'), findsOneWidget);
      expect(find.text('步行速度'), findsOneWidget);
      expect(find.text('外觀主題'), findsOneWidget);
      expect(find.text('淺色'), findsOneWidget);
      expect(find.text('深色'), findsOneWidget);
      expect(find.text('跟隨系統'), findsNothing);

      await tester.scrollUntilVisible(
        find.byKey(const Key('settings_about_tile')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('關於與授權'), findsWidgets);

      // Strictly zero excluded features.
      for (final excluded in ['補貼', '語音', '分享', '無障礙', '避雨', '小工具']) {
        expect(find.textContaining(excluded), findsNothing);
      }
      expect(find.byIcon(Icons.mic), findsNothing);
      expect(find.byIcon(Icons.share), findsNothing);
      expect(find.byIcon(Icons.eco), findsNothing);
      expect(find.byIcon(Icons.savings), findsNothing);

      // Navigate into Reminders sub-page.
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings_reminders_tile')),
        -200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings_reminders_tile')));
      await tester.pumpAndSettle();
      expect(find.byType(RemindersScreen), findsOneWidget);
      expect(find.text('暫無啟用的提醒'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // Navigate into Offline Map & Data Manager sub-page.
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings_offline_map_data_tile')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings_offline_map_data_tile')));
      await tester.pumpAndSettle();
      expect(find.byType(OfflineMapDataScreen), findsOneWidget);
      expect(find.textContaining('PMTiles z10–z15'), findsOneWidget);
      expect(find.textContaining('OpenStreetMap · Protomaps'), findsOneWidget);
      expect(find.textContaining('Schema v3'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // Navigate into About & Licences sub-page.
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings_about_tile')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings_about_tile')));
      await tester.pumpAndSettle();
      expect(find.byType(AboutLicencesScreen), findsOneWidget);
      expect(find.textContaining('CSDI'), findsWidgets);
      expect(find.text(kRouteShapeAttribution), findsOneWidget);
      expect(find.textContaining('ODbL'), findsWidgets);
    });
  });
}

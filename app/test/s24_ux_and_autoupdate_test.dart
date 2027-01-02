import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/config/app_config.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/data/update_manager.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/main.dart';
import 'package:hophk_transit/reminders/journey_reminder_service.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
import 'package:hophk_transit/ui/settings_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _EmptyDatabase implements Database {
  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) async => const [];

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async => const [];

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDbManager extends DatabaseManager {
  _FakeDbManager({
    required this.versionInfo,
    required this.isFixture,
  }) : super(dbFactory: databaseFactoryFfi);

  DatabaseVersionInfo versionInfo;
  final bool isFixture;
  final Database _emptyDb = _EmptyDatabase();

  @override
  bool get isInitialized => true;

  @override
  Database get database => _emptyDb;

  @override
  Future<DatabaseVersionInfo> initialize() async => versionInfo;

  @override
  DatabaseVersionInfo get currentVersionInfo => versionInfo;

  @override
  Future<bool> isFixtureSeedActive() async => isFixture;

  @override
  Future<void> close() async {}
}

class _FakeUpdateManager extends UpdateManager {
  _FakeUpdateManager({
    required super.databaseManager,
    required this.results,
  });

  final List<UpdateResult> results;
  int calls = 0;

  @override
  Future<UpdateResult> checkAndApplyUpdate({bool force = false}) async {
    final idx = calls < results.length ? calls : results.length - 1;
    calls++;
    return results[idx];
  }

  @override
  void dispose() {}
}

class _FakeRepository extends TransitRepository {
  _FakeRepository(super.databaseManager);

  @override
  Future<List<TransitRoute>> searchRoutes({
    String query = '',
    String? operatorFilter,
    int limit = 100,
  }) async => const [];

  @override
  Future<List<TransitStop>> findStopsInBounds({
    required double minLat,
    required double maxLat,
    required double minLon,
    required double maxLon,
    String? modeFilter,
    int limit = TransitRepository.kMaxSpatialCandidateLimit,
  }) async => const [];
}

class _FakePermissionSource implements NotificationPermissionSource {
  _FakePermissionSource({
    this.status = NotificationPermissionStatus.denied,
    this.exactAlarm = false,
  });

  NotificationPermissionStatus status;
  bool exactAlarm;
  int requestCalls = 0;
  int openAppSettingsCalls = 0;
  int openExactAlarmSettingsCalls = 0;

  @override
  Future<NotificationPermissionStatus> getNotificationPermissionStatus() async =>
      status;

  @override
  Future<ReminderPermissionResult> requestNotificationPermission() async {
    requestCalls++;
    status = NotificationPermissionStatus.granted;
    return ReminderPermissionResult.granted;
  }

  @override
  Future<bool> canScheduleExactAlarms() async => exactAlarm;

  @override
  Future<void> openAppSettings() async {
    openAppSettingsCalls++;
  }

  @override
  Future<void> openExactAlarmSettings() async {
    openExactAlarmSettingsCalls++;
  }
}

void main() {
  sqfliteFfiInit();
  const seedInfo = DatabaseVersionInfo(
    dataVersion: AppConfig.seedDataVersion,
    path: '/tmp/seed.db',
    sha256: 'abc',
    isSeed: true,
    hasLastKnownGood: false,
    activatedAt: '2026-12-27T00:00:00Z',
  );

  const liveInfo = DatabaseVersionInfo(
    dataVersion: '20261226T131102Z',
    path: '/tmp/live.db',
    sha256: 'def',
    isSeed: false,
    hasLastKnownGood: true,
    activatedAt: '2026-12-27T00:00:00Z',
  );

  group('S24 first-launch auto-update', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('hophk_s24_ux_');
    });

    tearDown(() async {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    testWidgets(
      'triggers auto-update on fixture seed, preserves fixture + shows Retry on failure, and retries cleanly',
      (tester) async {
        final db = _FakeDbManager(versionInfo: seedInfo, isFixture: true);
        final updater = _FakeUpdateManager(
          databaseManager: db,
          results: const [
            UpdateResult(
              status: UpdateStatus.networkError,
              message: 'offline',
            ),
            UpdateResult(
              status: UpdateStatus.updated,
              message: 'Updated to 20261226T131102Z',
            ),
          ],
        );
        final prefs = AppPreferencesController(
          supportDirProvider: () async => tempDir,
        );

        await tester.pumpWidget(
          HopHkApp(
            databaseManager: db,
            updateManager: updater,
            preferencesController: prefs,
            permissionSource: _FakePermissionSource(),
          ),
        );
        await tester.pumpAndSettle();

        expect(updater.calls, 1);
        expect(find.byKey(const Key('seed_auto_update_error_banner')), findsOneWidget);
        expect(find.byKey(const Key('seed_auto_update_retry_button')), findsOneWidget);

        await tester.tap(find.byKey(const Key('seed_auto_update_retry_button')));
        await tester.pumpAndSettle();

        expect(updater.calls, 2);
        expect(find.byKey(const Key('seed_auto_update_error_banner')), findsNothing);
      },
    );

    testWidgets(
      'silently checks for updates on live DB when autoUpdateData is enabled without showing seed banners',
      (tester) async {
        final db = _FakeDbManager(versionInfo: liveInfo, isFixture: false);
        final updater = _FakeUpdateManager(
          databaseManager: db,
          results: const [
            UpdateResult(status: UpdateStatus.upToDate, message: 'up to date'),
          ],
        );
        final prefs = AppPreferencesController(
          supportDirProvider: () async => tempDir,
        );

        await tester.pumpWidget(
          HopHkApp(
            databaseManager: db,
            updateManager: updater,
            preferencesController: prefs,
            permissionSource: _FakePermissionSource(),
          ),
        );
        await tester.pumpAndSettle();

        expect(updater.calls, 1);
        expect(find.byKey(const Key('seed_auto_update_banner')), findsNothing);
        expect(
          find.byKey(const Key('seed_auto_update_error_banner')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'does NOT auto-update on live DB when autoUpdateData is disabled',
      (tester) async {
        final db = _FakeDbManager(versionInfo: liveInfo, isFixture: false);
        final updater = _FakeUpdateManager(
          databaseManager: db,
          results: const [
            UpdateResult(status: UpdateStatus.upToDate, message: 'up to date'),
          ],
        );
        final prefs = AppPreferencesController(
          supportDirProvider: () async => tempDir,
        );
        await tester.runAsync(() => prefs.setAutoUpdateData(false));

        await tester.pumpWidget(
          HopHkApp(
            databaseManager: db,
            updateManager: updater,
            preferencesController: prefs,
            permissionSource: _FakePermissionSource(),
          ),
        );
        await tester.pumpAndSettle();

        expect(updater.calls, 0);
        expect(find.byKey(const Key('seed_auto_update_banner')), findsNothing);
        expect(
          find.byKey(const Key('seed_auto_update_error_banner')),
          findsNothing,
        );
      },
    );
  });

  group('S24 notification & exact-alarm settings widget', () {
    testWidgets('shows denied status and request action grants permission', (
      tester,
    ) async {
      final perms = _FakePermissionSource(
        status: NotificationPermissionStatus.denied,
        exactAlarm: false,
      );
      await tester.pumpWidget(
        MaterialApp(home: SettingsScreen(permissionSource: perms)),
      );
      await tester.pumpAndSettle();

      expect(find.text('Denied'), findsOneWidget);
      expect(find.byKey(const Key('settings_exact_alarm_card')), findsNothing);

      await tester.tap(find.byKey(const Key('settings_notif_request_button')));
      await tester.pumpAndSettle();

      expect(perms.requestCalls, 1);
      expect(find.text('Granted'), findsOneWidget);
    });

    testWidgets('shows permanently denied status with open app settings link', (
      tester,
    ) async {
      final perms = _FakePermissionSource(
        status: NotificationPermissionStatus.permanentlyDenied,
        exactAlarm: true,
      );
      await tester.pumpWidget(
        MaterialApp(home: SettingsScreen(permissionSource: perms)),
      );
      await tester.pumpAndSettle();

      expect(find.text('Permanently denied'), findsOneWidget);
      expect(find.byKey(const Key('settings_exact_alarm_card')), findsNothing);
      expect(find.byKey(const Key('settings_notif_request_button')), findsNothing);

      await tester.tap(find.byKey(const Key('settings_notif_open_button')));
      await tester.pumpAndSettle();
      expect(perms.openAppSettingsCalls, 1);
    });
  });

  group('S24 empty search state', () {
    testWidgets(
      'displays data_version (sample/fixture DB) and one-tap Update transit data button',
      (tester) async {
        final db = _FakeDbManager(versionInfo: seedInfo, isFixture: true);
        final updater = _FakeUpdateManager(
          databaseManager: db,
          results: const [
            UpdateResult(
              status: UpdateStatus.updated,
              message: 'Updated to 20261226T131102Z',
            ),
          ],
        );
        final repo = _FakeRepository(db);

        await tester.pumpWidget(
          MaterialApp(
            home: RouteSearchScreen(
              databaseManager: db,
              repository: repo,
              updateManager: updater,
              etaCoordinator: EtaCoordinator(),
              permissionSource: _FakePermissionSource(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('empty_search_state')), findsOneWidget);
        expect(
          find.textContaining(AppConfig.seedDataVersion),
          findsWidgets,
        );
        expect(
          find.textContaining('sample/fixture DB'),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('empty_search_update_button')));
        await tester.pumpAndSettle();
        expect(updater.calls, 1);
      },
    );
  });
}

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../config/app_config.dart';
import '../data/app_preferences.dart';
import '../data/database_manager.dart';
import '../data/update_manager.dart';
import '../map/location_provider.dart';
import '../map/offline_map_manager.dart';
import '../map/offline_ped_graph_manager.dart';
import '../map/route_shape.dart';
import '../reminders/journey_reminder_service.dart';
import '../routing/mtr_exit_recommender.dart';
import 'theme/hophk_theme.dart';

/// Unified Settings Hub (UI Stage 3 / 4 / 4b).
///
/// iOS-style grouped cards containing:
/// 1. 通知與提醒 — 提醒管理 (Reminders), 通知權限.
/// 2. 離線地圖及資料 — 自動更新資料, PMTiles z10–z15 & SQLite Schema v3 updater.
/// 3. 步行與顯示 — 開啟 GPS 定位, 步行速度, 字體大小, 外觀主題, 還原規劃預設值.
/// 4. 關於與授權 — CSDI TNC cl.3, OpenStreetMap/Protomaps ODbL, open-data notices.
///
/// Strictly ZERO excluded features (no weather, subsidy, eco, widget,
/// barrier-free, voice search, or share journey).
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    this.permissionSource = const PlatformReminderNotifier(),
    this.locationProvider = const GeolocatorLocationProvider(),
    this.databaseManager,
    this.updateManager,
    this.offlineMapManager,
    this.offlinePedGraphManager,
    this.onDataUpdated,
    this.activeReminders = const [],
    this.reminderController,
  });

  final NotificationPermissionSource permissionSource;
  final LocationProvider locationProvider;
  final DatabaseManager? databaseManager;
  final UpdateManager? updateManager;
  final OfflineMapManager? offlineMapManager;
  final OfflinePedGraphManager? offlinePedGraphManager;
  final Future<void> Function()? onDataUpdated;
  final List<String> activeReminders;
  final JourneyReminderController? reminderController;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen>
    with WidgetsBindingObserver {
  NotificationPermissionStatus _notifStatus =
      NotificationPermissionStatus.denied;
  bool _exactAlarmGranted = false;
  bool _loading = true;
  bool _updating = false;
  String? _updateMessage;
  bool _updateIsError = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshPermissions();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshPermissions();
    }
  }

  Future<void> _refreshPermissions() async {
    final notif =
        await widget.permissionSource.getNotificationPermissionStatus();
    final exact = await widget.permissionSource.canScheduleExactAlarms();
    if (!mounted) return;
    setState(() {
      _notifStatus = notif;
      _exactAlarmGranted = exact;
      _loading = false;
    });
  }

  Future<void> _requestNotificationPermission() async {
    await widget.permissionSource.requestNotificationPermission();
    await _refreshPermissions();
  }

  Future<void> _openAppSettings() async {
    await widget.permissionSource.openAppSettings();
  }

  Future<void> _openExactAlarmSettings() async {
    await widget.permissionSource.openExactAlarmSettings();
  }

  Future<void> _updateTransitData() async {
    final updater = widget.updateManager;
    if (updater == null) return;
    setState(() {
      _updating = true;
      _updateMessage = '正在檢查簽署更新...';
      _updateIsError = false;
    });
    final res = await updater.checkAndApplyUpdate();
    if (!mounted) return;
    setState(() {
      _updating = false;
      _updateMessage = res.message;
      _updateIsError = !res.isSuccess;
    });
    if (res.status == UpdateStatus.updated && widget.onDataUpdated != null) {
      await widget.onDataUpdated!();
    }
  }

  String _notifLabel(NotificationPermissionStatus status) {
    switch (status) {
      case NotificationPermissionStatus.granted:
        return 'Granted';
      case NotificationPermissionStatus.denied:
        return 'Denied';
      case NotificationPermissionStatus.permanentlyDenied:
        return 'Permanently denied';
    }
  }

  Color _notifColor(NotificationPermissionStatus status) {
    switch (status) {
      case NotificationPermissionStatus.granted:
        return const Color(0xFF15803D);
      case NotificationPermissionStatus.denied:
        return const Color(0xFFB45309);
      case NotificationPermissionStatus.permanentlyDenied:
        return const Color(0xFFB91C1C);
    }
  }

  @override
  Widget build(BuildContext context) {
    final prefs = AppPreferencesScope.maybeOf(context);
    final ver = widget.databaseManager?.isInitialized == true
        ? widget.databaseManager!.currentVersionInfo
        : null;
    final walkSpeed =
        prefs?.walkSpeedMps ?? AppPreferencesController.defaultWalkSpeedMps;
    final isLargeText = prefs?.largeTextMode ?? false;

    return Scaffold(
      appBar: AppBar(title: const Text('設定')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const _SectionHeader('通知與提醒'),
                if (widget.reminderController != null)
                  ListenableBuilder(
                    listenable: widget.reminderController!,
                    builder: (ctx, _) {
                      final items = <String>[
                        ...widget.reminderController!.activeReminderLabels,
                        ...widget.activeReminders,
                      ];
                      return Card(
                        key: const Key('settings_reminders_card'),
                        child: ListTile(
                          key: const Key('settings_reminders_tile'),
                          leading: const Icon(Icons.notifications_active_outlined),
                          title: const Text(
                            '提醒管理',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            items.isEmpty
                                ? '管理落車提醒及出門提醒（暫無啟用提醒）'
                                : '${items.length} 個啟用提醒',
                            style: TextStyle(
                              fontSize: 12,
                              color: HopHkColors.of(ctx).textSecondary,
                            ),
                          ),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => Navigator.of(ctx).push(
                            MaterialPageRoute<void>(
                              builder: (_) => RemindersScreen(
                                activeReminders: items,
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  )
                else
                  Card(
                    key: const Key('settings_reminders_card'),
                    child: ListTile(
                      key: const Key('settings_reminders_tile'),
                      leading: const Icon(Icons.notifications_active_outlined),
                      title: const Text(
                        '提醒管理',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                      subtitle: Text(
                        widget.activeReminders.isEmpty
                            ? '管理落車提醒及出門提醒（暫無啟用提醒）'
                            : '${widget.activeReminders.length} 個啟用提醒',
                        style: TextStyle(
                          fontSize: 12,
                          color: HopHkColors.of(context).textSecondary,
                        ),
                      ),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => RemindersScreen(
                            activeReminders: widget.activeReminders,
                          ),
                        ),
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                Card(
                  key: const Key('settings_notification_card'),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.notifications_outlined),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: Text(
                                '通知權限',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                            ),
                            Text(
                              _notifLabel(_notifStatus),
                              key: const Key('settings_notif_status'),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: _notifColor(_notifStatus),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Switch(
                              key: const Key('settings_notif_switch'),
                              value: (prefs?.notificationsEnabled ?? true) &&
                                  _notifStatus ==
                                      NotificationPermissionStatus.granted,
                              onChanged: (enabled) async {
                                if (enabled) {
                                  if (_notifStatus ==
                                      NotificationPermissionStatus
                                          .permanentlyDenied) {
                                    await _openAppSettings();
                                  } else if (_notifStatus !=
                                      NotificationPermissionStatus.granted) {
                                    await _requestNotificationPermission();
                                  }
                                  await prefs?.setNotificationsEnabled(true);
                                } else {
                                  await prefs?.setNotificationsEnabled(false);
                                }
                                if (mounted) setState(() {});
                              },
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '用於 Android 13+ 落車提醒與出門提醒通知。',
                          style: TextStyle(
                            fontSize: 12,
                            color: HopHkColors.of(context).textSecondary,
                          ),
                        ),
                        const SizedBox(height: 10),
                        if (_notifStatus == NotificationPermissionStatus.denied)
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              FilledButton.icon(
                                key: const Key('settings_notif_request_button'),
                                onPressed: _requestNotificationPermission,
                                icon: const Icon(Icons.notifications_active),
                                label: const Text('允許通知'),
                              ),
                              OutlinedButton.icon(
                                key: const Key('settings_notif_open_button'),
                                onPressed: _openAppSettings,
                                icon: const Icon(Icons.settings_outlined),
                                label: const Text('系統設定'),
                              ),
                            ],
                          )
                        else if (_notifStatus ==
                            NotificationPermissionStatus.permanentlyDenied)
                          FilledButton.icon(
                            key: const Key('settings_notif_open_button'),
                            onPressed: _openAppSettings,
                            icon: const Icon(Icons.settings_outlined),
                            label: const Text('開啟系統設定'),
                          )
                        else
                          const Text(
                            '已允許傳送提醒通知。',
                            style: TextStyle(
                              fontSize: 12,
                              color: Color(0xFF15803D),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                const _SectionHeader('離線地圖及資料'),
                Card(
                  key: const Key('settings_offline_map_data_card'),
                  child: Column(
                    children: [
                      ListTile(
                        key: const Key('settings_offline_map_data_tile'),
                        leading: Icon(
                          Icons.download_for_offline_outlined,
                          color: HopHkColors.of(context).accentTeal,
                        ),
                        title: Text(
                          '離線地圖及資料',
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            color: HopHkColors.of(context).textPrimary,
                          ),
                        ),
                        subtitle: Text(
                          ver != null
                              ? '交通資料庫 ${ver.dataVersion} · Schema v${AppConfig.supportedSchemaVersion}'
                              : '香港離線地圖 PMTiles z10–z15 與資料庫管理',
                          style: TextStyle(
                            fontSize: 12,
                            color: HopHkColors.of(context).textSecondary,
                          ),
                        ),
                        trailing: Icon(
                          Icons.chevron_right_rounded,
                          color: HopHkColors.of(context).textSecondary,
                        ),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => OfflineMapDataScreen(
                              databaseManager: widget.databaseManager,
                              updateManager: widget.updateManager,
                              offlineMapManager: widget.offlineMapManager,
                              offlinePedGraphManager:
                                  widget.offlinePedGraphManager,
                              onDataUpdated: widget.onDataUpdated,
                            ),
                          ),
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        key: const Key('settings_auto_update_switch'),
                        secondary: const Icon(Icons.sync_rounded),
                        title: const Text(
                          '自動更新資料',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          '啟動及返回應用程式時自動檢查並下載最新交通及行人路網資料',
                          style: TextStyle(
                            fontSize: 12,
                            color: HopHkColors.of(context).textSecondary,
                          ),
                        ),
                        value: prefs?.autoUpdateData ?? true,
                        onChanged: prefs == null
                            ? null
                            : (enabled) async {
                                await prefs.setAutoUpdateData(enabled);
                                if (enabled) {
                                  if (widget.updateManager != null) {
                                    unawaited(
                                      widget.updateManager!
                                          .checkAndApplyUpdate()
                                          .then((res) {
                                        if (res.status ==
                                                UpdateStatus.updated &&
                                            widget.onDataUpdated != null) {
                                          unawaited(widget.onDataUpdated!());
                                        }
                                      }),
                                    );
                                  }
                                  if (widget.offlinePedGraphManager != null) {
                                    unawaited(
                                      widget.offlinePedGraphManager!
                                          .checkAndUpdateIfNeeded(
                                        allowInitialDownload: true,
                                      ),
                                    );
                                  }
                                  if (widget.offlineMapManager?.state.isReady ==
                                      true) {
                                    unawaited(
                                      widget.offlineMapManager!
                                          .checkAndUpdateIfNeeded(),
                                    );
                                  }
                                }
                              },
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        key: const Key('settings_gps_switch'),
                        secondary: const Icon(Icons.my_location_rounded),
                        title: const Text(
                          '開啟 GPS 定位',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          '關閉後自動退回上次瀏覽位置或中環',
                          style: TextStyle(
                            fontSize: 12,
                            color: HopHkColors.of(context).textSecondary,
                          ),
                        ),
                        value: prefs?.gpsEnabled ?? true,
                        onChanged: prefs == null
                            ? null
                            : (enabled) async {
                                if (enabled) {
                                  final loc = await widget.locationProvider
                                      .requestCurrentPosition();
                                  if (loc.status ==
                                      LocationOutcomeStatus.deniedForever) {
                                    await _openAppSettings();
                                  }
                                }
                                await prefs.setGpsEnabled(enabled);
                                if (mounted) setState(() {});
                              },
                      ),
                    ],
                  ),
                ),
                if (widget.updateManager != null && ver != null) ...[
                  const SizedBox(height: 8),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '目前版本：${ver.dataVersion}${ver.isSeed ? '（範例資料）' : ''}',
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          if (_updateMessage != null) ...[
                            const SizedBox(height: 6),
                            Text(
                              _updateMessage!,
                              style: TextStyle(
                                fontSize: 12,
                                color: _updateIsError
                                    ? HopHkColors.of(context).dangerFg
                                    : Theme.of(context).colorScheme.primary,
                              ),
                            ),
                          ],
                          const SizedBox(height: 10),
                          FilledButton.icon(
                            key: const Key('settings_update_data_button'),
                            style: FilledButton.styleFrom(
                              backgroundColor:
                                  Theme.of(context).colorScheme.primary,
                              foregroundColor:
                                  Theme.of(context).colorScheme.onPrimary,
                            ),
                            onPressed: _updating ? null : _updateTransitData,
                            icon: _updating
                                ? SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onPrimary,
                                    ),
                                  )
                                : const Icon(Icons.system_update_alt),
                            label: Text(_updating ? '更新中...' : '檢查資料更新'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 20),
                const _SectionHeader('步行與顯示'),
                Card(
                  key: const Key('settings_walk_display_card'),
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.directions_walk),
                        title: const Text(
                          '步行速度',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        trailing: DropdownButtonHideUnderline(
                          child: DropdownButton<double>(
                            key: const Key('settings_walk_speed_dropdown'),
                            value: const [0.6, 0.8, 1.0, 1.2, 1.5, 1.6, 1.8, 2.0]
                                    .contains(walkSpeed)
                                ? walkSpeed
                                : AppPreferencesController.defaultWalkSpeedMps,
                            items: const [
                              DropdownMenuItem(value: 0.6, child: Text('0.6 m/s')),
                              DropdownMenuItem(value: 0.8, child: Text('0.8 m/s')),
                              DropdownMenuItem(value: 1.0, child: Text('1.0 m/s')),
                              DropdownMenuItem(value: 1.2, child: Text('1.2 m/s')),
                              DropdownMenuItem(value: 1.5, child: Text('1.5 m/s')),
                              DropdownMenuItem(value: 1.6, child: Text('1.6 m/s')),
                              DropdownMenuItem(value: 1.8, child: Text('1.8 m/s')),
                              DropdownMenuItem(value: 2.0, child: Text('2.0 m/s')),
                            ],
                            onChanged: prefs == null
                                ? null
                                : (v) {
                                    if (v != null) prefs.setWalkSpeedMps(v);
                                  },
                          ),
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Row(
                              children: [
                                Icon(Icons.format_size_rounded),
                                SizedBox(width: 12),
                                Text(
                                  '字體大小',
                                  style: TextStyle(fontWeight: FontWeight.w600),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              key: const Key('settings_font_size_selector'),
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                for (final opt in const [
                                  (1.0, '標準 (1.0x)'),
                                  (1.15, '大 (1.15x)'),
                                  (1.3, '特大 (1.3x)'),
                                ])
                                  ChoiceChip(
                                    label: Text(opt.$2),
                                    selected: ((prefs?.fontScale ?? 1.0) - opt.$1).abs() < 0.02,
                                    onSelected: prefs == null
                                        ? null
                                        : (selected) {
                                            if (selected) {
                                              prefs.setFontScale(opt.$1);
                                            }
                                          },
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.contrast_outlined),
                                const SizedBox(width: 12),
                                const Expanded(
                                  child: Text(
                                    '外觀主題',
                                    style: TextStyle(fontWeight: FontWeight.w600),
                                  ),
                                ),
                                if (isLargeText)
                                  Text(
                                    '淺色高對比',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: HopHkColors.of(context).textSecondary,
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              key: const Key('settings_theme_mode_selector'),
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                for (final opt in const [
                                  (ThemeMode.light, '淺色'),
                                  (ThemeMode.dark, '深色'),
                                ])
                                  ChoiceChip(
                                    label: Text(opt.$2),
                                    selected: (prefs?.themeMode ?? ThemeMode.light) == opt.$1,
                                    onSelected: prefs == null
                                        ? null
                                        : (selected) {
                                            if (selected) {
                                              prefs.setThemeMode(opt.$1);
                                            }
                                          },
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        key: const Key('settings_reset_planner_button'),
                        leading: const Icon(Icons.restart_alt_rounded),
                        title: const Text(
                          '還原規劃預設值',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          '清除起點、目的地、出發時間、車費類別及篩選條件',
                          style: TextStyle(
                            fontSize: 12,
                            color: HopHkColors.of(context).textSecondary,
                          ),
                        ),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () async {
                          final confirmed = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              title: const Text('還原規劃預設值'),
                              content: const Text(
                                '確定要重設起點、目的地、出發時間（現在出發）、車費類別（成人）及篩選條件（最快）嗎？',
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.of(ctx).pop(false),
                                  child: const Text('取消'),
                                ),
                                FilledButton(
                                  key: const Key('settings_reset_planner_confirm'),
                                  onPressed: () => Navigator.of(ctx).pop(true),
                                  child: const Text('確定還原'),
                                ),
                              ],
                            ),
                          );
                          if (confirmed == true) {
                            final messenger = ScaffoldMessenger.of(context);
                            final future = prefs?.resetPlannerDefaults();
                            if (mounted) {
                              messenger.showSnackBar(
                                const SnackBar(
                                  content: Text('已還原規劃預設值'),
                                ),
                              );
                            }
                            await future;
                          }
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                const _SectionHeader('關於與授權'),
                Card(
                  key: const Key('settings_about_card'),
                  child: ListTile(
                    key: const Key('settings_about_tile'),
                    leading: const Icon(Icons.info_outline_rounded),
                    title: const Text(
                      '關於與授權',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      'CSDI TNC cl.3 · OpenStreetMap · Protomaps · v${AppConfig.appVersion}',
                      style: TextStyle(
                        fontSize: 12,
                        color: HopHkColors.of(context).textSecondary,
                      ),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const AboutLicencesScreen(),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 24),
              ],
            ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w700,
          color: HopHkColors.of(context).textSecondary,
        ),
      ),
    );
  }
}

/// Reminders management sub-page opened from the unified Settings hub.
class RemindersScreen extends StatelessWidget {
  const RemindersScreen({
    super.key,
    this.activeReminders = const [],
  });

  final List<String> activeReminders;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('提醒管理')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (activeReminders.isEmpty)
            Card(
              child: Padding(
                padding: EdgeInsets.all(20),
                child: Column(
                  children: [
                    Icon(
                      Icons.notifications_none_rounded,
                      size: 40,
                      color: HopHkColors.of(context).textSecondary,
                    ),
                    SizedBox(height: 10),
                    Text(
                      '暫無啟用的提醒',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: HopHkColors.of(context).textPrimary,
                      ),
                    ),
                    SizedBox(height: 4),
                    Text(
                      '於「規劃」展開建議行程後，可設定「落車提醒」或「出門提醒」。',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        color: HopHkColors.of(context).textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            )
          else
            for (final item in activeReminders)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.notifications_active_outlined),
                  title: Text(item),
                  trailing: const Text(
                    '已啟用',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF15803D),
                    ),
                  ),
                ),
              ),
        ],
      ),
    );
  }
}

/// Offline Map (PMTiles z10–z15) & Transit Database Manager sub-page.
class OfflineMapDataScreen extends StatefulWidget {
  const OfflineMapDataScreen({
    super.key,
    this.databaseManager,
    this.updateManager,
    this.offlineMapManager,
    this.offlinePedGraphManager,
    this.onDataUpdated,
  });

  final DatabaseManager? databaseManager;
  final UpdateManager? updateManager;
  final OfflineMapManager? offlineMapManager;
  final OfflinePedGraphManager? offlinePedGraphManager;
  final Future<void> Function()? onDataUpdated;

  @override
  State<OfflineMapDataScreen> createState() => _OfflineMapDataScreenState();
}

class _OfflineMapDataScreenState extends State<OfflineMapDataScreen> {
  bool _updating = false;
  String? _statusMsg;

  void _onManagerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    widget.offlineMapManager?.addListener(_onManagerChanged);
    widget.offlinePedGraphManager?.addListener(_onManagerChanged);
  }

  @override
  void didUpdateWidget(covariant OfflineMapDataScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.offlineMapManager != widget.offlineMapManager) {
      oldWidget.offlineMapManager?.removeListener(_onManagerChanged);
      widget.offlineMapManager?.addListener(_onManagerChanged);
    }
    if (oldWidget.offlinePedGraphManager != widget.offlinePedGraphManager) {
      oldWidget.offlinePedGraphManager?.removeListener(_onManagerChanged);
      widget.offlinePedGraphManager?.addListener(_onManagerChanged);
    }
  }

  @override
  void dispose() {
    widget.offlineMapManager?.removeListener(_onManagerChanged);
    widget.offlinePedGraphManager?.removeListener(_onManagerChanged);
    super.dispose();
  }

  Future<void> _checkDbUpdate() async {
    final updater = widget.updateManager;
    if (updater == null) return;
    setState(() {
      _updating = true;
      _statusMsg = '正在檢查更新...';
    });
    final res = await updater.checkAndApplyUpdate();
    if (!mounted) return;
    setState(() {
      _updating = false;
      _statusMsg = res.message;
    });
    if (res.status == UpdateStatus.updated && widget.onDataUpdated != null) {
      await widget.onDataUpdated!();
    }
  }

  @override
  Widget build(BuildContext context) {
    final ver = widget.databaseManager?.isInitialized == true
        ? widget.databaseManager!.currentVersionInfo
        : null;
    final mapMgr = widget.offlineMapManager;
    final mapState = mapMgr?.state;
    final pedMgr = widget.offlinePedGraphManager;
    final pedState = pedMgr?.state;

    return Scaffold(
      appBar: AppBar(title: const Text('離線地圖及資料')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            key: const Key('offline_map_pmtiles_card'),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.map_outlined,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '香港離線地圖 PMTiles z10–z15',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: HopHkColors.of(context).textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    mapState?.isReady == true
                        ? '已下載 · SHA-256 已驗證'
                        : '尚未下載離線地圖（預設使用離線網格）',
                    style: TextStyle(
                      fontSize: 13,
                      color: HopHkColors.of(context).textSecondary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '© OpenStreetMap · Protomaps',
                    style: TextStyle(
                      fontSize: 11,
                      color: HopHkColors.of(context).textSecondary,
                    ),
                  ),
                  if (mapMgr != null) ...[
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (mapState?.isReady == true)
                          OutlinedButton.icon(
                            onPressed: mapMgr.deletePack,
                            icon: const Icon(Icons.delete_outline),
                            label: const Text('刪除離線地圖'),
                          )
                        else
                          FilledButton.icon(
                            onPressed: () async {
                              final manifest = await mapMgr.fetchManifest();
                              await mapMgr.downloadPack(manifest);
                              if (mounted) setState(() {});
                            },
                            icon: const Icon(Icons.download_outlined),
                            label: const Text('下載離線地圖'),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            key: const Key('offline_ped_graph_card'),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(
                        Icons.directions_walk_rounded,
                        color: HopHkTheme.accentTeal,
                      ),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '香港離線步行路網（CSDI）',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    pedState?.isReady == true
                        ? '已下載 (${pedState?.manifest?.sizeLabel ?? ''}) · SHA-256 已驗證'
                        : '尚未下載離線步行路網（預設顯示示意步行方向）',
                    style: TextStyle(
                      fontSize: 13,
                      color: HopHkColors.of(context).textSecondary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    AppConfig.offlinePedGraphAttributionLabel,
                    style: TextStyle(
                      fontSize: 11,
                      color: HopHkColors.of(context).textSecondary,
                    ),
                  ),
                  if (pedMgr != null) ...[
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (pedState?.isReady == true) ...[
                          OutlinedButton.icon(
                            onPressed: () async {
                              await pedMgr.checkAndUpdateIfNeeded();
                              if (mounted) setState(() {});
                            },
                            icon: const Icon(Icons.sync_rounded),
                            label: const Text('檢查步行路網更新'),
                          ),
                          OutlinedButton.icon(
                            onPressed: () async {
                              await pedMgr.deletePack();
                              if (mounted) setState(() {});
                            },
                            icon: const Icon(Icons.delete_outline),
                            label: const Text('刪除步行路網'),
                          ),
                        ] else
                          FilledButton.icon(
                            onPressed: () async {
                              final manifest = await pedMgr.fetchManifest();
                              await pedMgr.downloadPack(manifest);
                              if (mounted) setState(() {});
                            },
                            icon: const Icon(Icons.download_outlined),
                            label: const Text('下載步行路網'),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            key: const Key('offline_transit_db_card'),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.storage_outlined,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '香港交通資料庫',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: HopHkColors.of(context).textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    ver != null
                        ? '版本：${ver.dataVersion} · Schema v${AppConfig.supportedSchemaVersion}'
                        : 'Schema v${AppConfig.supportedSchemaVersion} · 離線可用',
                    style: TextStyle(
                      fontSize: 13,
                      color: HopHkColors.of(context).textSecondary,
                    ),
                  ),
                  if (_statusMsg != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      _statusMsg!,
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ],
                  if (widget.updateManager != null) ...[
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      key: const Key('offline_check_data_update_button'),
                      style: FilledButton.styleFrom(
                        backgroundColor: Theme.of(context).colorScheme.primary,
                        foregroundColor:
                            Theme.of(context).colorScheme.onPrimary,
                      ),
                      onPressed: _updating ? null : _checkDbUpdate,
                      icon: const Icon(Icons.system_update_alt),
                      label: Text(_updating ? '更新中...' : '檢查資料更新'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// About, Licences & Data Attribution sub-page.
class AboutLicencesScreen extends StatelessWidget {
  const AboutLicencesScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('關於與授權')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'HopHK Transit',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                  ),
                  SizedBox(height: 4),
                  Text(
                    '版本 ${AppConfig.appVersion} · Schema v${AppConfig.supportedSchemaVersion}',
                    style: TextStyle(
                      fontSize: 13,
                      color: HopHkColors.of(context).textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          SizedBox(height: 12),
          Card(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'CSDI 空間數據及路線幾何（TNC cl.3）',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                  SizedBox(height: 6),
                  Text(kRouteShapeAttribution),
                  const SizedBox(height: 6),
                  const Text(kWaypointsAttributionZh),
                  const SizedBox(height: 6),
                  const Text(kOsmRouteShapeAttributionZh),
                  const SizedBox(height: 6),
                  const Text('地政總署三維行人路網'),
                  SizedBox(height: 8),
                  Text(kMtrExitAttribution),
                ],
              ),
            ),
          ),
          SizedBox(height: 12),
          Card(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '離線地圖圖磚（ODbL）',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                  SizedBox(height: 6),
                  Text('© OpenStreetMap contributors (ODbL) · Protomaps PMTiles'),
                ],
              ),
            ),
          ),
          SizedBox(height: 12),
          Card(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '開放數據聲明',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                  SizedBox(height: 6),
                  Text(
                    '公共交通靜態資料及實時到站預報來自香港特別行政區政府「資料一線通」DATA.GOV.HK 及各營辦商開放數據介面。預算行車時間資料來源：Transport Department (Routes & Fares XML)。社群轉乘優惠參考資料 © Hong Kong Bus/Rail Wiki contributors (CC BY-SA)。',
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

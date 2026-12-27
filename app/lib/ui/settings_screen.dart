import 'package:material_ui/material_ui.dart';

import '../data/database_manager.dart';
import '../data/update_manager.dart';
import '../reminders/journey_reminder_service.dart';

/// App Settings & Reminder Permission Controls.
///
/// Surfaces:
/// - Notification permission status (`granted` / `denied` / `permanentlyDenied`)
///   with a request action or system app settings deep-link.
/// - Exact-alarm permission status (Android 12+ / S24) with a system settings
///   deep-link when not granted.
/// - Active transit database version and manual update trigger.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    this.permissionSource = const PlatformReminderNotifier(),
    this.databaseManager,
    this.updateManager,
    this.onDataUpdated,
  });

  final NotificationPermissionSource permissionSource;
  final DatabaseManager? databaseManager;
  final UpdateManager? updateManager;
  final Future<void> Function()? onDataUpdated;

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
      _updateMessage = 'Checking signed manifest...';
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
    final ver = widget.databaseManager?.isInitialized == true
        ? widget.databaseManager!.currentVersionInfo
        : null;

    return Scaffold(
      appBar: AppBar(title: const Text('Settings & Reminders')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Text(
                  'Notifications & Alarms',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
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
                                'Notification permission',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                            ),
                            Text(
                              _notifLabel(_notifStatus),
                              key: const Key('settings_notif_status'),
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: _notifColor(_notifStatus),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          'Required for leave-by and alighting reminder alerts on Android 13+.',
                          style: TextStyle(
                            fontSize: 12,
                            color: Color(0xFF475569),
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
                                label: const Text('Allow notifications'),
                              ),
                              OutlinedButton.icon(
                                key: const Key('settings_notif_open_button'),
                                onPressed: _openAppSettings,
                                icon: const Icon(Icons.settings_outlined),
                                label: const Text('App settings'),
                              ),
                            ],
                          )
                        else if (_notifStatus ==
                            NotificationPermissionStatus.permanentlyDenied)
                          FilledButton.icon(
                            key: const Key('settings_notif_open_button'),
                            onPressed: _openAppSettings,
                            icon: const Icon(Icons.settings_outlined),
                            label: const Text('Open app settings'),
                          )
                        else
                          const Text(
                            'Notifications are enabled for reminders.',
                            style: TextStyle(
                              fontSize: 12,
                              color: Color(0xFF15803D),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Card(
                  key: const Key('settings_exact_alarm_card'),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.alarm_outlined),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: Text(
                                'Exact alarms (Android 12+)',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                            ),
                            Text(
                              _exactAlarmGranted ? 'Allowed' : 'Not allowed',
                              key: const Key('settings_exact_alarm_status'),
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: _exactAlarmGranted
                                    ? const Color(0xFF15803D)
                                    : const Color(0xFFB45309),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _exactAlarmGranted
                              ? 'Leave-by reminders can fire at exact scheduled times.'
                              : 'Without exact alarm permission, leave-by reminders use inexact scheduling.',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF475569),
                          ),
                        ),
                        if (!_exactAlarmGranted) ...[
                          const SizedBox(height: 10),
                          OutlinedButton.icon(
                            key: const Key('settings_exact_alarm_open_button'),
                            onPressed: _openExactAlarmSettings,
                            icon: const Icon(Icons.settings_outlined),
                            label: const Text('Open alarm settings'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (ver != null) ...[
                  const SizedBox(height: 20),
                  const Text(
                    'Offline Transit Data',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 8),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Active version: ${ver.dataVersion}${ver.isSeed ? ' (sample/fixture DB)' : ''}',
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          if (_updateMessage != null) ...[
                            const SizedBox(height: 6),
                            Text(
                              _updateMessage!,
                              style: TextStyle(
                                fontSize: 12,
                                color: _updateIsError
                                    ? const Color(0xFFB91C1C)
                                    : const Color(0xFF075985),
                              ),
                            ),
                          ],
                          if (widget.updateManager != null) ...[
                            const SizedBox(height: 10),
                            FilledButton.icon(
                              key: const Key('settings_update_data_button'),
                              onPressed: _updating ? null : _updateTransitData,
                              icon: _updating
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : const Icon(Icons.system_update_alt),
                              label: Text(
                                _updating
                                    ? 'Updating...'
                                    : 'Update transit data',
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
    );
  }
}

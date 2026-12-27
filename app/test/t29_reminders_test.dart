import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/reminders/journey_reminder_service.dart';

class _FakeLocationSource implements ReminderLocationSource {
  _FakeLocationSource({this.permission = ReminderPermissionResult.granted});

  ReminderPermissionResult permission;
  final StreamController<ReminderPosition> controller =
      StreamController<ReminderPosition>.broadcast();
  int? lastDistanceFilter;

  @override
  Future<ReminderPermissionResult> requestPermission() async => permission;

  @override
  Stream<ReminderPosition> positionStream({int distanceFilterMeters = 50}) {
    lastDistanceFilter = distanceFilterMeters;
    return controller.stream;
  }

  Future<void> dispose() => controller.close();
}

class _FakeNotifier implements ReminderNotifier {
  _FakeNotifier({
    this.permission = ReminderPermissionResult.granted,
    this.exactAllowed = false,
  });

  ReminderPermissionResult permission;
  bool exactAllowed;
  final List<String> immediateAlerts = [];
  final List<ReminderAlert> scheduled = [];
  int cancelCalls = 0;

  @override
  Future<ReminderPermissionResult> requestNotificationPermission() async =>
      permission;

  @override
  Future<bool> canScheduleExactAlarms() async => exactAllowed;

  @override
  Future<void> triggerImmediate({required String title, required String body}) async {
    immediateAlerts.add('$title|$body');
  }

  @override
  Future<AlarmSchedulingMode> scheduleNotification(ReminderAlert alert) async {
    scheduled.add(alert);
    return exactAllowed
        ? AlarmSchedulingMode.exact
        : AlarmSchedulingMode.inexactFallback;
  }

  @override
  Future<void> cancelAll() async {
    cancelCalls++;
  }
}

void main() {
  test('threshold trigger fires once on fake GPS stream within 500m and stops tracking', () async {
    final loc = _FakeLocationSource();
    final notifier = _FakeNotifier();
    final ctrl = JourneyReminderController(locationSource: loc, notifier: notifier);

    final arrival = DateTime.utc(2026, 12, 27, 6, 0, 0);
    await ctrl.startAlightingReminder(
      journeyId: 'j1',
      mode: 'bus',
      alightingStopName: 'Tsim Sha Tsui Pier',
      targetLat: 22.2938,
      targetLon: 114.1687,
      estimatedArrival: arrival,
      thresholdMeters: 500,
    );
    expect(ctrl.state.status, ReminderStatus.trackingGps);
    expect(loc.lastDistanceFilter, 50); // battery-friendly distance filter

    // Far point (~1.5 km away) -> still tracking
    loc.controller.add(const ReminderPosition(lat: 22.3075, lon: 114.1720));
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.state.status, ReminderStatus.trackingGps);
    expect(notifier.immediateAlerts, isEmpty);

    // Within 500m (~150m away) -> triggers alert & stops tracking
    loc.controller.add(const ReminderPosition(lat: 22.2948, lon: 114.1695));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(ctrl.state.status, ReminderStatus.triggered);
    expect(ctrl.state.bannerMessage, contains('Tsim Sha Tsui Pier'));
    expect(notifier.immediateAlerts, hasLength(1));

    ctrl.dispose();
    await loc.dispose();
  });

  test('GPS permission denied degrades gracefully to time fallback without blocking', () async {
    final loc = _FakeLocationSource(permission: ReminderPermissionResult.denied);
    final notifier = _FakeNotifier(exactAllowed: false);
    final now = DateTime.utc(2026, 12, 27, 6, 0, 0);
    final ctrl = JourneyReminderController(
      locationSource: loc,
      notifier: notifier,
      nowFn: () => now,
    );

    await ctrl.startAlightingReminder(
      journeyId: 'j2',
      mode: 'bus',
      alightingStopName: 'Central Pier',
      targetLat: 22.2819,
      targetLon: 114.1580,
      estimatedArrival: now.add(const Duration(minutes: 15)),
    );
    expect(ctrl.state.status, ReminderStatus.degradedNoGps);
    expect(ctrl.state.statusLabel, contains('GPS permission denied'));
    expect(ctrl.state.alarmMode, AlarmSchedulingMode.inexactFallback);
    expect(notifier.scheduled, hasLength(1));

    await ctrl.cancel();
    expect(ctrl.state.status, ReminderStatus.cancelled);
    ctrl.dispose();
    await loc.dispose();
  });

  test('underground MTR uses time-based fallback and shows transfer countdown', () async {
    final loc = _FakeLocationSource();
    final notifier = _FakeNotifier(exactAllowed: false);
    final now = DateTime.utc(2026, 12, 27, 6, 0, 0);
    final ctrl = JourneyReminderController(
      locationSource: loc,
      notifier: notifier,
      nowFn: () => now,
    );

    await ctrl.startAlightingReminder(
      journeyId: 'j_mtr',
      mode: 'MTR',
      alightingStopName: 'Admiralty',
      targetLat: 22.2790,
      targetLon: 114.1650,
      estimatedArrival: now.add(const Duration(minutes: 10)),
      nextTransferDeparture: now.add(const Duration(minutes: 14)),
    );
    expect(ctrl.state.status, ReminderStatus.timeFallback);
    expect(ctrl.state.statusLabel, contains('underground MTR'));
    expect(ctrl.state.transferCountdown, 'Next in 14m');
    expect(notifier.scheduled, hasLength(1));

    await ctrl.cancel();
    ctrl.dispose();
    await loc.dispose();
  });

  test('leave-by math applies walk+buffer and stale ETA does NOT silently move alarm', () async {
    final now = DateTime.utc(2026, 12, 27, 6, 0, 0);
    final notifier = _FakeNotifier(exactAllowed: false);
    final ctrl = JourneyReminderController(notifier: notifier, nowFn: () => now);

    // Fresh live ETA: depart 06:20, walk 5m, buffer 3m -> leave 06:12
    final freshEta = EtaResult(
      operatorCode: 'KMB',
      status: EtaStatus.live,
      entries: const [],
      fetchedAt: now,
      dataTimestamp: now,
      isStale: false,
    );
    final p1 = await ctrl.updateLeaveByForEta(
      eta: freshEta,
      departureTime: now.add(const Duration(minutes: 20)),
      walkToStop: const Duration(minutes: 5),
      buffer: const Duration(minutes: 3),
      scheduleNotification: true,
    );
    expect(p1.latestLeaveTime, now.add(const Duration(minutes: 12)));
    expect(p1.formattedCountdown(now), 'Leave in 12m');
    expect(p1.alarmMode, AlarmSchedulingMode.inexactFallback);
    expect(notifier.scheduled, hasLength(1));

    // Stale ETA (>120s) claiming departure moved to 06:30 MUST NOT silently move alarm
    final staleEta = EtaResult(
      operatorCode: 'KMB',
      status: EtaStatus.live,
      entries: const [],
      fetchedAt: now.subtract(const Duration(minutes: 4)),
      dataTimestamp: now.subtract(const Duration(minutes: 4)),
      isStale: false,
    );
    final p2 = await ctrl.updateLeaveByForEta(
      eta: staleEta,
      departureTime: now.add(const Duration(minutes: 30)),
      walkToStop: const Duration(minutes: 5),
      buffer: const Duration(minutes: 3),
      scheduleNotification: true,
    );
    expect(p2.isStale, isTrue);
    expect(p2.preservedFromStale, isTrue);
    expect(p2.sourceLabel, contains('stale'));
    expect(p2.latestLeaveTime, p1.latestLeaveTime); // unchanged!
    expect(notifier.scheduled, hasLength(1)); // no silent reschedule

    await ctrl.cancel();
    ctrl.dispose();
  });

  test('new journey cancels previous active reminder and clears notifications', () async {
    final loc = _FakeLocationSource();
    final notifier = _FakeNotifier();
    final now = DateTime.utc(2026, 12, 27, 6, 0, 0);
    final ctrl = JourneyReminderController(
      locationSource: loc,
      notifier: notifier,
      nowFn: () => now,
    );

    await ctrl.startAlightingReminder(
      journeyId: 'j1',
      mode: 'bus',
      alightingStopName: 'Stop 1',
      targetLat: 22.3,
      targetLon: 114.1,
      estimatedArrival: now.add(const Duration(minutes: 10)),
    );
    await ctrl.startAlightingReminder(
      journeyId: 'j2',
      mode: 'MTR',
      alightingStopName: 'Stop 2',
      targetLat: 22.3,
      targetLon: 114.2,
      estimatedArrival: now.add(const Duration(minutes: 12)),
    );
    expect(ctrl.state.journeyId, 'j2');
    expect(notifier.cancelCalls, greaterThanOrEqualTo(2));

    await ctrl.cancel();
    expect(ctrl.state.status, ReminderStatus.cancelled);
    ctrl.dispose();
    await loc.dispose();
  });

  test('AndroidManifest declares POST_NOTIFICATIONS + VIBRATE and no background location', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('android.permission.POST_NOTIFICATIONS'));
    expect(manifest, contains('android.permission.VIBRATE'));
    expect(manifest, isNot(contains('android.permission.ACCESS_BACKGROUND_LOCATION')));
  });
}

// Opt-in alighting/transfer & leave-by reminders (T29).
//
// Guardrails:
// - Zero background location permission (foreground distance-filtered stream only).
// - Zero background ETA polling; location stays on-device and is never uploaded.
// - Graceful degradation when GPS/notification permission is denied or underground (MTR/AEL).
// - Exact-alarm constraint falls back cleanly to inexact scheduling.
// - Stale ETA (>120s) is labelled and NEVER silently moves an active leave-by alarm.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';

import '../eta/eta_models.dart';
import '../eta/eta_trust.dart';

const double kDefaultAlightingThresholdMeters = 500.0;
const Duration kDefaultLeaveByBuffer = Duration(minutes: 3);

enum ReminderStatus {
  idle,
  trackingGps,
  timeFallback,
  degradedNoGps,
  triggered,
  cancelled,
}

enum AlarmSchedulingMode { exact, inexactFallback }

enum ReminderPermissionResult { granted, denied }

enum NotificationPermissionStatus { granted, denied, permanentlyDenied }

abstract class NotificationPermissionSource {
  Future<NotificationPermissionStatus> getNotificationPermissionStatus();
  Future<ReminderPermissionResult> requestNotificationPermission();
  Future<bool> canScheduleExactAlarms();
  Future<void> openAppSettings();
  Future<void> openExactAlarmSettings();
}

class ReminderPosition {
  const ReminderPosition({
    required this.lat,
    required this.lon,
    this.accuracyMeters = 15.0,
  });

  final double lat;
  final double lon;
  final double accuracyMeters;
}

class ReminderAlert {
  const ReminderAlert({
    required this.id,
    required this.title,
    required this.body,
    required this.scheduledAt,
    required this.mode,
    required this.isAlighting,
  });

  final String id;
  final String title;
  final String body;
  final DateTime scheduledAt;
  final AlarmSchedulingMode mode;
  final bool isAlighting;
}

/// Pluggable location stream so unit tests inject fake GPS streams with zero native deps.
abstract class ReminderLocationSource {
  Future<ReminderPermissionResult> requestPermission();
  Stream<ReminderPosition> positionStream({int distanceFilterMeters = 50});
}

/// Real foreground-only Geolocator location source (distance-filtered, never uploads).
class GeolocatorReminderLocationSource implements ReminderLocationSource {
  const GeolocatorReminderLocationSource();

  @override
  Future<ReminderPermissionResult> requestPermission() async {
    try {
      final enabled = await Geolocator.isLocationServiceEnabled();
      if (!enabled) return ReminderPermissionResult.denied;
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.whileInUse ||
          perm == LocationPermission.always) {
        return ReminderPermissionResult.granted;
      }
      return ReminderPermissionResult.denied;
    } catch (_) {
      return ReminderPermissionResult.denied;
    }
  }

  @override
  Stream<ReminderPosition> positionStream({int distanceFilterMeters = 50}) {
    final settings = LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: distanceFilterMeters,
    );
    return Geolocator.getPositionStream(locationSettings: settings).map(
      (p) => ReminderPosition(
        lat: p.latitude,
        lon: p.longitude,
        accuracyMeters: p.accuracy,
      ),
    );
  }
}

/// Pluggable notifier for local notifications + vibration (zero Gradle risk in core).
abstract class ReminderNotifier {
  Future<ReminderPermissionResult> requestNotificationPermission();
  Future<bool> canScheduleExactAlarms();
  Future<void> triggerImmediate({required String title, required String body});
  Future<AlarmSchedulingMode> scheduleNotification(ReminderAlert alert);
  Future<void> cancelAll();
}

/// Real Android MethodChannel notifier (`app.hophk.hophk_transit/reminders`) with
/// graceful in-app vibration fallback when the platform channel is unavailable (e.g. tests).
class PlatformReminderNotifier
    implements ReminderNotifier, NotificationPermissionSource {
  const PlatformReminderNotifier();

  static const MethodChannel _channel =
      MethodChannel('app.hophk.hophk_transit/reminders');

  @override
  Future<NotificationPermissionStatus> getNotificationPermissionStatus() async {
    try {
      final raw =
          await _channel.invokeMethod<String>('getNotificationPermissionStatus');
      switch (raw) {
        case 'granted':
          return NotificationPermissionStatus.granted;
        case 'permanentlyDenied':
          return NotificationPermissionStatus.permanentlyDenied;
        case 'denied':
        default:
          return NotificationPermissionStatus.denied;
      }
    } catch (_) {
      return NotificationPermissionStatus.denied;
    }
  }

  @override
  Future<ReminderPermissionResult> requestNotificationPermission() async {
    try {
      final granted = await _channel.invokeMethod<bool>('requestPermission');
      return granted == true
          ? ReminderPermissionResult.granted
          : ReminderPermissionResult.denied;
    } catch (_) {
      return ReminderPermissionResult.denied;
    }
  }

  @override
  Future<bool> canScheduleExactAlarms() async {
    try {
      return await _channel.invokeMethod<bool>('canScheduleExactAlarms') ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> openAppSettings() async {
    try {
      await _channel.invokeMethod<void>('openAppSettings');
    } catch (_) {}
  }

  @override
  Future<void> openExactAlarmSettings() async {
    try {
      await _channel.invokeMethod<void>('openExactAlarmSettings');
    } catch (_) {}
  }

  @override
  Future<void> triggerImmediate({required String title, required String body}) async {
    try {
      await _channel.invokeMethod<void>('showNotification', {
        'title': title,
        'body': body,
      });
    } catch (_) {}
    try {
      await HapticFeedback.vibrate();
    } catch (_) {}
  }

  @override
  Future<AlarmSchedulingMode> scheduleNotification(ReminderAlert alert) async {
    try {
      final mode = await _channel.invokeMethod<String>('scheduleNotification', {
        'id': alert.id,
        'title': alert.title,
        'body': alert.body,
        'triggerAtMs': alert.scheduledAt.millisecondsSinceEpoch,
      });
      return mode == 'exact'
          ? AlarmSchedulingMode.exact
          : AlarmSchedulingMode.inexactFallback;
    } catch (_) {
      return AlarmSchedulingMode.inexactFallback;
    }
  }

  @override
  Future<void> cancelAll() async {
    try {
      await _channel.invokeMethod<void>('cancelAll');
    } catch (_) {}
  }
}

/// Default in-app notifier using Flutter HapticFeedback.vibrate() + inexact fallback.
class DefaultInAppReminderNotifier
    implements ReminderNotifier, NotificationPermissionSource {
  @override
  Future<NotificationPermissionStatus> getNotificationPermissionStatus() async =>
      NotificationPermissionStatus.granted;

  @override
  Future<ReminderPermissionResult> requestNotificationPermission() async =>
      ReminderPermissionResult.granted;

  @override
  Future<bool> canScheduleExactAlarms() async => false;

  @override
  Future<void> openAppSettings() async {}

  @override
  Future<void> openExactAlarmSettings() async {}

  @override
  Future<void> triggerImmediate({required String title, required String body}) async {
    try {
      await HapticFeedback.vibrate();
    } catch (_) {}
  }

  @override
  Future<AlarmSchedulingMode> scheduleNotification(ReminderAlert alert) async {
    final exact = await canScheduleExactAlarms();
    return exact ? AlarmSchedulingMode.exact : AlarmSchedulingMode.inexactFallback;
  }

  @override
  Future<void> cancelAll() async {}
}

class LeaveByPlan {
  const LeaveByPlan({
    required this.departureTime,
    required this.walkToStop,
    required this.buffer,
    required this.latestLeaveTime,
    required this.isStale,
    required this.sourceLabel,
    this.alarmMode,
    this.preservedFromStale = false,
  });

  final DateTime departureTime;
  final Duration walkToStop;
  final Duration buffer;
  final DateTime latestLeaveTime;
  final bool isStale;
  final String sourceLabel;
  final AlarmSchedulingMode? alarmMode;
  final bool preservedFromStale;

  Duration countdown(DateTime now) {
    final diff = latestLeaveTime.difference(now);
    return diff.isNegative ? Duration.zero : diff;
  }

  String formattedCountdown(DateTime now) {
    final d = countdown(now);
    if (d == Duration.zero) return 'Leave now';
    if (d.inMinutes < 1) return 'Leave in ${d.inSeconds}s';
    return 'Leave in ${d.inMinutes}m';
  }
}

/// Pure Haversine distance in meters (on-device only, never uploaded).
double haversineMeters(double lat1, double lon1, double lat2, double lon2) {
  const r = 6371000.0;
  final dLat = (lat2 - lat1) * math.pi / 180.0;
  final dLon = (lon2 - lon1) * math.pi / 180.0;
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(lat1 * math.pi / 180.0) *
          math.cos(lat2 * math.pi / 180.0) *
          math.sin(dLon / 2) *
          math.sin(dLon / 2);
  final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
  return r * c;
}

/// Compute latest leave time = departure/ETA - walk-to-stop - buffer.
LeaveByPlan computeLeaveBy({
  required DateTime departureTime,
  required Duration walkToStop,
  Duration buffer = kDefaultLeaveByBuffer,
  bool isStale = false,
  String sourceLabel = 'Live',
  LeaveByPlan? previousPlan,
}) {
  if (isStale && previousPlan != null) {
    // Do NOT silently move an active alarm on stale ETA data.
    return LeaveByPlan(
      departureTime: previousPlan.departureTime,
      walkToStop: previousPlan.walkToStop,
      buffer: previousPlan.buffer,
      latestLeaveTime: previousPlan.latestLeaveTime,
      isStale: true,
      sourceLabel: sourceLabel,
      alarmMode: previousPlan.alarmMode,
      preservedFromStale: true,
    );
  }
  final leave = departureTime.subtract(walkToStop).subtract(buffer);
  return LeaveByPlan(
    departureTime: departureTime,
    walkToStop: walkToStop,
    buffer: buffer,
    latestLeaveTime: leave,
    isStale: isStale,
    sourceLabel: sourceLabel,
  );
}

class JourneyReminderState {
  const JourneyReminderState({
    this.status = ReminderStatus.idle,
    this.journeyId,
    this.alightingStopName,
    this.statusLabel,
    this.bannerMessage,
    this.distanceMeters,
    this.transferCountdown,
    this.leaveByPlan,
    this.alarmMode,
  });

  final ReminderStatus status;
  final String? journeyId;
  final String? alightingStopName;
  final String? statusLabel;
  final String? bannerMessage;
  final double? distanceMeters;
  final String? transferCountdown;
  final LeaveByPlan? leaveByPlan;
  final AlarmSchedulingMode? alarmMode;

  bool get isActive =>
      status == ReminderStatus.trackingGps ||
      status == ReminderStatus.timeFallback ||
      status == ReminderStatus.degradedNoGps;
}

class JourneyReminderController extends ChangeNotifier {
  JourneyReminderController({
    ReminderLocationSource? locationSource,
    ReminderNotifier? notifier,
    DateTime Function()? nowFn,
    bool Function()? notificationsEnabledProvider,
  })  : _locationSource = locationSource,
        _notifier = notifier ?? DefaultInAppReminderNotifier(),
        _nowFn = nowFn ?? DateTime.now,
        _notificationsEnabledProvider = notificationsEnabledProvider ?? _alwaysEnabled;

  static bool _alwaysEnabled() => true;

  final ReminderLocationSource? _locationSource;
  final ReminderNotifier _notifier;
  final DateTime Function() _nowFn;
  final bool Function() _notificationsEnabledProvider;

  JourneyReminderState _state = const JourneyReminderState();
  JourneyReminderState get state => _state;

  List<String> get activeReminderLabels {
    final labels = <String>[];
    final stop = _state.alightingStopName?.trim() ?? '';
    if (_state.isActive && stop.isNotEmpty) {
      labels.add('落車：$stop');
    }
    final leave = _state.leaveByPlan;
    if (leave != null) {
      final t = leave.latestLeaveTime;
      final hh = t.hour.toString().padLeft(2, '0');
      final mm = t.minute.toString().padLeft(2, '0');
      labels.add('出門：$hh:$mm');
    }
    return labels;
  }

  StreamSubscription<ReminderPosition>? _posSub;
  Timer? _fallbackTimer;
  Timer? _leaveByTimer;
  bool _disposed = false;

  void _emit(JourneyReminderState next) {
    _state = next;
    if (!_disposed) notifyListeners();
  }

  /// Start opt-in alighting reminder for a chosen journey leg.
  /// Automatically cancels any previous active reminder.
  Future<void> startAlightingReminder({
    required String journeyId,
    required String mode,
    required String alightingStopName,
    required double targetLat,
    required double targetLon,
    required DateTime estimatedArrival,
    double thresholdMeters = kDefaultAlightingThresholdMeters,
    DateTime? nextTransferDeparture,
  }) async {
    await cancel();

    final modeUpper = mode.trim().toUpperCase();
    final isUnderground = modeUpper == 'MTR' || modeUpper == 'AEL';
    final transferLabel = nextTransferDeparture != null
        ? _formatTransferCountdown(nextTransferDeparture)
        : null;

    // Underground rail uses scheduled arrival time fallback instead of poor GPS.
    if (isUnderground || _locationSource == null) {
      await _startTimeFallback(
        journeyId: journeyId,
        alightingStopName: alightingStopName,
        estimatedArrival: estimatedArrival,
        reasonLabel: isUnderground
            ? 'Time-based reminder (underground $modeUpper)'
            : 'Time-based reminder (GPS unavailable)',
        transferLabel: transferLabel,
      );
      return;
    }

    final perm = await _locationSource.requestPermission();
    if (perm != ReminderPermissionResult.granted) {
      await _startTimeFallback(
        journeyId: journeyId,
        alightingStopName: alightingStopName,
        estimatedArrival: estimatedArrival,
        reasonLabel: 'GPS permission denied — time fallback active',
        transferLabel: transferLabel,
        degraded: true,
      );
      return;
    }

    _emit(
      JourneyReminderState(
        status: ReminderStatus.trackingGps,
        journeyId: journeyId,
        alightingStopName: alightingStopName,
        statusLabel: 'Tracking arrival (within ${thresholdMeters.round()}m)',
        transferCountdown: transferLabel,
      ),
    );

    _posSub = _locationSource.positionStream(distanceFilterMeters: 50).listen(
      (pos) {
        final dist = haversineMeters(pos.lat, pos.lon, targetLat, targetLon);
        if (dist <= thresholdMeters) {
          unawaited(_fireAlightingAlert(alightingStopName, dist, transferLabel));
        } else {
          _emit(
            JourneyReminderState(
              status: ReminderStatus.trackingGps,
              journeyId: journeyId,
              alightingStopName: alightingStopName,
              distanceMeters: dist,
              statusLabel: '${dist.round()}m to $alightingStopName',
              transferCountdown: transferLabel,
            ),
          );
        }
      },
      onError: (_) {
        unawaited(
          _startTimeFallback(
            journeyId: journeyId,
            alightingStopName: alightingStopName,
            estimatedArrival: estimatedArrival,
            reasonLabel: 'GPS unavailable — time fallback active',
            transferLabel: transferLabel,
            degraded: true,
          ),
        );
      },
    );
  }

  Future<void> _startTimeFallback({
    required String journeyId,
    required String alightingStopName,
    required DateTime estimatedArrival,
    required String reasonLabel,
    String? transferLabel,
    bool degraded = false,
  }) async {
    await _posSub?.cancel();
    _posSub = null;
    _fallbackTimer?.cancel();

    final alertTime = estimatedArrival.subtract(const Duration(minutes: 2));
    final delay = alertTime.difference(_nowFn());
    final waitDuration = delay.isNegative ? Duration.zero : delay;

    final mode = _notificationsEnabledProvider()
        ? await _notifier.scheduleNotification(
            ReminderAlert(
              id: 'alighting:$journeyId',
              title: 'Approaching $alightingStopName',
              body: transferLabel ?? 'Prepare to alight soon.',
              scheduledAt: alertTime,
              mode: AlarmSchedulingMode.inexactFallback,
              isAlighting: true,
            ),
          )
        : AlarmSchedulingMode.inexactFallback;

    _emit(
      JourneyReminderState(
        status: degraded ? ReminderStatus.degradedNoGps : ReminderStatus.timeFallback,
        journeyId: journeyId,
        alightingStopName: alightingStopName,
        statusLabel: reasonLabel,
        transferCountdown: transferLabel,
        alarmMode: mode,
      ),
    );

    _fallbackTimer = Timer(waitDuration, () {
      unawaited(_fireAlightingAlert(alightingStopName, null, transferLabel));
    });
  }

  Future<void> _fireAlightingAlert(
    String stopName,
    double? distanceMeters,
    String? transferLabel,
  ) async {
    await _posSub?.cancel();
    _posSub = null;
    _fallbackTimer?.cancel();
    _fallbackTimer = null;

    final distPart = distanceMeters != null ? ' (${distanceMeters.round()}m away)' : '';
    final msg = 'Prepare to alight at $stopName$distPart.';
    if (_notificationsEnabledProvider()) {
      await _notifier.triggerImmediate(title: 'Alight at $stopName', body: msg);
    }
    _emit(
      JourneyReminderState(
        status: ReminderStatus.triggered,
        journeyId: _state.journeyId,
        alightingStopName: stopName,
        distanceMeters: distanceMeters,
        statusLabel: 'Reminder triggered',
        bannerMessage: msg,
        transferCountdown: transferLabel,
      ),
    );
  }

  /// Compute and optionally schedule a leave-by alarm.
  /// Stale ETAs are labelled and NEVER silently move an existing leave-by alarm.
  Future<LeaveByPlan> updateLeaveByForEta({
    required EtaResult eta,
    required DateTime departureTime,
    required Duration walkToStop,
    Duration buffer = kDefaultLeaveByBuffer,
    bool scheduleNotification = false,
  }) async {
    final now = _nowFn();
    final stale = isEtaTrustStale(eta, now: now);
    final label = etaSourceKindLabel(eta);
    final plan = computeLeaveBy(
      departureTime: departureTime,
      walkToStop: walkToStop,
      buffer: buffer,
      isStale: stale,
      sourceLabel: stale ? '$label (stale)' : label,
      previousPlan: _state.leaveByPlan,
    );

    AlarmSchedulingMode? alarmMode = plan.alarmMode;
    if (scheduleNotification &&
        !plan.preservedFromStale &&
        _notificationsEnabledProvider()) {
      final perm = await _notifier.requestNotificationPermission();
      if (perm == ReminderPermissionResult.granted) {
        alarmMode = await _notifier.scheduleNotification(
          ReminderAlert(
            id: 'leave_by:${eta.operatorCode}',
            title: 'Time to leave',
            body: 'Leave for ${eta.operatorCode} stop (${plan.formattedCountdown(now)}).',
            scheduledAt: plan.latestLeaveTime,
            mode: AlarmSchedulingMode.inexactFallback,
            isAlighting: false,
          ),
        );
      }
    }

    final finalPlan = LeaveByPlan(
      departureTime: plan.departureTime,
      walkToStop: plan.walkToStop,
      buffer: plan.buffer,
      latestLeaveTime: plan.latestLeaveTime,
      isStale: plan.isStale,
      sourceLabel: plan.sourceLabel,
      alarmMode: alarmMode,
      preservedFromStale: plan.preservedFromStale,
    );
    _emit(
      JourneyReminderState(
        status: _state.status,
        journeyId: _state.journeyId,
        alightingStopName: _state.alightingStopName,
        statusLabel: _state.statusLabel,
        bannerMessage: _state.bannerMessage,
        distanceMeters: _state.distanceMeters,
        transferCountdown: _state.transferCountdown,
        leaveByPlan: finalPlan,
        alarmMode: alarmMode ?? _state.alarmMode,
      ),
    );
    return finalPlan;
  }

  String _formatTransferCountdown(DateTime nextDeparture) {
    final diff = nextDeparture.difference(_nowFn());
    if (diff.isNegative || diff.inSeconds < 30) return 'Next departing now';
    return 'Next in ${diff.inMinutes}m';
  }

  /// Cancel active tracking, timers, and scheduled notifications.
  Future<void> cancel() async {
    await _posSub?.cancel();
    _posSub = null;
    _fallbackTimer?.cancel();
    _fallbackTimer = null;
    _leaveByTimer?.cancel();
    _leaveByTimer = null;
    await _notifier.cancelAll();
    if (_state.status != ReminderStatus.idle) {
      _emit(const JourneyReminderState(status: ReminderStatus.cancelled));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _posSub?.cancel();
    _fallbackTimer?.cancel();
    _leaveByTimer?.cancel();
    super.dispose();
  }
}

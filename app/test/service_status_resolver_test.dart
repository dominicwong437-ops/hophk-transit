import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/disruptions/disruption_models.dart';
import 'package:hophk_transit/routing/disruption_overlay.dart';
import 'package:hophk_transit/service/service_status_resolver.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';

const _forbiddenWords = [
  '服務正常',
  '服務中',
  '正常行駛',
  '運作正常',
  '延誤或部分受阻',
  '暫停服務或嚴重受阻',
  '不在服務時間',
];

void _assertNoForbiddenWords(String text) {
  for (final word in _forbiddenWords) {
    expect(text, isNot(contains(word)), reason: 'Forbidden "$word" in "$text"');
  }
}

void main() {
  const fl = [
    FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:00', lastTime: '23:00'),
  ];
  const freqs = [
    FrequencyInfo(
      serviceId: 'WK',
      startTime: '06:00',
      endTime: '23:00',
      headwaySec: 600,
      dayType: 'WEEKDAY',
    ),
  ];

  group('ServiceStatusResolver', () {
    test('stopOffsetSec shifts firstClock/lastClock and phase boundaries', () {
      // +20 min stop offset => 06:20 - 23:20.
      final before = ServiceStatusResolver.resolve(
        routeUid: 'KMB:1:O:1',
        referenceTime: DateTime(2026, 12, 28, 6, 10),
        firstLastRows: fl,
        frequencies: freqs,
        stopOffsetSec: 20 * 60,
      );
      expect(before.firstClock, '06:20');
      expect(before.lastClock, '23:20');
      expect(before.phase, ServicePhase.beforeFirst);
      expect(before.tone, ServiceStatusTone.grey);

      final last = ServiceStatusResolver.resolve(
        routeUid: 'KMB:1:O:1',
        referenceTime: DateTime(2026, 12, 28, 23, 10),
        firstLastRows: fl,
        frequencies: freqs,
        stopOffsetSec: 20 * 60,
      );
      expect(last.phase, ServicePhase.lastService);
      expect(last.tone, ServiceStatusTone.amber);

      final ended = ServiceStatusResolver.resolve(
        routeUid: 'KMB:1:O:1',
        referenceTime: DateTime(2026, 12, 28, 23, 25),
        firstLastRows: fl,
        frequencies: freqs,
        stopOffsetSec: 20 * 60,
      );
      expect(ended.phase, ServicePhase.ended);
      expect(ended.tone, ServiceStatusTone.grey);
    });

    test('last-service threshold is 15 min for bus and 30 min for ferry', () {
      final t20Before = DateTime(2026, 12, 28, 22, 40);
      final bus = ServiceStatusResolver.resolve(
        routeUid: 'KMB:1:O:1',
        mode: 'bus',
        referenceTime: t20Before,
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(bus.phase, ServicePhase.running);
      expect(bus.tone, ServiceStatusTone.normal);

      final ferry = ServiceStatusResolver.resolve(
        routeUid: 'FERRY:7005:O:1',
        mode: 'ferry',
        referenceTime: t20Before,
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(ferry.phase, ServicePhase.lastService);
      expect(ferry.tone, ServiceStatusTone.amber);
    });

    test('ETA-only fallback without first_last marks isPossiblyLast and 可能尾班', () {
      final status = ServiceStatusResolver.resolve(
        routeUid: 'KMB:1:O:1',
        referenceTime: DateTime(2026, 12, 28, 23, 10),
        firstLastRows: const [],
        frequencies: const [],
        isPlanEntry: true,
        boardingStopEtaCount: 1,
        isTerminusBoarding: true,
      );
      expect(status.phase, ServicePhase.lastService);
      expect(status.evidence, ServiceStatusEvidence.etaOnly);
      expect(status.isPossiblyLast, isTrue);
      expect(status.copy, '可能尾班');
      expect(status.tone, ServiceStatusTone.amber);
      _assertNoForbiddenWords(status.copy);
    });

    test('deriveServiceStatusTone covers full matrix', () {
      expect(
        deriveServiceStatusTone(
          ServicePhase.running,
          ServiceDisruptionLevel.suspended,
        ),
        ServiceStatusTone.red,
      );
      expect(
        deriveServiceStatusTone(
          ServicePhase.running,
          ServiceDisruptionLevel.delayed,
        ),
        ServiceStatusTone.amber,
      );
      expect(
        deriveServiceStatusTone(
          ServicePhase.running,
          ServiceDisruptionLevel.notice,
        ),
        ServiceStatusTone.amber,
      );
      expect(
        deriveServiceStatusTone(
          ServicePhase.lastService,
          ServiceDisruptionLevel.none,
        ),
        ServiceStatusTone.amber,
      );
      expect(
        deriveServiceStatusTone(
          ServicePhase.beforeFirst,
          ServiceDisruptionLevel.none,
        ),
        ServiceStatusTone.grey,
      );
      expect(
        deriveServiceStatusTone(
          ServicePhase.ended,
          ServiceDisruptionLevel.none,
        ),
        ServiceStatusTone.grey,
      );
      expect(
        deriveServiceStatusTone(
          ServicePhase.noSchedule,
          ServiceDisruptionLevel.none,
        ),
        ServiceStatusTone.grey,
      );
      expect(
        deriveServiceStatusTone(
          ServicePhase.running,
          ServiceDisruptionLevel.none,
        ),
        ServiceStatusTone.normal,
      );
    });

    test('suspended copy uses short reason and time range without 今日 and zero forbidden words', () {
      final suspendedInc = TrafficIncident(
        id: 'inc1',
        sourceId: 'td',
        titleEn: 'Line suspended',
        titleCn: '信號故障停駛',
        contentEn: '',
        contentCn: '信號故障停駛',
        statusEn: '',
        statusCn: '',
        observedAtUtc: DateTime.utc(2026, 12, 28, 4, 0),
        expiresAtUtc: DateTime.utc(2026, 12, 28, 8, 0),
        severity: DisruptionSeverity.suspended,
        isRail: true,
        isCleared: false,
      );
      final results = [
        ServiceStatusResolver.resolve(
          routeUid: 'MTR:TWL:O:1',
          mode: 'mtr',
          referenceTime: DateTime(2026, 12, 28, 12, 0),
          firstLastRows: fl,
          frequencies: freqs,
          incidents: [suspendedInc],
        ),
        ServiceStatusResolver.resolve(
          routeUid: 'KMB:1:O:1',
          referenceTime: DateTime(2026, 12, 28, 5, 0),
          firstLastRows: fl,
          frequencies: freqs,
        ),
        ServiceStatusResolver.resolve(
          routeUid: 'KMB:1:O:1',
          referenceTime: DateTime(2026, 12, 28, 12, 0),
          firstLastRows: fl,
          frequencies: freqs,
        ),
        ServiceStatusResolver.resolve(
          routeUid: 'KMB:1:O:1',
          referenceTime: DateTime(2026, 12, 28, 22, 50),
          firstLastRows: fl,
          frequencies: freqs,
        ),
        ServiceStatusResolver.resolve(
          routeUid: 'KMB:1:O:1',
          referenceTime: DateTime(2026, 12, 28, 23, 30),
          firstLastRows: fl,
          frequencies: freqs,
        ),
        ServiceStatusResolver.resolve(
          routeUid: 'KMB:1:O:1',
          referenceTime: DateTime(2026, 12, 28, 12, 0),
          firstLastRows: const [],
          frequencies: const [],
        ),
        ServiceStatusResolver.resolve(
          routeUid: 'KMB:1:O:1',
          referenceTime: DateTime(2026, 12, 28, 12, 0),
          firstLastRows: fl,
          frequencies: freqs,
          explicitDisruptionTone: ServiceStatusTone.amber,
        ),
        ServiceStatusResolver.resolve(
          routeUid: 'KMB:1:O:1',
          referenceTime: DateTime(2026, 12, 28, 12, 0),
          firstLastRows: fl,
          frequencies: freqs,
          explicitDisruptionTone: ServiceStatusTone.amber,
          specialArrangementLabel: '特別服務安排',
        ),
      ];

      expect(results.first.tone, ServiceStatusTone.red);
      expect(results.first.copy, '信號故障停駛 · 06:00-23:00');
      expect(results.first.copy, isNot(contains('今日')));
      for (final s in results) {
        _assertNoForbiddenWords(s.copy);
      }
    });
  });
}

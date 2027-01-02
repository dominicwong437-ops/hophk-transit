import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/service/service_calendar.dart';

void main() {
  group('service_calendar', () {
    test('kServiceDayCutoffHour is 4 and rolls overnight hours to previous day', () {
      expect(kServiceDayCutoffHour, 4);
      // Saturday 01:30 belongs to Friday's WEEKDAY service day.
      expect(resolveDayTypeForDate(DateTime(2026, 12, 19, 1, 30)), 'WEEKDAY');
      // Sunday 01:30 belongs to Saturday's SAT service day.
      expect(resolveDayTypeForDate(DateTime(2026, 12, 20, 1, 30)), 'SAT');
      // Sunday 05:00 belongs to SUN_PH.
      expect(resolveDayTypeForDate(DateTime(2026, 12, 20, 5, 0)), 'SUN_PH');
    });

    test('HK public holiday Thursday 2026-01-01 resolves to SUN_PH', () {
      expect(resolveDayTypeForDate(DateTime(2026, 1, 1, 10, 0)), 'SUN_PH');
    });

    test('+24h wrap helpers handle 25:00, 00:30, and 03:30-23:30 spans', () {
      expect(parseServiceTimeSec('25:00:00'), 25 * 3600);
      expect(parseServiceTimeSec('00:30:00'), 24 * 3600 + 1800);
      expect(parseServiceTimeSec('00:30:00', wrapEarlyMorning: false), 1800);
      expect(formatServiceSecHhMm(25 * 3600), '01:00');
      expect(formatServiceSecHhMm(24 * 3600 + 1800), '00:30');

      expect(
        isInServiceTimeWindow(
          timeSec: 25 * 3600,
          startSec: 24 * 3600 + 1800,
          endSec: 26 * 3600,
        ),
        isTrue,
      );
      expect(
        isInServiceTimeWindow(
          timeSec: 1 * 3600,
          startSec: 24 * 3600 + 1800,
          endSec: 26 * 3600,
        ),
        isTrue,
      );
      expect(
        isInServiceTimeWindow(
          timeSec: 10 * 3600,
          startSec: parseServiceTimeSec('03:30:00')!,
          endSec: parseServiceTimeSec('23:30:00')!,
        ),
        isTrue,
      );
    });

    test('activeFrequencyBand and pickHeadwayMinutes handle in/between/after/preferFirst', () {
      const freqs = [
        FrequencyInfo(
          serviceId: 'WK',
          startTime: '07:00:00',
          endTime: '09:00:00',
          headwaySec: 480, // 8m
          dayType: 'WEEKDAY',
        ),
        FrequencyInfo(
          serviceId: 'WK',
          startTime: '11:00:00',
          endTime: '14:00:00',
          headwaySec: 900, // 15m
          dayType: 'WEEKDAY',
        ),
      ];
      final monday = DateTime(2026, 12, 28, 8, 0);

      final band = activeFrequencyBand(freqs, DateTime(2026, 12, 28, 8, 0));
      expect(band?.headwaySec, 480);

      // In band.
      expect(
        pickHeadwayMinutes(freqs, refSec: 8 * 3600, serviceDate: monday),
        8,
      );
      // Between bands -> next upcoming band (15m).
      expect(
        pickHeadwayMinutes(freqs, refSec: 10 * 3600, serviceDate: monday),
        15,
      );
      // After last band -> null.
      expect(
        pickHeadwayMinutes(freqs, refSec: 16 * 3600, serviceDate: monday),
        isNull,
      );
      // preferFirst returns first band even before 07:00.
      expect(
        pickHeadwayMinutes(
          freqs,
          refSec: 5 * 3600,
          serviceDate: monday,
          preferFirst: true,
        ),
        8,
      );
    });
  });
}

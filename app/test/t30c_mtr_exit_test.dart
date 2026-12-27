import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/mtr_exit_recommender.dart';

void main() {
  group('T30c-fix2 MTR exit recommender (CSDI 3D Indoor Map)', () {
    const admExits = [
      MtrExitPoint(
        stationCode: 'ADM',
        exitCode: 'A',
        lat: 22.279436,
        lon: 114.165036,
        floor: 'L1',
      ),
      MtrExitPoint(
        stationCode: 'ADM',
        exitCode: 'B',
        lat: 22.279388,
        lon: 114.164374,
        floor: 'L1',
      ),
      MtrExitPoint(
        stationCode: 'ADM',
        exitCode: 'C',
        lat: 22.279158,
        lon: 114.165057,
        floor: 'L1',
      ),
    ];

    test('golden station ADM selects nearest real exit and scales with walk speed', () {
      final slow = recommendMtrExit(
        targetLat: 22.2798,
        targetLon: 114.1641,
        centroidLat: 22.278628,
        centroidLon: 114.165524,
        exits: admExits,
        walkSpeedMps: 0.8,
      );
      final fast = recommendMtrExit(
        targetLat: 22.2798,
        targetLon: 114.1641,
        centroidLat: 22.278628,
        centroidLon: 114.165524,
        exits: admExits,
        walkSpeedMps: 1.6,
      );
      expect(slow.isEstimated, isFalse);
      expect(slow.exitCode, 'B');
      expect(fast.exitCode, 'B');
      expect(slow.label, startsWith('Exit B · '));
      expect(fast.label, startsWith('Exit B · '));
      expect(fast.walkSec, lessThan(slow.walkSec));
    });

    test('empty exits list falls back honestly to Exit (est.) without inventing letter', () {
      final rec = recommendMtrExit(
        targetLat: 22.5150,
        targetLon: 114.0660,
        centroidLat: 22.514457,
        centroidLon: 114.065682,
        exits: const [],
        walkSpeedMps: 1.2,
      );
      expect(rec.isEstimated, isTrue);
      expect(rec.exitCode, isNull);
      expect(rec.label, startsWith('Exit (est.) · '));
    });

    test('required CSDI TNC cl. 3 attribution constant is exact', () {
      expect(
        kMtrExitAttribution,
        'Source: Government of HKSAR / CSDI Portal / Lands Department',
      );
    });
  });
}

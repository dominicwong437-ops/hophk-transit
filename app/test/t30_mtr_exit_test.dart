import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/mtr_exit_recommender.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  test('selects nearest real MTR exit to target and computes walk time', () {
    // Central MTR exits (representative coordinates)
    const exits = [
      MtrExitPoint(stationCode: 'CEN', exitCode: 'A', lat: 22.2812, lon: 114.1578),
      MtrExitPoint(stationCode: 'CEN', exitCode: 'E', lat: 22.2825, lon: 114.1592),
    ];
    // Target near Chater House / Exit E side
    final rec = recommendMtrExit(
      targetLat: 22.2829,
      targetLon: 114.1595,
      centroidLat: 22.2819,
      centroidLon: 114.1585,
      exits: exits,
    );
    expect(rec.isEstimated, isFalse);
    expect(rec.exitCode, 'E');
    expect(rec.walkSec, greaterThan(0));
    expect(rec.label, startsWith('Exit E · '));
    expect(rec.label, endsWith('min walk'));
  });

  test('falls back honestly to centroid estimated label when no exits exist', () {
    final rec = recommendMtrExit(
      targetLat: 22.2835,
      targetLon: 114.1598,
      centroidLat: 22.2819,
      centroidLon: 114.1585,
      exits: const [],
    );
    expect(rec.isEstimated, isTrue);
    expect(rec.exitCode, isNull);
    expect(rec.label, contains('Exit (est.)'));
    expect(rec.label, endsWith('min walk'));
  });

  test('coverage ratio helper reports 0% when absent and exact ratio when present', () {
    expect(
      computeExitCoverageRatio(
        allStationCodes: const ['CEN', 'ADM', 'TST'],
        exitsByStation: const {},
      ),
      0.0,
    );
    expect(
      computeExitCoverageRatio(
        allStationCodes: const ['CEN', 'ADM', 'TST', 'MOK'],
        exitsByStation: const {
          'CEN': [MtrExitPoint(stationCode: 'CEN', exitCode: 'A', lat: 22.28, lon: 114.15)],
        },
      ),
      0.25,
    );
  });

  test('loadMtrExitsSafely is v2-LKG safe when optional mtr_exit table is absent', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    final empty = await loadMtrExitsSafely(db);
    expect(empty, isEmpty);

    await db.execute(
      'CREATE TABLE mtr_exit (station_code TEXT, exit_code TEXT, lat REAL, lon REAL, floor TEXT)',
    );
    await db.execute(
      "INSERT INTO mtr_exit VALUES ('CEN', 'E', 22.2825, 114.1592, 'G')",
    );
    final loaded = await loadMtrExitsSafely(db);
    expect(loaded['CEN'], hasLength(1));
    expect(loaded['CEN']!.first.exitCode, 'E');
    await db.close();
  });
}

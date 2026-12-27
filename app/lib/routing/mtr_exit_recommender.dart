// Pure-Dart MTR exit recommender (T30).
//
// Guardrails:
// - Never fabricates exit letters when exit-level coordinates are absent.
// - Explicit `isEstimated: true` centroid fallback labelled `Exit (est.)`.
// - `loadMtrExitsSafely` is v2-LKG safe: checks `sqlite_master` for optional `mtr_exit`.

import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

/// Required attribution under CSDI Terms and Conditions of Use, cl. 3 (T30c-fix1).
const String kMtrExitAttribution =
    'Source: Government of HKSAR / CSDI Portal / Lands Department';

class MtrExitPoint {
  const MtrExitPoint({
    required this.stationCode,
    required this.exitCode,
    required this.lat,
    required this.lon,
    this.floor,
  });

  final String stationCode;
  final String exitCode;
  final double lat;
  final double lon;
  final String? floor;
}

class MtrExitRecommendation {
  const MtrExitRecommendation({
    this.exitCode,
    required this.walkSec,
    required this.isEstimated,
  });

  /// Null when falling back to station centroid (never fabricated).
  final String? exitCode;
  final int walkSec;
  final bool isEstimated;

  int get walkMinutes => (walkSec / 60).ceil().clamp(1, 999);

  String get label {
    if (isEstimated || exitCode == null || exitCode!.isEmpty) {
      return 'Exit (est.) · $walkMinutes min walk';
    }
    return 'Exit $exitCode · $walkMinutes min walk';
  }
}

double _haversineMeters(double lat1, double lon1, double lat2, double lon2) {
  const r = 6371000.0;
  final dLat = (lat2 - lat1) * math.pi / 180.0;
  final dLon = (lon2 - lon1) * math.pi / 180.0;
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(lat1 * math.pi / 180.0) *
          math.cos(lat2 * math.pi / 180.0) *
          math.sin(dLon / 2) *
          math.sin(dLon / 2);
  return r * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
}

/// Recommend nearest real exit to target coords, or honest centroid fallback.
MtrExitRecommendation recommendMtrExit({
  required double targetLat,
  required double targetLon,
  required double centroidLat,
  required double centroidLon,
  List<MtrExitPoint> exits = const [],
  double urbanDetourFactor = 1.30,
  double walkSpeedMps = 1.2,
}) {
  if (exits.isEmpty) {
    final distM = _haversineMeters(centroidLat, centroidLon, targetLat, targetLon);
    final walkSec = ((distM * urbanDetourFactor) / walkSpeedMps).ceil();
    return MtrExitRecommendation(
      exitCode: null,
      walkSec: walkSec,
      isEstimated: true,
    );
  }

  MtrExitPoint best = exits.first;
  var bestDist = _haversineMeters(best.lat, best.lon, targetLat, targetLon);
  for (var i = 1; i < exits.length; i++) {
    final candidate = exits[i];
    final d = _haversineMeters(candidate.lat, candidate.lon, targetLat, targetLon);
    if (d < bestDist) {
      best = candidate;
      bestDist = d;
    }
  }
  final walkSec = ((bestDist * urbanDetourFactor) / walkSpeedMps).ceil();
  return MtrExitRecommendation(
    exitCode: best.exitCode,
    walkSec: walkSec,
    isEstimated: false,
  );
}

/// Compute exit coordinate coverage ratio across known MTR/AEL stations.
double computeExitCoverageRatio({
  required Iterable<String> allStationCodes,
  required Map<String, List<MtrExitPoint>> exitsByStation,
}) {
  final codes = allStationCodes.toSet();
  if (codes.isEmpty) return 0.0;
  final covered = codes.where((c) => (exitsByStation[c]?.isNotEmpty ?? false)).length;
  return covered / codes.length;
}

/// v2-LKG safe loader: returns empty map when optional `mtr_exit` table is absent.
Future<Map<String, List<MtrExitPoint>>> loadMtrExitsSafely(Database db) async {
  final tbl = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' AND name='mtr_exit' LIMIT 1",
  );
  if (tbl.isEmpty) return const {};

  final rows = await db.rawQuery(
    'SELECT station_code, exit_code, lat, lon, floor FROM mtr_exit',
  );
  final out = <String, List<MtrExitPoint>>{};
  for (final r in rows) {
    final sc = (r['station_code'] ?? '').toString().trim().toUpperCase();
    final ec = (r['exit_code'] ?? '').toString().trim();
    final lat = (r['lat'] as num?)?.toDouble();
    final lon = (r['lon'] as num?)?.toDouble();
    if (sc.isEmpty || ec.isEmpty || lat == null || lon == null) continue;
    out.putIfAbsent(sc, () => []).add(
          MtrExitPoint(
            stationCode: sc,
            exitCode: ec,
            lat: lat,
            lon: lon,
            floor: r['floor']?.toString(),
          ),
        );
  }
  return out;
}

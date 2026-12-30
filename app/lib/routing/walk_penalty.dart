// Heuristic walk-penalty model (T32c, Option A).
//
// Source: CSDI 3D Pedestrian Network (landsd_rcd_1637222018065_52265) +
// 3D Indoor Network (landsd_rcd_1742809197336_78665), TNC cl. 3.
// Attribution: Source: Government of HKSAR / CSDI Portal / Lands Department
//
// Rules (fixed seconds, NOT speed-scaled, once per walk leg, effectiveMeters >= 60):
// - crossing: 30s if signalized > 0 else 8s if zebra > 0 else 0s
// - vertical: 20s if footbridge > 0 || subway > 0 else 12s if stairs > 0 else 0s
// - escalator/lift: 0s in v1 (counts stored only)
// - bad weather: 1.0 + 0.35 * (1.0 - coveredFracAvg) when profile present (vs flat 1.35)

import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

class WalkPenaltyProfile {
  const WalkPenaltyProfile({
    this.signalized = 0,
    this.zebra = 0,
    this.footbridge = 0,
    this.subway = 0,
    this.stairs = 0,
    this.escalator = 0,
    this.lift = 0,
    this.coveredFrac = 0.0,
  });

  final int signalized;
  final int zebra;
  final int footbridge;
  final int subway;
  final int stairs;
  final int escalator;
  final int lift;
  final double coveredFrac;

  /// Combine two endpoint profiles using element-wise max for counts and avg for coveredFrac.
  static WalkPenaltyProfile combine(WalkPenaltyProfile? a, WalkPenaltyProfile? b) {
    if (a == null && b == null) return const WalkPenaltyProfile();
    if (a == null) return b!;
    if (b == null) return a;
    return WalkPenaltyProfile(
      signalized: math.max(a.signalized, b.signalized),
      zebra: math.max(a.zebra, b.zebra),
      footbridge: math.max(a.footbridge, b.footbridge),
      subway: math.max(a.subway, b.subway),
      stairs: math.max(a.stairs, b.stairs),
      escalator: math.max(a.escalator, b.escalator),
      lift: math.max(a.lift, b.lift),
      coveredFrac: ((a.coveredFrac + b.coveredFrac) / 2.0).clamp(0.0, 1.0),
    );
  }
}

class WalkPenaltyResult {
  const WalkPenaltyResult({
    required this.crossingPenaltySec,
    required this.verticalPenaltySec,
    required this.weatherFactor,
  });

  final int crossingPenaltySec;
  final int verticalPenaltySec;
  final double weatherFactor;

  int get totalPenaltySec => crossingPenaltySec + verticalPenaltySec;
}

/// Compute exact T32c fixed-second penalties and bad-weather factor.
WalkPenaltyResult computeWalkPenalty({
  required double effectiveMeters,
  WalkPenaltyProfile? fromProfile,
  WalkPenaltyProfile? toProfile,
  bool badWeather = false,
}) {
  final hasProfile = fromProfile != null || toProfile != null;
  final combined = WalkPenaltyProfile.combine(fromProfile, toProfile);

  final weatherFactor = !badWeather
      ? 1.0
      : hasProfile
          ? 1.0 + 0.35 * (1.0 - combined.coveredFrac.clamp(0.0, 1.0))
          : 1.35;

  if (effectiveMeters < 60.0 || !hasProfile) {
    return WalkPenaltyResult(
      crossingPenaltySec: 0,
      verticalPenaltySec: 0,
      weatherFactor: weatherFactor,
    );
  }

  final crossing = combined.signalized > 0
      ? 30
      : combined.zebra > 0
          ? 8
          : 0;
  final vertical = (combined.footbridge > 0 || combined.subway > 0)
      ? 20
      : combined.stairs > 0
          ? 12
          : 0;

  return WalkPenaltyResult(
    crossingPenaltySec: crossing,
    verticalPenaltySec: vertical,
    weatherFactor: weatherFactor,
  );
}

/// v2-LKG safe loader: returns empty map when optional `walk_penalty` table is absent.
Future<Map<String, WalkPenaltyProfile>> loadWalkPenaltiesSafely(Database db) async {
  final tbl = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' AND name='walk_penalty' LIMIT 1",
  );
  if (tbl.isEmpty) return const {};

  final rows = await db.rawQuery(
    'SELECT stop_uid, signalized, zebra, footbridge, subway, stairs, escalator, lift, covered_frac FROM walk_penalty',
  );
  final out = <String, WalkPenaltyProfile>{};
  for (final r in rows) {
    final uid = r['stop_uid']?.toString();
    if (uid == null || uid.isEmpty) continue;
    out[uid] = WalkPenaltyProfile(
      signalized: (r['signalized'] as num?)?.toInt() ?? 0,
      zebra: (r['zebra'] as num?)?.toInt() ?? 0,
      footbridge: (r['footbridge'] as num?)?.toInt() ?? 0,
      subway: (r['subway'] as num?)?.toInt() ?? 0,
      stairs: (r['stairs'] as num?)?.toInt() ?? 0,
      escalator: (r['escalator'] as num?)?.toInt() ?? 0,
      lift: (r['lift'] as num?)?.toInt() ?? 0,
      coveredFrac: ((r['covered_frac'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0),
    );
  }
  return out;
}

/// Optional-table safe loader: returns empty map when `stop_elevation` table is absent.
Future<Map<String, double>> loadStopElevationsSafely(Database db) async {
  final tbl = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' AND name='stop_elevation' LIMIT 1",
  );
  if (tbl.isEmpty) return const {};

  final rows = await db.rawQuery(
    'SELECT stop_uid, elevation_m FROM stop_elevation',
  );
  final out = <String, double>{};
  for (final r in rows) {
    final uid = r['stop_uid']?.toString();
    final elev = (r['elevation_m'] as num?)?.toDouble();
    if (uid == null || uid.isEmpty || elev == null || elev.isNaN || elev.isInfinite) {
      continue;
    }
    out[uid] = elev;
  }
  return out;
}

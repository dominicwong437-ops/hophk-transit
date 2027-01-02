// Walking distance/time model with direction-aware cache, slope/weather hooks,
// real pole-to-pole stop_group distance (never 0), and explicit MTR interchange pair table.

import 'dart:math' as math;

import 'routing_models.dart';
import 'walk_penalty.dart';

const double _earthRadiusMeters = 6371000.0;

double haversineMeters(double lat1, double lon1, double lat2, double lon2) {
  final phi1 = lat1 * math.pi / 180.0;
  final phi2 = lat2 * math.pi / 180.0;
  final dPhi = (lat2 - lat1) * math.pi / 180.0;
  final dLambda = (lon2 - lon1) * math.pi / 180.0;
  final a = math.sin(dPhi / 2) * math.sin(dPhi / 2) +
      math.cos(phi1) * math.cos(phi2) * math.sin(dLambda / 2) * math.sin(dLambda / 2);
  final c = 2 * math.atan2(math.sqrt(a), math.sqrt(math.max(0.0, 1.0 - a)));
  return _earthRadiusMeters * c;
}

/// Non-linear Tobler-shaped slope multiplier from signed gradient `g = rise / run`
/// (PLAN-12-FIX1 Item 3).
/// - NO downhill discount: factor is ALWAYS `>= 1.0`.
/// - Adult (`isElderly == false`):
///   - Uphill (`g > 0`): `exp(3.5 * g)`, capped at `2.5`.
///   - Downhill (`g < 0`): `exp(1.9 * |g|)`, capped at `2.5`.
/// - Elderly / `FareProfile.joyYou` (`isElderly == true`, exponent scale `x1.6`):
///   - Uphill (`g > 0`): `exp(5.6 * g)`, capped at `3.5`.
///   - Downhill (`g < 0`): `exp(3.0 * |g|)`, capped at `3.5`.
double toblerSlopeFactor(double gradient, {bool isElderly = false}) {
  if (gradient.isNaN || gradient.isInfinite || gradient == 0.0) return 1.0;
  final cap = isElderly ? 3.5 : 2.5;
  final expCoeff = gradient > 0
      ? (isElderly ? 5.6 : 3.5)
      : (isElderly ? 3.0 : 1.9);
  final raw = math.exp(expCoeff * gradient.abs());
  return raw.clamp(1.0, cap);
}

/// Progressive super-linear discomfort penalty (seconds-equivalent for generalized
/// routing cost) as total uphill elevation gain increases (Batch 3 #5/#8).
///
/// Triggered above 10 m uphill climb (`k * Δh^1.5`, adult `k = 1.8`, elderly/JoyYou
/// doubled `k = 3.6`), with an additional steep-gradient multiplier when average slope
/// exceeds 6%. Never distorts the displayed physical walk clock.
int elevationClimbDiscomfortPenaltySec(
  double elevationGainMeters, {
  bool isElderly = false,
  double? runMeters,
}) {
  if (!elevationGainMeters.isFinite || elevationGainMeters <= 10.0) return 0;
  final k = isElderly ? 3.6 : 1.8;
  var steepMult = 1.0;
  if (runMeters != null && runMeters >= 20.0) {
    final g = elevationGainMeters / runMeters;
    if (g > 0.06) {
      steepMult = (1.0 + 4.0 * (g - 0.06)).clamp(1.0, 1.8);
    }
  }
  final raw = k * math.pow(elevationGainMeters, 1.5) * steepMult;
  return raw.round().clamp(0, isElderly ? 4200 : 2400);
}

/// Piecewise nonlinear generalized walk cost (seconds-equivalent) for a single walk leg:
/// - `0–5 min`  (`0–300 s`): `1.2x` (encourages walking a little further for better trunk routes)
/// - `5–12 min` (`300–720 s`): `1.8x` (reflects mounting fatigue)
/// - `> 12 min` (`> 720 s`): `3.4x` (steeply penalizes 15–20+ min marches)
/// Dynamically multiplied by `1.8x` under bad weather (rainstorm/typhoon) and `1.4x`
/// under elderly/JoyYou mode.
int piecewiseWalkCostSec(
  int walkSec, {
  bool badWeather = false,
  bool isElderly = false,
}) {
  if (walkSec <= 0) return 0;
  final b1 = math.min(walkSec, 300);
  final b2 = math.max(0, math.min(walkSec, 720) - 300);
  final b3 = math.max(0, walkSec - 720);
  var weighted = b1 * 1.2 + b2 * 1.8 + b3 * 3.4;
  if (badWeather) weighted *= 1.8;
  if (isElderly) weighted *= 1.4;
  return weighted.round();
}

/// Extra discomfort penalty above raw physical [walkSec] (i.e. `piecewiseWalkCostSec - walkSec`).
int piecewiseWalkPenaltySec(
  int walkSec, {
  bool badWeather = false,
  bool isElderly = false,
}) {
  if (walkSec <= 0) return 0;
  final cost = piecewiseWalkCostSec(
    walkSec,
    badWeather: badWeather,
    isElderly: isElderly,
  );
  return math.max(0, cost - walkSec);
}

/// Direction-aware walk calculator and cache.
///
/// Cache keys include `(fromId, toId, isUrban, badWeather, slopeBucket, speedBucket, pen, elderly)`
/// so asymmetric uphill/downhill slope penalties never collide between A->B and B->A.
class WalkModel {
  WalkModel(
    this.config, {
    this.walkPenalties = const {},
    this.stopElevations = const {},
    this.isElderly = false,
  });

  final RoutingConfig config;
  final Map<String, WalkPenaltyProfile> walkPenalties;

  /// Optional real per-stop elevations in meters (CSDI 3D Pedestrian Network, TNC cl.3).
  final Map<String, double> stopElevations;

  /// True when `FareProfile.joyYou` is active (enables elderly slope exponent scaling).
  final bool isElderly;
  final Map<String, WalkEstimate> _cache = {};
  int cacheHits = 0;
  int cacheMisses = 0;

  void clearCache() {
    _cache.clear();
    cacheHits = 0;
    cacheMisses = 0;
  }

  /// Resolve signed gradient `g = (toElev - fromElev) / run` when both endpoints have
  /// real seeded elevations and horizontal distance is meaningful (`>= 20m`).
  double? resolveElevationGradient(
    String fromId,
    String toId,
    double straightMeters, {
    double? fromElevationM,
    double? toElevationM,
  }) {
    if (straightMeters < 20.0) return null;
    final zFrom = fromElevationM ?? stopElevations[fromId];
    final zTo = toElevationM ?? stopElevations[toId];
    if (zFrom == null || zTo == null) return null;
    return (zTo - zFrom) / straightMeters;
  }

  WalkEstimate estimate({
    required String fromId,
    required double fromLat,
    required double fromLon,
    required String toId,
    required double toLat,
    required double toLon,
    bool? isUrban,
    double? slopeFactor,
    double? gradient,
    double? fromElevationM,
    double? toElevationM,
    bool? isElderlyOverride,
    WalkDistanceSource source = WalkDistanceSource.estimated,
    bool applyFacilityPenalty = true,
  }) {
    final elderly = isElderlyOverride ?? isElderly;
    final urban = isUrban ?? config.urbanDefault;
    final straight = haversineMeters(fromLat, fromLon, toLat, toLon);
    final effectiveGradient = gradient ??
        (slopeFactor == null
            ? resolveElevationGradient(
                fromId,
                toId,
                straight,
                fromElevationM: fromElevationM,
                toElevationM: toElevationM,
              )
            : null);
    final slope = slopeFactor ??
        (effectiveGradient != null
            ? toblerSlopeFactor(effectiveGradient, isElderly: elderly)
            : config.slopeFactor);
    final slopeBucket = (slope * 100).round();
    final speed = config.walkSpeedMps > 0 ? config.walkSpeedMps : 1.2;
    final speedBucket = (speed * 100).round();
    final key =
        '$fromId->$toId|u=${urban ? 1 : 0}|w=${config.badWeather ? 1 : 0}|s=$slopeBucket|v=$speedBucket|p=${applyFacilityPenalty ? 1 : 0}|e=${elderly ? 1 : 0}';

    final cached = _cache[key];
    if (cached != null) {
      cacheHits++;
      return cached;
    }
    cacheMisses++;

    final detour = urban ? config.urbanDetourFactor : config.flatDetourFactor;
    final effective = straight * detour;

    final fromProf = applyFacilityPenalty ? walkPenalties[fromId] : null;
    final toProf = applyFacilityPenalty ? walkPenalties[toId] : null;
    final pen = computeWalkPenalty(
      effectiveMeters: effective,
      fromProfile: fromProf,
      toProfile: toProf,
      badWeather: config.badWeather,
    );
    // Double-counting guard (PLAN-12-FIX1 Item 3):
    // When a real continuous elevation/gradient penalty is active (slope > 1.0),
    // suppress fixed verticalPenaltySec (stairs 12s / footbridge-subway 20s).
    final suppressFixedVertical = effectiveGradient != null && slope > 1.0;
    final effectiveVerticalPenaltySec =
        suppressFixedVertical ? 0 : pen.verticalPenaltySec;
    final weatherFactor = config.badWeather
        ? (fromProf != null || toProf != null ? pen.weatherFactor : config.badWeatherWalkFactor)
        : 1.0;
    final rawSec = (effective / speed) * slope * weatherFactor;
    final baseSec = math.max(0, rawSec.ceil());
    final durationSec = baseSec + pen.crossingPenaltySec + effectiveVerticalPenaltySec;

    final result = WalkEstimate(
      fromId: fromId,
      toId: toId,
      straightMeters: straight,
      effectiveMeters: effective,
      durationSec: durationSec,
      distanceSource: source,
      isUrban: urban,
      badWeatherApplied: config.badWeather,
      slopeFactor: slope,
      crossingPenaltySec: pen.crossingPenaltySec,
      verticalPenaltySec: effectiveVerticalPenaltySec,
    );
    _cache[key] = result;
    return result;
  }

  /// Compute real pole-to-pole transfer estimate for same `stop_group` members.
  /// Never returns 0 m / 0 s; enforces at least `config.sameGroupMinTransferSec`.
  WalkEstimate estimateSameGroupTransfer(RoutingStop from, RoutingStop to) {
    final base = estimate(
      fromId: from.stopUid,
      fromLat: from.lat,
      fromLon: from.lon,
      toId: to.stopUid,
      toLat: to.lat,
      toLon: to.lon,
    );
    // Real pole distance must never collapse to 0 (even when two poles share truncated coords).
    final minMeters = base.effectiveMeters > 0.0 ? base.effectiveMeters : 1.0;
    final minSec = math.max(config.sameGroupMinTransferSec, base.durationSec);
    return WalkEstimate(
      fromId: base.fromId,
      toId: base.toId,
      straightMeters: base.straightMeters,
      effectiveMeters: minMeters,
      durationSec: minSec,
      distanceSource: base.distanceSource,
      isUrban: base.isUrban,
      badWeatherApplied: base.badWeatherApplied,
      slopeFactor: base.slopeFactor,
    );
  }

  static final RegExp _railCodeSplit = RegExp(r'[:\-]');

  /// Normalize an MTR/AEL stop UID or stopCode to a station code token (e.g. "MTR:ADM" -> "ADM").
  static String normalizeRailStationCode(RoutingStop stop) {
    final code = stop.stopCode.trim().toUpperCase();
    if (code.isNotEmpty) {
      // Strip optional line prefixes like "TWL-ADM" or "MTR:ADM"
      final parts = code.split(_railCodeSplit);
      return parts.last;
    }
    final uidParts = stop.stopUid.trim().toUpperCase().split(':');
    return uidParts.last;
  }

  /// Returns true when both stops belong to MTR or AEL rail systems.
  static bool isRailSystemStop(RoutingStop stop) {
    final op = stop.operatorCode.toUpperCase();
    return op == 'MTR' || op == 'AEL';
  }

  /// Look up explicit MTR/AEL interchange penalty (240-600s for listed pairs/line-pairs, else 180s).
  /// Returns null when the two stops are not an MTR/AEL interchange.
  int? mtrInterchangePenaltySec(
    RoutingStop from,
    RoutingStop to, {
    String? fromLine,
    String? toLine,
  }) {
    if (!isRailSystemStop(from) || !isRailSystemStop(to)) return null;
    final codeA = normalizeRailStationCode(from);
    final codeB = normalizeRailStationCode(to);
    final lineAUp = fromLine?.trim().toUpperCase();
    final lineBUp = toLine?.trim().toUpperCase();
    final nameA = from.nameEn.trim().toUpperCase();
    final nameB = to.nameEn.trim().toUpperCase();

    // First pass: exact station-pair + line-pair match (e.g. ADM|EAL-ISL = 300s).
    if (lineAUp != null && lineBUp != null && lineAUp.isNotEmpty && lineBUp.isNotEmpty) {
      for (final entry in config.interchangeTable) {
        if (entry.lineA == null || entry.lineB == null) continue;
        final a = entry.stationA.toUpperCase();
        final b = entry.stationB.toUpperCase();
        final la = entry.lineA!.toUpperCase();
        final lb = entry.lineB!.toUpperCase();
        final stationMatch = (codeA == a && codeB == b) || (codeA == b && codeB == a);
        final lineMatch = (lineAUp == la && lineBUp == lb) || (lineAUp == lb && lineBUp == la);
        if (stationMatch && lineMatch) {
          return entry.penaltySec;
        }
      }
    }

    // Second pass: generic station-pair match (no line restriction).
    for (final entry in config.interchangeTable) {
      if (entry.lineA != null || entry.lineB != null) continue;
      final a = entry.stationA.toUpperCase();
      final b = entry.stationB.toUpperCase();
      final forward = (codeA == a && codeB == b);
      final reverse = (codeA == b && codeB == a);
      if (forward || reverse) {
        return entry.penaltySec;
      }
    }

    // Same station code across lines (or same-station centroid match) -> default 180s.
    if (codeA == codeB || (nameA.isNotEmpty && nameA == nameB)) {
      return config.defaultMtrInterchangeSec;
    }
    return null;
  }

  /// Extra platform-to-exit walk seconds for deep MTR stations (ADM/HKU/SYP/HOM).
  int deepExitPenaltyForStop(RoutingStop stop) {
    if (!isRailSystemStop(stop)) return 0;
    final code = normalizeRailStationCode(stop);
    return config.deepExitPenaltySec[code] ?? 0;
  }
}

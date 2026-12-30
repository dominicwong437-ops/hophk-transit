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

/// Non-linear Tobler-shaped slope multiplier from signed gradient `g = rise / run` (PLAN-12 Item 6).
/// - Uphill (`g > 0`): `exp(3.5 * (|g + 0.05| - 0.05))`, clamped to `[0.9, 2.5]`.
/// - Downhill (`g < 0`): mild benefit, clamped to `[0.9, 1.0]` (never below `0.9`).
double toblerSlopeFactor(double gradient) {
  if (gradient.isNaN || gradient.isInfinite) return 1.0;
  final raw = math.exp(3.5 * ((gradient + 0.05).abs() - 0.05));
  if (gradient < 0) {
    return raw.clamp(0.9, 1.0);
  }
  return raw.clamp(0.9, 2.5);
}

/// Direction-aware walk calculator and cache.
///
/// Cache keys include `(fromId, toId, isUrban, badWeather, slopeBucket, speedBucket, pen)`
/// so future asymmetric uphill/downhill slope penalties never collide between A->B and B->A.
class WalkModel {
  WalkModel(this.config, {this.walkPenalties = const {}});

  final RoutingConfig config;
  final Map<String, WalkPenaltyProfile> walkPenalties;
  final Map<String, WalkEstimate> _cache = {};
  int cacheHits = 0;
  int cacheMisses = 0;

  void clearCache() {
    _cache.clear();
    cacheHits = 0;
    cacheMisses = 0;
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
    WalkDistanceSource source = WalkDistanceSource.estimated,
    bool applyFacilityPenalty = true,
  }) {
    final urban = isUrban ?? config.urbanDefault;
    final slope = slopeFactor ?? (gradient != null ? toblerSlopeFactor(gradient) : config.slopeFactor);
    final slopeBucket = (slope * 100).round();
    final speed = config.walkSpeedMps > 0 ? config.walkSpeedMps : 1.2;
    final speedBucket = (speed * 100).round();
    final key =
        '$fromId->$toId|u=${urban ? 1 : 0}|w=${config.badWeather ? 1 : 0}|s=$slopeBucket|v=$speedBucket|p=${applyFacilityPenalty ? 1 : 0}';

    final cached = _cache[key];
    if (cached != null) {
      cacheHits++;
      return cached;
    }
    cacheMisses++;

    final straight = haversineMeters(fromLat, fromLon, toLat, toLon);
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
    final weatherFactor = config.badWeather
        ? (fromProf != null || toProf != null ? pen.weatherFactor : config.badWeatherWalkFactor)
        : 1.0;
    final rawSec = (effective / speed) * slope * weatherFactor;
    final baseSec = math.max(0, rawSec.ceil());
    final durationSec = baseSec + pen.crossingPenaltySec + pen.verticalPenaltySec;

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
      verticalPenaltySec: pen.verticalPenaltySec,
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

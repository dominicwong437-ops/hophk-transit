// Single unified WalkEstimator abstraction for Haversine, offline HPED PedGraph,
// and online PedRoute results (Batch 3).
//
// Both routing evaluation and the walk-leg map sheet consume [WalkResult] so
// timeline time/distance/tags and rendered polylines cannot drift.

import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import '../map/pedestrian_pathfinder.dart';
import 'routing_models.dart';
import 'walk_model.dart';
import 'walk_penalty.dart';

enum WalkSource { haversine, pedGraph, pedRouteOnline }

class WalkResult {
  const WalkResult({
    required this.distanceM,
    required this.durationSec,
    this.polyline,
    this.tags = const {},
    required this.source,
    this.slopeFactor = 1.0,
    this.badWeatherApplied = false,
    this.crossingPenaltySec = 0,
    this.verticalPenaltySec = 0,
    this.elevationGainM = 0.0,
    this.climbPenaltySec = 0,
    this.isUnreachable = false,
  });

  final int distanceM;
  final int durationSec;
  final List<LatLng>? polyline;
  final Set<String> tags;
  final WalkSource source;
  final double slopeFactor;
  final bool badWeatherApplied;
  final int crossingPenaltySec;
  final int verticalPenaltySec;
  final double elevationGainM;
  final int climbPenaltySec;
  final bool isUnreachable;

  WalkResult copyWith({
    int? distanceM,
    int? durationSec,
    List<LatLng>? polyline,
    Set<String>? tags,
    WalkSource? source,
    double? slopeFactor,
    bool? badWeatherApplied,
    int? crossingPenaltySec,
    int? verticalPenaltySec,
    double? elevationGainM,
    int? climbPenaltySec,
    bool? isUnreachable,
  }) {
    return WalkResult(
      distanceM: distanceM ?? this.distanceM,
      durationSec: durationSec ?? this.durationSec,
      polyline: polyline ?? this.polyline,
      tags: tags ?? this.tags,
      source: source ?? this.source,
      slopeFactor: slopeFactor ?? this.slopeFactor,
      badWeatherApplied: badWeatherApplied ?? this.badWeatherApplied,
      crossingPenaltySec: crossingPenaltySec ?? this.crossingPenaltySec,
      verticalPenaltySec: verticalPenaltySec ?? this.verticalPenaltySec,
      elevationGainM: elevationGainM ?? this.elevationGainM,
      climbPenaltySec: climbPenaltySec ?? this.climbPenaltySec,
      isUnreachable: isUnreachable ?? this.isUnreachable,
    );
  }
}

class WalkContext {
  const WalkContext({
    this.config = const RoutingConfig(),
    this.fromId = '',
    this.toId = '',
    this.isUrban,
    this.slopeFactor,
    this.gradient,
    this.fromElevationM,
    this.toElevationM,
    this.cumulativeClimbM,
    this.cumulativeDescentM,
    this.isElderly = false,
    this.applyFacilityPenalty = true,
    this.hardSlope = false,
    this.walkPenalties = const {},
    this.stopElevations = const {},
  });

  final RoutingConfig config;
  final String fromId;
  final String toId;
  final bool? isUrban;
  final double? slopeFactor;
  final double? gradient;
  final double? fromElevationM;
  final double? toElevationM;
  final double? cumulativeClimbM;
  final double? cumulativeDescentM;
  final bool isElderly;
  final bool applyFacilityPenalty;
  final bool hardSlope;
  final Map<String, WalkPenaltyProfile> walkPenalties;
  final Map<String, double> stopElevations;
}

abstract class WalkEstimator {
  WalkResult estimate(LatLng from, LatLng to, WalkContext ctx);
}

/// Shared pure distance -> timing, slope, penalty, and facility-tag computation
/// used by both [HaversineWalkEstimator] and [PedGraphWalkEstimator].
WalkResult computeWalkResultForDistance({
  required double effectiveMeters,
  required double runMeters,
  required WalkContext ctx,
  required List<LatLng>? polyline,
  required WalkSource source,
  bool isUnreachable = false,
}) {
  final zFrom = ctx.fromElevationM ?? ctx.stopElevations[ctx.fromId];
  final zTo = ctx.toElevationM ?? ctx.stopElevations[ctx.toId];
  final double elevationGainM;
  if (ctx.cumulativeClimbM != null && ctx.cumulativeClimbM! >= 0) {
    elevationGainM = ctx.cumulativeClimbM!;
  } else if (zFrom != null && zTo != null && zTo > zFrom) {
    elevationGainM = zTo - zFrom;
  } else {
    elevationGainM = 0.0;
  }

  final double? effectiveGradient;
  if (ctx.gradient != null) {
    effectiveGradient = ctx.gradient;
  } else if (ctx.slopeFactor == null && runMeters >= 20.0) {
    if (ctx.cumulativeClimbM != null &&
        ctx.cumulativeDescentM != null &&
        (ctx.cumulativeClimbM! > 0 || ctx.cumulativeDescentM! > 0)) {
      // Use total vertical activity over real path length so hill crests don't cancel out.
      effectiveGradient = ctx.cumulativeClimbM! >= ctx.cumulativeDescentM!
          ? (ctx.cumulativeClimbM! / runMeters)
          : -(ctx.cumulativeDescentM! / runMeters);
    } else if (zFrom != null && zTo != null) {
      effectiveGradient = (zTo - zFrom) / runMeters;
    } else {
      effectiveGradient = null;
    }
  } else {
    effectiveGradient = null;
  }

  final slope = ctx.slopeFactor ??
      (effectiveGradient != null
          ? toblerSlopeFactor(effectiveGradient, isElderly: ctx.isElderly)
          : ctx.config.slopeFactor);
  final speed = ctx.config.walkSpeedMps > 0 ? ctx.config.walkSpeedMps : 1.2;

  final fromProf = ctx.applyFacilityPenalty ? ctx.walkPenalties[ctx.fromId] : null;
  final toProf = ctx.applyFacilityPenalty ? ctx.walkPenalties[ctx.toId] : null;
  final combined = WalkPenaltyProfile.combine(fromProf, toProf);
  final pen = computeWalkPenalty(
    effectiveMeters: effectiveMeters,
    fromProfile: fromProf,
    toProfile: toProf,
    badWeather: ctx.config.badWeather,
  );

  // Double-counting guard (PLAN-12-FIX1 Item 3): suppress fixed vertical penalty
  // when a continuous elevation/gradient penalty is active (slope > 1.0).
  final suppressFixedVertical = effectiveGradient != null && slope > 1.0;
  final effectiveVerticalPenaltySec =
      suppressFixedVertical ? 0 : pen.verticalPenaltySec;
  final weatherFactor = ctx.config.badWeather
      ? (fromProf != null || toProf != null
          ? pen.weatherFactor
          : ctx.config.badWeatherWalkFactor)
      : 1.0;
  final rawSec = (effectiveMeters / speed) * slope * weatherFactor;
  final baseSec = math.max(0, rawSec.ceil());
  final durationSec = baseSec + pen.crossingPenaltySec + effectiveVerticalPenaltySec;
  final climbPenaltySec = elevationClimbDiscomfortPenaltySec(
    elevationGainM,
    isElderly: ctx.isElderly,
  );

  final tags = <String>{};
  if (pen.crossingPenaltySec > 0 ||
      (effectiveMeters >= 60.0 &&
          (combined.signalized > 0 || combined.zebra > 0))) {
    tags.add('traffic');
  }
  if (effectiveVerticalPenaltySec > 0 ||
      (effectiveMeters >= 60.0 &&
          (combined.stairs > 0 ||
              combined.footbridge > 0 ||
              combined.subway > 0))) {
    tags.add('stairs');
  }
  if (ctx.hardSlope || slope >= 1.15 || elevationGainM >= 15.0) {
    tags.add('slope');
  }

  return WalkResult(
    distanceM: effectiveMeters.round(),
    durationSec: durationSec,
    polyline: polyline,
    tags: tags,
    source: source,
    slopeFactor: slope,
    badWeatherApplied: ctx.config.badWeather,
    crossingPenaltySec: pen.crossingPenaltySec,
    verticalPenaltySec: effectiveVerticalPenaltySec,
    elevationGainM: elevationGainM,
    climbPenaltySec: climbPenaltySec,
    isUnreachable: isUnreachable,
  );
}

String _cacheKey(LatLng from, LatLng to, WalkContext ctx) {
  final fromKey = ctx.fromId.isNotEmpty
      ? ctx.fromId
      : '${from.latitude.toStringAsFixed(5)},${from.longitude.toStringAsFixed(5)}';
  final toKey = ctx.toId.isNotEmpty
      ? ctx.toId
      : '${to.latitude.toStringAsFixed(5)},${to.longitude.toStringAsFixed(5)}';
  final urban = ctx.isUrban ?? ctx.config.urbanDefault;
  final speed = ctx.config.walkSpeedMps > 0 ? ctx.config.walkSpeedMps : 1.2;
  final speedBucket = (speed * 100).round();
  final slopeBucket = ctx.slopeFactor != null
      ? (ctx.slopeFactor! * 100).round()
      : (ctx.gradient != null ? (ctx.gradient! * 1000).round() : 0);
  final zFrom = ctx.fromElevationM ?? ctx.stopElevations[ctx.fromId];
  final zTo = ctx.toElevationM ?? ctx.stopElevations[ctx.toId];
  final elevFromBucket = zFrom != null ? '${zFrom.round()}' : 'none';
  final elevToBucket = zTo != null ? '${zTo.round()}' : 'none';
  return '$fromKey->$toKey|u=${urban ? 1 : 0}|w=${ctx.config.badWeather ? 1 : 0}'
      '|s=$slopeBucket|v=$speedBucket|p=${ctx.applyFacilityPenalty ? 1 : 0}'
      '|e=${ctx.isElderly ? 1 : 0}|h=${ctx.hardSlope ? 1 : 0}'
      '|zf=$elevFromBucket|zt=$elevToBucket';
}

/// Fast Haversine × detour estimator matching legacy [WalkModel] math 100%.
class HaversineWalkEstimator implements WalkEstimator {
  HaversineWalkEstimator();

  final Map<String, WalkResult> _cache = {};
  int cacheHits = 0;
  int cacheMisses = 0;

  void clearCache() {
    _cache.clear();
    cacheHits = 0;
    cacheMisses = 0;
  }

  @override
  WalkResult estimate(LatLng from, LatLng to, WalkContext ctx) {
    final key = _cacheKey(from, to, ctx);
    final cached = _cache[key];
    if (cached != null) {
      cacheHits++;
      return cached;
    }
    cacheMisses++;

    final urban = ctx.isUrban ?? ctx.config.urbanDefault;
    final straight = haversineMeters(
      from.latitude,
      from.longitude,
      to.latitude,
      to.longitude,
    );
    final detour = urban
        ? ctx.config.urbanDetourFactor
        : ctx.config.flatDetourFactor;
    final effective = straight * detour;
    final result = computeWalkResultForDistance(
      effectiveMeters: effective,
      runMeters: straight,
      ctx: ctx,
      polyline: List<LatLng>.unmodifiable([from, to]),
      source: WalkSource.haversine,
    );
    _cache[key] = result;
    return result;
  }
}

/// Offline CSDI `HPED` pedestrian-graph estimator with direction-aware cache.
///
/// Only falls back to [HaversineWalkEstimator] when graph coverage is absent
/// (`pf == null` or `failureReason == WalkPathFailureReason.unsnapped`).
/// When BOTH endpoints snap inside the pedestrian graph but no path exists within
/// the detour budget (`disconnected` / `detourExceeded`), returns an honest
/// `isUnreachable: true` high-distance result instead of an optimistic straight line
/// (fixes Issue #15 hill/cliff shortcut hallucination).
class PedGraphWalkEstimator implements WalkEstimator {
  PedGraphWalkEstimator({
    this.pathfinder,
    HaversineWalkEstimator? fallback,
  }) : fallback = fallback ?? HaversineWalkEstimator();

  final PedestrianPathfinder? pathfinder;
  final HaversineWalkEstimator fallback;
  final Map<String, WalkResult> _cache = {};
  int cacheHits = 0;
  int cacheMisses = 0;

  void clearCache() {
    _cache.clear();
    cacheHits = 0;
    cacheMisses = 0;
    fallback.clearCache();
  }

  @override
  WalkResult estimate(LatLng from, LatLng to, WalkContext ctx) {
    final pf = pathfinder;
    if (pf == null) {
      return fallback.estimate(from, to, ctx);
    }

    final key = _cacheKey(from, to, ctx);
    final cached = _cache[key];
    if (cached != null) {
      cacheHits++;
      return cached;
    }
    cacheMisses++;

    final path = pf.findPath(from, to);
    if (!path.isActualFootpath ||
        !path.distanceMeters.isFinite ||
        path.distanceMeters <= 0) {
      if (path.snappedBothEnds &&
          (path.failureReason == WalkPathFailureReason.disconnected ||
              path.failureReason == WalkPathFailureReason.detourExceeded)) {
        final barrierDist = math.max(
          4500.0,
          path.distanceMeters.isFinite ? path.distanceMeters : 4500.0,
        );
        final blocked = computeWalkResultForDistance(
          effectiveMeters: barrierDist,
          runMeters: barrierDist,
          ctx: ctx,
          polyline: List<LatLng>.unmodifiable([from, to]),
          source: WalkSource.pedGraph,
          isUnreachable: true,
        );
        _cache[key] = blocked;
        return blocked;
      }
      final fb = fallback.estimate(from, to, ctx);
      _cache[key] = fb;
      return fb;
    }

    final effectiveMeters = math.max(1.0, path.distanceMeters);
    final straight = haversineMeters(
      from.latitude,
      from.longitude,
      to.latitude,
      to.longitude,
    );
    final effCtx = path.hasElevationProfile
        ? WalkContext(
            config: ctx.config,
            fromId: ctx.fromId,
            toId: ctx.toId,
            isUrban: ctx.isUrban,
            slopeFactor: ctx.slopeFactor,
            gradient: ctx.gradient,
            fromElevationM: ctx.fromElevationM,
            toElevationM: ctx.toElevationM,
            cumulativeClimbM: path.cumulativeClimbMeters,
            cumulativeDescentM: path.cumulativeDescentMeters,
            isElderly: ctx.isElderly,
            applyFacilityPenalty: ctx.applyFacilityPenalty,
            hardSlope: ctx.hardSlope,
            walkPenalties: ctx.walkPenalties,
            stopElevations: ctx.stopElevations,
          )
        : ctx;
    // When HPED v1 lacks per-node Z, use straight runMeters for endpoint-only gradient
    // so winding switchbacks don't artificially dilute slope severity.
    final runForGradient = path.hasElevationProfile
        ? effectiveMeters
        : math.max(20.0, straight);
    final result = computeWalkResultForDistance(
      effectiveMeters: effectiveMeters,
      runMeters: runForGradient,
      ctx: effCtx,
      polyline: List<LatLng>.unmodifiable(path.points),
      source: WalkSource.pedGraph,
    );
    _cache[key] = result;
    return result;
  }
}

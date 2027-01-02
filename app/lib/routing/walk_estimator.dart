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
}) {
  final zFrom = ctx.fromElevationM ?? ctx.stopElevations[ctx.fromId];
  final zTo = ctx.toElevationM ?? ctx.stopElevations[ctx.toId];
  final double? effectiveGradient = ctx.gradient ??
      ((ctx.slopeFactor == null && runMeters >= 20.0 && zFrom != null && zTo != null)
          ? (zTo - zFrom) / runMeters
          : null);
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
  if (ctx.hardSlope || slope >= 1.15) {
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

/// Offline CSDI `HPED` pedestrian-graph estimator with direction-aware cache
/// and clean fallback to [HaversineWalkEstimator] when graph is absent/disconnected.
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
      final fb = fallback.estimate(from, to, ctx);
      _cache[key] = fb;
      return fb;
    }

    final effectiveMeters = math.max(1.0, path.distanceMeters);
    final result = computeWalkResultForDistance(
      effectiveMeters: effectiveMeters,
      runMeters: effectiveMeters,
      ctx: ctx,
      polyline: List<LatLng>.unmodifiable(path.points),
      source: WalkSource.pedGraph,
    );
    _cache[key] = result;
    return result;
  }
}

// Pure-Dart deterministic multi-criteria offline journey router (T13).
// Implements docs/ROUTING_RULES.md:
// - Max 4 transit legs (3 transfers)
// - Multi-entrance VenueAnchor access/egress (<=1000m) + transfer walks (<=500m)
// - Real pole-to-pole stop_group transfers (never 0, min 60s)
// - Explicit MTR interchange pair table (240-360s, else 180s)
// - Service calendar + holiday + calendar_date + first_last hard gate + headway/2 (cap 15m)
// - No-backtracking pruning + loop prevention
// - Adult-only fares (unknown != 0), explicit-only BBI, same-side/short-trip dominance
// - Non-dominated Pareto frontier capped at top 5 with deterministic tie-breakers

import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import 'bbi_engine.dart';
import 'itinerary_evaluator.dart';
import 'itinerary_filters.dart';
import 'itinerary_selector.dart';
import 'routing_graph.dart';
import 'routing_models.dart';
import 'schedule_and_fare.dart';
import 'walk_estimator.dart';
import 'walk_model.dart';
import 'walk_penalty.dart';

class _SearchState {
  _SearchState({
    required this.currentStopUid,
    required this.elapsedSec,
    required this.generalizedCostSec,
    required this.totalWalkMeters,
    required this.totalWalkSec,
    required this.knownFareCents,
    required this.hasUnknownFare,
    required this.drafts,
    required this.usedRoutes,
    required this.visitedStops,
    required this.lastRouteScheme,
    required this.transitLegCount,
    required this.bbiSuccessiveCount,
    required this.hasPremiumRoute,
    required this.minRemainingMeters,
    this.prevTransit,
  });

  final String currentStopUid;
  final int elapsedSec;
  final int generalizedCostSec;
  final double totalWalkMeters;
  final int totalWalkSec;
  final int knownFareCents;
  final bool hasUnknownFare;
  final List<LegDraft> drafts;
  final Set<String> usedRoutes;
  final Set<String> visitedStops;
  final String? lastRouteScheme;
  final int transitLegCount;
  final int bbiSuccessiveCount;
  final bool hasPremiumRoute;
  final double minRemainingMeters;
  final TransitLeg? prevTransit;
}

class JourneyRouter {
  JourneyRouter(
    this.graph, {
    this.defaultConfig = const RoutingConfig(),
    this.walkPenalties = const {},
    this.stopElevations = const {},
    this.globalExpansionBudget = defaultGlobalExpansionBudget,
    this.walkEstimator,
  });

  final RoutingGraph graph;
  final RoutingConfig defaultConfig;
  final Map<String, WalkPenaltyProfile> walkPenalties;
  final Map<String, double> stopElevations;
  final WalkEstimator? walkEstimator;

  /// Single global expansion budget across all rounds (replaces per-round frontier cap &
  /// per-stop state cap so search and ranking use the same objective without hiding routes).
  final int globalExpansionBudget;

  static const int defaultGlobalExpansionBudget = 1200;
  static const int _maxTransfersPerStop = 24;

  RoutingResult plan(RoutingQuery query) {
    final sw = Stopwatch()..start();
    final cfg = query.config ?? defaultConfig;
    final allowedModes =
        (query.allowedModes != null && query.allowedModes!.isNotEmpty)
            ? query.allowedModes
            : null;
    final walk = WalkModel(
      cfg,
      walkPenalties: walkPenalties,
      stopElevations: stopElevations,
      isElderly: query.fareProfile == FareProfile.joyYou,
    );
    final baseTimeSec = query.departureTime.hour * 3600 +
        query.departureTime.minute * 60 +
        query.departureTime.second;

    int expandedStates = 0;
    int prunedSchedule = 0;
    int prunedBacktrack = 0;
    int prunedDominance = 0;

    // Precompute best destination entrance reference for fast distance-to-dest pruning.
    double bestDistToDest(double lat, double lon) {
      var best = double.infinity;
      for (final ent in query.destination.entrances) {
        final d = haversineMeters(lat, lon, ent.lat, ent.lon);
        if (d < best) best = d;
      }
      return best;
    }

    // Check whether query endpoints are likely on the same side of Victoria Harbour,
    // using the closest entrance pair across multi-entrance venues (Issue #18).
    var origRef = query.origin.entrances.first;
    var destRef = query.destination.entrances.first;
    var minPairDist = double.infinity;
    for (final oe in query.origin.entrances) {
      for (final de in query.destination.entrances) {
        final d = haversineMeters(oe.lat, oe.lon, de.lat, de.lon);
        if (d < minPairDist) {
          minPairDist = d;
          origRef = oe;
          destRef = de;
        }
      }
    }
    final sameSide = areSameSideOfHarbour(origRef.lat, origRef.lon, destRef.lat, destRef.lon);

    // Precompute active service_ids + first_last eligibility lazily per route.
    final activeServicesCache = <String, Set<String>?>{};
    Set<String>? getActiveServices(String routeUid) {
      if (activeServicesCache.containsKey(routeUid)) {
        return activeServicesCache[routeUid];
      }
      final cals = graph.calendarsByRoute[routeUid] ?? const [];
      final active = activeServiceIds(
        calendars: cals,
        exceptionsByServiceDate: graph.calendarDatesByServiceDate,
        date: query.departureTime,
        isPublicHoliday: query.isPublicHoliday,
      );
      activeServicesCache[routeUid] = active;
      return active;
    }

    // Resolve each VenueAnchor entrance elevation once per query: nearest stop within 300m
    // that has a seeded elevation; null otherwise (preserves current flat behavior).
    double? resolveEntranceElevation(EntrancePoint ent) {
      if (stopElevations.isEmpty) return null;
      double bestDist = double.infinity;
      double? bestElev;
      for (final entry in stopElevations.entries) {
        final s = graph.stops[entry.key];
        if (s == null) continue;
        final d = haversineMeters(ent.lat, ent.lon, s.lat, s.lon);
        if (d <= 300.0 && d < bestDist) {
          bestDist = d;
          bestElev = entry.value;
        }
      }
      return bestElev;
    }

    final originEntElev = <String, double?>{
      for (final ent in query.origin.entrances) ent.id: resolveEntranceElevation(ent),
    };
    final destEntElev = <String, double?>{
      for (final ent in query.destination.entrances) ent.id: resolveEntranceElevation(ent),
    };

    // 1. Build initial states from all origin VenueAnchor entrances (<= maxAccessWalkMeters).
    // Include +550m sprawling-station pre-filter buffer so long MTR stations (HKU, SYP) aren't missed.
    final accessByStop = <String, (EntrancePoint, WalkEstimate, RoutingStop)>{};
    for (final ent in query.origin.entrances) {
      final entElev = originEntElev[ent.id];
      final rawCap = cfg.maxAccessWalkMeters / math.min(cfg.urbanDetourFactor, cfg.flatDetourFactor);
      for (final stop in graph.stopsNear(ent.lat, ent.lon, rawCap + cfg.sprawlingStationBufferMeters)) {
        final est = walk.estimate(
          fromId: ent.id,
          fromLat: ent.lat,
          fromLon: ent.lon,
          toId: stop.stopUid,
          toLat: stop.lat,
          toLon: stop.lon,
          slopeFactor: ent.slopeFactor,
          fromElevationM: entElev,
          toElevationM: stopElevations[stop.stopUid],
        );
        if (est.effectiveMeters > cfg.maxAccessWalkMeters) continue;
        final prev = accessByStop[stop.stopUid];
        if (prev == null || est.durationSec < prev.$2.durationSec) {
          accessByStop[stop.stopUid] = (ent, est, stop);
        }
      }
    }

    // 2. Precompute best egress walk from stops near destination entrances (<= maxEgressWalkMeters).
    final egressByStop = <String, (EntrancePoint, WalkEstimate)>{};
    for (final ent in query.destination.entrances) {
      final entElev = destEntElev[ent.id];
      final rawCap = cfg.maxEgressWalkMeters / math.min(cfg.urbanDetourFactor, cfg.flatDetourFactor);
      for (final stop in graph.stopsNear(ent.lat, ent.lon, rawCap + cfg.sprawlingStationBufferMeters)) {
        final est = walk.estimate(
          fromId: stop.stopUid,
          fromLat: stop.lat,
          fromLon: stop.lon,
          toId: ent.id,
          toLat: ent.lat,
          toLon: ent.lon,
          slopeFactor: ent.slopeFactor,
          fromElevationM: stopElevations[stop.stopUid],
          toElevationM: entElev,
        );
        if (est.effectiveMeters > cfg.maxEgressWalkMeters) continue;
        final prev = egressByStop[stop.stopUid];
        if (prev == null || est.durationSec < prev.$2.durationSec) {
          egressByStop[stop.stopUid] = (ent, est);
        }
      }
    }

    // AEL isolation: domestic trips (neither endpoint near HKIA or AsiaWorld-Expo) never board AEL.
    bool nearAirportOrExpo(VenueAnchor anchor) {
      for (final e in anchor.entrances) {
        if (haversineMeters(e.lat, e.lon, 22.3160, 113.9369) <= 3000.0 ||
            haversineMeters(e.lat, e.lon, 22.3210, 113.9415) <= 3000.0) {
          return true;
        }
      }
      return false;
    }
    final isAirportTrip = nearAirportOrExpo(query.origin) || nearAirportOrExpo(query.destination);
    final weights = RoutingCostWeights.fromConfig(
      cfg,
      elderly: query.fareProfile == FareProfile.joyYou,
    );
    final isPeak = isWeekdayPeakHour(
      query.departureTime,
      isPublicHoliday: query.isPublicHoliday,
    );
    final rawDrafts = <List<LegDraft>>[];

    // Lazy index of fare stages by (routeCode, bound) for tier-3 sibling / joint-op fallback.
    Map<String, List<RoutingFareStage>>? siblingStagesByKey;
    List<RoutingFareStage>? lookupSiblingFareStages(RoutingRoute route) {
      if (siblingStagesByKey == null) {
        final idx = <String, List<RoutingFareStage>>{};
        for (final r in graph.routes.values) {
          final stages = graph.fareStagesByRoute[r.routeUid];
          if (stages == null || stages.isEmpty) continue;
          final key = '${r.routeCode.trim().toUpperCase()}|${r.bound.trim().toUpperCase()}';
          idx.putIfAbsent(key, () => stages);
        }
        siblingStagesByKey = idx;
      }
      final key = '${route.routeCode.trim().toUpperCase()}|${route.bound.trim().toUpperCase()}';
      return siblingStagesByKey![key];
    }

    // Direct walk option (only if origin->destination real entrance pair is within maxAccessWalkMeters).
    WalkEstimate? bestDirectWalk;
    EntrancePoint? directOrigEnt;
    EntrancePoint? directDestEnt;
    for (final oe in query.origin.entrances) {
      final oeElev = originEntElev[oe.id];
      for (final de in query.destination.entrances) {
        final deElev = destEntElev[de.id];
        final est = walk.estimate(
          fromId: oe.id,
          fromLat: oe.lat,
          fromLon: oe.lon,
          toId: de.id,
          toLat: de.lat,
          toLon: de.lon,
          slopeFactor: oe.slopeFactor,
          fromElevationM: oeElev,
          toElevationM: deElev,
        );
        if (est.effectiveMeters <= cfg.maxAccessWalkMeters) {
          if (bestDirectWalk == null || est.durationSec < bestDirectWalk.durationSec) {
            bestDirectWalk = est;
            directOrigEnt = oe;
            directDestEnt = de;
          }
        }
      }
    }
    if (bestDirectWalk != null && directOrigEnt != null && directDestEnt != null) {
      final leg = WalkLeg(
        fromId: directOrigEnt.id,
        toId: directDestEnt.id,
        fromLabel: directOrigEnt.labelEn ?? query.origin.nameEn,
        toLabel: directDestEnt.labelEn ?? query.destination.nameEn,
        distanceMeters: bestDirectWalk.effectiveMeters,
        durationSec: bestDirectWalk.durationSec,
        distanceSource: bestDirectWalk.distanceSource,
        isCentroidFallback: query.origin.isCentroidFallback || query.destination.isCentroidFallback,
        badWeatherApplied: bestDirectWalk.badWeatherApplied,
        slopeFactor: bestDirectWalk.slopeFactor,
      );
      rawDrafts.add([WalkDraft(leg)]);
    }

    // Seed round 0 frontier with access walks.
    var frontier = <_SearchState>[];
    final sortedAccessKeys = accessByStop.keys.toList()..sort();
    // PLAN-12 Item 2: Track bounds reachable within access walk per (operator, route_code).
    final accessRouteBounds = <String, Set<String>>{};
    for (final stopUid in sortedAccessKeys) {
      final servings = graph.routesByStop[stopUid];
      if (servings == null) continue;
      for (final srv in servings) {
        final rt = graph.routes[srv.routeUid];
        if (rt == null) continue;
        if (allowedModes != null && !isRouteModeAllowed(rt.operatorCode, rt.mode, allowedModes)) {
          continue;
        }
        final key = '${rt.operatorCode.toUpperCase()}:${rt.routeCode.toUpperCase()}';
        accessRouteBounds.putIfAbsent(key, () => <String>{}).add(rt.bound.toUpperCase());
      }
    }
    for (final stopUid in sortedAccessKeys) {
      final (ent, est, stop) = accessByStop[stopUid]!;
      final deepExitSec = walk.deepExitPenaltyForStop(stop);
      final accessDurSec = est.durationSec + deepExitSec;
      final accessLeg = WalkLeg(
        fromId: ent.id,
        toId: stop.stopUid,
        fromLabel: ent.labelEn ?? query.origin.nameEn,
        toLabel: stop.nameEn.isNotEmpty ? stop.nameEn : stop.stopUid,
        distanceMeters: est.effectiveMeters,
        durationSec: accessDurSec,
        distanceSource: est.distanceSource,
        isCentroidFallback: query.origin.isCentroidFallback,
        badWeatherApplied: est.badWeatherApplied,
        slopeFactor: est.slopeFactor,
        hardSlope: ent.hardSlope,
      );
      final initCost = accessDurSec +
          piecewiseWalkPenaltySec(
            accessDurSec,
            badWeather: weights.badWeather,
            isElderly: weights.elderly,
          );
      frontier.add(
        _SearchState(
          currentStopUid: stop.stopUid,
          elapsedSec: accessDurSec,
          generalizedCostSec: initCost,
          totalWalkMeters: est.effectiveMeters,
          totalWalkSec: accessDurSec,
          knownFareCents: 0,
          hasUnknownFare: false,
          drafts: [WalkDraft(accessLeg)],
          usedRoutes: const {},
          visitedStops: {stop.stopUid},
          lastRouteScheme: null,
          transitLegCount: 0,
          bbiSuccessiveCount: 0,
          hasPremiumRoute: false,
          minRemainingMeters: bestDistToDest(stop.lat, stop.lon),
        ),
      );
    }

    // Cache transfer neighbors per stop for speed.
    final transferCache = <String, List<(RoutingStop, WalkLeg)>>{};
    bool stopHasAllowedRoute(String stopUid) {
      final srvs = graph.routesByStop[stopUid];
      if (srvs == null || srvs.isEmpty) return false;
      if (allowedModes == null) return true;
      for (final srv in srvs) {
        final rt = graph.routes[srv.routeUid];
        if (rt != null && isRouteModeAllowed(rt.operatorCode, rt.mode, allowedModes)) {
          return true;
        }
      }
      return false;
    }

    String stopRouteSignature(String stopUid) {
      final srvs = graph.routesByStop[stopUid];
      if (srvs == null || srvs.isEmpty) return '';
      final keys = <String>[];
      for (final srv in srvs) {
        final rt = graph.routes[srv.routeUid];
        if (rt == null) continue;
        if (allowedModes != null && !isRouteModeAllowed(rt.operatorCode, rt.mode, allowedModes)) {
          continue;
        }
        keys.add('${rt.operatorCode}:${rt.routeCode}:${rt.bound}');
      }
      keys.sort();
      return keys.join(',');
    }

    List<(RoutingStop, WalkLeg)> getTransfers(RoutingStop fromStop) {
      final cached = transferCache[fromStop.stopUid];
      if (cached != null) return cached;

      final byTarget = <String, (RoutingStop, WalkLeg)>{};
      void offer(RoutingStop target, WalkLeg leg) {
        if (target.stopUid == fromStop.stopUid) return;
        if (!stopHasAllowedRoute(target.stopUid)) return;
        final prev = byTarget[target.stopUid];
        if (prev == null || leg.durationSec < prev.$2.durationSec) {
          byTarget[target.stopUid] = (target, leg);
        }
      }

      // A) Explicit MTR / AEL interchange table entries & same-station interchanges.
      if (WalkModel.isRailSystemStop(fromStop)) {
        final code = WalkModel.normalizeRailStationCode(fromStop);
        final candidateCodes = <String>{code};
        for (final entry in cfg.interchangeTable) {
          if (entry.stationA.toUpperCase() == code) {
            candidateCodes.add(entry.stationB.toUpperCase());
          } else if (entry.stationB.toUpperCase() == code) {
            candidateCodes.add(entry.stationA.toUpperCase());
          }
        }
        final railTargets = <String, RoutingStop>{};
        for (final c in candidateCodes) {
          for (final s in graph.railStopsByCode[c] ?? const <RoutingStop>[]) {
            railTargets[s.stopUid] = s;
          }
        }
        final nameKey = fromStop.nameEn.trim().toUpperCase();
        if (nameKey.isNotEmpty) {
          for (final s in graph.railStopsByName[nameKey] ?? const <RoutingStop>[]) {
            railTargets[s.stopUid] = s;
          }
        }
        for (final target in railTargets.values) {
          if (target.stopUid == fromStop.stopUid) continue;
          final penalty = walk.mtrInterchangePenaltySec(fromStop, target);
          if (penalty == null) continue;
          final est = walk.estimate(
            fromId: fromStop.stopUid,
            fromLat: fromStop.lat,
            fromLon: fromStop.lon,
            toId: target.stopUid,
            toLat: target.lat,
            toLon: target.lon,
          );
          final dist = est.effectiveMeters > 0.0 ? est.effectiveMeters : 1.0;
          offer(
            target,
            WalkLeg(
              fromId: fromStop.stopUid,
              toId: target.stopUid,
              fromLabel: fromStop.nameEn,
              toLabel: target.nameEn,
              distanceMeters: dist,
              durationSec: math.max(penalty, est.durationSec),
              distanceSource: est.distanceSource,
              isTransfer: true,
              isMtrInterchange: true,
              badWeatherApplied: est.badWeatherApplied,
              slopeFactor: est.slopeFactor,
            ),
          );
        }
      }

      // B) Same stop_group transfers (real pole-to-pole distance, never 0, min 60s).
      for (final gid in graph.groupsByStop[fromStop.stopUid] ?? const <String>[]) {
        for (final memberUid in graph.groupMembersByGroup[gid] ?? const <String>[]) {
          if (memberUid == fromStop.stopUid) continue;
          final target = graph.stops[memberUid];
          if (target == null) continue;
          final est = walk.estimateSameGroupTransfer(fromStop, target);
          if (est.effectiveMeters > cfg.maxTransferWalkMeters) continue;
          offer(
            target,
            WalkLeg(
              fromId: fromStop.stopUid,
              toId: target.stopUid,
              fromLabel: fromStop.nameEn,
              toLabel: target.nameEn,
              distanceMeters: est.effectiveMeters,
              durationSec: est.durationSec,
              distanceSource: est.distanceSource,
              isTransfer: true,
              isSameStopGroup: true,
              badWeatherApplied: est.badWeatherApplied,
              slopeFactor: est.slopeFactor,
            ),
          );
        }
      }

      // C) Spatial walk transfer within maxTransferWalkMeters (exact pole-to-pole, graph-cached).
      // Pull up to 64 nearby active stops so large multi-bay interchanges never crowd out nearby hubs (#5/#7).
      final rawCap = cfg.maxTransferWalkMeters / math.min(cfg.urbanDetourFactor, cfg.flatDetourFactor);
      final nearby = graph.nearbyTransferCandidates(fromStop, rawCap + 40.0, limit: 64);
      for (var ni = 0; ni < nearby.length; ni++) {
        final target = nearby[ni];
        if (target.stopUid == fromStop.stopUid) continue;
        final straightPre = haversineMeters(fromStop.lat, fromStop.lon, target.lat, target.lon);
        if (straightPre > rawCap) continue;
        final mtrPenalty = walk.mtrInterchangePenaltySec(fromStop, target);
        if (mtrPenalty != null) continue; // Already handled in (A).
        final est = walk.estimate(
          fromId: fromStop.stopUid,
          fromLat: fromStop.lat,
          fromLon: fromStop.lon,
          toId: target.stopUid,
          toLat: target.lat,
          toLon: target.lon,
        );
        if (est.effectiveMeters > cfg.maxTransferWalkMeters) continue;
        final nonZeroDist = est.effectiveMeters > 0.0 ? est.effectiveMeters : 1.0;
        final sameGroup = _shareStopGroup(fromStop.stopUid, target.stopUid);
        final dur = sameGroup
            ? math.max(cfg.sameGroupMinTransferSec, est.durationSec)
            : est.durationSec;
        offer(
          target,
          WalkLeg(
            fromId: fromStop.stopUid,
            toId: target.stopUid,
            fromLabel: fromStop.nameEn,
            toLabel: target.nameEn,
            distanceMeters: nonZeroDist,
            durationSec: dur,
            distanceSource: est.distanceSource,
            isTransfer: true,
            isSameStopGroup: sameGroup,
            badWeatherApplied: est.badWeatherApplied,
            slopeFactor: est.slopeFactor,
          ),
        );
      }

      final result = byTarget.values.toList()
        ..sort((a, b) {
          final aPrio = (a.$2.isMtrInterchange || a.$2.isSameStopGroup) ? 0 : 1;
          final bPrio = (b.$2.isMtrInterchange || b.$2.isSameStopGroup) ? 0 : 1;
          final pc = aPrio.compareTo(bPrio);
          if (pc != 0) return pc;
          final dc = a.$2.durationSec.compareTo(b.$2.durationSec);
          if (dc != 0) return dc;
          return a.$1.stopUid.compareTo(b.$1.stopUid);
        });

      // Deduplicate stops offering the exact same serving-route set inside the transfer hub.
      final deduped = <(RoutingStop, WalkLeg)>[];
      final seenRouteSigs = <String>{};
      for (final item in result) {
        final sig = stopRouteSignature(item.$1.stopUid);
        if (sig.isEmpty || seenRouteSigs.add(sig)) {
          deduped.add(item);
        }
      }

      List<(RoutingStop, WalkLeg)> capped;
      if (deduped.length <= _maxTransfersPerStop) {
        capped = deduped;
      } else {
        // Reserve one slot for the closest transfer target of each distinct transit mode
        // so dense bus bays never crowd out adjacent MTR/LRT/GMB/Ferry hubs (Issue #11).
        final picked = <(RoutingStop, WalkLeg)>[];
        final pickedIds = <String>{};
        final seenModes = <String>{};
        for (final item in deduped) {
          final mb = canonicalModeGroup(item.$1.operatorCode, item.$1.mode);
          if (seenModes.add(mb)) {
            picked.add(item);
            pickedIds.add(item.$1.stopUid);
            if (picked.length >= _maxTransfersPerStop) break;
          }
        }
        for (final item in deduped) {
          if (picked.length >= _maxTransfersPerStop) break;
          if (pickedIds.add(item.$1.stopUid)) {
            picked.add(item);
          }
        }
        capped = picked;
      }
      transferCache[fromStop.stopUid] = capped;
      return capped;
    }

    // 3. Round-based expansion up to cfg.maxLegs transit legs.
    // Calibrated A* heuristic (~42.5 km/h effective transit speed) pulls major transfer
    // hubs ahead of short local hops without starving cross-district transfers (Issue #11).
    const effectiveHeuristicSpeedMps = 42.5 / 3.6;
    TruncationInfo? truncation;
    var globalExpanded = 0;
    final useCustomGlobalBudget =
        globalExpansionBudget != defaultGlobalExpansionBudget;
    int roundBudgetFor(int round) {
      if (round == 1) return 1400;
      if (round == 2) return 2000;
      if (round == 3) return 1800;
      return 1000;
    }

    double frontierHeuristicSec(_SearchState st) {
      final stop = graph.stops[st.currentStopUid];
      if (stop == null) return 0.0;
      return bestDistToDest(stop.lat, stop.lon) / effectiveHeuristicSpeedMps;
    }

    for (var round = 1; round <= cfg.maxLegs && frontier.isNotEmpty; round++) {
      if (useCustomGlobalBudget && globalExpanded >= globalExpansionBudget) {
        truncation = TruncationInfo(reason: 'expansion_budget', reachedRound: round);
        break;
      }
      var roundExpanded = 0;
      final roundCap = roundBudgetFor(round);
      final round1RouteUses = round == 1 ? <String, int>{} : null;
      final nextBuckets = <String, List<_SearchState>>{};

      // Precompute calibrated A* f-score (g = generalizedCostSec, h = remaining distance / 42.5 km/h).
      final scoredFrontier = List<(double, _SearchState)>.generate(
        frontier.length,
        (i) {
          final st = frontier[i];
          return (st.generalizedCostSec + frontierHeuristicSec(st), st);
        },
        growable: false,
      );
      scoredFrontier.sort((a, b) {
        final c = a.$1.compareTo(b.$1);
        if (c != 0) return c;
        final gc = a.$2.generalizedCostSec.compareTo(b.$2.generalizedCostSec);
        if (gc != 0) return gc;
        final ec = a.$2.elapsedSec.compareTo(b.$2.elapsedSec);
        if (ec != 0) return ec;
        return a.$2.currentStopUid.compareTo(b.$2.currentStopUid);
      });
      frontier = List<_SearchState>.generate(
        scoredFrontier.length,
        (i) => scoredFrontier[i].$2,
        growable: false,
      );

      for (final state in frontier) {
        if ((useCustomGlobalBudget && globalExpanded >= globalExpansionBudget) ||
            (!useCustomGlobalBudget && roundExpanded >= roundCap)) {
          truncation = TruncationInfo(reason: 'expansion_budget', reachedRound: round);
          break;
        }
        final boardStop = graph.stops[state.currentStopUid];
        if (boardStop == null) continue;

        // Build boarding points: direct current stop + valid transfer stops (only after >=1 transit leg).
        WalkLeg? sameStationRailXfer;
        if (state.transitLegCount >= 1 && WalkModel.isRailSystemStop(boardStop)) {
          final penalty = walk.mtrInterchangePenaltySec(boardStop, boardStop);
          if (penalty != null) {
            sameStationRailXfer = WalkLeg(
              fromId: boardStop.stopUid,
              toId: boardStop.stopUid,
              fromLabel: boardStop.nameEn,
              toLabel: boardStop.nameEn,
              distanceMeters: 1.0,
              durationSec: penalty,
              distanceSource: WalkDistanceSource.estimated,
              isTransfer: true,
              isMtrInterchange: true,
              badWeatherApplied: cfg.badWeather,
              slopeFactor: cfg.slopeFactor,
            );
          }
        }
        final boardOptions = <(RoutingStop, WalkLeg?)>[(boardStop, sameStationRailXfer)];
        if (state.transitLegCount >= 1) {
          for (final (tStop, tWalk) in getTransfers(boardStop)) {
            if (state.visitedStops.contains(tStop.stopUid)) continue;
            boardOptions.add((tStop, tWalk));
          }
        }

        for (final (fromStop, baseXferWalk) in boardOptions) {
          final servings = graph.routesByStop[fromStop.stopUid];
          if (servings == null || servings.isEmpty) continue;

          final prevTransit = state.prevTransit;

          for (final srv in servings) {
            if (state.usedRoutes.contains(srv.routeUid)) continue;
            final route = graph.routes[srv.routeUid];
            if (route == null) continue;
            if (allowedModes != null &&
                !isRouteModeAllowed(route.operatorCode, route.mode, allowedModes)) {
              continue;
            }
            if (round1RouteUses != null) {
              final used = round1RouteUses[srv.routeUid] ?? 0;
              if (used >= 2) continue;
            }
            final routeKey =
                '${route.operatorCode.toUpperCase()}:${route.routeCode.toUpperCase()}';
            // PLAN-12 Item 1: Ban reboarding the same (operator, route_code) in any bound.
            if (state.usedRoutes.contains(routeKey)) continue;

            // AEL isolation: domestic MTR journeys never board separate-fare Airport Express.
            if (cfg.isolateAelToAirportTrips &&
                !isAirportTrip &&
                route.operatorCode.toUpperCase() == 'AEL') {
              prunedDominance++;
              continue;
            }

            final routeStops = graph.routeStopsByRoute[srv.routeUid];
            if (routeStops == null || routeStops.length < 2) continue;

            // PLAN-12 Item 2 (softened for estate/PTI exit loops, Issue #11):
            // On Round 1, if another bound of the same (operator, route_code) is reachable
            // within access walk range, look ahead up to 3 hops and only prune if ALL
            // lookahead stops head away from destination (cos < -0.15).
            if (state.transitLegCount == 0) {
              final bounds = accessRouteBounds[routeKey];
              if (bounds != null && bounds.length > 1) {
                final nextIdx = routeStops.indexWhere((rs) => rs.seq > srv.seq);
                if (nextIdx >= 0) {
                  final maxLookIdx = math.min(nextIdx + 2, routeStops.length - 1);
                  var checkedAny = false;
                  var anyForwardOrSide = false;
                  for (var li = nextIdx; li <= maxLookIdx; li++) {
                    final lookStop = graph.stops[routeStops[li].stopUid];
                    if (lookStop == null) continue;
                    checkedAny = true;
                    final cos =
                        _directionCosineToAnchor(fromStop, lookStop, query.destination);
                    if (cos >= -0.15) {
                      anyForwardOrSide = true;
                      break;
                    }
                  }
                  if (checkedAny && !anyForwardOrSide) {
                    prunedBacktrack++;
                    continue;
                  }
                }
              }
            }

            // Only apply same-station MTR interchange penalty when actually boarding another rail line.
            // Pass (fromLine, toLine) so station-line-pair penalties like ADM|EAL-ISL (300s) apply.
            final isRailToRail = route.operatorCode.toUpperCase() == 'MTR' ||
                route.operatorCode.toUpperCase() == 'AEL';
            WalkLeg? xferWalk;
            if (baseXferWalk != null &&
                baseXferWalk.fromId == baseXferWalk.toId &&
                baseXferWalk.isMtrInterchange) {
              if (isRailToRail) {
                final linePenalty = walk.mtrInterchangePenaltySec(
                  fromStop,
                  fromStop,
                  fromLine: prevTransit?.routeCode,
                  toLine: route.routeCode,
                );
                xferWalk = WalkLeg(
                  fromId: baseXferWalk.fromId,
                  toId: baseXferWalk.toId,
                  fromLabel: baseXferWalk.fromLabel,
                  toLabel: baseXferWalk.toLabel,
                  distanceMeters: baseXferWalk.distanceMeters,
                  durationSec: linePenalty ?? baseXferWalk.durationSec,
                  distanceSource: baseXferWalk.distanceSource,
                  isTransfer: true,
                  isMtrInterchange: true,
                  badWeatherApplied: baseXferWalk.badWeatherApplied,
                  slopeFactor: baseXferWalk.slopeFactor,
                );
              } else {
                xferWalk = null;
              }
            } else {
              xferWalk = baseXferWalk;
            }
            final xferSec = xferWalk?.durationSec ?? 0;
            final xferDist = xferWalk?.distanceMeters ?? 0.0;
            final boardTimeSec = baseTimeSec + state.elapsedSec + xferSec;

            // Active service calendar + holiday check.
            final activeSvcs = getActiveServices(route.routeUid);
            if (activeSvcs == null) {
              if (cfg.requireScheduleWhenMissing) {
                prunedSchedule++;
                continue;
              }
            } else if (activeSvcs.isEmpty) {
              prunedSchedule++;
              continue;
            }

            // Hard first_last gate.
            final flRows = graph.firstLastByRoute[route.routeUid] ?? const [];
            if (!isWithinFirstLast(
              rows: flRows,
              timeSec: boardTimeSec,
              date: query.departureTime,
              isPublicHoliday: query.isPublicHoliday,
            )) {
              prunedSchedule++;
              continue;
            }

            // Layered wait resolver: live ETA -> frequency -> mode-typical -> waitUnknown (never blind 600s).
            final freqs = graph.frequenciesByRoute[route.routeUid] ?? const [];
            final layeredWait = resolveLayeredWait(
              route: route,
              frequencies: freqs,
              activeServices: activeSvcs,
              timeSec: boardTimeSec,
              isPeak: isPeak,
              config: cfg,
              hasFirstLast: flRows.isNotEmpty,
            );
            final waitSec = layeredWait.waitSec;
            final fromFreq = layeredWait.isFromFrequency;
            final matchedHeadwaySec = layeredWait.headwaySec;
            final isWaitUnknown = layeredWait.waitUnknown;

            // Last-service safety margin check (>= 5m buffer before cutoff).
            final remLastSec = remainingSecondsUntilLastService(
              rows: flRows,
              timeSec: boardTimeSec,
              date: query.departureTime,
              isPublicHoliday: query.isPublicHoliday,
            );
            final nearLastService =
                remLastSec != null && remLastSec < cfg.lastServiceSafetyMarginSec;

            final roadMode = isRoadMode(route.mode);
            final disruptionNow = query.disruptionNow ?? query.departureTime;

            final rClass = graph.routeClasses[route.routeUid] ?? RouteClass.regular;
            final isPremium = rClass != RouteClass.regular;
            final modeKey = route.mode.trim().toLowerCase();
            final speed = route.avgSpeedMpsOverride ??
                cfg.inVehicleSpeedMpsByMode[modeKey] ??
                5.8;

            // O(1) index lookup via precomputed RouteServingEntry.index.
            final startIdx = srv.index >= 0
                ? srv.index
                : routeStops.indexWhere((rs) => rs.seq == srv.seq);
            if (startIdx < 0 || startIdx >= routeStops.length) continue;

            final isCircularRoute = graph.circularRoutes.contains(route.routeUid);
            final legTargets = <RoutingRouteStop>[];
            if (!isCircularRoute) {
              if (startIdx >= routeStops.length - 1) continue;
              legTargets.addAll(routeStops.sublist(startIdx + 1));
            } else {
              // Circular route (循環線): wrap modulo loopLen without revisiting boardStop or duplicating terminus.
              final dupTerminus = routeStops.length >= 3 &&
                  routeStops.first.stopUid == routeStops.last.stopUid;
              final loopLen = dupTerminus ? routeStops.length - 1 : routeStops.length;
              if (loopLen < 2) continue;
              final seenInLeg = <String>{fromStop.stopUid};
              final startLoopIdx = startIdx % loopLen;
              for (var step = 1; step < loopLen; step++) {
                final candRs = routeStops[(startLoopIdx + step) % loopLen];
                if (seenInLeg.contains(candRs.stopUid)) continue;
                seenInLeg.add(candRs.stopUid);
                legTargets.add(candRs);
              }
              if (legTargets.isEmpty) continue;
            }

            final boardSchedOffset = routeStops[startIdx].schedOffsetSec;
            final boardDistToDest = bestDistToDest(fromStop.lat, fromStop.lon);
            final useSegmentModel =
                route.avgSpeedMpsOverride == null && modeKey != 'ferry';
            final jtMin = route.journeyTimeMin;
            final routeTotalMeters = graph.routeTotalMetersByRoute[route.routeUid] ?? 0.0;
            final routeCumMeters = graph.routeCumMetersByRoute[route.routeUid];
            final routeTotalStops =
                routeStops.length >= 2 ? routeStops.length - 1 : 0;
            var cumInVehicle = cfg.boardingPenaltySec.toDouble();
            var cumDistRideMin = 0.0;
            var cumLegMeters = 0.0;
            var cumHops = 0;
            var prevStop = fromStop;
            final routeMaxSeq = graph.routeMaxSeq[route.routeUid];
            final crossedCorridors = <String>{};
            final crossedCorridorLabels = <String>{};
            var legCorridorPeakPenalty = 0;

            void scanStopForCorridors(RoutingStop s) {
              if (!roadMode || cfg.congestionCorridors.isEmpty) return;
              for (final c in cfg.congestionCorridors) {
                final cid = c.id.toUpperCase();
                if (crossedCorridors.contains(cid)) continue;
                // Cheap degree bounding-box reject before haversine.
                final dLatDeg = (s.lat - c.centerLat).abs();
                final dLonDeg = (s.lon - c.centerLon).abs();
                final radDeg = c.radiusMeters / 100000.0;
                if (dLatDeg > radDeg || dLonDeg > radDeg * 1.1) continue;
                if (haversineMeters(s.lat, s.lon, c.centerLat, c.centerLon) <= c.radiusMeters) {
                  crossedCorridors.add(cid);
                  crossedCorridorLabels.add(c.label);
                  legCorridorPeakPenalty += c.penaltySec;
                }
              }
            }
            scanStopForCorridors(fromStop);
            globalExpanded++;
            roundExpanded++;
            if (round1RouteUses != null) {
              round1RouteUses[srv.routeUid] =
                  (round1RouteUses[srv.routeUid] ?? 0) + 1;
            }

            var nonCircTargetIdx = startIdx;
            for (final targetRs in legTargets) {
              if (!isCircularRoute) nonCircTargetIdx++;
              final targetStop = graph.stops[targetRs.stopUid];
              if (targetStop == null) continue;
              scanStopForCorridors(targetStop);
              if (state.visitedStops.contains(targetStop.stopUid)) {
                prevStop = targetStop;
                continue;
              }

              final double segMeters;
              if (!isCircularRoute &&
                  routeCumMeters != null &&
                  nonCircTargetIdx > 0 &&
                  nonCircTargetIdx < routeCumMeters.length) {
                segMeters = math.max(
                  0.0,
                  routeCumMeters[nonCircTargetIdx] - routeCumMeters[nonCircTargetIdx - 1],
                );
              } else {
                segMeters = haversineMeters(
                  prevStop.lat,
                  prevStop.lon,
                  targetStop.lat,
                  targetStop.lon,
                );
              }
              cumLegMeters += segMeters;
              cumHops++;
              if (useSegmentModel) {
                cumDistRideMin += segmentRideMinutes(
                  hopMeters: segMeters,
                  mode: route.mode,
                  operatorCode: route.operatorCode,
                  routeCode: route.routeCode,
                );
              } else {
                cumInVehicle += (segMeters / speed) + cfg.dwellSecPerStop;
              }
              final stepCos = _directionCosineToAnchor(prevStop, targetStop, query.destination);
              prevStop = targetStop;

              final distRem = bestDistToDest(targetStop.lat, targetStop.lon);
              final isEgressStop = egressByStop.containsKey(targetStop.stopUid);

              // Backtracking false-positive guard:
              // Legitimate curved corridors (Tsing Ma, CHT, TKO tunnels/bridges) may briefly arc
              // outward within maxCorridorCurveMeters; only break on true backward heading reversal
              // or extreme overshoot beyond the curve allowance.
              final beyondBacktrack = distRem > state.minRemainingMeters + cfg.maxBacktrackMeters &&
                  distRem > state.minRemainingMeters * cfg.maxBacktrackRatio;
              final headingBackwards = stepCos < cfg.backtrackCosineThreshold;
              final beyondCurveAllowance =
                  distRem > state.minRemainingMeters + cfg.maxCorridorCurveMeters &&
                      distRem > state.minRemainingMeters * cfg.maxBacktrackRatio;
              if (!isEgressStop && ((beyondBacktrack && headingBackwards) || beyondCurveAllowance)) {
                prunedBacktrack++;
                break;
              }

              final int? schedDiff = (boardSchedOffset != null &&
                      targetRs.schedOffsetSec != null &&
                      targetRs.seq > srv.seq &&
                      targetRs.schedOffsetSec! >= boardSchedOffset)
                  ? (targetRs.schedOffsetSec! - boardSchedOffset)
                  : null;
              final double estRideSec;
              if (useSegmentModel) {
                final blendedMin = (jtMin != null &&
                        jtMin > 0 &&
                        routeTotalMeters > 0 &&
                        routeTotalStops > 0)
                    ? blendJourneyTimeMinutes(
                        distanceEstMin: cumDistRideMin,
                        journeyTimeMin: jtMin,
                        distanceShare:
                            (cumLegMeters / routeTotalMeters).clamp(0.0, 1.0),
                        stopCountShare:
                            (cumHops / routeTotalStops).clamp(0.0, 1.0),
                      )
                    : cumDistRideMin;
                estRideSec = blendedMin * 60.0;
              } else {
                estRideSec = cumInVehicle;
              }
              final inVehSec = math.max(30, schedDiff ?? estRideSec.round());
              final routeStages = graph.fareStagesByRoute[route.routeUid] ?? const [];
              final fare = resolveLegFare(
                route: route,
                fromStopUid: fromStop.stopUid,
                toStopUid: targetStop.stopUid,
                fromSeq: srv.seq,
                toSeq: targetRs.seq,
                routeMaxSeq: routeMaxSeq,
                date: query.departureTime,
                isPublicHoliday: query.isPublicHoliday,
                fareMatrixByPair: graph.fareMatrixByPair,
                fareStages: routeStages,
                siblingFareStages:
                    routeStages.isEmpty ? lookupSiblingFareStages(route) : null,
              );

              final concessionExcluded = isElderlyConcessionExcluded(
                route,
                fromStopUid: fromStop.stopUid,
                toStopUid: targetStop.stopUid,
                fromStopCode: fromStop.stopCode,
                toStopCode: targetStop.stopCode,
                stageConcessionEligible: fare.concessionEligible,
              );

              // Evaluate DDL v3 BBI rule engine first (window measured from leg-1 tap-on/start).
              final bbiNowUtc = query.bbiNowUtc ?? query.departureTime.toUtc();
              BbiFareEvaluation? v3BbiEval;
              if (prevTransit != null && graph.bbiRulesByFromKey.isNotEmpty) {
                final elapsedFromPrevTapOnSec =
                    prevTransit.inVehicleSec + xferSec + waitSec;
                v3BbiEval = selectBestBbiRule(
                  rulesByFromKey: graph.bbiRulesByFromKey,
                  groupsByStop: graph.groupsByStop,
                  prevTransit: prevTransit,
                  nextRoute: route,
                  nextBoardStop: fromStop,
                  prevAlightStop: graph.stops[prevTransit.toStopUid],
                  elapsedSincePrevTapOnSec: elapsedFromPrevTapOnSec,
                  prevSuccessiveCount: state.bbiSuccessiveCount,
                  leg2AdultFareCents: fare.cents,
                  fareProfile: query.fareProfile,
                  concessionExcluded: concessionExcluded,
                  nowUtc: bbiNowUtc,
                );
              }

              int? legFare;
              bool legFareKnown;
              int? legAdultFareCents;
              int bbiAppliedCents;
              String? bbiRuleId;
              String? bbiSourceId;
              String? bbiConfidence;
              String? bbiSourceUrl;
              bool concessionApplied;
              bool legConcessionExcluded;
              bool bbiAppliedThisLeg;

              if (v3BbiEval != null) {
                legFare = v3BbiEval.finalFareCents;
                legFareKnown = v3BbiEval.fareKnown;
                legAdultFareCents = fare.cents;
                bbiAppliedCents = v3BbiEval.bbiAppliedCents;
                bbiRuleId = v3BbiEval.rule.ruleId;
                bbiSourceId = v3BbiEval.rule.sourceId;
                bbiConfidence = v3BbiEval.rule.confidence.dbValue;
                bbiSourceUrl = v3BbiEval.rule.sourceUrl;
                concessionApplied = v3BbiEval.concessionApplied;
                legConcessionExcluded = v3BbiEval.concessionExcluded;
                bbiAppliedThisLeg = true;
              } else {
                final legacyBbiRule = state.transitLegCount >= 1
                    ? graph.lookupExplicitBbiRule(
                        state.lastRouteScheme,
                        fare.bbiGroup ?? route.bbiSchemeId,
                      )
                    : null;
                final computedFare = applyFareProfileAndBbi(
                  adultFareCents: fare.cents,
                  fareProfile: query.fareProfile,
                  concessionExcluded: concessionExcluded,
                  bbiDiscountCents: legacyBbiRule?.discountCents ?? 0,
                  bbiDiscountOrder:
                      legacyBbiRule?.discountOrder ?? BbiDiscountOrder.beforeConcession,
                );
                legFare = computedFare.finalFareCents;
                legFareKnown = fare.known;
                legAdultFareCents = computedFare.adultFareCents;
                bbiAppliedCents = computedFare.bbiAppliedCents;
                bbiRuleId = null;
                bbiSourceId = null;
                bbiConfidence = null;
                bbiSourceUrl = null;
                concessionApplied = computedFare.concessionApplied;
                legConcessionExcluded = computedFare.concessionExcluded;
                bbiAppliedThisLeg = legacyBbiRule != null && bbiAppliedCents > 0;
              }

              // Caution badges (strictly additive — never hides sole route).
              final badges = <String>[];
              final peakCongestion = (isPeak && roadMode) ? legCorridorPeakPenalty : 0;
              if (peakCongestion > 0) {
                badges.add('Peak traffic est. (${crossedCorridorLabels.join(", ")})');
              }
              final opUp = route.operatorCode.toUpperCase();
              final isGmb = opUp == 'GMB' || modeKey == 'gmb' || modeKey == 'minibus';
              if (isGmb && srv.seq > 1) {
                badges.add('Full risk (GMB)');
              } else if (roadMode && isPeak && srv.seq > 1) {
                badges.add('Peak mid-route');
              }
              if (state.transitLegCount >= 1 &&
                  matchedHeadwaySec != null &&
                  matchedHeadwaySec >= cfg.lowFrequencyHeadwayThresholdSec &&
                  (roadMode || modeKey == 'ferry')) {
                badges.add('Low-freq xfer risk');
              }
              if (nearLastService) {
                badges.add('Near last service');
              }

              // DisruptionOverlay evaluation (empty default in P1b; auto-expiry TTL).
              final disEval = query.disruptionOverlay.evaluateLeg(
                now: disruptionNow,
                legOperator: route.operatorCode,
                legMode: route.mode,
                legRouteCode: route.routeCode,
                legBound: route.bound,
                fromStopUid: fromStop.stopUid,
                toStopUid: targetStop.stopUid,
                legCorridors: crossedCorridors,
              );

              final isFerry = modeKey == 'ferry';
              final segVariants = isFerry
                  ? (graph.ferryVariantsBySegment[
                          '${route.routeCode}|${route.bound}|${fromStop.stopCode}|${targetStop.stopCode}'] ??
                      const <RoutingFerryVariant>[])
                  : const <RoutingFerryVariant>[];
              final fDayType = (query.isPublicHoliday ||
                      query.departureTime.weekday == DateTime.sunday)
                  ? 'SUN_PH'
                  : (query.departureTime.weekday == DateTime.saturday
                      ? 'SAT'
                      : 'WEEKDAY');
              final dayVariants = segVariants
                  .where((v) => v.dayType == fDayType)
                  .toList(growable: false);

              final List<({
                TransitLeg leg,
                int inVehSec,
                int? fareCents,
                bool fareKnown,
              })> legOptions;

              if (dayVariants.isEmpty) {
                legOptions = [
                  (
                    leg: TransitLeg(
                      routeUid: route.routeUid,
                      operatorCode: route.operatorCode,
                      mode: route.mode,
                      routeCode: route.routeCode,
                      bound: route.bound,
                      routeClass: rClass,
                      fromStopUid: fromStop.stopUid,
                      fromStopName:
                          fromStop.nameEn.isNotEmpty ? fromStop.nameEn : fromStop.stopUid,
                      fromSeq: srv.seq,
                      toStopUid: targetStop.stopUid,
                      toStopName:
                          targetStop.nameEn.isNotEmpty ? targetStop.nameEn : targetStop.stopUid,
                      toSeq: targetRs.seq,
                      waitSec: waitSec,
                      inVehicleSec: inVehSec,
                      fareCents: legFare,
                      fareKnown: legFareKnown,
                      adultFareCents: legAdultFareCents,
                      routeFullFareCents: fare.routeFullFareCents,
                      fareSource: fare.source,
                      bbiAppliedCents: bbiAppliedCents,
                      bbiRuleId: bbiRuleId,
                      bbiSourceId: bbiSourceId,
                      bbiConfidence: bbiConfidence,
                      bbiSourceUrl: bbiSourceUrl,
                      concessionApplied: concessionApplied,
                      concessionExcluded: legConcessionExcluded,
                      headwayEstimated: fromFreq,
                      headwaySec: matchedHeadwaySec,
                      peakCongestionSec: peakCongestion,
                      cautionBadges: badges,
                      disruptionWarnings: disEval.warnings,
                      disruptionDelaySec: disEval.delayPenaltySec,
                      isSuspended: disEval.isSuspended,
                      rideDistanceMeters: cumLegMeters,
                    ),
                    inVehSec: inVehSec,
                    fareCents: legFare,
                    fareKnown: legFareKnown,
                  ),
                ];
              } else {
                // Group by variant_code ('ORD', 'FAST'); attach DELUXE to ORD leg.
                // Never mix fast & ordinary schedules, wait times, or last-service warnings (New #1/#6).
                final byVariant = <String, List<RoutingFerryVariant>>{};
                for (final v in dayVariants) {
                  byVariant.putIfAbsent(v.variantCode, () => []).add(v);
                }
                legOptions = [];
                for (final entry in byVariant.entries) {
                  final vCode = entry.key;
                  final vRows = entry.value;
                  final stdRow = vRows.cast<RoutingFerryVariant?>().firstWhere(
                        (r) => r?.fareClass == 'STD',
                        orElse: () => vRows.cast<RoutingFerryVariant?>().firstWhere(
                              (r) => r?.fareClass == 'LOWER',
                              orElse: () => vRows.first,
                            ),
                      )!;
                  final deluxeRow = vRows.cast<RoutingFerryVariant?>().firstWhere(
                        (r) => r?.fareClass == 'DELUXE',
                        orElse: () => null,
                      );
                  final upperRow = stdRow.fareClass == 'LOWER'
                      ? vRows.cast<RoutingFerryVariant?>().firstWhere(
                            (r) => r?.fareClass == 'UPPER',
                            orElse: () => null,
                          )
                      : null;
                  // First/last gating & nearLastService strictly per vessel variant.
                  var vNearLast = false;
                  if (stdRow.firstTime != null && stdRow.lastTime != null) {
                    var fSec = parseServiceSeconds(stdRow.firstTime);
                    var lSec = parseServiceSeconds(stdRow.lastTime);
                    if (fSec != null && lSec != null) {
                      if (lSec < fSec) lSec += 86400;
                      final effT = (lSec >= 86400 && boardTimeSec < fSec && boardTimeSec + 86400 <= lSec)
                          ? boardTimeSec + 86400
                          : boardTimeSec;
                      final inWindow = effT >= fSec && effT <= lSec;
                      if (!inWindow) continue;
                      final vRem = lSec - effT;
                      vNearLast = vRem >= 0 && vRem < cfg.lastServiceSafetyMarginSec;
                    }
                  } else {
                    vNearLast = nearLastService;
                  }
                  final vBadges = [
                    for (final b in badges)
                      if (b != 'Near last service') b,
                    if (vNearLast) 'Near last service',
                  ];
                  final vWaitSec = (stdRow.headwayMinSec != null && stdRow.headwayMinSec! > 0)
                      ? (stdRow.headwayMinSec! ~/ 2)
                      : waitSec;
                  final vInVeh = (stdRow.durationMinSec != null &&
                          stdRow.durationMaxSec != null)
                      ? ((stdRow.durationMinSec! + stdRow.durationMaxSec!) ~/ 2)
                      : (stdRow.durationMinSec ?? inVehSec);
                  final vConcessionExcluded = isElderlyConcessionExcluded(
                    route,
                    fromStopUid: fromStop.stopUid,
                    toStopUid: targetStop.stopUid,
                    fromStopCode: fromStop.stopCode,
                    toStopCode: targetStop.stopCode,
                    stageConcessionEligible: stdRow.concessionEligible,
                  );
                  final vComputed = applyFareProfileAndBbi(
                    adultFareCents: stdRow.fareFullCents,
                    fareProfile: query.fareProfile,
                    concessionExcluded: vConcessionExcluded,
                    bbiDiscountCents: 0,
                    bbiDiscountOrder: BbiDiscountOrder.beforeConcession,
                  );
                  legOptions.add((
                    leg: TransitLeg(
                      routeUid: route.routeUid,
                      operatorCode: route.operatorCode,
                      mode: route.mode,
                      routeCode: route.routeCode,
                      bound: route.bound,
                      routeClass: rClass,
                      fromStopUid: fromStop.stopUid,
                      fromStopName:
                          fromStop.nameEn.isNotEmpty ? fromStop.nameEn : fromStop.stopUid,
                      fromSeq: srv.seq,
                      toStopUid: targetStop.stopUid,
                      toStopName:
                          targetStop.nameEn.isNotEmpty ? targetStop.nameEn : targetStop.stopUid,
                      toSeq: targetRs.seq,
                      waitSec: vWaitSec,
                      inVehicleSec: math.max(30, vInVeh),
                      fareCents: vComputed.finalFareCents,
                      fareKnown: true,
                      adultFareCents: vComputed.adultFareCents,
                      routeFullFareCents: stdRow.fareFullCents,
                      fareSource: 'ferry_variant',
                      bbiAppliedCents: 0,
                      concessionApplied: vComputed.concessionApplied,
                      concessionExcluded: vComputed.concessionExcluded,
                      headwayEstimated: stdRow.headwayMinSec != null || fromFreq,
                      headwaySec: stdRow.headwayMinSec ?? matchedHeadwaySec,
                      peakCongestionSec: peakCongestion,
                      cautionBadges: vBadges,
                      disruptionWarnings: disEval.warnings,
                      disruptionDelaySec: disEval.delayPenaltySec,
                      isSuspended: disEval.isSuspended,
                      ferryVariantCode: vCode,
                      ferryFareClass: stdRow.fareClass,
                      deluxeFareCents: deluxeRow?.fareFullCents,
                      deluxeConcessionExcluded:
                          deluxeRow != null && deluxeRow.concessionEligible == false,
                      upperDeckFareCents: upperRow?.fareFullCents,
                      rideDistanceMeters: cumLegMeters,
                    ),
                    inVehSec: math.max(30, vInVeh),
                    fareCents: vComputed.finalFareCents,
                    fareKnown: true,
                  ));
                }
                if (legOptions.isEmpty) continue;
              }

              // Elevation gain saved by riding this segment (exempts uphill feeder >= 10m climb).
              final fromElevM = stopElevations[fromStop.stopUid];
              final toElevM = stopElevations[targetStop.stopUid];
              final climbSavedM = (fromElevM != null && toElevM != null)
                  ? math.max(0.0, toElevM - fromElevM)
                  : 0.0;
              final prevLegWalkDistM = xferWalk != null
                  ? xferDist
                  : (state.drafts.isNotEmpty && state.drafts.last is WalkDraft
                      ? (state.drafts.last as WalkDraft).leg.distanceMeters
                      : 0.0);
              final egressWalkDistM = egressByStop[targetStop.stopUid]?.$2.effectiveMeters ?? 0.0;

              for (final opt in legOptions) {
                final tLeg = opt.leg;
                final effWaitSec = tLeg.waitSec;
                var extraPen = tLeg.disruptionDelaySec;
                if (tLeg.cautionBadges.contains('Full risk (GMB)')) {
                  extraPen += isPeak
                      ? cfg.gmbFullRiskPeakPenaltySec
                      : cfg.gmbFullRiskOffPeakPenaltySec;
                } else if (tLeg.cautionBadges.contains('Peak mid-route')) {
                  extraPen += cfg.busPeakMidRoutePenaltySec;
                }
                if (tLeg.cautionBadges.contains('Low-freq xfer risk')) {
                  extraPen += cfg.lowFreqTransferRiskPenaltySec;
                }
                if (tLeg.cautionBadges.contains('Near last service')) {
                  extraPen += cfg.nearLastServicePenaltySec;
                }

                // Short-ride / short-hop feeder penalty (exempt when riding saves >= 10m uphill climb).
                final rideDistM = tLeg.rideDistanceMeters;
                var shortHopPenalized = false;
                if (climbSavedM < 10.0 && rideDistM != null && rideDistM > 0) {
                  if (rideDistM < cfg.shortRideDistanceMeters) {
                    final estWalk = walk.estimate(
                      fromId: fromStop.stopUid,
                      fromLat: fromStop.lat,
                      fromLon: fromStop.lon,
                      toId: targetStop.stopUid,
                      toLat: targetStop.lat,
                      toLon: targetStop.lon,
                      slopeFactor: cfg.slopeFactor,
                    );
                    if (estWalk.durationSec <= (cfg.shortRideMaxWalkMinutes * 60)) {
                      extraPen += cfg.shortRidePenaltySec;
                      shortHopPenalized = true;
                      if (opt.fareKnown &&
                          opt.fareCents != null &&
                          opt.fareCents! >= cfg.shortRideHighFareCents) {
                        extraPen += cfg.shortRideHighFarePenaltySec;
                      }
                    }
                  }
                  // Distance-ratio feeder rule: single leg < 8 min where adjacent walk distance >= ride distance.
                  if (!shortHopPenalized && opt.inVehSec < 480) {
                    final adjWalkDist = prevLegWalkDistM + (isEgressStop ? egressWalkDistM : 0.0);
                    final isFeederRatioBad =
                        (state.transitLegCount >= 1 && adjWalkDist >= rideDistM) ||
                        (state.transitLegCount == 0 && !isEgressStop && prevLegWalkDistM >= rideDistM);
                    final progressRatio = (boardDistToDest - distRem) / math.max(rideDistM, 1.0);
                    final isLowProgressShortHop =
                        !isEgressStop && rideDistM < 1800.0 && progressRatio < 0.25;
                    if (isFeederRatioBad || isLowProgressShortHop) {
                      extraPen += cfg.shortRidePenaltySec;
                      shortHopPenalized = true;
                    }
                  }
                }

                // Short-trip full-leg backtrack guard (straight OD < 3km & cos < 0).
                if (minPairDist < 3000.0 &&
                    _directionCosineToAnchor(fromStop, targetStop, query.destination) < 0.0) {
                  extraPen += cfg.shortRidePenaltySec;
                }

                final tDraft = TransitDraft(
                  tLeg,
                  baseFareCents: tLeg.adultFareCents ?? opt.fareCents,
                  extraPenaltySec: extraPen,
                  waitUnknown: isWaitUnknown,
                );
                final newDrafts = <LegDraft>[...state.drafts];
                if (xferWalk != null) newDrafts.add(WalkDraft(xferWalk));
                newDrafts.add(tDraft);

                final newElapsed =
                    state.elapsedSec + xferSec + effWaitSec + opt.inVehSec + tLeg.peakCongestionSec;
                final newWalkMeters = state.totalWalkMeters + xferDist;
                final newWalkSec = state.totalWalkSec + xferSec;
                final newKnownFare = state.knownFareCents + (opt.fareCents ?? 0);
                final newHasUnknown = state.hasUnknownFare || !opt.fareKnown;
                final newPremium = state.hasPremiumRoute || isPremium;

                // Incremental generalized cost using the EXACT same unified formula as ItineraryEvaluator.
                final int boardPen;
                if (prevTransit == null) {
                  boardPen = weights.boardingInconvenienceSec;
                } else {
                  final pop = prevTransit.operatorCode.toUpperCase();
                  final cop = tLeg.operatorCode.toUpperCase();
                  final bothMtr = (pop == 'MTR' || pop == 'AEL') && (cop == 'MTR' || cop == 'AEL');
                  if (bothMtr) {
                    boardPen = math.min(
                      weights.maxBoardingPlusTransferPenaltySec,
                      weights.mtrTransferPenaltySec,
                    );
                  } else {
                    final isSameStop = xferWalk == null || xferDist <= 40.0;
                    final sameMode = prevTransit.mode.toLowerCase() == tLeg.mode.toLowerCase();
                    if (isSameStop && sameMode) {
                      boardPen = math.min(
                        weights.maxBoardingPlusTransferPenaltySec,
                        weights.sameSystemTransferPenaltySec,
                      );
                    } else {
                      boardPen = math.min(
                        weights.maxBoardingPlusTransferPenaltySec,
                        weights.crossModeTransferPenaltySec + weights.crossStreetTransferBufferSec,
                      );
                    }
                  }
                }
                final effFareCents = (opt.fareKnown && opt.fareCents != null)
                    ? opt.fareCents!
                    : estimateUnknownFareCents(
                        mode: tLeg.mode,
                        operatorCode: tLeg.operatorCode,
                        rideDistanceMeters: tLeg.rideDistanceMeters ?? 3000.0,
                      );
                final fareInc = weights.fareWeightSecPerDollar > 0
                    ? ((effFareCents / 100.0) * weights.fareWeightSecPerDollar).round()
                    : 0;
                final waitInc = (effWaitSec > 0 && weights.waitTimeWeight != 1.0)
                    ? ((weights.waitTimeWeight - 1.0) * effWaitSec).round()
                    : 0;
                final walkInc = xferSec > 0
                    ? piecewiseWalkPenaltySec(
                        xferSec,
                        badWeather: weights.badWeather,
                        isElderly: weights.elderly,
                      )
                    : 0;
                final newGenCost = state.generalizedCostSec +
                    xferSec +
                    effWaitSec +
                    opt.inVehSec +
                    tLeg.peakCongestionSec +
                    boardPen +
                    extraPen +
                    fareInc +
                    waitInc +
                    walkInc;

                expandedStates++;

                // Record finished candidate draft if target stop can egress to destination.
                final egress = egressByStop[targetStop.stopUid];
                if (egress != null) {
                  final (destEnt, egressEst) = egress;
                  final deepExitSec = walk.deepExitPenaltyForStop(targetStop);
                  final egressDurSec = egressEst.durationSec + deepExitSec;
                  final egressLeg = WalkLeg(
                    fromId: targetStop.stopUid,
                    toId: destEnt.id,
                    fromLabel:
                        targetStop.nameEn.isNotEmpty ? targetStop.nameEn : targetStop.stopUid,
                    toLabel: destEnt.labelEn ?? query.destination.nameEn,
                    distanceMeters: egressEst.effectiveMeters,
                    durationSec: egressDurSec,
                    distanceSource: egressEst.distanceSource,
                    isCentroidFallback: query.destination.isCentroidFallback,
                    badWeatherApplied: egressEst.badWeatherApplied,
                    slopeFactor: egressEst.slopeFactor,
                    hardSlope: destEnt.hardSlope,
                  );
                  rawDrafts.add([...newDrafts, WalkDraft(egressLeg)]);
                }

                // Queue for next round if below maxLegs (pruning backward transfer reversals).
                if (round < cfg.maxLegs) {
                  final xferCos =
                      _directionCosineToAnchor(fromStop, targetStop, query.destination);
                  final isBackwardTransfer = !isEgressStop &&
                      distRem > boardDistToDest + cfg.maxBacktrackMeters &&
                      distRem > boardDistToDest * cfg.maxBacktrackRatio &&
                      xferCos < cfg.backtrackCosineThreshold;
                  if (isBackwardTransfer) {
                    prunedBacktrack++;
                    continue;
                  }
                  final newVisited = Set<String>.from(state.visitedStops)
                    ..add(fromStop.stopUid)
                    ..add(targetStop.stopUid);
                  final newRoutes = Set<String>.from(state.usedRoutes)
                    ..add(route.routeUid)
                    ..add(routeKey);
                  final ns = _SearchState(
                    currentStopUid: targetStop.stopUid,
                    elapsedSec: newElapsed,
                    generalizedCostSec: newGenCost,
                    totalWalkMeters: newWalkMeters,
                    totalWalkSec: newWalkSec,
                    knownFareCents: newKnownFare,
                    hasUnknownFare: newHasUnknown,
                    drafts: newDrafts,
                    usedRoutes: newRoutes,
                    visitedStops: newVisited,
                    lastRouteScheme: fare.bbiGroup ?? route.bbiSchemeId,
                    transitLegCount: state.transitLegCount + 1,
                    bbiSuccessiveCount:
                        bbiAppliedThisLeg ? state.bbiSuccessiveCount + 1 : 0,
                    hasPremiumRoute: newPremium,
                    minRemainingMeters: math.min(state.minRemainingMeters, distRem),
                    prevTransit: tLeg,
                  );
                  _insertBounded(nextBuckets, ns, pruneDominated: cfg.enforceDominance);
                }
              }
            }
          }
        }
      }

      frontier = nextBuckets.values.expand((e) => e).toList();
    }

    // 4. Evaluate every draft ONCE through ItineraryEvaluator (single source of truth
    // for clocks, wait, ride, fare, BBI, generalizedCostSec, and all 5 invariants).
    const evaluator = ItineraryEvaluator();
    final evalCtx = EvaluationContext(
      departTime: query.departureTime,
      fareProfile: query.fareProfile,
      weights: weights,
      congestionResolver: (d, _) => d.leg.peakCongestionSec,
      bbiApplier: (legs) => [
        for (final d in legs)
          BbiLegOutcome(
            fareCents: d.leg.fareKnown ? d.leg.fareCents : null,
            bbiAppliedCents: d.leg.bbiAppliedCents,
            bbiRuleId: d.leg.bbiRuleId,
            bbiSourceId: d.leg.bbiSourceId,
            bbiConfidence: d.leg.bbiConfidence,
            bbiSourceUrl: d.leg.bbiSourceUrl,
            concessionApplied: d.leg.concessionApplied,
            concessionExcluded: d.leg.concessionExcluded,
          ),
      ],
      isCircular: (routeUid) => graph.circularRoutes.contains(routeUid),
    );

    String legSig(List<JourneyLeg> legs) => [
          for (final l in legs)
            switch (l) {
              WalkLeg() =>
                'W:${l.fromId}->${l.toId}:${l.isTransfer ? 1 : 0}:${l.isMtrInterchange ? 1 : 0}',
              TransitLeg() =>
                'T:${l.routeUid}:${l.fromSeq}:${l.toSeq}:${l.ferryVariantCode ?? ''}',
            },
        ].join('|');

    (LatLng, double?, bool)? resolveEndpointCoord(String id) {
      final s = graph.stops[id];
      if (s != null) {
        return (LatLng(s.lat, s.lon), stopElevations[s.stopUid], false);
      }
      for (final e in query.origin.entrances) {
        if (e.id == id) {
          return (LatLng(e.lat, e.lon), originEntElev[e.id], e.hardSlope);
        }
      }
      for (final e in query.destination.entrances) {
        if (e.id == id) {
          return (LatLng(e.lat, e.lon), destEntElev[e.id], e.hardSlope);
        }
      }
      return null;
    }

    final evaluated = <JourneyItinerary>[];
    final draftsBySig = <String, (int, List<LegDraft>)>{};
    for (final drafts in rawDrafts) {
      final it = evaluator.evaluate(drafts, evalCtx);
      if (it == null) continue;
      evaluated.add(it);
      final sig = legSig(it.legs);
      final prev = draftsBySig[sig];
      if (prev == null || it.rankingScoreSec < prev.$1) {
        draftsBySig[sig] = (it.rankingScoreSec, drafts);
      }
    }

    // 5. Dedupe + soft marginal-transfer tagging before Stage 2 PedGraph refinement.
    var filtered = dedupeByRouteSequence(evaluated);
    final beforeDomCount = filtered.length;
    filtered = dropMarginalTransfers(filtered, softDemote: true);

    // Tail short-hop interception: if >= 2-leg itinerary ends with a short leg (<3m or <600m)
    // where walking directly from its boarding stop to destination adds < 4 min AND doesn't save >=10m climb,
    // soft-demote as marginalTransfer.
    filtered = [
      for (final it in filtered)
        () {
          if (it.transitLegCount < 2) return it;
          final lastT = it.transitLegs.last;
          final isShortTail = lastT.inVehicleSec < 180 ||
              (lastT.rideDistanceMeters != null && lastT.rideDistanceMeters! < 600.0);
          if (!isShortTail) return it;
          final boardS = graph.stops[lastT.fromStopUid];
          final alightS = graph.stops[lastT.toStopUid];
          if (boardS == null || alightS == null) return it;
          final climbSaved = (stopElevations[alightS.stopUid] != null &&
                  stopElevations[boardS.stopUid] != null)
              ? math.max(0.0, stopElevations[alightS.stopUid]! - stopElevations[boardS.stopUid]!)
              : 0.0;
          if (climbSaved >= 10.0) return it;
          final tailEgress = it.legs.isNotEmpty && it.legs.last is WalkLeg
              ? (it.legs.last as WalkLeg).durationSec
              : 0;
          final directTailWalk = walk.estimate(
            fromId: boardS.stopUid,
            fromLat: boardS.lat,
            fromLon: boardS.lon,
            toId: destRef.id,
            toLat: destRef.lat,
            toLon: destRef.lon,
            fromElevationM: stopElevations[boardS.stopUid],
            toElevationM: destEntElev[destRef.id],
          );
          if (directTailWalk.effectiveMeters <= cfg.maxEgressWalkMeters &&
              directTailWalk.durationSec <= lastT.durationSec + tailEgress + 240) {
            return it.copyWith(tags: {...it.tags, ItineraryTag.marginalTransfer});
          }
          return it;
        }(),
    ];

    int? effectiveDirectWalkSec = bestDirectWalk?.durationSec;
    double? effectiveDirectWalkMeters = bestDirectWalk?.effectiveMeters;

    final estimator = walkEstimator;
    if (estimator != null && filtered.isNotEmpty) {
      final sortedForRefine = [...filtered]..sort(compareItineraries);
      final shortlistSigs = <String>{};
      final shortlist = <JourneyItinerary>[];
      void addToShortlist(JourneyItinerary it) {
        final sig = legSig(it.legs);
        if (shortlistSigs.add(sig)) {
          shortlist.add(it);
        }
      }

      // Always keep direct walk candidate in shortlist if present.
      for (final it in sortedForRefine) {
        if (it.transitLegCount == 0) addToShortlist(it);
      }
      var nonDisruptedAdded = 0;
      for (final it in sortedForRefine) {
        if (!it.effectiveTags.contains(ItineraryTag.disrupted) &&
            nonDisruptedAdded < 35) {
          final before = shortlist.length;
          addToShortlist(it);
          if (shortlist.length > before) nonDisruptedAdded++;
        }
      }
      var extraAdded = 0;
      for (final it in sortedForRefine) {
        if (extraAdded >= 8) break;
        final before = shortlist.length;
        addToShortlist(it);
        if (shortlist.length > before) extraAdded++;
      }

      final refinedBySig = <String, JourneyItinerary>{};
      final rejectedSigs = <String>{};
      final walkCapExceededSigs = <String>{};
      final oversizedDirectSigs = <String>{};
      for (final it in shortlist) {
        final sig = legSig(it.legs);
        final draftEntry = draftsBySig[sig];
        if (draftEntry == null) continue;
        final origDrafts = draftEntry.$2;
        final refinedDrafts = <LegDraft>[];
        var changed = false;
        var unreachable = false;
        var walkCapExceeded = false;
        var oversizedDirect = false;
        var totalRefinedWalkM = 0.0;

        for (var i = 0; i < origDrafts.length; i++) {
          final d = origDrafts[i];
          if (d is! WalkDraft) {
            refinedDrafts.add(d);
            continue;
          }
          final leg = d.leg;
          if (leg.isMtrInterchange || leg.fromId == leg.toId) {
            refinedDrafts.add(d);
            continue;
          }
          final fromCoord = resolveEndpointCoord(leg.fromId);
          final toCoord = resolveEndpointCoord(leg.toId);
          if (fromCoord == null || toCoord == null) {
            refinedDrafts.add(d);
            continue;
          }
          final res = estimator.estimate(
            fromCoord.$1,
            toCoord.$1,
            WalkContext(
              config: cfg,
              fromId: leg.fromId,
              toId: leg.toId,
              fromElevationM: fromCoord.$2,
              toElevationM: toCoord.$2,
              isElderly: query.fareProfile == FareProfile.joyYou,
              hardSlope: leg.hardSlope,
              walkPenalties: walkPenalties,
              stopElevations: stopElevations,
            ),
          );
          var distM = res.distanceM;
          var dur = res.durationSec;
          if (i == 0 && !leg.isTransfer) {
            final toStop = graph.stops[leg.toId];
            if (toStop != null) dur += walk.deepExitPenaltyForStop(toStop);
          } else if (i == origDrafts.length - 1 && !leg.isTransfer) {
            final fromStop = graph.stops[leg.fromId];
            if (fromStop != null) dur += walk.deepExitPenaltyForStop(fromStop);
          }
          if (leg.isSameStopGroup) {
            distM = math.max(1, distM);
            dur = math.max(cfg.sameGroupMinTransferSec, dur);
          }
          totalRefinedWalkM += distM;

          // Only hard-reject physically unreachable walks (impassable highway/cliff).
          // Over-cap real PedGraph walks stay refined and get soft-demoted via walkRadius
          // so we NEVER silently revert to optimistic Stage-1 Haversine (#3/#8).
          if (res.isUnreachable) {
            unreachable = true;
            break;
          }
          if (it.transitLegCount > 0) {
            final double capMeters;
            if (leg.isTransfer) {
              capMeters = cfg.maxTransferWalkMeters;
            } else if (i == 0) {
              capMeters = cfg.maxAccessWalkMeters;
            } else {
              capMeters = cfg.maxEgressWalkMeters;
            }
            if (distM > capMeters) {
              walkCapExceeded = true;
            }
          } else if (distM > cfg.maxAccessWalkMeters) {
            oversizedDirect = true;
          }

          final aligned = res.copyWith(distanceM: distM, durationSec: dur);
          refinedDrafts.add(
            WalkDraft(
              leg.copyWith(
                distanceMeters: distM.toDouble(),
                durationSec: dur,
                distanceSource: res.source == WalkSource.pedGraph
                    ? WalkDistanceSource.verified
                    : leg.distanceSource,
                slopeFactor: res.slopeFactor,
                badWeatherApplied: res.badWeatherApplied,
                walkResult: aligned,
              ),
            ),
          );
          changed = true;
        }

        if (unreachable) {
          rejectedSigs.add(sig);
          continue;
        }
        if (it.transitLegCount > 0 && totalRefinedWalkM > cfg.maxTotalWalkMeters) {
          walkCapExceeded = true;
        }
        if (walkCapExceeded) {
          walkCapExceededSigs.add(sig);
        }
        if (oversizedDirect) {
          oversizedDirectSigs.add(sig);
        }
        if (!changed) continue;
        final reEvaluated = evaluator.evaluate(refinedDrafts, evalCtx);
        if (reEvaluated != null) {
          final mergedTags = {
            ...it.tags,
            ...reEvaluated.tags,
            if (walkCapExceeded) ItineraryTag.walkRadius,
          };
          refinedBySig[sig] = reEvaluated.copyWith(tags: mergedTags);
        }
      }

      if (refinedBySig.isNotEmpty || rejectedSigs.isNotEmpty) {
        final kept = <JourneyItinerary>[];
        for (final it in filtered) {
          final sig = legSig(it.legs);
          if (rejectedSigs.contains(sig)) continue;
          final refIt = refinedBySig[sig];
          if (refIt != null) {
            kept.add(refIt);
          } else if (walkCapExceededSigs.contains(sig)) {
            kept.add(it.copyWith(tags: {...it.tags, ItineraryTag.walkRadius}));
          } else {
            kept.add(it);
          }
        }
        final hasHealthyTransit = kept.any(
          (it) => it.transitLegCount > 0 && !it.effectiveTags.contains(ItineraryTag.walkRadius),
        );
        if (oversizedDirectSigs.isNotEmpty && hasHealthyTransit) {
          kept.removeWhere((it) => oversizedDirectSigs.contains(legSig(it.legs)));
        }
        if (kept.isNotEmpty) {
          filtered = kept;
        }
        effectiveDirectWalkSec = null;
        effectiveDirectWalkMeters = null;
        for (final it in filtered) {
          if (it.transitLegCount == 0) {
            effectiveDirectWalkSec = it.totalTimeSec;
            effectiveDirectWalkMeters = it.totalWalkMeters;
            break;
          }
        }
      }
    }

    // Apply remaining pure, route-agnostic filters in order (soft-demotion first).
    final origCoord = (lat: origRef.lat, lon: origRef.lon);
    final destCoord = (lat: destRef.lat, lon: destRef.lon);
    final shortWalkActive =
        effectiveDirectWalkSec != null && effectiveDirectWalkSec <= 600;

    LatLon? locateStop(String stopUid) {
      final s = graph.stops[stopUid];
      return s == null ? null : (lat: s.lat, lon: s.lon);
    }

    filtered = suppressShortWalkTransfers(
      filtered,
      directWalkSec: effectiveDirectWalkSec,
      origin: origCoord,
      destination: destCoord,
      locate: locateStop,
      requireWalkReduction: true,
    );
    final directWalkDominatesShort = effectiveDirectWalkMeters != null &&
        effectiveDirectWalkMeters <= cfg.shortWalkDominanceMeters &&
        !cfg.badWeather &&
        !(directOrigEnt?.hardSlope ?? false) &&
        !(directDestEnt?.hardSlope ?? false);
    if (directWalkDominatesShort && effectiveDirectWalkSec != null) {
      filtered = [
        for (final it in filtered)
          it.transitLegCount > 0 &&
                  it.totalTimeSec >
                      effectiveDirectWalkSec - cfg.shortWalkMinSavingsSec
              ? it.copyWith(tags: {...it.tags, ItineraryTag.shortWalkDominated})
              : it,
      ];
    }
    filtered = guardDetours(filtered, minKeep: cfg.maxResults, softDemote: true);
    if (cfg.enforceDominance) {
      filtered = applyPremiumFareRule(
        filtered,
        sameSide: sameSide,
        dominantTimeRatio: cfg.dominantTimeRatio,
        enableRelativeFareIsolation: true,
      );
    }
    filtered = demoteDisrupted(filtered);
    final dominatedFallbackCount = filtered
        .where(
          (it) =>
              it.effectiveTags.contains(ItineraryTag.higherFare) ||
              it.effectiveTags.contains(ItineraryTag.shortWalkDominated),
        )
        .length;
    prunedDominance +=
        math.max(0, beforeDomCount - filtered.length) + dominatedFallbackCount;

    // 6. Isolate higherFare / disrupted / shortWalkDominated into fallbackItineraries when
    // healthy non-isolated primary candidates exist (keeps T13/T14 fallback contracts clean).
    bool isIsolatedFallback(JourneyItinerary it) =>
        it.effectiveTags.contains(ItineraryTag.higherFare) ||
        it.effectiveTags.contains(ItineraryTag.disrupted) ||
        it.effectiveTags.contains(ItineraryTag.shortWalkDominated);

    final primaryCandidates =
        filtered.where((it) => !isIsolatedFallback(it)).toList();
    final fallbackPool = filtered.where(isIsolatedFallback).toList()
      ..sort(compareItineraries);

    JourneyItinerary attachFallbackWalkResults(JourneyItinerary it) {
      var modified = false;
      final newLegs = <JourneyLeg>[];
      for (final leg in it.legs) {
        if (leg is WalkLeg &&
            leg.walkResult == null &&
            !leg.isMtrInterchange &&
            leg.fromId != leg.toId) {
          final fromCoord = resolveEndpointCoord(leg.fromId);
          final toCoord = resolveEndpointCoord(leg.toId);
          if (fromCoord != null && toCoord != null) {
            final fromProf = walkPenalties[leg.fromId];
            final toProf = walkPenalties[leg.toId];
            final combined = WalkPenaltyProfile.combine(fromProf, toProf);
            final tags = <String>{};
            if (leg.distanceMeters >= 60.0 &&
                (combined.signalized > 0 || combined.zebra > 0)) {
              tags.add('traffic');
            }
            if (leg.distanceMeters >= 60.0 &&
                (combined.stairs > 0 ||
                    combined.footbridge > 0 ||
                    combined.subway > 0)) {
              tags.add('stairs');
            }
            if (leg.hardSlope || leg.slopeFactor >= 1.15) {
              tags.add('slope');
            }
            newLegs.add(
              leg.copyWith(
                walkResult: WalkResult(
                  distanceM: leg.distanceMeters.round(),
                  durationSec: leg.durationSec,
                  polyline: List<LatLng>.unmodifiable([fromCoord.$1, toCoord.$1]),
                  tags: tags,
                  source: WalkSource.haversine,
                  slopeFactor: leg.slopeFactor,
                  badWeatherApplied: leg.badWeatherApplied,
                ),
              ),
            );
            modified = true;
            continue;
          }
        }
        newLegs.add(leg);
      }
      return modified ? it.copyWith(legs: newLegs) : it;
    }

    final selected = selectItineraries(
      primaryCandidates.isNotEmpty ? primaryCandidates : filtered,
      minResults: cfg.minResults,
      maxResults: cfg.maxResults,
      directWalkFirst: shortWalkActive,
      fillToMax: true,
    ).map(attachFallbackWalkResults).toList(growable: false);

    final finalFallbacks = fallbackPool
        .take(cfg.maxResults)
        .map(attachFallbackWalkResults)
        .toList(growable: false);

    final extraHits = estimator is PedGraphWalkEstimator
        ? estimator.cacheHits + estimator.fallback.cacheHits
        : (estimator is HaversineWalkEstimator ? estimator.cacheHits : 0);
    final extraMisses = estimator is PedGraphWalkEstimator
        ? estimator.cacheMisses + estimator.fallback.cacheMisses
        : (estimator is HaversineWalkEstimator ? estimator.cacheMisses : 0);

    sw.stop();
    return RoutingResult(
      itineraries: selected,
      fallbackItineraries: finalFallbacks,
      isTruncated: truncation != null,
      truncation: truncation,
      stats: RoutingStats(
        elapsedMicros: sw.elapsedMicroseconds,
        expandedStates: expandedStates,
        prunedSchedule: prunedSchedule,
        prunedBacktrack: prunedBacktrack,
        prunedDominance: prunedDominance,
        walkCacheHits: walk.cacheHits + extraHits,
        walkCacheMisses: walk.cacheMisses + extraMisses,
        candidatesBeforePareto: evaluated.length,
      ),
    );
  }

  /// Cosine of angle between step `(from -> to)` and destination vector `(from -> closest dest entrance)`.
  /// Positive = moving toward destination, ~0 = perpendicular curve, negative = moving backwards.
  static double _directionCosineToAnchor(
    RoutingStop from,
    RoutingStop to,
    VenueAnchor dest,
  ) {
    var ent = dest.entrances.first;
    var bestD = double.infinity;
    for (final candidate in dest.entrances) {
      final d = haversineMeters(from.lat, from.lon, candidate.lat, candidate.lon);
      if (d < bestD) {
        bestD = d;
        ent = candidate;
      }
    }
    final cosLat = math.cos(from.lat * math.pi / 180.0);
    final vx = (to.lon - from.lon) * cosLat;
    final vy = to.lat - from.lat;
    final dx = (ent.lon - from.lon) * cosLat;
    final dy = ent.lat - from.lat;
    final vLen = math.sqrt(vx * vx + vy * vy);
    final dLen = math.sqrt(dx * dx + dy * dy);
    if (vLen < 1e-7 || dLen < 1e-7) return 1.0;
    return (vx * dx + vy * dy) / (vLen * dLen);
  }

  bool _shareStopGroup(String stopA, String stopB) {
    final gA = graph.groupsByStop[stopA];
    final gB = graph.groupsByStop[stopB];
    if (gA == null || gB == null) return false;
    for (final g in gA) {
      if (gB.contains(g)) return true;
    }
    return false;
  }

  void _insertBounded(
    Map<String, List<_SearchState>> buckets,
    _SearchState ns, {
    bool pruneDominated = true,
  }) {
    final list = buckets.putIfAbsent(ns.currentStopUid, () => []);
    if (!pruneDominated) {
      list.add(ns);
      return;
    }
    // True per-(stop, transitLegCount) Pareto dominance on (generalizedCostSec, fare, hasUnknownFare).
    // No arbitrary top-3 cap; unknown-fare states never falsely dominate known-fare states.
    for (final ex in list) {
      if (ex.transitLegCount != ns.transitLegCount) continue;
      final exDominates = ex.generalizedCostSec <= ns.generalizedCostSec &&
          ((!ex.hasUnknownFare && !ns.hasUnknownFare && ex.knownFareCents <= ns.knownFareCents) ||
              (!ex.hasUnknownFare && ns.hasUnknownFare) ||
              (ex.hasUnknownFare && ns.hasUnknownFare));
      if (exDominates) {
        return; // Dominated by existing label.
      }
    }
    list.removeWhere(
      (ex) =>
          ex.transitLegCount == ns.transitLegCount &&
          ns.generalizedCostSec <= ex.generalizedCostSec &&
          ((!ns.hasUnknownFare && !ex.hasUnknownFare && ns.knownFareCents <= ex.knownFareCents) ||
              (!ns.hasUnknownFare && ex.hasUnknownFare) ||
              (ns.hasUnknownFare && ex.hasUnknownFare)),
    );
    list.add(ns);
  }
}

/// MTR per-line cruising speeds (km/h) for segment ride-time estimation (PLAN-10).
const Map<String, double> kMtrLineSpeedKmh = {
  'AEL': 85.0,
  'TCL': 72.0,
  'TML': 64.0,
  'EAL': 62.0,
  'DRL': 55.0,
  'SIL': 52.0,
  'TKL': 50.0,
};

/// Computes estimated ride time in minutes for a single inter-stop hop (PLAN-10):
/// - Road hop: `hop >= 1800m` -> `55 km/h`; urban: `GMB` -> `25 km/h`,
///   route code starting `A` or `9` -> `28 km/h`, else `24 km/h`. Dwell: `0.35 min/stop`.
/// - MTR/AEL: per-line speed table (`AEL 85`, `TCL 72`, `TML 64`, `EAL 62`,
///   `DRL 55`, `SIL 52`, `TKL 50`, others `42 km/h`). Dwell: `0.65 min/stop`.
double segmentRideMinutes({
  required double hopMeters,
  required String mode,
  required String operatorCode,
  required String routeCode,
}) {
  final km = hopMeters / 1000.0;
  final m = mode.trim().toLowerCase();
  final op = operatorCode.trim().toUpperCase();
  final rc = routeCode.trim().toUpperCase();

  if (m == 'mtr' || m == 'ael' || op == 'MTR' || op == 'AEL') {
    final speedKmh = kMtrLineSpeedKmh[rc] ?? (op == 'AEL' ? 85.0 : 42.0);
    return (km / speedKmh) * 60.0 + 0.65;
  }

  final double speedKmh;
  if (hopMeters >= 1800.0) {
    speedKmh = 55.0;
  } else if (m == 'gmb' || op == 'GMB') {
    speedKmh = 25.0;
  } else if (rc.startsWith('A') || rc.startsWith('9')) {
    speedKmh = 28.0;
  } else {
    speedKmh = 24.0;
  }
  return (km / speedKmh) * 60.0 + 0.35;
}

/// Blends segment distance-based ride minutes with TD `JOURNEY_TIME` anchor:
/// `jtEst = jtMin * (0.65 * distanceShare + 0.35 * stopCountShare)`,
/// `ride = average(jtEst, distanceEst)`, clamped to `[3, jtMin]` minutes.
double blendJourneyTimeMinutes({
  required double distanceEstMin,
  required int journeyTimeMin,
  required double distanceShare,
  required double stopCountShare,
}) {
  final jt = journeyTimeMin.toDouble();
  final jtEst = jt * (0.65 * distanceShare + 0.35 * stopCountShare);
  final blended = 0.5 * (jtEst + distanceEstMin);
  final clampedLow = math.max(3.0, blended);
  return math.min(jt, clampedLow);
}


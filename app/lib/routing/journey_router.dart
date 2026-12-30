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

import 'bbi_engine.dart';
import 'routing_graph.dart';
import 'walk_penalty.dart';
import 'routing_models.dart';
import 'schedule_and_fare.dart';
import 'walk_model.dart';

class _SearchState {
  _SearchState({
    required this.currentStopUid,
    required this.elapsedSec,
    required this.totalWalkMeters,
    required this.totalWalkSec,
    required this.knownFareCents,
    required this.hasUnknownFare,
    required this.legs,
    required this.usedRoutes,
    required this.visitedStops,
    required this.lastRouteScheme,
    required this.transitLegCount,
    required this.bbiSuccessiveCount,
    required this.hasPremiumRoute,
    required this.minRemainingMeters,
  });

  final String currentStopUid;
  final int elapsedSec;
  final double totalWalkMeters;
  final int totalWalkSec;
  final int knownFareCents;
  final bool hasUnknownFare;
  final List<JourneyLeg> legs;
  final Set<String> usedRoutes;
  final Set<String> visitedStops;
  final String? lastRouteScheme;
  final int transitLegCount;
  final int bbiSuccessiveCount;
  final bool hasPremiumRoute;
  final double minRemainingMeters;
}

class JourneyRouter {
  JourneyRouter(
    this.graph, {
    this.defaultConfig = const RoutingConfig(),
    this.walkPenalties = const {},
    this.stopElevations = const {},
  });

  final RoutingGraph graph;
  final RoutingConfig defaultConfig;
  final Map<String, WalkPenaltyProfile> walkPenalties;
  final Map<String, double> stopElevations;

  static const int _maxStatesPerStopPerRound = 3;
  static const int _maxFrontierPerRound = 80;
  static const int _maxTransfersPerStop = 4;
  static const int _maxTotalExpandedPerRound = 800;

  RoutingResult plan(RoutingQuery query) {
    final sw = Stopwatch()..start();
    final cfg = query.config ?? defaultConfig;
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

    // Check whether query endpoints are likely on the same side of Victoria Harbour.
    final origRef = query.origin.entrances.first;
    final destRef = query.destination.entrances.first;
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
      for (final s in graph.stopsNear(ent.lat, ent.lon, 300.0)) {
        final elev = stopElevations[s.stopUid];
        if (elev == null) continue;
        final d = haversineMeters(ent.lat, ent.lon, s.lat, s.lon);
        if (d <= 300.0 && d < bestDist) {
          bestDist = d;
          bestElev = elev;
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

    final candidates = <JourneyItinerary>[];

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
      candidates.add(
        JourneyItinerary(
          legs: [leg],
          totalTimeSec: leg.durationSec,
          totalWalkMeters: leg.distanceMeters,
          totalWalkSec: leg.durationSec,
          transfers: 0,
          fareStatus: FareStatus.known,
          totalFareCents: 0,
          knownFareSubtotalCents: 0,
          signature: 'WALK:${directOrigEnt.id}->${directDestEnt.id}',
        ),
      );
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
      frontier.add(
        _SearchState(
          currentStopUid: stop.stopUid,
          elapsedSec: accessDurSec,
          totalWalkMeters: est.effectiveMeters,
          totalWalkSec: accessDurSec,
          knownFareCents: 0,
          hasUnknownFare: false,
          legs: [accessLeg],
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
    List<(RoutingStop, WalkLeg)> getTransfers(RoutingStop fromStop) {
      final cached = transferCache[fromStop.stopUid];
      if (cached != null) return cached;

      final byTarget = <String, (RoutingStop, WalkLeg)>{};
      void offer(RoutingStop target, WalkLeg leg) {
        if (target.stopUid == fromStop.stopUid) return;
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
      final rawCap = cfg.maxTransferWalkMeters / math.min(cfg.urbanDetourFactor, cfg.flatDetourFactor);
      final nearby = graph.nearbyTransferCandidates(fromStop, rawCap + 40.0, limit: 12);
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
      final capped = result.length > _maxTransfersPerStop
          ? result.sublist(0, _maxTransfersPerStop)
          : result;
      transferCache[fromStop.stopUid] = capped;
      return capped;
    }

    // 3. Round-based expansion up to cfg.maxLegs transit legs.
    const maxPlausibleSpeedMps = 85.0 / 3.6; // AEL cruise speed (admissible heuristic).
    var searchTruncated = false;
    double frontierHeuristicSec(_SearchState st) {
      final stop = graph.stops[st.currentStopUid];
      if (stop == null) return 0.0;
      return bestDistToDest(stop.lat, stop.lon) / maxPlausibleSpeedMps;
    }

    for (var round = 1; round <= cfg.maxLegs && frontier.isNotEmpty; round++) {
      final nextBuckets = <String, List<_SearchState>>{};
      var expandedThisRound = 0;

      // Precompute weighted A* f-score once per state instead of inside the sort comparator.
      final scoredFrontier = List<(double, _SearchState)>.generate(
        frontier.length,
        (i) {
          final st = frontier[i];
          return (st.elapsedSec + 2.0 * frontierHeuristicSec(st), st);
        },
        growable: false,
      );
      scoredFrontier.sort((a, b) {
        final c = a.$1.compareTo(b.$1);
        if (c != 0) return c;
        final ec = a.$2.elapsedSec.compareTo(b.$2.elapsedSec);
        if (ec != 0) return ec;
        return a.$2.currentStopUid.compareTo(b.$2.currentStopUid);
      });
      final frontierLimit = math.min(scoredFrontier.length, _maxFrontierPerRound);
      if (round == 1 && scoredFrontier.length > _maxFrontierPerRound) {
        // Reserve one Round-1 slot per distinct (operator, routeCode) by best f-score
        // so duplicate poles of nearer feeders cannot crowd out trunk routes (e.g. KMB:58M).
        final picked = <_SearchState>[];
        final pickedIdx = <int>{};
        final coveredRoutes = <String>{};
        for (var i = 0; i < scoredFrontier.length && picked.length < frontierLimit; i++) {
          final st = scoredFrontier[i].$2;
          final srvs = graph.routesByStop[st.currentStopUid];
          if (srvs == null || srvs.isEmpty) continue;
          var addsNew = false;
          for (final srv in srvs) {
            final rt = graph.routes[srv.routeUid];
            if (rt == null) continue;
            final rk = '${rt.operatorCode.toUpperCase()}:${rt.routeCode.toUpperCase()}';
            if (!coveredRoutes.contains(rk)) {
              addsNew = true;
              break;
            }
          }
          if (!addsNew) continue;
          for (final srv in srvs) {
            final rt = graph.routes[srv.routeUid];
            if (rt == null) continue;
            coveredRoutes.add('${rt.operatorCode.toUpperCase()}:${rt.routeCode.toUpperCase()}');
          }
          picked.add(st);
          pickedIdx.add(i);
        }
        for (var i = 0; i < scoredFrontier.length && picked.length < frontierLimit; i++) {
          if (pickedIdx.contains(i)) continue;
          picked.add(scoredFrontier[i].$2);
        }
        frontier = picked;
      } else {
        frontier = List<_SearchState>.generate(
          frontierLimit,
          (i) => scoredFrontier[i].$2,
          growable: false,
        );
      }

      for (final state in frontier) {
        if (expandedThisRound >= _maxTotalExpandedPerRound) {
          searchTruncated = true;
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

          final prevTransit = state.legs.whereType<TransitLeg>().isNotEmpty
              ? state.legs.whereType<TransitLeg>().last
              : null;

          for (final srv in servings) {
            if (state.usedRoutes.contains(srv.routeUid)) continue;
            final route = graph.routes[srv.routeUid];
            if (route == null) continue;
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

            // PLAN-12 Item 2: Reverse-direction access guard.
            // On Round 1, if another bound of the same (operator, route_code) is reachable
            // within access walk range and this bound's first hop heads away from destination,
            // skip boarding the wrong-direction stop.
            if (state.transitLegCount == 0) {
              final bounds = accessRouteBounds[routeKey];
              if (bounds != null && bounds.length > 1) {
                final nextIdx = routeStops.indexWhere((rs) => rs.seq > srv.seq);
                if (nextIdx >= 0) {
                  final nextStop = graph.stops[routeStops[nextIdx].stopUid];
                  if (nextStop != null) {
                    final firstCos =
                        _directionCosineToAnchor(fromStop, nextStop, query.destination);
                    if (firstCos < -0.15) {
                      prunedBacktrack++;
                      continue;
                    }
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

            // Estimate wait time = min(headway/2, maxWaitSec) and retain raw headwaySec.
            final freqs = graph.frequenciesByRoute[route.routeUid] ?? const [];
            final (waitSec, fromFreq, matchedHeadwaySec) = estimateWaitAndHeadway(
              frequencies: freqs,
              activeServices: activeSvcs,
              timeSec: boardTimeSec,
              config: cfg,
            );

            // Last-service safety margin check (>= 5m buffer before cutoff).
            final remLastSec = remainingSecondsUntilLastService(
              rows: flRows,
              timeSec: boardTimeSec,
              date: query.departureTime,
              isPublicHoliday: query.isPublicHoliday,
            );
            final nearLastService =
                remLastSec != null && remLastSec < cfg.lastServiceSafetyMarginSec;

            final isPeak = isWeekdayPeakHour(
              query.departureTime,
              isPublicHoliday: query.isPublicHoliday,
            );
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
            expandedThisRound++;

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
                fareStages: graph.fareStagesByRoute[route.routeUid] ?? const [],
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
                  // First/last gating per variant when published.
                  if (stdRow.firstTime != null && stdRow.lastTime != null) {
                    final fSec = parseServiceSeconds(stdRow.firstTime);
                    final lSec = parseServiceSeconds(stdRow.lastTime);
                    if (fSec != null && lSec != null) {
                      final inWindow = lSec >= fSec
                          ? (boardTimeSec >= fSec && boardTimeSec <= lSec)
                          : (boardTimeSec >= fSec || boardTimeSec <= lSec);
                      if (!inWindow) continue;
                    }
                  }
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
                      waitSec: waitSec,
                      inVehicleSec: math.max(30, vInVeh),
                      fareCents: vComputed.finalFareCents,
                      fareKnown: true,
                      adultFareCents: vComputed.adultFareCents,
                      fareSource: 'ferry_variant',
                      bbiAppliedCents: 0,
                      concessionApplied: vComputed.concessionApplied,
                      concessionExcluded: vComputed.concessionExcluded,
                      headwayEstimated: fromFreq,
                      headwaySec: matchedHeadwaySec,
                      peakCongestionSec: peakCongestion,
                      cautionBadges: badges,
                      disruptionWarnings: disEval.warnings,
                      disruptionDelaySec: disEval.delayPenaltySec,
                      isSuspended: disEval.isSuspended,
                      ferryVariantCode: vCode,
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

              for (final opt in legOptions) {
              final tLeg = opt.leg;
              final newLegs = <JourneyLeg>[...state.legs];
              if (xferWalk != null) newLegs.add(xferWalk);
              newLegs.add(tLeg);

              final newElapsed = state.elapsedSec + xferSec + waitSec + opt.inVehSec;
              final newWalkMeters = state.totalWalkMeters + xferDist;
              final newWalkSec = state.totalWalkSec + xferSec;
              final newKnownFare = state.knownFareCents + (opt.fareCents ?? 0);
              final newHasUnknown = state.hasUnknownFare || !opt.fareKnown;
              final newPremium = state.hasPremiumRoute || isPremium;

              expandedStates++;

              // Record finished candidate if target stop can egress to destination.
              final egress = egressByStop[targetStop.stopUid];
              if (egress != null) {
                final (destEnt, egressEst) = egress;
                final deepExitSec = walk.deepExitPenaltyForStop(targetStop);
                final egressDurSec = egressEst.durationSec + deepExitSec;
                final egressLeg = WalkLeg(
                  fromId: targetStop.stopUid,
                  toId: destEnt.id,
                  fromLabel: targetStop.nameEn.isNotEmpty ? targetStop.nameEn : targetStop.stopUid,
                  toLabel: destEnt.labelEn ?? query.destination.nameEn,
                  distanceMeters: egressEst.effectiveMeters,
                  durationSec: egressDurSec,
                  distanceSource: egressEst.distanceSource,
                  isCentroidFallback: query.destination.isCentroidFallback,
                  badWeatherApplied: egressEst.badWeatherApplied,
                  slopeFactor: egressEst.slopeFactor,
                  hardSlope: destEnt.hardSlope,
                );
                final finalLegs = <JourneyLeg>[...newLegs, egressLeg];
                final totalTime = newElapsed + egressLeg.durationSec;
                final totalWalkM = newWalkMeters + egressLeg.distanceMeters;
                final totalWalkS = newWalkSec + egressLeg.durationSec;
                final tLegs = finalLegs.whereType<TransitLeg>().toList(growable: false);
                final fareStatus = newHasUnknown
                    ? (newKnownFare > 0 ? FareStatus.partial : FareStatus.unknown)
                    : FareStatus.known;
                // Canonical dedup key collapses MTR trunk branches (EAL LMC/LOW, TKL POA/LHP)
                // and joint-op duplicates (KMB+CTB / LWB+CTB vs single-op) serving the exact
                // same boarding->alighting corridor segment.
                final sig = tLegs
                    .map((l) =>
                        '${l.mode}:${l.routeCode}:${l.ferryVariantCode ?? ''}:${l.fromStopUid}->${l.toStopUid}')
                    .join('|');
                candidates.add(
                  JourneyItinerary(
                    legs: finalLegs,
                    totalTimeSec: totalTime,
                    totalWalkMeters: totalWalkM,
                    totalWalkSec: totalWalkS,
                    transfers: math.max(0, tLegs.length - 1),
                    fareStatus: fareStatus,
                    fareProfile: query.fareProfile,
                    totalFareCents: newHasUnknown ? null : newKnownFare,
                    knownFareSubtotalCents: newKnownFare,
                    hasPremiumRoute: newPremium,
                    signature: sig,
                  ),
                );
              }

              // Queue for next round if below maxLegs (pruning backward transfer reversals).
              if (round < cfg.maxLegs) {
                final xferCos = _directionCosineToAnchor(fromStop, targetStop, query.destination);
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
                  totalWalkMeters: newWalkMeters,
                  totalWalkSec: newWalkSec,
                  knownFareCents: newKnownFare,
                  hasUnknownFare: newHasUnknown,
                  legs: newLegs,
                  usedRoutes: newRoutes,
                  visitedStops: newVisited,
                  lastRouteScheme: fare.bbiGroup ?? route.bbiSchemeId,
                  transitLegCount: state.transitLegCount + 1,
                  bbiSuccessiveCount: bbiAppliedThisLeg
                      ? state.bbiSuccessiveCount + 1
                      : 0,
                  hasPremiumRoute: newPremium,
                  minRemainingMeters: math.min(state.minRemainingMeters, distRem),
                );
                _insertBounded(nextBuckets, ns);
              }
              }
            }
          }
        }
      }

      frontier = nextBuckets.values.expand((e) => e).toList();
    }

    // 3b. Score every candidate with generalized ranking score (display `totalTimeSec` stays honest!).
    final isPeak = isWeekdayPeakHour(
      query.departureTime,
      isPublicHoliday: query.isPublicHoliday,
    );
    final directWalkDominatesShort = bestDirectWalk != null &&
        bestDirectWalk.effectiveMeters <= cfg.shortWalkDominanceMeters &&
        !cfg.badWeather &&
        !(directOrigEnt?.hardSlope ?? false) &&
        !(directDestEnt?.hardSlope ?? false);

    JourneyItinerary applyGeneralizedScoring(JourneyItinerary it) {
      final tLegs = it.transitLegs;
      if (tLegs.isEmpty) {
        return it.copyWith(generalizedCostSec: it.totalTimeSec);
      }
      var score = it.totalTimeSec;
      final badges = <String>{};
      final warnings = <String>{};
      var hasSuspended = false;

      for (var i = 0; i < tLegs.length; i++) {
        final leg = tLegs[i];
        badges.addAll(leg.cautionBadges);
        warnings.addAll(leg.disruptionWarnings);
        if (leg.isSuspended) hasSuspended = true;

        // PLAN-11 boarding & transfer inconvenience:
        // - First transit leg: 180s boarding inconvenience.
        // - Each transfer: boarding (180s) + transfer (same-system 180s / cross-mode 300s),
        //   capped at 360s combined so penalties never double-stack.
        if (i == 0) {
          score += cfg.boardingInconvenienceSec;
        } else {
          final prev = tLegs[i - 1];
          final sameSystem = prev.mode.toLowerCase() == leg.mode.toLowerCase() &&
              prev.operatorCode.toUpperCase() == leg.operatorCode.toUpperCase();
          final xferPenalty = sameSystem
              ? cfg.sameSystemTransferPenaltySec
              : cfg.crossModeTransferPenaltySec;
          score += math.min(
            cfg.maxBoardingPlusTransferPenaltySec,
            cfg.boardingInconvenienceSec + xferPenalty,
          );
        }

        // PLAN-11 short-ride penalty (along-route hop sum < 650m AND effective walk <= 9 min).
        // Long 1-stop highway hops incur 0 penalty by construction.
        final rideDistM = leg.rideDistanceMeters;
        if (rideDistM != null && rideDistM < cfg.shortRideDistanceMeters) {
          final bStop = graph.stops[leg.fromStopUid];
          final aStop = graph.stops[leg.toStopUid];
          if (bStop != null && aStop != null) {
            final estWalk = walk.estimate(
              fromId: bStop.stopUid,
              fromLat: bStop.lat,
              fromLon: bStop.lon,
              toId: aStop.stopUid,
              toLat: aStop.lat,
              toLon: aStop.lon,
              slopeFactor: cfg.slopeFactor,
            );
            if (estWalk.durationSec <= (cfg.shortRideMaxWalkMinutes * 60)) {
              score += cfg.shortRidePenaltySec;
              if (leg.fareKnown &&
                  leg.fareCents != null &&
                  leg.fareCents! >= cfg.shortRideHighFareCents) {
                score += cfg.shortRideHighFarePenaltySec;
              }
            }
          }
        }

        // Peak-hour road congestion (road modes only; weekday non-holiday peak).
        score += leg.peakCongestionSec;

        // Non-terminus boarding-full risk (GMB 19-seat & peak mid-route bus).
        if (leg.cautionBadges.contains('Full risk (GMB)')) {
          score += isPeak
              ? cfg.gmbFullRiskPeakPenaltySec
              : cfg.gmbFullRiskOffPeakPenaltySec;
        } else if (leg.cautionBadges.contains('Peak mid-route')) {
          score += cfg.busPeakMidRoutePenaltySec;
        }

        // Low-frequency transfer miss-risk.
        if (leg.cautionBadges.contains('Low-freq xfer risk')) {
          score += cfg.lowFreqTransferRiskPenaltySec;
        }

        // Near last-service safety margin (< 5m).
        if (leg.cautionBadges.contains('Near last service')) {
          score += cfg.nearLastServicePenaltySec;
        }

        // Pre-evaluated active disruption delay penalty (avoids message-string rematching/double-count).
        score += leg.disruptionDelaySec;
      }

      // PLAN-11 fare weight: +15s per HK$1 of total fare.
      if (it.fareStatus == FareStatus.known && it.totalFareCents != null) {
        score += ((it.totalFareCents! / 100.0) * cfg.fareWeightSecPerDollar).round();
      }

      // PLAN-12 Item 5a walk inconvenience weight (default 1.5x total walk; display time unchanged).
      if (it.totalWalkSec > 0 && cfg.walkScoreWeight != 1.0) {
        score += ((cfg.walkScoreWeight - 1.0) * it.totalWalkSec).round();
      }

      final directWalkDur = bestDirectWalk?.durationSec;
      final shortWalkDemoted = directWalkDominatesShort &&
          directWalkDur != null &&
          it.totalTimeSec > (directWalkDur - cfg.shortWalkMinSavingsSec);

      return it.copyWith(
        generalizedCostSec: score,
        cautionBadges: badges.toList(growable: false),
        disruptionWarnings: warnings.toList(growable: false),
        isDisruptionDemoted: hasSuspended,
        isShortWalkDominated: shortWalkDemoted,
      );
    }

    final scoredCandidates = candidates.map(applyGeneralizedScoring).toList();

    // 4. Deduplicate by signature (keep lowest generalized score / fastest).
    final bySig = <String, JourneyItinerary>{};
    for (final it in scoredCandidates) {
      final prev = bySig[it.signature];
      if (prev == null || _compareItineraries(it, prev) < 0) {
        bySig[it.signature] = it;
      }
    }
    var deduped = bySig.values.toList();

    // 5. Same-side / anti-overpriced-premium dominance & fallback isolation (no blanket hard ban).
    // Dominated AEL/cross-harbour/border itineraries are demoted to `isHigherFareFallback = true`
    // and kept isolated in `fallbackItineraries`, never mixed into primary Pareto.
    final fallbackItineraries = <JourneyItinerary>[];
    if (cfg.enforceDominance && deduped.length > 1) {
      final nonPremium = deduped
          .where((it) => !it.hasPremiumRoute && !it.isDisruptionDemoted)
          .toList();
      if (nonPremium.isNotEmpty) {
        final fastestNonPremium = nonPremium.map((i) => i.totalTimeSec).reduce(math.min);
        final cheapestNonPremium = nonPremium
            .where((i) => i.fareStatus == FareStatus.known && i.totalFareCents != null)
            .map((i) => i.totalFareCents!)
            .fold<int?>(null, (acc, v) => acc == null || v < acc ? v : acc);
        final kept = <JourneyItinerary>[];
        for (final it in deduped) {
          if (!it.hasPremiumRoute || it.isDisruptionDemoted) {
            kept.add(it);
            continue;
          }
          final usesCrossHarbour = it.transitLegs.any((l) => l.routeClass == RouteClass.crossHarbour);
          final strictlySameSideHarbour = sameSide && usesCrossHarbour;
          final nonPremiumCloseInTime = fastestNonPremium <= (it.totalTimeSec * cfg.dominantTimeRatio);
          final strictlyOverpriced = cheapestNonPremium != null &&
              it.totalFareCents != null &&
              it.totalFareCents! > cheapestNonPremium;
          if ((strictlySameSideHarbour && (nonPremiumCloseInTime || strictlyOverpriced)) ||
              (strictlyOverpriced && nonPremiumCloseInTime)) {
            prunedDominance++;
            fallbackItineraries.add(it.copyWith(isHigherFareFallback: true));
            continue;
          }
          kept.add(it);
        }
        deduped = kept;
      }
    }

    // 6. Primary Pareto frontier over (totalTimeSec, fare, transfers), unknown-fare safe,
    // ordered by generalized rankingScoreSec (display time remains honest).
    bool isFallback(JourneyItinerary it) =>
        it.isHigherFareFallback ||
        it.isWalkRadiusFallback ||
        it.isDisruptionDemoted ||
        it.isShortWalkDominated;

    final primaryPool = deduped.where((it) => !isFallback(it)).toList();
    fallbackItineraries.addAll(deduped.where(isFallback));
    final pareto = <JourneyItinerary>[];
    final dominatedPrimary = <JourneyItinerary>[];
    primaryPool.sort(_compareItineraries);
    for (final cand in primaryPool) {
      final dominated = pareto.any((existing) => _dominates(existing, cand));
      if (!dominated) {
        pareto.add(cand);
      } else {
        dominatedPrimary.add(cand);
      }
    }
    pareto.sort(_compareItineraries);
    dominatedPrimary.sort(_compareItineraries);
    fallbackItineraries.sort(_compareItineraries);

    // PLAN-11 fallback pool cleanup:
    // 1. Dedupe by route sequence (ignoring alight-stop-only differences, keeping ferry variant).
    final fbBySeq = <String, JourneyItinerary>{};
    for (final fb in fallbackItineraries) {
      final seqSig = _routeSequenceSignature(fb);
      final prev = fbBySeq[seqSig];
      if (prev == null || _compareItineraries(fb, prev) < 0) {
        fbBySeq[seqSig] = fb;
      }
    }
    var cleanedFallbacks = fbBySeq.values.toList()..sort(_compareItineraries);

    // 2. Drop fallback itineraries costing > 2.0x best primary fare AND not faster than best primary.
    //    If dropping would empty the pool, keep the cheapest one.
    if (pareto.isNotEmpty && cleanedFallbacks.isNotEmpty) {
      final bestPrimaryFare = pareto
          .where((it) => it.fareStatus == FareStatus.known && it.totalFareCents != null)
          .map((it) => it.totalFareCents!)
          .fold<int?>(null, (acc, v) => acc == null || v < acc ? v : acc);
      final bestPrimaryTime = pareto.map((it) => it.totalTimeSec).reduce(math.min);
      if (bestPrimaryFare != null) {
        final filtered = cleanedFallbacks.where((it) {
          final isTooExpensive = it.fareStatus == FareStatus.known &&
              it.totalFareCents != null &&
              it.totalFareCents! > bestPrimaryFare * 2;
          final isNotFaster = it.totalTimeSec >= bestPrimaryTime;
          return !(isTooExpensive && isNotFaster);
        }).toList();
        if (filtered.isNotEmpty) {
          cleanedFallbacks = filtered;
        } else {
          cleanedFallbacks.sort((a, b) {
            final af = a.totalFareCents ?? (1 << 30);
            final bf = b.totalFareCents ?? (1 << 30);
            final fc = af.compareTo(bf);
            if (fc != 0) return fc;
            return _compareItineraries(a, b);
          });
          cleanedFallbacks = [cleanedFallbacks.first];
        }
      }
    }

    final top = <JourneyItinerary>[];
    final seenSigs = <String>{};
    final seenRouteSeqs = <String>{};
    final firstTransitCounts = <String, int>{};

    void addWithDiversity(
      List<JourneyItinerary> pool, {
      required int limit,
      bool dedupeByRouteSeq = false,
      bool enforceFirstTransitCap = true,
    }) {
      for (final cand in pool) {
        if (top.length >= limit) break;
        final sig = _itineraryLegSignature(cand);
        final seqSig = _routeSequenceSignature(cand);
        if (dedupeByRouteSeq && seenRouteSeqs.contains(seqSig)) continue;
        if (!seenSigs.contains(sig)) {
          final firstKey = _firstTransitKey(cand);
          final cnt = firstKey == null ? 0 : (firstTransitCounts[firstKey] ?? 0);
          if (enforceFirstTransitCap && firstKey != null && cnt >= 2) continue;
          seenSigs.add(sig);
          seenRouteSeqs.add(seqSig);
          if (firstKey != null) {
            firstTransitCounts[firstKey] = cnt + 1;
          }
          top.add(cand);
        }
      }
    }

    // 1. Pareto frontier first, up to maxResults (10).
    addWithDiversity(pareto, limit: cfg.maxResults, dedupeByRouteSeq: true);
    // 2. Backfill from dominated primary candidates ONLY until minResults (5),
    //    deduped by route sequence so alight-stop variants cannot fill min-5.
    if (top.length < cfg.minResults) {
      addWithDiversity(
        dominatedPrimary,
        limit: cfg.minResults,
        dedupeByRouteSeq: true,
      );
    }
    // 3. Backfill from non-excluded fallback pool if still < minResults (5);
    // keep dominated isHigherFareFallback (T13), isDisruptionDemoted (T14), and
    // isShortWalkDominated (T14) routes isolated in `fallbackItineraries`
    // whenever primary recommendations already exist.
    if (top.length < cfg.minResults) {
      final eligibleFallback = top.isEmpty
          ? cleanedFallbacks
          : cleanedFallbacks
              .where(
                (it) =>
                    !it.isHigherFareFallback &&
                    !it.isDisruptionDemoted &&
                    !it.isShortWalkDominated,
              )
              .toList(growable: false);
      addWithDiversity(
        eligibleFallback,
        limit: cfg.minResults,
        dedupeByRouteSeq: true,
      );
    }
    // 4. If still < minResults (5) solely due to the per-first-route diversity cap
    //    (e.g. only 2 feeder routes reach an interchange corridor), allow additional
    //    distinct route sequences from primary pools before leaving the list short.
    if (top.length < cfg.minResults) {
      addWithDiversity(
        pareto,
        limit: cfg.minResults,
        dedupeByRouteSeq: true,
        enforceFirstTransitCap: false,
      );
      if (top.length < cfg.minResults) {
        addWithDiversity(
          dominatedPrimary,
          limit: cfg.minResults,
          dedupeByRouteSeq: true,
          enforceFirstTransitCap: false,
        );
      }
    }

    // PLAN-12-FIX1 Item 2: Ensure final display order matches rankingScoreSec monotonically
    // (backfill from dominatedPrimary / eligibleFallback must not stay out of score order).
    top.sort(_compareItineraries);

    sw.stop();
    return RoutingResult(
      itineraries: top,
      fallbackItineraries: cleanedFallbacks.take(cfg.maxResults).toList(growable: false),
      isTruncated: searchTruncated,
      stats: RoutingStats(
        elapsedMicros: sw.elapsedMicroseconds,
        expandedStates: expandedStates,
        prunedSchedule: prunedSchedule,
        prunedBacktrack: prunedBacktrack,
        prunedDominance: prunedDominance,
        walkCacheHits: walk.cacheHits,
        walkCacheMisses: walk.cacheMisses,
        candidatesBeforePareto: deduped.length,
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
    final ent = dest.entrances.first;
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

  void _insertBounded(Map<String, List<_SearchState>> buckets, _SearchState ns) {
    final list = buckets.putIfAbsent(ns.currentStopUid, () => []);
    // True per-(stop, legCount) Pareto dominance on (elapsedSec, fare), unknown-fare safe.
    for (final ex in list) {
      if (ex.transitLegCount != ns.transitLegCount) continue;
      if (ex.elapsedSec <= ns.elapsedSec &&
          ex.hasUnknownFare == ns.hasUnknownFare &&
          ex.knownFareCents <= ns.knownFareCents) {
        return; // Dominated by existing state.
      }
    }
    list.removeWhere(
      (ex) =>
          ex.transitLegCount == ns.transitLegCount &&
          ns.elapsedSec <= ex.elapsedSec &&
          ns.hasUnknownFare == ex.hasUnknownFare &&
          ns.knownFareCents <= ex.knownFareCents,
    );
    list.add(ns);
    if (list.length > _maxStatesPerStopPerRound) {
      list.sort((a, b) {
        final c = a.elapsedSec.compareTo(b.elapsedSec);
        if (c != 0) return c;
        final fc = a.knownFareCents.compareTo(b.knownFareCents);
        if (fc != 0) return fc;
        return a.transitLegCount.compareTo(b.transitLegCount);
      });
      list.removeRange(_maxStatesPerStopPerRound, list.length);
    }
  }

  /// Strict Pareto dominance with unknown-fare safety:
  /// - Unknown fare NEVER coerces to 0.
  /// - An unknown-fare itinerary cannot dominate a known-fare itinerary on fare alone.
  /// - A known-fare itinerary dominates an unknown-fare itinerary only if time & transfers <=.
  static bool _dominates(JourneyItinerary a, JourneyItinerary b) {
    if (a.totalTimeSec > b.totalTimeSec) return false;
    if (a.transfers > b.transfers) return false;

    final aKnown = a.fareStatus == FareStatus.known && a.totalFareCents != null;
    final bKnown = b.fareStatus == FareStatus.known && b.totalFareCents != null;

    if (aKnown && bKnown) {
      if (a.totalFareCents! > b.totalFareCents!) return false;
      final strictlyBetter = a.totalTimeSec < b.totalTimeSec ||
          a.totalFareCents! < b.totalFareCents! ||
          a.transfers < b.transfers;
      return strictlyBetter;
    }
    if (aKnown && !bKnown) {
      return a.totalTimeSec <= b.totalTimeSec && a.transfers <= b.transfers;
    }
    if (!aKnown && bKnown) {
      return false; // Unknown fare must NEVER falsely dominate a known-fare route.
    }
    // Both unknown: compare time & transfers only.
    return a.totalTimeSec < b.totalTimeSec || a.transfers < b.transfers;
  }

  static int _compareItineraries(JourneyItinerary a, JourneyItinerary b) {
    final s = a.rankingScoreSec.compareTo(b.rankingScoreSec);
    if (s != 0) return s;
    final t = a.totalTimeSec.compareTo(b.totalTimeSec);
    if (t != 0) return t;
    final x = a.transfers.compareTo(b.transfers);
    if (x != 0) return x;
    final w = a.totalWalkMeters.compareTo(b.totalWalkMeters);
    if (w != 0) return w;
    final aFare = a.totalFareCents ?? (1 << 30);
    final bFare = b.totalFareCents ?? (1 << 30);
    final f = aFare.compareTo(bFare);
    if (f != 0) return f;
    return a.signature.compareTo(b.signature);
  }

  static String _itineraryLegSignature(JourneyItinerary it) {
    final legs = it.transitLegs;
    if (legs.isEmpty) return it.signature;
    return legs
        .map(
          (l) =>
              '${l.operatorCode.toUpperCase()}:${l.routeCode.toUpperCase()}:${l.bound.toUpperCase()}:${l.fromStopUid}>${l.toStopUid}'
              '${l.ferryVariantCode != null && l.ferryVariantCode!.isNotEmpty ? '#${l.ferryVariantCode!.toUpperCase()}' : ''}',
        )
        .join('|');
  }

  /// Route-sequence dedupe key ignoring board/alight stop differences while
  /// preserving ferry variant codes (PLAN-11 fallback & min-5 backfill).
  static String _routeSequenceSignature(JourneyItinerary it) {
    final legs = it.transitLegs;
    if (legs.isEmpty) return it.signature;
    return legs
        .map(
          (l) =>
              '${l.operatorCode.toUpperCase()}:${l.routeCode.toUpperCase()}:${l.bound.toUpperCase()}'
              '${l.ferryVariantCode != null && l.ferryVariantCode!.isNotEmpty ? '#${l.ferryVariantCode!.toUpperCase()}' : ''}',
        )
        .join('|');
  }

  static String? _firstTransitKey(JourneyItinerary it) {
    final legs = it.transitLegs;
    if (legs.isEmpty) return null;
    final first = legs.first;
    return '${first.operatorCode.toUpperCase()}:${first.routeCode.toUpperCase()}:${first.bound.toUpperCase()}';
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


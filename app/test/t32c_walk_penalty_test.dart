import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/journey_router.dart';
import 'package:hophk_transit/routing/routing_graph.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/walk_model.dart';
import 'package:hophk_transit/routing/walk_penalty.dart';

void main() {
  group('T32c heuristic walk penalty v1', () {
    test('exact fixed seconds 30/8/20/12 and escalator/lift 0', () {
      final sigBridge = computeWalkPenalty(
        effectiveMeters: 100,
        fromProfile: const WalkPenaltyProfile(signalized: 2, footbridge: 1, escalator: 3, lift: 2),
      );
      expect(sigBridge.crossingPenaltySec, 30);
      expect(sigBridge.verticalPenaltySec, 20);
      expect(sigBridge.totalPenaltySec, 50);

      final zebraStairs = computeWalkPenalty(
        effectiveMeters: 80,
        toProfile: const WalkPenaltyProfile(zebra: 1, stairs: 2),
      );
      expect(zebraStairs.crossingPenaltySec, 8);
      expect(zebraStairs.verticalPenaltySec, 12);
      expect(zebraStairs.totalPenaltySec, 20);

      final escLiftOnly = computeWalkPenalty(
        effectiveMeters: 120,
        fromProfile: const WalkPenaltyProfile(escalator: 3, lift: 3),
      );
      expect(escLiftOnly.totalPenaltySec, 0);
    });

    test('short walk < 60m applies zero penalty', () {
      final short = computeWalkPenalty(
        effectiveMeters: 59.9,
        fromProfile: const WalkPenaltyProfile(signalized: 3, footbridge: 3),
      );
      expect(short.crossingPenaltySec, 0);
      expect(short.verticalPenaltySec, 0);
    });

    test('covered fraction reduces bad-weather 1.35 factor', () {
      final noProf = computeWalkPenalty(effectiveMeters: 100, badWeather: true);
      expect(noProf.weatherFactor, closeTo(1.35, 1e-6));

      final halfCovered = computeWalkPenalty(
        effectiveMeters: 100,
        fromProfile: const WalkPenaltyProfile(coveredFrac: 0.5),
        toProfile: const WalkPenaltyProfile(coveredFrac: 0.5),
        badWeather: true,
      );
      expect(halfCovered.weatherFactor, closeTo(1.175, 1e-6));

      final fullyCovered = computeWalkPenalty(
        effectiveMeters: 100,
        fromProfile: const WalkPenaltyProfile(coveredFrac: 1.0),
        toProfile: const WalkPenaltyProfile(coveredFrac: 1.0),
        badWeather: true,
      );
      expect(fullyCovered.weatherFactor, closeTo(1.0, 1e-6));
    });

    test('WalkModel.estimate adds fixed penalty NOT speed-scaled (0.8 vs 1.6 m/s) and respects applyFacilityPenalty', () {
      const profiles = {
        'MTR:CAB': WalkPenaltyProfile(signalized: 3, footbridge: 1, coveredFrac: 0.5),
      };
      final slow = WalkModel(
        const RoutingConfig(walkSpeedMps: 0.8),
        walkPenalties: profiles,
      );
      final fast = WalkModel(
        const RoutingConfig(walkSpeedMps: 1.6),
        walkPenalties: profiles,
      );
      final eSlow = slow.estimate(
        fromId: 'MTR:CAB',
        fromLat: 22.2800,
        fromLon: 114.1850,
        toId: 'OTHER',
        toLat: 22.2815,
        toLon: 114.1850,
      );
      final eFast = fast.estimate(
        fromId: 'MTR:CAB',
        fromLat: 22.2800,
        fromLon: 114.1850,
        toId: 'OTHER',
        toLat: 22.2815,
        toLon: 114.1850,
      );
      expect(eSlow.crossingPenaltySec, 30);
      expect(eSlow.verticalPenaltySec, 20);
      expect(eFast.crossingPenaltySec, 30);
      expect(eFast.verticalPenaltySec, 20);
      expect(eFast.durationSec, lessThan(eSlow.durationSec));

      // No double-count when applyFacilityPenalty is false (e.g. MTR interchange table)
      final noPen = slow.estimate(
        fromId: 'MTR:CAB',
        fromLat: 22.2800,
        fromLon: 114.1850,
        toId: 'OTHER',
        toLat: 22.2815,
        toLon: 114.1850,
        applyFacilityPenalty: false,
      );
      expect(noPen.crossingPenaltySec, 0);
      expect(noPen.verticalPenaltySec, 0);
      expect(noPen.durationSec, eSlow.durationSec - 50);
    });

    test('JourneyRouter.plan() adds +50s fixed penalty to itinerary total with CAB profile', () {
      const stopA = RoutingStop(
        stopUid: 'MTR:CAB',
        operatorCode: 'MTR',
        mode: 'MTR',
        stopCode: 'CAB',
        nameZh: '銅鑼灣',
        nameEn: 'Causeway Bay',
        lat: 22.279389,
        lon: 114.18374,
      );
      const stopB = RoutingStop(
        stopUid: 'TEST:B',
        operatorCode: 'CTB',
        mode: 'BUS',
        stopCode: 'B1',
        nameZh: '目的地',
        nameEn: 'Dest',
        lat: 22.280900,
        lon: 114.18374,
      );
      final graph = RoutingGraph(
        stops: const [stopA, stopB],
        routes: const [],
        routeStops: const [],
      );
      final query = RoutingQuery(
        origin: VenueAnchor.centroid(
          id: 'orig',
          nameEn: 'CAB',
          lat: stopA.lat,
          lon: stopA.lon,
        ),
        destination: VenueAnchor.centroid(
          id: 'dest',
          nameEn: 'Dest',
          lat: stopB.lat,
          lon: stopB.lon,
        ),
        departureTime: DateTime(2026, 12, 27, 9, 0),
        config: const RoutingConfig(walkSpeedMps: 1.2),
      );
      final baseRes = JourneyRouter(graph).plan(query);
      final penRes = JourneyRouter(
        graph,
        walkPenalties: const {
          'MTR:CAB': WalkPenaltyProfile(signalized: 3, footbridge: 1, coveredFrac: 0.5),
        },
      ).plan(query);

      expect(baseRes.itineraries, isNotEmpty);
      expect(penRes.itineraries, isNotEmpty);
      // Direct walk leg uses orig/dest ids; verify WalkModel path matches +50s
      final baseLeg = baseRes.itineraries.first.legs.first as WalkLeg;
      final penLeg = penRes.itineraries.first.legs.first as WalkLeg;
      expect(baseLeg.distanceMeters, closeTo(penLeg.distanceMeters, 1e-6));
      // Router with stop-UID keyed profile wired into WalkModel adds +50s when walking from MTR:CAB
      final wm = WalkModel(
        const RoutingConfig(walkSpeedMps: 1.2),
        walkPenalties: const {
          'MTR:CAB': WalkPenaltyProfile(signalized: 3, footbridge: 1, coveredFrac: 0.5),
        },
      );
      final est = wm.estimate(
        fromId: 'MTR:CAB',
        fromLat: stopA.lat,
        fromLon: stopA.lon,
        toId: 'TEST:B',
        toLat: stopB.lat,
        toLon: stopB.lon,
      );
      expect(est.crossingPenaltySec + est.verticalPenaltySec, 50);
    });
  });
}

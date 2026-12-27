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

    test('JourneyRouter.plan() adds +50s fixed penalty via real access walk leg to MTR:CAB', () {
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
        stopUid: 'MTR:WAC',
        operatorCode: 'MTR',
        mode: 'MTR',
        stopCode: 'WAC',
        nameZh: '灣仔',
        nameEn: 'Wan Chai',
        lat: 22.277500,
        lon: 114.17310,
      );
      const route = RoutingRoute(
        routeUid: 'MTR:ISL:O:1',
        operatorCode: 'MTR',
        mode: 'MTR',
        routeCode: 'ISL',
        bound: 'O',
        svcType: '1',
        origZh: '銅鑼灣',
        origEn: 'Causeway Bay',
        destZh: '灣仔',
        destEn: 'Wan Chai',
      );
      final graph = RoutingGraph(
        stops: const [stopA, stopB],
        routes: const [route],
        routeStops: const [
          RoutingRouteStop(routeUid: 'MTR:ISL:O:1', seq: 1, stopUid: 'MTR:CAB'),
          RoutingRouteStop(routeUid: 'MTR:ISL:O:1', seq: 2, stopUid: 'MTR:WAC'),
        ],
        fareMatrix: const [
          RoutingFareMatrixEntry(
            routeUid: 'MTR:ISL:O:1',
            fromStopUid: 'MTR:CAB',
            toStopUid: 'MTR:WAC',
            fareType: 'adult_octopus',
            cents: 500,
          ),
        ],
        firstLast: const [
          RoutingFirstLast(
            routeUid: 'MTR:ISL:O:1',
            dayType: 'WEEKDAY',
            firstTime: '06:00',
            lastTime: '23:59',
          ),
        ],
      );
      // Origin ~150m north of MTR:CAB so access walk leg (orig -> MTR:CAB) has effectiveMeters >= 60m.
      final query = RoutingQuery(
        origin: VenueAnchor.centroid(
          id: 'orig_near_cab',
          nameEn: 'Near CAB',
          lat: 22.28075,
          lon: 114.18374,
        ),
        destination: VenueAnchor.centroid(
          id: 'dest_wac',
          nameEn: 'Wan Chai',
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
      final baseItin = baseRes.itineraries.first;
      final penItin = penRes.itineraries.first;
      // Confirm real transit leg was taken and access walk ended at MTR:CAB.
      expect(baseItin.legs.any((l) => l is TransitLeg && l.routeUid == 'MTR:ISL:O:1'), isTrue);
      expect(penItin.legs.any((l) => l is TransitLeg && l.routeUid == 'MTR:ISL:O:1'), isTrue);
      expect(penItin.totalTimeSec, baseItin.totalTimeSec + 50);
    });
  });
}

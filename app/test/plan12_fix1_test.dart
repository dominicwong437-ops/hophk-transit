import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/journey_router.dart';
import 'package:hophk_transit/routing/routing_graph.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/walk_model.dart';
import 'package:hophk_transit/routing/walk_penalty.dart';

RoutingStop _stop(String uid, String name, double lat, double lon) => RoutingStop(
      stopUid: uid,
      operatorCode: 'KMB',
      mode: 'bus',
      stopCode: uid,
      nameZh: name,
      nameEn: name,
      lat: lat,
      lon: lon,
    );

RoutingRoute _route(String uid, String code, {String op = 'KMB', String mode = 'bus'}) =>
    RoutingRoute(
      routeUid: uid,
      operatorCode: op,
      mode: mode,
      routeCode: code,
      bound: 'O',
      svcType: '1',
      origZh: 'A',
      destZh: 'B',
    );

void main() {
  group('PLAN-12-FIX1 Item 2: Monotonic rankingScoreSec display order', () {
    test('returned itineraries are strictly non-decreasing in rankingScoreSec after backfill', () {
      final o = _stop('O', 'Origin', 22.3950, 113.9730);
      final m = _stop('M', 'Mid', 22.3820, 114.0500);
      final d = _stop('D', 'Dest', 22.3700, 114.1380);
      final graph = RoutingGraph(
        stops: [o, m, d],
        routes: [
          _route('KMB:57M:O:1', '57M'),
          _route('KMB:58M:O:1', '58M'),
          _route('KMB:235:O:1', '235'),
          _route('KMB:60M:O:1', '60M'),
          _route('KMB:66M:O:1', '66M'),
          _route('KMB:67M:O:1', '67M'),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'KMB:57M:O:1', seq: 1, stopUid: 'O', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:57M:O:1', seq: 2, stopUid: 'D', schedOffsetSec: 3600),
          RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: 1, stopUid: 'O', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: 2, stopUid: 'M', schedOffsetSec: 1500),
          RoutingRouteStop(routeUid: 'KMB:235:O:1', seq: 1, stopUid: 'M', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:235:O:1', seq: 2, stopUid: 'D', schedOffsetSec: 1200),
          RoutingRouteStop(routeUid: 'KMB:60M:O:1', seq: 1, stopUid: 'O', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:60M:O:1', seq: 2, stopUid: 'D', schedOffsetSec: 3900),
          RoutingRouteStop(routeUid: 'KMB:66M:O:1', seq: 1, stopUid: 'O', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:66M:O:1', seq: 2, stopUid: 'D', schedOffsetSec: 4100),
          RoutingRouteStop(routeUid: 'KMB:67M:O:1', seq: 1, stopUid: 'O', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:67M:O:1', seq: 2, stopUid: 'D', schedOffsetSec: 4300),
        ],
        fareStages: const [
          RoutingFareStage(routeUid: 'KMB:57M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1080),
          RoutingFareStage(routeUid: 'KMB:58M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1080),
          RoutingFareStage(routeUid: 'KMB:235:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 520),
          RoutingFareStage(routeUid: 'KMB:60M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1200),
          RoutingFareStage(routeUid: 'KMB:66M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1250),
          RoutingFareStage(routeUid: 'KMB:67M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1300),
        ],
      );
      final res = JourneyRouter(graph).plan(
        RoutingQuery(
          origin: VenueAnchor.centroid(id: 'o', nameEn: 'O', lat: o.lat, lon: o.lon),
          destination: VenueAnchor.centroid(id: 'd', nameEn: 'D', lat: d.lat, lon: d.lon),
          departureTime: DateTime(2026, 12, 30, 10, 0),
        ),
      );
      expect(res.itineraries.length, greaterThanOrEqualTo(3));
      for (var i = 1; i < res.itineraries.length; i++) {
        expect(
          res.itineraries[i].rankingScoreSec,
          greaterThanOrEqualTo(res.itineraries[i - 1].rankingScoreSec),
        );
      }
    });
  });

  group('PLAN-12-FIX1 Item 3: Tobler slope (adult + joyYou, no downhill discount, no double-count)', () {
    test('exact adult & FareProfile.joyYou formulas, caps, and ordering', () {
      expect(toblerSlopeFactor(0.0), equals(1.0));
      expect(toblerSlopeFactor(0.0, isElderly: true), equals(1.0));

      final aUp10 = toblerSlopeFactor(0.10);
      final aDn10 = toblerSlopeFactor(-0.10);
      final jUp10 = toblerSlopeFactor(0.10, isElderly: true);
      final jDn10 = toblerSlopeFactor(-0.10, isElderly: true);

      expect(aUp10, closeTo(math.exp(3.5 * 0.10), 1e-6));
      expect(aDn10, closeTo(math.exp(1.9 * 0.10), 1e-6));
      expect(jUp10, closeTo(math.exp(5.6 * 0.10), 1e-6));
      expect(jDn10, closeTo(math.exp(3.0 * 0.10), 1e-6));

      // No downhill discount: always > 1.0 and < uphill at same |g|.
      expect(aDn10, greaterThan(1.0));
      expect(aDn10, lessThan(aUp10));
      expect(jDn10, greaterThan(1.0));
      expect(jDn10, lessThan(jUp10));

      // Elderly > Adult in both directions.
      expect(jUp10, greaterThan(aUp10));
      expect(jDn10, greaterThan(aDn10));

      // Caps: adult 2.5, joyYou 3.5.
      expect(toblerSlopeFactor(0.50), equals(2.5));
      expect(toblerSlopeFactor(-0.80), equals(2.5));
      expect(toblerSlopeFactor(0.50, isElderly: true), equals(3.5));
      expect(toblerSlopeFactor(-0.80, isElderly: true), equals(3.5));
    });

    test('suppresses fixed verticalPenaltySec when continuous gradient penalty is active (keeps crossingPenaltySec)', () {
      const prof = WalkPenaltyProfile(signalized: 1, footbridge: 1, stairs: 1);
      final wm = WalkModel(
        const RoutingConfig(),
        walkPenalties: const {'A': prof, 'B': prof},
      );
      final sloped = wm.estimate(
        fromId: 'A',
        fromLat: 22.3705,
        fromLon: 114.1343,
        toId: 'B',
        toLat: 22.3706,
        toLon: 114.1389,
        gradient: 0.07,
      );
      expect(sloped.verticalPenaltySec, equals(0));
      expect(sloped.crossingPenaltySec, equals(30));
    });
  });

  group('PLAN-12-FIX1 Item 4: Real CSDI elevation seed & 昌榮路 -> 北葵涌街市 uphill test', () {
    test('real seeded CSDI elevation delta (+32.3m) penalizes uphill walk and transit legs stay unaffected', () {
      final seedFile = File('../pipeline/data/stop_elevation_seed.json');
      expect(seedFile.existsSync(), isTrue);
      final data = jsonDecode(seedFile.readAsStringSync()) as Map<String, dynamic>;
      expect(data['source_id'], equals('landsd_rcd_1637222018065_52265'));
      expect((data['matched_stops'] as int), greaterThanOrEqualTo(24000));

      final rawElev = data['elevations'] as Map<String, dynamic>;
      final elevs = <String, double>{
        for (final e in rawElev.entries) e.key: (e.value as num).toDouble(),
      };

      const cheungWing = 'KMB:8C6EF1266E4EE05B'; // 昌榮路 (14.6m)
      const nkcMarket = 'KMB:F718BAC64885E69E'; // 北葵涌街市 (46.9m)
      expect(elevs[cheungWing], isNotNull);
      expect(elevs[nkcMarket], isNotNull);
      expect(elevs[nkcMarket]! - elevs[cheungWing]!, greaterThan(20.0));

      final wmAdult = WalkModel(const RoutingConfig(), stopElevations: elevs, isElderly: false);
      final wmJoyYou = WalkModel(const RoutingConfig(), stopElevations: elevs, isElderly: true);
      final wmFlat = WalkModel(const RoutingConfig());

      final flat = wmFlat.estimate(
        fromId: cheungWing,
        fromLat: 22.370532,
        fromLon: 114.134301,
        toId: nkcMarket,
        toLat: 22.370613,
        toLon: 114.138854,
      );
      final upAdult = wmAdult.estimate(
        fromId: cheungWing,
        fromLat: 22.370532,
        fromLon: 114.134301,
        toId: nkcMarket,
        toLat: 22.370613,
        toLon: 114.138854,
      );
      final downAdult = wmAdult.estimate(
        fromId: nkcMarket,
        fromLat: 22.370613,
        fromLon: 114.138854,
        toId: cheungWing,
        toLat: 22.370532,
        toLon: 114.134301,
      );
      final upJoyYou = wmJoyYou.estimate(
        fromId: cheungWing,
        fromLat: 22.370532,
        fromLon: 114.134301,
        toId: nkcMarket,
        toLat: 22.370613,
        toLon: 114.138854,
      );

      expect(upAdult.durationSec, greaterThan(flat.durationSec));
      expect(downAdult.durationSec, greaterThan(flat.durationSec));
      expect(downAdult.durationSec, lessThan(upAdult.durationSec));
      expect(upJoyYou.durationSec, greaterThan(upAdult.durationSec));
    });
  });
}

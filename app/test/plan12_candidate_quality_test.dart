import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/journey_router.dart';
import 'package:hophk_transit/routing/routing_graph.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/walk_model.dart';

RoutingStop _stop(
  String uid,
  String nameEn,
  double lat,
  double lon, {
  String operatorCode = 'KMB',
  String mode = 'bus',
}) {
  return RoutingStop(
    stopUid: uid,
    operatorCode: operatorCode,
    mode: mode,
    stopCode: uid,
    nameZh: nameEn,
    nameEn: nameEn,
    lat: lat,
    lon: lon,
  );
}

RoutingRoute _route(
  String uid,
  String op,
  String code, {
  String mode = 'bus',
  String bound = 'O',
  String orig = 'A',
  String dest = 'B',
}) {
  return RoutingRoute(
    routeUid: uid,
    operatorCode: op,
    mode: mode,
    routeCode: code,
    bound: bound,
    svcType: '1',
    origZh: orig,
    destZh: dest,
  );
}

RoutingQuery _query(RoutingStop from, RoutingStop to, DateTime when, {RoutingConfig? config}) {
  return RoutingQuery(
    origin: VenueAnchor.centroid(
      id: from.stopUid,
      nameZh: from.nameZh,
      nameEn: from.nameEn,
      lat: from.lat,
      lon: from.lon,
    ),
    destination: VenueAnchor.centroid(
      id: to.stopUid,
      nameZh: to.nameZh,
      nameEn: to.nameEn,
      lat: to.lat,
      lon: to.lon,
    ),
    departureTime: when,
    fareProfile: FareProfile.adult,
    config: config,
  );
}

void main() {
  group('PLAN-12 Items 1 & 2: Same-route reboard ban & reverse-direction access guard', () {
    test('48X New Town Plaza -> Allway Gardens yields zero 48X+48X and boards outbound', () {
      final ntpOut = _stop('KMB:NTP_O', 'Sha Tin Central (Out)', 22.3822, 114.1879);
      final ntpIn = _stop('KMB:NTP_I', 'Sha Tin Central (In)', 22.3824, 114.1881);
      final woCheIn = _stop('KMB:WOC_I', 'Wo Che (In)', 22.3871, 114.1945);
      final woCheOut = _stop('KMB:WOC_O', 'Wo Che (Out)', 22.3874, 114.1949); // 64m from WOC_I
      final allway = _stop('KMB:AW', 'Allway Gardens', 22.3780, 114.1110);

      final graph = RoutingGraph(
        stops: [ntpOut, ntpIn, woCheIn, woCheOut, allway],
        routes: [
          _route('KMB:48X:O:1', 'KMB', '48X', bound: 'O'),
          _route('KMB:48X:I:1', 'KMB', '48X', bound: 'I'),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'KMB:48X:I:1', seq: 1, stopUid: 'KMB:NTP_I', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:48X:I:1', seq: 2, stopUid: 'KMB:WOC_I', schedOffsetSec: 240),
          RoutingRouteStop(routeUid: 'KMB:48X:O:1', seq: 1, stopUid: 'KMB:WOC_O', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:48X:O:1', seq: 2, stopUid: 'KMB:NTP_O', schedOffsetSec: 240),
          RoutingRouteStop(routeUid: 'KMB:48X:O:1', seq: 3, stopUid: 'KMB:AW', schedOffsetSec: 1500),
        ],
        fareStages: const [
          RoutingFareStage(routeUid: 'KMB:48X:I:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 520),
          RoutingFareStage(routeUid: 'KMB:48X:O:1', fromSeq: 1, toSeq: 3, dayType: 'ALL', fareFullCents: 930),
        ],
      );

      final res = JourneyRouter(graph).plan(
        _query(ntpOut, allway, DateTime(2026, 12, 30, 10, 0)),
      );
      expect(res.itineraries, isNotEmpty);
      for (final it in [...res.itineraries, ...res.fallbackItineraries]) {
        final count48X = it.transitLegs.where((l) => l.routeCode == '48X').length;
        expect(count48X, lessThanOrEqualTo(1), reason: 'must never reboard 48X in same itinerary');
      }
      expect(res.itineraries.first.transitLegs.first.bound, equals('O'));
    });
  });

  group('PLAN-12 Item 3: 58M + 235 transfer candidate', () {
    test('Tuen Mun -> North Kwai Chung Market surfaces 58M + 235 transfer', () {
      final tm = _stop('KMB:TM', 'Tuen Mun', 22.3954, 113.9731);
      final twk = _stop('KMB:TWK', 'Tai Wo Hau Interchange', 22.3705, 114.1242);
      final nkc = _stop('KMB:NKC', 'North Kwai Chung Market', 22.3706, 114.1389);

      final graph = RoutingGraph(
        stops: [tm, twk, nkc],
        routes: [
          _route('KMB:57M:O:1', 'KMB', '57M'),
          _route('KMB:58M:O:1', 'KMB', '58M'),
          _route('KMB:235:O:1', 'KMB', '235'),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'KMB:57M:O:1', seq: 1, stopUid: 'KMB:TM', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:57M:O:1', seq: 2, stopUid: 'KMB:NKC', schedOffsetSec: 3300),
          RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: 1, stopUid: 'KMB:TM', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: 2, stopUid: 'KMB:TWK', schedOffsetSec: 2100),
          RoutingRouteStop(routeUid: 'KMB:235:O:1', seq: 17, stopUid: 'KMB:TWK', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:235:O:1', seq: 23, stopUid: 'KMB:NKC', schedOffsetSec: 420),
        ],
        fareStages: const [
          RoutingFareStage(routeUid: 'KMB:57M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1080),
          RoutingFareStage(routeUid: 'KMB:58M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1080),
          RoutingFareStage(routeUid: 'KMB:235:O:1', fromSeq: 17, toSeq: 23, dayType: 'ALL', fareFullCents: 520),
        ],
      );

      final res = JourneyRouter(graph).plan(
        _query(tm, nkc, DateTime(2026, 12, 30, 10, 0)),
      );
      final has58M235 = res.itineraries.any(
        (it) =>
            it.transitLegs.map((l) => l.routeCode).toList().join('+') == '58M+235',
      );
      expect(has58M235, isTrue);
    });
  });

  group('PLAN-12 Item 5a: walkScoreWeight = 1.5x', () {
    test('13-min walk egress itinerary scores worse than equal-total-time doorstep transfer', () {
      const cfg = RoutingConfig();
      expect(cfg.walkScoreWeight, equals(1.5));

      final orig = _stop('O', 'Origin', 22.3950, 113.9730);
      final xfer = _stop('X', 'Doorstep Xfer', 22.3705, 114.1242);
      final farAlight = _stop('FAR', 'Cheung Wing Rd', 22.3705, 114.1318); // ~730m straight (~13m urban walk)
      final dest = _stop('D', 'North Kwai Chung Market', 22.3705, 114.1389);

      final graph = RoutingGraph(
        stops: [orig, xfer, farAlight, dest],
        routes: [
          _route('KMB:61M:O:1', 'KMB', '61M'),
          _route('KMB:58M:O:1', 'KMB', '58M'),
          _route('KMB:235:O:1', 'KMB', '235'),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'KMB:61M:O:1', seq: 1, stopUid: 'O', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:61M:O:1', seq: 2, stopUid: 'FAR', schedOffsetSec: 2100),
          RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: 1, stopUid: 'O', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: 2, stopUid: 'X', schedOffsetSec: 1800),
          RoutingRouteStop(routeUid: 'KMB:235:O:1', seq: 1, stopUid: 'X', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:235:O:1', seq: 2, stopUid: 'D', schedOffsetSec: 700),
        ],
        fareStages: const [
          RoutingFareStage(routeUid: 'KMB:61M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1080),
          RoutingFareStage(routeUid: 'KMB:58M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1080),
          RoutingFareStage(routeUid: 'KMB:235:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 520),
        ],
      );

      final res = JourneyRouter(graph).plan(
        _query(orig, dest, DateTime(2026, 12, 30, 10, 0)),
      );
      final walkIt = res.itineraries.firstWhere((it) => it.transitLegs.length == 1 && it.transitLegs.first.routeCode == '61M');
      final xferIt = res.itineraries.firstWhere((it) => it.transitLegs.length == 2);
      // Display totalTimeSec excludes walkScoreWeight inflation:
      final walkPenalty = ((cfg.walkScoreWeight - 1.0) * walkIt.totalWalkSec).round();
      expect(walkPenalty, greaterThan(0));
      expect(walkIt.rankingScoreSec - walkIt.totalTimeSec, greaterThan(walkPenalty));
      // Verify 1.5x walk weight penalizes the long-walk leg relative to walkScoreWeight = 1.0.
      final resUnweighted = JourneyRouter(graph, defaultConfig: const RoutingConfig(walkScoreWeight: 1.0)).plan(
        _query(orig, dest, DateTime(2026, 12, 30, 10, 0)),
      );
      final walkUnweighted = resUnweighted.itineraries.firstWhere((it) => it.transitLegs.length == 1 && it.transitLegs.first.routeCode == '61M');
      expect(walkIt.rankingScoreSec - walkUnweighted.rankingScoreSec, equals(walkPenalty));
      expect(walkIt.totalTimeSec, equals(walkUnweighted.totalTimeSec));
      expect(xferIt.totalWalkSec, lessThan(walkIt.totalWalkSec));
    });
  });

  group('PLAN-12 Item 6: Non-linear Tobler slopeFactor', () {
    test('uphill 10% >= 1.4x flat, downhill < uphill and >= 0.9, steep uphill <= 2.5', () {
      expect(toblerSlopeFactor(0.0), closeTo(1.0, 1e-6));
      final up10 = toblerSlopeFactor(0.10);
      final down10 = toblerSlopeFactor(-0.10);
      final down05 = toblerSlopeFactor(-0.05);
      final upSteep = toblerSlopeFactor(0.40);

      expect(up10, greaterThanOrEqualTo(1.4));
      expect(down10, lessThan(up10));
      expect(down05, greaterThanOrEqualTo(0.9));
      expect(down10, greaterThanOrEqualTo(0.9));
      expect(upSteep, lessThanOrEqualTo(2.5));

      final wm = WalkModel(const RoutingConfig());
      final flat = wm.estimate(
        fromId: 'A',
        fromLat: 22.3705,
        fromLon: 114.1318,
        toId: 'B',
        toLat: 22.3705,
        toLon: 114.1389,
        gradient: 0.0,
      );
      final uphill = wm.estimate(
        fromId: 'A',
        fromLat: 22.3705,
        fromLon: 114.1318,
        toId: 'B',
        toLat: 22.3705,
        toLon: 114.1389,
        gradient: 0.10,
      );
      final downhill = wm.estimate(
        fromId: 'B',
        fromLat: 22.3705,
        fromLon: 114.1389,
        toId: 'A',
        toLat: 22.3705,
        toLon: 114.1318,
        gradient: -0.10,
      );
      expect(uphill.durationSec, greaterThanOrEqualTo((flat.durationSec * 1.4).floor()));
      expect(downhill.durationSec, lessThan(uphill.durationSec));
      expect(downhill.durationSec, greaterThanOrEqualTo((flat.durationSec * 0.9).floor()));
    });
  });
}

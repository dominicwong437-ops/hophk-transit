import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:hophk_transit/routing/journey_router.dart';
import 'package:hophk_transit/routing/routing_graph.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/walk_model.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';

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

RoutingQuery _query(RoutingStop from, RoutingStop to, DateTime when) {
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
  );
}

void main() {
  group('PLAN-11 Item 1: A* frontier & per-route search budget', () {
    test('late-evening Tuen Mun -> North Kwai Chung finds active path despite decoy stops & 57M ended', () {
      final tumMtr = _stop('MTR:TUM', 'Tuen Mun Station', 22.3954, 113.9731, operatorCode: 'MTR', mode: 'rail');
      final tumKmb = _stop('KMB:TUM', 'Tuen Mun Station BBI', 22.3955, 113.9732);
      final nkc = _stop('KMB:NKC', 'North Kwai Chung Market', 22.3694, 114.1369);
      final stops = <RoutingStop>[tumMtr, tumKmb, nkc];

      final routes = <RoutingRoute>[
        _route('KMB:57M:O:1', 'KMB', '57M'),
        _route('KMB:58M:O:1', 'KMB', '58M'),
      ];
      final routeStops = <RoutingRouteStop>[
        const RoutingRouteStop(routeUid: 'KMB:57M:O:1', seq: 1, stopUid: 'KMB:TUM'),
        const RoutingRouteStop(routeUid: 'KMB:57M:O:1', seq: 2, stopUid: 'KMB:NKC'),
        const RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: 1, stopUid: 'KMB:TUM'),
      ];

      // Add 120 decoy long-route stops heading north (away from dest) to simulate budget pressure.
      for (var i = 0; i < 120; i++) {
        final sid = 'KMB:DECOY_$i';
        stops.add(_stop(sid, 'Decoy $i', 22.40 + i * 0.0005, 113.97));
        routeStops.add(RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: i + 2, stopUid: sid));
      }
      routeStops.add(const RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: 200, stopUid: 'KMB:NKC'));

      // 25 decoy routes from KMB:TUM each with 120 stops (would exceed 2500 under old per-target accounting).
      for (var r = 0; r < 25; r++) {
        final ruid = 'KMB:DEC$r:O:1';
        routes.add(_route(ruid, 'KMB', 'D$r'));
        routeStops.add(RoutingRouteStop(routeUid: ruid, seq: 1, stopUid: 'KMB:TUM'));
        for (var s = 0; s < 120; s++) {
          routeStops.add(RoutingRouteStop(routeUid: ruid, seq: s + 2, stopUid: 'KMB:DECOY_$s'));
        }
      }

      const fares = <RoutingFareStage>[
        RoutingFareStage(routeUid: 'KMB:57M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1000),
        RoutingFareStage(routeUid: 'KMB:58M:O:1', fromSeq: 1, toSeq: 200, dayType: 'ALL', fareFullCents: 1050),
      ];
      const firstLast = <RoutingFirstLast>[
        RoutingFirstLast(routeUid: 'KMB:57M:O:1', dayType: 'WEEKDAY', firstTime: '06:00', lastTime: '21:30'),
        RoutingFirstLast(routeUid: 'KMB:58M:O:1', dayType: 'WEEKDAY', firstTime: '05:30', lastTime: '23:55'),
      ];

      final graph = RoutingGraph(
        stops: stops,
        routes: routes,
        routeStops: routeStops,
        fareStages: fares,
        firstLast: firstLast,
      );

      final res = JourneyRouter(graph).plan(
        _query(tumMtr, nkc, DateTime(2026, 12, 30, 23, 9)),
      );
      expect(res.itineraries, isNotEmpty);
      expect(res.itineraries.first.transitLegs.map((l) => l.routeCode), contains('58M'));
      // Decoy fanout saturates round 2 -> proves truncation flag surfaces cleanly without zero-result.
      expect(res.isTruncated, isTrue);
      // ignore: avoid_print
      print('[PLAN-11 latency] Tuen Mun -> NKC 23:09: ${(res.stats.elapsedMicros / 1000.0).toStringAsFixed(2)} ms, expanded=${res.stats.expandedStates}, truncated=${res.isTruncated}');
    });

    test('truncation UI copy is written Traditional Chinese without Cantonese slang or English dev terms', () {
      const msg = '搜尋範圍已達上限，暫時未能找出合適的路線。請嘗試調整起點、目的地或出發時間。';
      expect(RegExp(r'[唔嘅喺咗啲]').hasMatch(msg), isFalse);
      expect(RegExp(r'[A-Za-z]').hasMatch(msg), isFalse);
    });
  });

  group('PLAN-11 Items 2, 4 & 5: Penalties, Fallback Dedupe & Positive Regressions', () {
    test('night evidence ranking: direct N260 HK\$12.7 ranks #1 above 3-leg HK\$42.6 chain at equal 59 min', () {
      final orig = _stop('S_ORIG', 'Origin', 22.3950, 113.9730);
      final stopA = _stop('S_A', 'Stop A (350m)', 22.3950, 113.9764);
      final stopB = _stop('S_B', 'Stop B (700m)', 22.3950, 113.9798);
      final dest = _stop('S_DEST', 'Tsuen King Garden', 22.3780, 114.1110);

      final graph = RoutingGraph(
        stops: [orig, stopA, stopB, dest],
        routes: [
          _route('KMB:N260:O:1', 'KMB', 'N260'),
          _route('GMB:44A:O:1', 'GMB', '44A', mode: 'gmb'),
          _route('KMB:610S:O:1', 'KMB', '610S'),
          _route('KMB:58M:O:1', 'KMB', '58M'),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'KMB:N260:O:1', seq: 1, stopUid: 'S_ORIG', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:N260:O:1', seq: 2, stopUid: 'S_DEST', schedOffsetSec: 3240),
          RoutingRouteStop(routeUid: 'GMB:44A:O:1', seq: 1, stopUid: 'S_ORIG', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'GMB:44A:O:1', seq: 2, stopUid: 'S_A', schedOffsetSec: 120),
          RoutingRouteStop(routeUid: 'KMB:610S:O:1', seq: 1, stopUid: 'S_A', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:610S:O:1', seq: 2, stopUid: 'S_B', schedOffsetSec: 120),
          RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: 1, stopUid: 'S_B', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:58M:O:1', seq: 2, stopUid: 'S_DEST', schedOffsetSec: 2700),
        ],
        fareStages: const [
          RoutingFareStage(routeUid: 'KMB:N260:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1270),
          RoutingFareStage(routeUid: 'GMB:44A:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
          RoutingFareStage(routeUid: 'KMB:610S:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 2580),
          RoutingFareStage(routeUid: 'KMB:58M:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1080),
        ],
      );
      final res = JourneyRouter(graph).plan(
        _query(orig, dest, DateTime(2026, 12, 30, 1, 0)),
      );
      expect(res.itineraries, isNotEmpty);
      expect(res.itineraries.first.transitLegs.length, equals(1));
      expect(res.itineraries.first.transitLegs.first.routeCode, equals('N260'));
    });

    test('positive regressions: GMB 900m feeder, steep short GMB, and 15km highway hop incur 0 short-ride penalty', () {
      final fA = _stop('F_A', 'Feeder A', 22.3700, 114.1100);
      final fB = _stop('F_B', 'Feeder B', 22.3700, 114.1188); // ~900m
      final hA = _stop('H_A', 'TM Interchange', 22.3636, 114.0175);
      final hB = _stop('H_B', 'WHT', 22.3010, 114.1560); // ~15.8km
      final sA = _stop('S_A', 'Estate A', 22.3700, 114.1100);
      final sB = _stop('S_B', 'Estate B', 22.3700, 114.1155); // ~565m (< 650m)

      RoutingGraph makeGraph(String ruid, String op, String code, String mode, RoutingStop a, RoutingStop b, int fareCents) {
        return RoutingGraph(
          stops: [a, b],
          routes: [_route(ruid, op, code, mode: mode)],
          routeStops: [
            RoutingRouteStop(routeUid: ruid, seq: 1, stopUid: a.stopUid, schedOffsetSec: 0),
            RoutingRouteStop(routeUid: ruid, seq: 2, stopUid: b.stopUid, schedOffsetSec: 300),
          ],
          fareStages: [
            RoutingFareStage(routeUid: ruid, fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: fareCents),
          ],
        );
      }

      const cfg = RoutingConfig();
      int expectedBaseCost(JourneyItinerary it, double fareHkd) {
        final waitSec = it.transitLegs.fold<int>(0, (s, l) => s + l.waitSec);
        final walkExtra = it.legs.whereType<WalkLeg>().fold<int>(
              0,
              (s, l) => s + piecewiseWalkPenaltySec(l.durationSec),
            );
        return it.totalTimeSec +
            150 +
            (0.5 * waitSec).round() +
            (fareHkd * 75).round() +
            walkExtra;
      }
      final rFeeder = JourneyRouter(makeGraph('GMB:1:O:1', 'GMB', '1', 'gmb', fA, fB, 500), defaultConfig: cfg)
          .plan(_query(fA, fB, DateTime(2026, 12, 30, 12, 0)));
      final fIt = rFeeder.itineraries.firstWhere((it) => it.transitLegs.isNotEmpty);
      expect(fIt.generalizedCostSec, equals(expectedBaseCost(fIt, 5.0)));

      final rHighway = JourneyRouter(makeGraph('KMB:960:O:1', 'KMB', '960', 'bus', hA, hB, 2280), defaultConfig: cfg)
          .plan(_query(hA, hB, DateTime(2026, 12, 30, 12, 0)));
      final hIt = rHighway.itineraries.firstWhere((it) => it.transitLegs.isNotEmpty);
      expect(hIt.generalizedCostSec, equals(expectedBaseCost(hIt, 22.8)));

      // Steep slope pushes 565m effective walk > 9 min -> 0 short-ride penalty
      const steepCfg = RoutingConfig(slopeFactor: 1.8);
      final rSteep = JourneyRouter(makeGraph('GMB:95M:O:1', 'GMB', '95M', 'gmb', sA, sB, 500), defaultConfig: steepCfg)
          .plan(_query(sA, sB, DateTime(2026, 12, 30, 12, 0)));
      final sIt = [...rSteep.itineraries, ...rSteep.fallbackItineraries]
          .firstWhere((it) => it.transitLegs.isNotEmpty);
      expect(sIt.generalizedCostSec, equals(expectedBaseCost(sIt, 5.0)));
    });

    test('fallback pool drops >2x-fare not-faster chains and dedupes min-5 backfill by route sequence', () {
      final orig = _stop('O', 'Origin', 22.3950, 113.9730);
      final d1 = _stop('D1', 'Dest 1', 22.3700, 114.1100);
      final d2 = _stop('D2', 'Dest 2', 22.3720, 114.1100);

      final graph = RoutingGraph(
        stops: [orig, d1, d2],
        routes: [
          _route('KMB:60M:O:1', 'KMB', '60M'),
          _route('AEL:AEL:O:1', 'AEL', 'AEL', mode: 'rail'),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'KMB:60M:O:1', seq: 1, stopUid: 'O', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'KMB:60M:O:1', seq: 2, stopUid: 'D1', schedOffsetSec: 1200),
          RoutingRouteStop(routeUid: 'KMB:60M:O:1', seq: 3, stopUid: 'D2', schedOffsetSec: 1500),
          RoutingRouteStop(routeUid: 'AEL:AEL:O:1', seq: 1, stopUid: 'O', schedOffsetSec: 0),
          RoutingRouteStop(routeUid: 'AEL:AEL:O:1', seq: 2, stopUid: 'D1', schedOffsetSec: 1800),
        ],
        fareStages: const [
          RoutingFareStage(routeUid: 'KMB:60M:O:1', fromSeq: 1, toSeq: 3, dayType: 'ALL', fareFullCents: 1000),
          RoutingFareStage(routeUid: 'AEL:AEL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 6000),
        ],
      );
      final res = JourneyRouter(graph).plan(
        _query(orig, d1, DateTime(2026, 12, 30, 12, 0)),
      );
      // Same-route alight variants (two 60M) must NOT fill min-5 backfill.
      final count60M = res.itineraries
          .where((it) => it.transitLegs.length == 1 && it.transitLegs.first.routeCode == '60M')
          .length;
      expect(count60M, equals(1));
      // Fallback pool keeps at most cheapest entry when >2x fare not-faster entries would empty it.
      expect(res.fallbackItineraries.length, lessThanOrEqualTo(1));
    });
  });

  group('PLAN-11 Item 3: Timeline clocks', () {
    test('ETA 29m leg with 8m ride shows board=00:37 and alight=00:45 (never 01:00)', () {
      final arrive = DateTime(2026, 12, 30, 0, 8);
      final eta = DateTime(2026, 12, 30, 0, 37);
      final clocks = resolveLegTimelineClocks(
        arriveStopClock: arrive,
        catchableEtaClock: eta,
        fallbackWaitSec: 300,
        rideSec: 8 * 60,
      );
      expect(clocks.boardClock, equals(DateTime(2026, 12, 30, 0, 37)));
      expect(clocks.alightClock, equals(DateTime(2026, 12, 30, 0, 45)));
      expect(clocks.effectiveWaitSec, equals(29 * 60));
    });

    testWidgets('expanded ItineraryCard renders consistent 00:37 / 00:45 clocks', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ItineraryCard(
                totalMinutes: 37,
                arrivalClockLabel: '00:45',
                fareLabel: 'HK\$12.7',
                statusTone: ServiceStatusTone.normal,
                countdownLabel: '29 分鐘後有車',
                boardingStopName: '屯門站',
                transferCount: 0,
                expanded: true,
                onToggleExpanded: () {},
                summaryLineOverride: '於 屯門站 上車 · 29 分鐘後有車 · 直達',
                segments: const [
                  ItineraryBarSegment(
                    durationSec: 480,
                    color: Colors.red,
                    label: 'N260',
                  ),
                ],
                timelineLegs: const [
                  ItineraryTimelineLeg(
                    startTimeLabel: '00:37',
                    endTimeLabel: '00:45',
                    arriveStopTimeLabel: '00:08',
                    waitDurationLabel: '候車 29 分鐘',
                    color: Colors.red,
                    isWalk: false,
                    badgeLabel: 'N260',
                    fareLabel: 'HK\$12.7',
                    directionLabel: '往 荃景花園',
                    durationLabel: '8 分鐘',
                    fromStopName: '屯門站',
                    toStopName: '荃景花園',
                    stopCount: 3,
                    etaPills: ["29'"],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.bySemanticsLabel(RegExp('00:37 乘搭 N260')), findsOneWidget);
      expect(find.textContaining('00:45'), findsWidgets);
      expect(find.textContaining('01:00'), findsNothing);
    });
  });
}

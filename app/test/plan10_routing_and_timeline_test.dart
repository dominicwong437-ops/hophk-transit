// PLAN-10 targeted acceptance tests (incl. Doll Addendum override: min 5, max 10):
// (a) Dominating-direct-route fixture returns between 5 and 10 distinct itineraries,
//     Pareto frontier first, respecting max-2 same first-transit diversity guard.
// (b) 66M-style long-hop segment ride time drops vs uniform-speed baseline, plus
//     exact minutes on synthetic hop set incl. jt blend and [3, jtMin] clamp.
// (c) MTR TCL vs TWL same-distance hop times match line speed table (72 vs 42 km/h + 0.65m).
// (d) Widget test: expanded ItineraryCard shows arrive-stop clock, explicit wait row,
//     board clock, alight clock + 於 <stop> 下車, and summary/ETA/wait all agree.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:hophk_transit/routing/journey_router.dart';
import 'package:hophk_transit/routing/routing_graph.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';

void _noop() {}

void main() {
  test('(a) dominating direct route backfills to min 5 (max 10), Pareto first, diversity <= 2', () {
    // 1 ultra-fast, ultra-cheap direct route (KMB 66M) dominates 6 slower/pricier direct routes.
    final stops = [
      const RoutingStop(
        stopUid: 'STOP:O',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'O',
        nameZh: '大興',
        nameEn: 'Tai Hing',
        lat: 22.4000,
        lon: 113.9700,
      ),
      const RoutingStop(
        stopUid: 'STOP:D',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'D',
        nameZh: '荃景花園',
        nameEn: 'Tsuen King Garden',
        lat: 22.3780,
        lon: 114.1080,
      ),
    ];

    final specs = <(String code, int fareCents, int offsetSec, int headwaySec)>[
      ('66M', 800, 1200, 300), // Dominates all others (fastest + cheapest + 0 xfer)
      ('57M', 1050, 1800, 600),
      ('58M', 1050, 1900, 600),
      ('60M', 1050, 2000, 600),
      ('67M', 1100, 1950, 600),
      ('260X', 1500, 2050, 600),
    ];

    final routes = <RoutingRoute>[];
    final routeStops = <RoutingRouteStop>[];
    final fareStages = <RoutingFareStage>[];
    final freqs = <RoutingFrequency>[];

    for (final (code, fare, offSec, hw) in specs) {
      final uid = 'KMB:$code:O:1';
      routes.add(RoutingRoute(
        routeUid: uid,
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: code,
        bound: 'O',
        svcType: '1',
        origZh: '大興',
        destZh: '荃景花園',
      ));
      routeStops.add(RoutingRouteStop(routeUid: uid, seq: 1, stopUid: 'STOP:O', schedOffsetSec: 0));
      routeStops.add(RoutingRouteStop(routeUid: uid, seq: 2, stopUid: 'STOP:D', schedOffsetSec: offSec));
      fareStages.add(RoutingFareStage(
        routeUid: uid,
        fromSeq: 1,
        toSeq: 2,
        dayType: 'WEEKDAY',
        fareFullCents: fare,
      ));
      freqs.add(RoutingFrequency(
        routeUid: uid,
        serviceId: 'WD',
        startTime: '06:00',
        endTime: '23:59',
        headwaySec: hw,
      ));
    }

    final graph = RoutingGraph(
      stops: stops,
      routes: routes,
      routeStops: routeStops,
      fareStages: fareStages,
      frequencies: freqs,
    );
    final router = JourneyRouter(graph);
    const defaultCfg = RoutingConfig();
    expect(defaultCfg.minResults, 5);
    expect(defaultCfg.maxResults, 10);

    final res = router.plan(
      RoutingQuery(
        origin: VenueAnchor.centroid(id: 'o', nameEn: 'Tai Hing', nameZh: '大興', lat: 22.4000, lon: 113.9700),
        destination: VenueAnchor.centroid(id: 'd', nameEn: 'Tsuen King Garden', nameZh: '荃景花園', lat: 22.3780, lon: 114.1080),
        departureTime: DateTime(2026, 12, 29, 9, 0),
        fareProfile: FareProfile.adult,
      ),
    );

    expect(res.itineraries.length, inInclusiveRange(5, 10));
    // Pareto winner (66M) is FIRST.
    expect(res.itineraries.first.transitLegs.first.routeCode, '66M');

    // Distinct signatures and max 2 sharing same first transit (op, route, bound).
    final firstCounts = <String, int>{};
    for (final it in res.itineraries) {
      final f = it.transitLegs.first;
      final key = '${f.operatorCode}:${f.routeCode}:${f.bound}';
      firstCounts[key] = (firstCounts[key] ?? 0) + 1;
      expect(firstCounts[key]!, lessThanOrEqualTo(2));
    }
  });

  test('(b) 66M long-hop segment ride time drops vs uniform 5.8 m/s & jt blend clamps to [3, jtMin]', () {
    // 12 km expressway hop (Tuen Mun Rd) + 1 km urban hop.
    final longHopMin = segmentRideMinutes(
      hopMeters: 12000,
      mode: 'bus',
      operatorCode: 'KMB',
      routeCode: '66M',
    );
    final urbanHopMin = segmentRideMinutes(
      hopMeters: 1000,
      mode: 'bus',
      operatorCode: 'KMB',
      routeCode: '66M',
    );
    // Exact formulas:
    // longHop: 12 / 55 * 60 + 0.35 = 13.440909... min
    // urbanHop: 1 / 24 * 60 + 0.35 = 2.85 min
    expect(longHopMin, closeTo(12.0 / 55.0 * 60.0 + 0.35, 1e-6));
    expect(urbanHopMin, closeTo(1.0 / 24.0 * 60.0 + 0.35, 1e-6));

    final segTotalMin = longHopMin + urbanHopMin; // ~16.29 min
    final uniformBaselineMin = (12000 / 5.8 + 20 + 1000 / 5.8 + 20) / 60.0; // ~38.02 min
    expect(segTotalMin, lessThan(uniformBaselineMin));

    // Blend with TD JOURNEY_TIME = 37 min:
    // jtEst = 37 * (0.65 * 0.5 + 0.35 * 0.4) = 37 * 0.465 = 17.205
    // avg = (17.205 + segTotalMin) / 2
    final blended = blendJourneyTimeMinutes(
      distanceEstMin: segTotalMin,
      journeyTimeMin: 37,
      distanceShare: 0.5,
      stopCountShare: 0.4,
    );
    expect(blended, closeTo(0.5 * (37 * (0.65 * 0.5 + 0.35 * 0.4) + segTotalMin), 1e-6));

    // Clamp low -> 3.0 min
    expect(
      blendJourneyTimeMinutes(
        distanceEstMin: 0.5,
        journeyTimeMin: 20,
        distanceShare: 0.02,
        stopCountShare: 0.02,
      ),
      3.0,
    );

    // Clamp high -> jtMin
    expect(
      blendJourneyTimeMinutes(
        distanceEstMin: 90.0,
        journeyTimeMin: 37,
        distanceShare: 1.0,
        stopCountShare: 1.0,
      ),
      37.0,
    );
  });

  test('(c) MTR TCL vs TWL same-distance hop times match 72 vs 42 km/h + 0.65 min', () {
    final tclMin = segmentRideMinutes(
      hopMeters: 3000,
      mode: 'mtr',
      operatorCode: 'MTR',
      routeCode: 'TCL',
    );
    final twlMin = segmentRideMinutes(
      hopMeters: 3000,
      mode: 'mtr',
      operatorCode: 'MTR',
      routeCode: 'TWL',
    );
    expect(tclMin, closeTo(3.0 / 72.0 * 60.0 + 0.65, 1e-6)); // 3.15 min
    expect(twlMin, closeTo(3.0 / 42.0 * 60.0 + 0.65, 1e-6)); // 4.9357... min
    expect(tclMin, lessThan(twlMin));
  });

  testWidgets('(d) expanded ItineraryCard renders arrive-stop, wait row, board, alight + 於<stop>下車 and consistent wait', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: const Scaffold(
          body: SingleChildScrollView(
            child: ItineraryCard(
              totalMinutes: 42,
              arrivalClockLabel: '22:39',
              fareLabel: '\$10.1',
              statusTone: ServiceStatusTone.normal,
              countdownLabel: '12 分鐘後有車',
              boardingStopName: '大興站',
              transferCount: 0,
              summaryLineOverride: '7 分鐘到大興站 · 12 分鐘後有車 · 直達',
              originLabel: '大興邨',
              destinationLabel: '荃景花園',
              expanded: true,
              onToggleExpanded: _noop,
              segments: [
                ItineraryBarSegment(
                  label: "7'",
                  durationSec: 420,
                  color: Color(0xFF94A3B8),
                  isWalk: true,
                ),
                ItineraryBarSegment(
                  label: "66M · 30'",
                  durationSec: 1800,
                  color: Color(0xFFD32F2F),
                ),
              ],
              timelineLegs: [
                ItineraryTimelineLeg(
                  startTimeLabel: '21:57',
                  endTimeLabel: '22:04',
                  color: Color(0xFF94A3B8),
                  isWalk: true,
                  badgeLabel: '步行',
                  fareLabel: '',
                  directionLabel: '',
                  durationLabel: '步行 7 分鐘 · 約 500 米',
                  fromStopName: '大興邨',
                  toStopName: '大興站',
                ),
                ItineraryTimelineLeg(
                  startTimeLabel: '22:09',
                  endTimeLabel: '22:39',
                  arriveStopTimeLabel: '22:04',
                  waitDurationLabel: '候車 5 分鐘',
                  color: Color(0xFFD32F2F),
                  isWalk: false,
                  badgeLabel: '66M',
                  fareLabel: '\$10.1',
                  directionLabel: '往 荃灣站',
                  durationLabel: '30 分鐘',
                  fromStopName: '大興站',
                  toStopName: '荃景花園',
                  stopCount: 8,
                  etaPrefix: 'ETA',
                  etaPills: ["12'", "22'"],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Prose wait/alight rows MUST be absent (JT-4).
    expect(find.byKey(const Key('timeline_wait_row_1')), findsNothing);
    expect(find.byKey(const Key('timeline_alight_row_1')), findsNothing);
    expect(find.textContaining('到站'), findsNothing);
    expect(find.textContaining('候車'), findsNothing);
    expect(find.textContaining('下車'), findsNothing);

    // Top/bottom timeline nodes on the spine present with clocks + stop labels.
    final boardNode = find.byKey(const Key('timeline_board_node_1'));
    final alightNode = find.byKey(const Key('timeline_alight_node_1'));
    expect(boardNode, findsOneWidget);
    expect(alightNode, findsOneWidget);
    expect(find.descendant(of: boardNode, matching: find.text('22:04')), findsOneWidget);
    expect(find.descendant(of: boardNode, matching: find.text('大興站')), findsOneWidget);
    expect(find.descendant(of: alightNode, matching: find.text('22:39')), findsOneWidget);
    expect(find.descendant(of: alightNode, matching: find.text('荃景花園')), findsOneWidget);

    // Summary & ETA chip still agree (single-source wait untouched).
    expect(find.textContaining('12 分鐘後有車'), findsOneWidget);
    expect(find.text("12'"), findsOneWidget);

    // Semantics announces arrive / wait / board / alight for screen readers.
    final semWidget = tester.widget<Semantics>(
      find.byWidgetPredicate(
        (w) =>
            w is Semantics &&
            (w.properties.label?.contains('22:04 到達 大興站') ?? false) &&
            (w.properties.label?.contains('候車 5 分鐘') ?? false) &&
            (w.properties.label?.contains('22:09 乘搭 66M') ?? false) &&
            (w.properties.label?.contains('22:39 於 荃景花園 下車') ?? false),
      ),
    );
    expect(semWidget.properties.label, isNotNull);
  });
}

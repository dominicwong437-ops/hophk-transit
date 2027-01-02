import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/planner_state.dart';
import 'package:hophk_transit/map/building_label_overlay.dart';
import 'package:hophk_transit/map/offline_pmtiles_theme.dart';
import 'package:hophk_transit/map/pedestrian_pathfinder.dart';
import 'package:hophk_transit/routing/ferry_variant_logic.dart';
import 'package:hophk_transit/routing/itinerary_evaluator.dart';
import 'package:hophk_transit/routing/itinerary_filters.dart';
import 'package:hophk_transit/routing/itinerary_selector.dart';
import 'package:hophk_transit/routing/routing_graph.dart';
import 'package:hophk_transit/routing/routing_models.dart';
import 'package:hophk_transit/routing/schedule_and_fare.dart';
import 'package:hophk_transit/routing/walk_model.dart';
import 'package:hophk_transit/service/service_status_resolver.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/itinerary_presenter.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/timeline_formatters.dart';
import 'package:hophk_transit/ui/widgets/route_timetable_view.dart';
import 'package:hophk_transit/ui/widgets/walk_leg_map_sheet.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('Batch 3 #1: Orphan active stops excluded from RoutingGraph', () {
    test('RoutingGraph excludes stops with zero route_stop references from spatial grid', () {
      const activeStop = RoutingStop(
        stopUid: 'KMB:ACTIVE1',
        operatorCode: 'KMB',
        mode: 'BUS',
        stopCode: 'A1',
        nameZh: '屯門市中心',
        nameEn: 'Tuen Mun Town Centre',
        lat: 22.3910,
        lon: 113.9760,
      );
      const orphanStop = RoutingStop(
        stopUid: 'KMB:ORPHAN1',
        operatorCode: 'KMB',
        mode: 'BUS',
        stopCode: 'O1',
        nameZh: '已停用孤立站',
        nameEn: 'Orphan Stop',
        lat: 22.3910,
        lon: 113.9760,
      );
      const route = RoutingRoute(
        routeUid: 'KMB:60M:O:1',
        operatorCode: 'KMB',
        mode: 'BUS',
        routeCode: '60M',
        bound: 'O',
        svcType: '1',
        origZh: '屯門站',
        origEn: 'Tuen Mun Station',
        destZh: '荃灣站',
        destEn: 'Tsuen Wan Station',
      );
      final graph = RoutingGraph(
        stops: const [activeStop, orphanStop],
        routes: const [route],
        routeStops: const [
          RoutingRouteStop(routeUid: 'KMB:60M:O:1', seq: 1, stopUid: 'KMB:ACTIVE1'),
        ],
      );
      final nearby = graph.stopsNear(22.3910, 113.9760, 200);
      expect(nearby.map((e) => e.stopUid), contains('KMB:ACTIVE1'));
      expect(nearby.map((e) => e.stopUid), isNot(contains('KMB:ORPHAN1')));
    });
  });

  group('Batch 3 #2: Section fare vs full route fare accuracy', () {
    test('ItineraryPresenter flags section fare only when adultFareCents < routeFullFareCents', () {
      final depart = DateTime(2027, 1, 2, 10, 0);
      const fullFareItin = JourneyItinerary(
        legs: [
          TransitLeg(
            routeUid: 'KMB:67M:O:1',
            operatorCode: 'KMB',
            mode: 'BUS',
            routeCode: '67M',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopName: '上車站',
            toStopName: '落車站',
            fromStopUid: 'KMB:S1',
            toStopUid: 'KMB:S10',
            fromSeq: 1,
            toSeq: 10,
            waitSec: 180,
            inVehicleSec: 900,
            fareCents: 1090,
            adultFareCents: 1090,
            routeFullFareCents: 1090,
            fareSource: 'fare_stage:one_way:1',
            fareKnown: true,
          ),
        ],
        totalTimeSec: 1080,
        totalFareCents: 1090,
        fareStatus: FareStatus.known,
        transfers: 0,
        totalWalkMeters: 0,
        totalWalkSec: 0,
        signature: 'full_67m',
      );
      const sectionFareItin = JourneyItinerary(
        legs: [
          TransitLeg(
            routeUid: 'KMB:67M:O:1',
            operatorCode: 'KMB',
            mode: 'BUS',
            routeCode: '67M',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopName: '上車站',
            toStopName: '落車站',
            fromStopUid: 'KMB:S5',
            toStopUid: 'KMB:S10',
            fromSeq: 5,
            toSeq: 10,
            waitSec: 180,
            inVehicleSec: 600,
            fareCents: 670,
            adultFareCents: 670,
            routeFullFareCents: 1090,
            fareSource: 'fare_stage:one_way:5',
            fareKnown: true,
          ),
        ],
        totalTimeSec: 780,
        totalFareCents: 670,
        fareStatus: FareStatus.known,
        transfers: 0,
        totalWalkMeters: 0,
        totalWalkSec: 0,
        signature: 'sec_67m',
      );

      final ctx = PresentationContext(
        departTime: depart,
        now: depart,
        isCustomDeparture: false,
        stopNameZh: (uid, _) => uid,
      );
      final fullVm = const ItineraryPresenter().present(fullFareItin, ctx);
      final secVm = const ItineraryPresenter().present(sectionFareItin, ctx);
      expect(fullVm.legs.first.sectionFareNote, isNull);
      expect(secVm.legs.first.sectionFareNote, contains('\$6.7'));
      expect(secVm.legs.first.sectionFareNote, contains('\$10.9'));
    });
  });

  group('Batch 3 #3 & #8: Nonlinear slope discomfort, PedGraph snap & timeline climb display', () {
    test('PedestrianPathfinder maxSnapDistanceMeters is 350m', () {
      expect(PedestrianPathfinder.maxSnapDistanceMeters, 350.0);
    });

    test('Nonlinear uphill climb discomfort triggers above 10m and doubles for elderly', () {
      expect(
        elevationClimbDiscomfortPenaltySec(8, runMeters: 200),
        0,
      );
      final adult40m = elevationClimbDiscomfortPenaltySec(
        40,
        runMeters: 500,
      );
      final elderly40m = elevationClimbDiscomfortPenaltySec(
        40,
        runMeters: 500,
        isElderly: true,
      );
      expect(adult40m, greaterThan(100));
      expect(elderly40m, closeTo(adult40m * 2.0, 2.0));
    });

    test('formatWalkSummary appends 上坡 +Z 米 when elevationGainM >= 10', () {
      expect(formatWalkSummary(480, 520, elevationGainM: 5), '8 分 · 520 米');
      expect(
        formatWalkSummary(480, 520, elevationGainM: 32),
        '8 分 · 520 米 · 上坡 +32 米',
      );
    });

    test('Piecewise nonlinear walk penalty escalates steeply beyond 12 minutes', () {
      final short5 = piecewiseWalkPenaltySec(300); // 5 min
      final mid10 = piecewiseWalkPenaltySec(600); // 10 min
      final long20 = piecewiseWalkPenaltySec(1200); // 20 min
      expect(short5, greaterThan(0));
      expect(mid10 / 600, greaterThan(short5 / 300));
      expect(long20 / 1200, greaterThan(mid10 / 600));
    });
  });

  group('Batch 3 #5 & #7: Unified generalized cost, soft-demotion pool & relative fare isolation', () {
    test('PlannerSettings defaults to recommended ranking mode and null (all) allowedModes', () {
      const settings = PlannerSettings();
      expect(settings.rankingMode, 'recommended');
      expect(settings.allowedModes, isNull);
    });

    test('Unknown fare defense uses mode median instead of \$0', () {
      expect(
        estimateUnknownFareCents(mode: 'BUS', rideDistanceMeters: 3500),
        greaterThanOrEqualTo(580),
      );
      expect(
        estimateUnknownFareCents(mode: 'MTR', rideDistanceMeters: 6000),
        greaterThanOrEqualTo(800),
      );
    });

    test('applyPremiumFareRule isolates non-AEL expensive fare when >2x and >\$10 vs normal option', () {
      JourneyItinerary makeBus(String code, int timeSec, int fareCents) =>
          JourneyItinerary(
            legs: [
              TransitLeg(
                routeUid: 'KMB:$code:O:1',
                operatorCode: 'KMB',
                mode: 'BUS',
                routeCode: code,
                bound: 'O',
                routeClass: RouteClass.regular,
                fromStopName: '上車站',
                toStopName: '落車站',
                fromStopUid: 'S1',
                toStopUid: 'S2',
                fromSeq: 1,
                toSeq: 8,
                waitSec: 180,
                inVehicleSec: timeSec - 180,
                fareCents: fareCents,
                adultFareCents: fareCents,
                fareKnown: true,
              ),
            ],
            totalTimeSec: timeSec,
            totalFareCents: fareCents,
            fareStatus: FareStatus.known,
            transfers: 0,
            totalWalkMeters: 100,
            totalWalkSec: 80,
            signature: 'sig_$code',
          );

      final cheapNormal = makeBus('1A', 1200, 700); // 20 min, $7.0
      final expensiveCrossHarbour = makeBus('104', 1100, 1850); // 18.3 min, $18.5
      final out = applyPremiumFareRule(
        [expensiveCrossHarbour, cheapNormal],
        sameSide: true,
        enableRelativeFareIsolation: true,
      );
      final tagged = out.firstWhere((i) => i.signature == 'sig_104');
      expect(tagged.tags, contains(ItineraryTag.higherFare));
      final ranked = selectItineraries(out, maxResults: 5);
      expect(ranked.first.signature, 'sig_1A');
    });

    test('selectItineraries uses soft-demotion fallback pool instead of returning 0 results', () {
      const softTagged = JourneyItinerary(
        legs: [
          TransitLeg(
            routeUid: 'KMB:48X:O:1',
            operatorCode: 'KMB',
            mode: 'BUS',
            routeCode: '48X',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopName: '上車站',
            toStopName: '落車站',
            fromStopUid: 'S1',
            toStopUid: 'S2',
            fromSeq: 1,
            toSeq: 5,
            waitSec: 300,
            inVehicleSec: 900,
            fareCents: 940,
            adultFareCents: 940,
            fareKnown: true,
          ),
        ],
        totalTimeSec: 1200,
        totalFareCents: 940,
        fareStatus: FareStatus.known,
        transfers: 0,
        totalWalkMeters: 1350,
        totalWalkSec: 1120,
        signature: 'walk_radius_only',
        tags: {ItineraryTag.walkRadius},
        generalizedCostSec: 2500,
      );

      final selected = selectItineraries(const [softTagged], maxResults: 5);
      expect(selected, isNotEmpty);
      expect(selected.first.signature, 'walk_radius_only');
    });

    test('Unified evaluator applies tiered transfer penalties (MTR < same-stop <=40m < cross-street)', () {
      final depart = DateTime(2027, 1, 2, 10, 0);
      List<LegDraft> makeDrafts({
        required bool mtr,
        required double meters,
        required bool sameGroup,
      }) =>
          [
            TransitDraft(
              TransitLeg(
                routeUid: 'KMB:60M:O:1',
                operatorCode: mtr ? 'MTR' : 'KMB',
                mode: mtr ? 'MTR' : 'BUS',
                routeCode: mtr ? 'TML' : '60M',
                bound: 'O',
            routeClass: RouteClass.regular,
            fromStopName: '上車站',
            toStopName: '落車站',
                fromStopUid: 'S1',
                toStopUid: 'S2',
                fromSeq: 1,
                toSeq: 5,
                waitSec: 180,
                inVehicleSec: 600,
                fareCents: 600,
                adultFareCents: 600,
                fareKnown: true,
              ),
              baseFareCents: 600,
            ),
            WalkDraft(
              WalkLeg(
                fromId: 'S2',
                toId: mtr ? 'S2_MTR' : 'S3',
                fromLabel: 'S2',
                toLabel: 'S3',
                distanceMeters: meters,
                durationSec: (meters / 1.2).round(),
                distanceSource: WalkDistanceSource.estimated,
                isTransfer: true,
                isMtrInterchange: mtr,
                isSameStopGroup: sameGroup,
              ),
            ),
            TransitDraft(
              TransitLeg(
                routeUid: 'KMB:49X:O:1',
                operatorCode: mtr ? 'MTR' : 'KMB',
                mode: mtr ? 'MTR' : 'BUS',
                routeCode: mtr ? 'TWL' : '49X',
                bound: 'O',
            routeClass: RouteClass.regular,
            fromStopName: '上車站',
            toStopName: '落車站',
                fromStopUid: mtr ? 'S2_MTR' : 'S3',
                toStopUid: 'S4',
                fromSeq: 1,
                toSeq: 5,
                waitSec: 180,
                inVehicleSec: 600,
                fareCents: 600,
                adultFareCents: 600,
                fareKnown: true,
              ),
              baseFareCents: 600,
            ),
          ];

      final evalCtx = EvaluationContext(
        departTime: depart,
        waitResolver: (d, _) => WaitEstimate(d.leg.waitSec),
      );
      final mtrScore = const ItineraryEvaluator()
          .evaluate(makeDrafts(mtr: true, meters: 30, sameGroup: true), evalCtx)!
          .rankingScoreSec;
      final sameStopScore = const ItineraryEvaluator()
          .evaluate(makeDrafts(mtr: false, meters: 30, sameGroup: true), evalCtx)!
          .rankingScoreSec;
      final crossStreetScore = const ItineraryEvaluator()
          .evaluate(makeDrafts(mtr: false, meters: 120, sameGroup: false), evalCtx)!
          .rankingScoreSec;
      expect(mtrScore, lessThan(sameStopScore));
      expect(sameStopScore, lessThan(crossStreetScore));
    });
  });

  group('Batch 3 #6: Confirmed same-stop vs walk transfer label rule', () {
    test('Same-mode same-group <=40m is 同站; cross-mode 121m is 步行', () {
      expect(
        formatTransferLabel(
          isMtrInterchange: false,
          isSameStopGroup: true,
          fromStopId: 'KMB:A',
          toStopId: 'KMB:B',
          walkMeters: 28,
          fromMode: 'BUS',
          toMode: 'BUS',
        ),
        '同站',
      );
      expect(
        formatTransferLabel(
          isMtrInterchange: false,
          isSameStopGroup: true,
          fromStopId: 'LRT:265',
          toStopId: 'KMB:GF',
          walkMeters: 121,
          fromMode: 'LRT',
          toMode: 'BUS',
        ),
        '步行',
      );
      expect(
        canShowWalkLegMap(
          isMtrInterchange: false,
          isSameStopTransfer: true,
          fromStopId: 'KMB:A',
          toStopId: 'KMB:B',
          distanceMeters: 25,
          startLat: 22.39,
          startLon: 113.97,
          endLat: 22.3902,
          endLon: 113.9701,
        ),
        isFalse,
      );
    });
  });

  group('Batch 3 #9: Collapsed card countdown measured from now', () {
    test('5 min walk + 1 min wait at stop shows 6 分後開出 from now (not 1 分後開出)', () {
      final now = DateTime(2027, 1, 2, 10, 0);
      const itin = JourneyItinerary(
        legs: [
          WalkLeg(
            fromId: 'ORIGIN',
            toId: 'KMB:S1',
            fromLabel: '起點',
            toLabel: '大興',
            distanceMeters: 360,
            durationSec: 300, // 5 min walk
            distanceSource: WalkDistanceSource.estimated,
          ),
          TransitLeg(
            routeUid: 'KMB:66M:O:1',
            operatorCode: 'KMB',
            mode: 'BUS',
            routeCode: '66M',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopName: '上車站',
            toStopName: '落車站',
            fromStopUid: 'KMB:S1',
            toStopUid: 'KMB:S9',
            fromSeq: 1,
            toSeq: 9,
            waitSec: 60, // 1 min wait after arriving at stop
            inVehicleSec: 1200,
            fareCents: 910,
            adultFareCents: 910,
            fareKnown: true,
          ),
        ],
        totalTimeSec: 1560,
        totalFareCents: 910,
        fareStatus: FareStatus.known,
        transfers: 0,
        totalWalkMeters: 360,
        totalWalkSec: 300,
        signature: 'countdown_from_now',
      );
      final vm = const ItineraryPresenter().present(
        itin,
        PresentationContext(
          departTime: now,
          now: now,
          isCustomDeparture: false,
          stopNameZh: (uid, _) => uid,
          legEtas: {
            'KMB:66M:O:1|KMB:S1': LegEtaSnapshot(
              etaTimes: [
                now.add(const Duration(minutes: 6)),
                now.add(const Duration(minutes: 16)),
              ],
              isLive: true,
              checked: true,
              estBoardTime: now.add(const Duration(minutes: 6)),
              estArrivalTime: now.add(const Duration(minutes: 26)),
            ),
          },
        ),
      );
      expect(vm.countdownLabel, contains('6 分'));
    });
  });

  group('Batch 3 #12: Transport mode filtering in JourneyRouter', () {
    test('isRouteModeAllowed excludes disallowed modes', () {
      expect(isRouteModeAllowed('KMB', 'BUS', const {'MTR'}), isFalse);
      expect(isRouteModeAllowed('MTR', 'MTR', const {'MTR'}), isTrue);
      expect(isRouteModeAllowed('LRT', 'LRT', const {'LRT'}), isTrue);
    });
  });

  group('Batch 3 #13 Option B: PMTiles label improvements & BuildingLabelOverlay declutter', () {
    test('buildHopHkLightStyleJson adds landuse_labels and prioritizes name:zh-HK', () {
      final style = buildHopHkLightStyleJson();
      final layers =
          (style['layers'] as List<Object?>).cast<Map<String, Object?>>();
      final landuse = layers.firstWhere((l) => l['id'] == 'landuse_labels');
      expect(landuse['minzoom'], 14);
      final layout = landuse['layout'] as Map<String, Object?>;
      expect(layout['text-field'].toString(), contains('name:zh-HK'));
      expect(layout['text-field'].toString(), contains('name:zh-Hant'));
    });

    test('declutterBuildingLabels hides below z15.5 and resolves overlapping boxes by priority', () {
      const labels = [
        BuildingLabelInfo(
          id: 1,
          nameZh: '大興花園',
          nameEn: 'Tai Hing Gardens',
          category: 'ESTATE',
          lat: 22.4040,
          lon: 113.9730,
          priority: 90,
        ),
        BuildingLabelInfo(
          id: 2,
          nameZh: '大興大廈',
          nameEn: 'Tai Hing Building',
          category: 'BUILDING',
          lat: 22.40401,
          lon: 113.97301,
          priority: 40,
        ),
        BuildingLabelInfo(
          id: 3,
          nameZh: '屯門醫院',
          nameEn: 'Tuen Mun Hospital',
          category: 'HOSPITAL',
          lat: 22.4080,
          lon: 113.9770,
          priority: 95,
        ),
      ];
      expect(declutterBuildingLabels(labels, zoom: 14.5), isEmpty);
      final visible = declutterBuildingLabels(labels, zoom: 16.5);
      expect(visible.map((e) => e.id), containsAll([1, 3]));
      expect(visible.map((e) => e.id), isNot(contains(2)));
    });
  });

  group('New #1: Ferry class & fast/ordinary recalculates duration, fare & cost', () {
    test('applyFerryVariantToItinerary updates duration, fare, JoyYou DELUXE exclusion & ranking cost', () {
      const base = JourneyItinerary(
        legs: [
          TransitLeg(
            routeUid: 'FERRY:7005:O:1',
            operatorCode: 'FERRY',
            mode: 'FERRY',
            routeCode: '7005',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopName: '上車站',
            toStopName: '落車站',
            fromStopUid: 'FERRY:5P',
            toStopUid: 'FERRY:CC',
            fromSeq: 1,
            toSeq: 2,
            waitSec: 900,
            inVehicleSec: 3600,
            fareCents: 200,
            adultFareCents: 1480,
            fareKnown: true,
            ferryVariantCode: 'ORD',
            ferryFareClass: 'STD',
          ),
        ],
        totalTimeSec: 4500,
        totalFareCents: 200,
        fareStatus: FareStatus.known,
        transfers: 0,
        totalWalkMeters: 0,
        totalWalkSec: 0,
        signature: 'ferry_cc',
        fareProfile: FareProfile.joyYou,
        generalizedCostSec: 5000,
      );
      const fastStd = FerryVariantOption(
        variantCode: 'FAST',
        fareClass: 'STD',
        label: '高速船',
        fareCents: 2920,
        waitSec: 900,
        sailingSec: 2100,
        concessionEligible: true,
      );
      const ordDeluxe = FerryVariantOption(
        variantCode: 'ORD',
        fareClass: 'DELUXE',
        label: '普通渡輪 · 豪華位',
        fareCents: 2320,
        waitSec: 900,
        sailingSec: 3600,
        concessionEligible: false,
      );

      final fastItin = applyFerryVariantToItinerary(
        base: base,
        ferryLegIndex: 0,
        selected: fastStd,
      );
      expect(fastItin.totalTimeSec, 3000);
      expect((fastItin.legs.first as TransitLeg).ferryVariantCode, 'FAST');
      expect((fastItin.legs.first as TransitLeg).ferryFareClass, 'STD');
      expect(fastItin.generalizedCostSec, isNotNull);

      final deluxeItin = applyFerryVariantToItinerary(
        base: base,
        ferryLegIndex: 0,
        selected: ordDeluxe,
      );
      // JoyYou $2 does NOT apply to DELUXE cabins!
      expect(deluxeItin.totalFareCents, 2320);
      expect((deluxeItin.legs.first as TransitLeg).ferryFareClass, 'DELUXE');
    });
  });

  group('New #2 & New #6: Ferry discrete timetable + separate fast/ordinary schedule status', () {
    testWidgets('RouteTimetableView displays discrete departure times alongside frequency bands and per-vessel badges', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RouteTimetableView(
                firstLast: const [
                  FirstLastInfo(dayType: 'WEEKDAY', firstTime: '00:30:00', lastTime: '23:45:00'),
                ],
                frequencies: const [
                  FrequencyInfo(
                    serviceId: 'WD',
                    dayType: 'WEEKDAY',
                    startTime: '07:00:00',
                    endTime: '23:00:00',
                    headwaySec: 1800,
                  ),
                ],
                departures: const [
                  RouteDepartureInfo(dayType: 'WEEKDAY', depTime: '07:00:00'),
                  RouteDepartureInfo(dayType: 'WEEKDAY', depTime: '07:30:00'),
                  RouteDepartureInfo(dayType: 'WEEKDAY', depTime: '08:00:00'),
                ],
                ferryVariants: const [
                  FerryVariantInfo(
                    variantCode: 'ORD',
                    fareClass: 'STD',
                    dayType: 'WEEKDAY',
                    fareFullCents: 1480,
                    firstTime: '00:30:00',
                    lastTime: '23:45:00',
                  ),
                  FerryVariantInfo(
                    variantCode: 'FAST',
                    fareClass: 'STD',
                    dayType: 'WEEKDAY',
                    fareFullCents: 2920,
                    firstTime: '07:00:00',
                    lastTime: '23:45:00',
                  ),
                ],
                referenceTime: DateTime(2027, 1, 5, 14, 0),
              ),
            ),
          ),
        ),
      );

      expect(find.text('07:00'), findsWidgets);
      expect(find.text('07:30'), findsOneWidget);
      expect(find.text('08:00'), findsOneWidget);
      expect(find.textContaining('普通船'), findsOneWidget);
      expect(find.textContaining('快船'), findsOneWidget);
      expect(find.text('近尾班船'), findsNothing);
    });

    test('Cheung Chau 7005 fast/ordinary ServiceStatusResolver never triggers false 尾班船 midday', () {
      const variants = [
        FerryVariantInfo(
          variantCode: 'ORD',
          fareClass: 'STD',
          dayType: 'WEEKDAY',
          fareFullCents: 1480,
          firstTime: '00:30:00',
          lastTime: '23:45:00',
        ),
        FerryVariantInfo(
          variantCode: 'FAST',
          fareClass: 'STD',
          dayType: 'WEEKDAY',
          fareFullCents: 2920,
          firstTime: '07:00:00',
          lastTime: '23:45:00',
        ),
      ];
      final status = ServiceStatusResolver.resolve(
        routeUid: 'FERRY:7005:O:1',
        mode: 'FERRY',
        referenceTime: DateTime(2027, 1, 5, 15, 30),
        firstLastRows: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '00:30:00', lastTime: '23:45:00'),
        ],
        frequencies: const [],
        ferryVariants: variants,
      );
      expect(status.tone, ServiceStatusTone.normal);
      expect(status.isLastBus, isFalse);
    });
  });

  group('New #3: Tram 4003 22:32 must NOT show 尾班車 when frequencies run to 00:45', () {
    test('ServiceStatusResolver extends rawLastSec using frequencies endTime (24:45:00)', () {
      final status = ServiceStatusResolver.resolve(
        routeUid: 'TRAM:4003:O:1',
        mode: 'TRAM',
        referenceTime: DateTime(2027, 1, 5, 22, 32),
        firstLastRows: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '05:40:00', lastTime: '22:50:00'),
        ],
        frequencies: const [
          FrequencyInfo(
            serviceId: 'TRAM_WD',
            dayType: 'WEEKDAY',
            startTime: '22:50:00',
            endTime: '24:45:00',
            headwaySec: 600,
          ),
        ],
      );
      expect(status.tone, ServiceStatusTone.normal);
      expect(status.isLastBus, isFalse);
    });
  });

  group('New #4: 200m nearby departures & visual stop-group merging', () {
    test('kNearbyDeparturesRadiusMeters is 200m and mergeMapStopsByGroupId merges same group_id visually', () {
      expect(kNearbyDeparturesRadiusMeters, 200.0);
      const grp = StopGroupInfo(
        groupId: 'SG:TM_HUB',
        groupType: 'STATION',
        nameZh: '屯門站',
        nameEn: 'Tuen Mun Station',
      );
      const mtrStop = TransitStop(
        stopUid: 'MTR:TUM',
        operatorCode: 'MTR',
        mode: 'MTR',
        stopCode: 'TUM',
        nameZh: '屯門',
        nameEn: 'Tuen Mun',
        lat: 22.3952,
        lon: 113.9730,
      );
      const busStop = TransitStop(
        stopUid: 'KMB:TUM_PTI',
        operatorCode: 'KMB',
        mode: 'BUS',
        stopCode: 'TUM1',
        nameZh: '屯門站總站',
        nameEn: 'Tuen Mun Station BBI',
        lat: 22.3958,
        lon: 113.9734,
      );
      const routeMtr = TransitRoute(
        routeUid: 'MTR:TML:O:1',
        operatorCode: 'MTR',
        mode: 'MTR',
        routeCode: 'TML',
        bound: 'O',
        svcType: '1',
        origZh: '屯門',
        origEn: 'Tuen Mun',
        destZh: '烏溪沙',
        destEn: 'Wu Kai Sha',
        isJointOp: false,
      );
      const routeBus = TransitRoute(
        routeUid: 'KMB:60M:O:1',
        operatorCode: 'KMB',
        mode: 'BUS',
        routeCode: '60M',
        bound: 'O',
        svcType: '1',
        origZh: '屯門站',
        origEn: 'Tuen Mun Station',
        destZh: '荃灣站',
        destEn: 'Tsuen Wan Station',
        isJointOp: false,
      );

      final merged = mergeMapStopsByGroupId(const [
        NearbyStopInfo(
          stop: mtrStop,
          distanceMeters: 80,
          group: grp,
          servingRoutes: [routeMtr],
          groupStopUids: ['MTR:TUM'],
        ),
        NearbyStopInfo(
          stop: busStop,
          distanceMeters: 110,
          group: grp,
          servingRoutes: [routeBus],
          groupStopUids: ['KMB:TUM_PTI'],
        ),
      ]);
      expect(merged.length, 1);
      expect(merged.first.isMergedGroup, isTrue);
      expect(merged.first.memberStopUids, containsAll(['MTR:TUM', 'KMB:TUM_PTI']));
      expect(merged.first.servingRoutes.map((r) => r.routeUid), containsAll(['MTR:TML:O:1', 'KMB:60M:O:1']));
      expect(merged.first.displayStop.lat, closeTo(22.3955, 1e-4));
    });
  });
}

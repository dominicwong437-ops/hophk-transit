// T18b tests: HK JoyYou ("兩蚊兩折", eff. 2026-04-03) fare formula, exclusions,
// two-way section fares, synthetic BBI beforeConcession vs afterConcession ordering,
// Pareto consistency, and JourneyPlannerScreen Adult / JoyYou ($2/20%) toggle widget tests.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/theme.dart';

void main() {
  group('JoyYou 2026-04-03 fare formula', () {
    test('handles <\$2, \$2..\$10, and >\$10 half-up to nearest 10 cents', () {
      expect(computeJoyYouFareCents(0), equals(0));
      expect(computeJoyYouFareCents(150), equals(150)); // $1.5 -> $1.5
      expect(computeJoyYouFareCents(190), equals(190)); // $1.9 -> $1.9
      expect(computeJoyYouFareCents(200), equals(200)); // $2.0 -> $2.0
      expect(computeJoyYouFareCents(490), equals(200)); // $4.9 -> $2.0
      expect(computeJoyYouFareCents(860), equals(200)); // $8.6 -> $2.0
      expect(computeJoyYouFareCents(1000), equals(200)); // $10.0 -> $2.0

      // > $10: round(F * 0.2) half-up to nearest 10 cents
      expect(computeJoyYouFareCents(1080), equals(220)); // $10.8 -> $2.16 -> $2.2
      expect(computeJoyYouFareCents(2020), equals(400)); // $20.2 -> $4.04 -> $4.0
      expect(computeJoyYouFareCents(1025), equals(210)); // $10.25 -> $2.05 -> $2.1 (half-up)
      expect(computeJoyYouFareCents(1024), equals(200)); // $10.24 -> $2.048 -> $2.0
      expect(computeJoyYouFareCents(1250), equals(250)); // $12.50 -> $2.50 -> $2.5
      expect(computeJoyYouFareCents(2025), equals(410)); // $20.25 -> $4.05 -> $4.1 (half-up)
    });

    test('unknown adult fare stays null (never 0) under JoyYou profile', () {
      final res = applyFareProfileAndBbi(
        adultFareCents: null,
        fareProfile: FareProfile.joyYou,
        concessionExcluded: false,
        bbiDiscountCents: 420,
      );
      expect(res.finalFareCents, isNull);
      expect(res.adultFareCents, isNull);
      expect(res.bbiAppliedCents, equals(0));
      expect(res.concessionApplied, isFalse);
    });
  });

  group('JoyYou official exclusion list (2026-04-03)', () {
    test('excludes AEL, EAL LOW/LMC/RAC (not ADM->SHS), A*/NA*, racecourse, P960/P968, H1-H4/HK1, DB flag', () {
      const ael = RoutingRoute(routeUid: 'AEL:AEL:O:1', operatorCode: 'AEL', mode: 'ael', routeCode: 'AEL', bound: 'O', svcType: '1');
      expect(isElderlyConcessionExcluded(ael), isTrue);

      const ealLmc = RoutingRoute(routeUid: 'MTR:EAL:O:LMC', operatorCode: 'MTR', mode: 'mtr', routeCode: 'EAL', bound: 'O', svcType: 'LMC');
      expect(isElderlyConcessionExcluded(ealLmc, fromStopUid: 'MTR:ADM', toStopUid: 'MTR:LMC'), isTrue);
      expect(isElderlyConcessionExcluded(ealLmc, fromStopUid: 'MTR:LOW', toStopUid: 'MTR:ADM'), isTrue);
      expect(isElderlyConcessionExcluded(ealLmc, fromStopUid: 'MTR:UNI', toStopUid: 'MTR:RAC'), isTrue);
      // Domestic journey on an LMC-branch train (ADM -> SHS) stays ELIGIBLE!
      expect(isElderlyConcessionExcluded(ealLmc, fromStopUid: 'MTR:ADM', toStopUid: 'MTR:SHS'), isFalse);

      for (final (op, code) in const [
        ('LWB', 'A31'),
        ('CTB', 'A10'),
        ('CTB', 'NA29'),
        ('LWB+CTB', 'A34'),
        ('NLB', 'A1'),
        ('KMB', 'A2'),
        ('KMB', '848'),
        ('KMB', '868'),
        ('KMB', '869'),
        ('KMB', '872'),
        ('KMB', '872X'),
        ('KMB', '887'),
        ('KMB', '888'),
        ('KMB', '889'),
        ('KMB', '891'),
        ('KMB', '893'),
        ('KMB', 'P960'),
        ('KMB', 'P968'),
        ('CTB', 'H1'),
        ('CTB', 'H2'),
        ('CTB', 'H3'),
        ('CTB', 'H4'),
        ('KMB', 'HK1'),
      ]) {
        final r = RoutingRoute(routeUid: '$op:$code:O:1', operatorCode: op, mode: 'bus', routeCode: code, bound: 'O', svcType: '1');
        expect(isElderlyConcessionExcluded(r), isTrue, reason: '$op $code should be excluded');
      }

      const regularBus = RoutingRoute(routeUid: 'KMB:1:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '1', bound: 'O', svcType: '1');
      expect(isElderlyConcessionExcluded(regularBus), isFalse);
      expect(isElderlyConcessionExcluded(regularBus, stageConcessionEligible: false), isTrue);
    });
  });

  group('Two-way section fares & synthetic BBI ordering (TD FAQ Q5)', () {
    test('applyFareProfileAndBbi respects beforeConcession (bus) vs afterConcession (MTR)', () {
      // Bus BBI (beforeConcession): $8.6 - $4.2 = $4.4 -> JoyYou($4.4) = $2.0
      final bus1 = applyFareProfileAndBbi(
        adultFareCents: 860,
        fareProfile: FareProfile.joyYou,
        concessionExcluded: false,
        bbiDiscountCents: 420,
        bbiDiscountOrder: BbiDiscountOrder.beforeConcession,
      );
      expect(bus1.finalFareCents, equals(200));
      expect(bus1.bbiAppliedCents, equals(420));
      expect(bus1.concessionApplied, isTrue);

      // Bus BBI where discounted leg-2 < $2: $5.0 - $3.5 = $1.5 -> pay $1.5
      final bus2 = applyFareProfileAndBbi(
        adultFareCents: 500,
        fareProfile: FareProfile.joyYou,
        concessionExcluded: false,
        bbiDiscountCents: 350,
        bbiDiscountOrder: BbiDiscountOrder.beforeConcession,
      );
      expect(bus2.finalFareCents, equals(150));

      // MTR interchange (afterConcession): JoyYou($10.6) = $2.1 -> $2.1 - $0.5 = $1.6
      final mtr = applyFareProfileAndBbi(
        adultFareCents: 1060,
        fareProfile: FareProfile.joyYou,
        concessionExcluded: false,
        bbiDiscountCents: 50,
        bbiDiscountOrder: BbiDiscountOrder.afterConcession,
      );
      expect(mtr.finalFareCents, equals(160));
      expect(mtr.bbiAppliedCents, equals(50));
      expect(mtr.concessionApplied, isTrue);

      // Excluded route charges full adult fare (no $2/20% concession)
      final excl = applyFareProfileAndBbi(
        adultFareCents: 12000,
        fareProfile: FareProfile.joyYou,
        concessionExcluded: true,
        bbiDiscountCents: 0,
      );
      expect(excl.finalFareCents, equals(12000));
      expect(excl.concessionApplied, isFalse);
      expect(excl.concessionExcluded, isTrue);
    });

    test('JourneyRouter applies two-way section fare + synthetic BBI ordering end-to-end', () {
      // Synthetic graph:
      // Bus path: S1 --(KMB 1, $6.0)--> S2 --(KMB 2, two-way short $8.6, full $14.0, BBI -$4.2 beforeConcession)--> S3
      // MTR path: S1 --(GMB 5, $4.0)--> S2 --(MTR X, $10.6, BBI -$0.5 afterConcession)--> S3
      final graph = RoutingGraph(
        stops: const [
          RoutingStop(stopUid: 'S1', operatorCode: 'KMB', mode: 'bus', stopCode: 'S1', nameZh: '甲', nameEn: 'S1', lat: 22.3000, lon: 114.1700),
          RoutingStop(stopUid: 'S2', operatorCode: 'KMB', mode: 'bus', stopCode: 'S2', nameZh: '乙', nameEn: 'S2', lat: 22.3100, lon: 114.1700),
          RoutingStop(stopUid: 'S3', operatorCode: 'KMB', mode: 'bus', stopCode: 'S3', nameZh: '丙', nameEn: 'S3', lat: 22.3200, lon: 114.1700),
          RoutingStop(stopUid: 'S4', operatorCode: 'KMB', mode: 'bus', stopCode: 'S4', nameZh: '丁', nameEn: 'S4', lat: 22.3400, lon: 114.1700),
        ],
        routes: const [
          RoutingRoute(routeUid: 'KMB:1:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '1', bound: 'O', svcType: '1', bbiSchemeId: 'BUS_A'),
          RoutingRoute(routeUid: 'KMB:2:O:1', operatorCode: 'KMB', mode: 'bus', routeCode: '2', bound: 'O', svcType: '1', bbiSchemeId: 'BUS_B'),
          RoutingRoute(routeUid: 'GMB:5:O:1', operatorCode: 'GMB', mode: 'gmb', routeCode: '5', bound: 'O', svcType: '1', bbiSchemeId: 'GMB_M'),
          RoutingRoute(routeUid: 'MTR:TWL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TWL', bound: 'O', svcType: '1', bbiSchemeId: 'MTR_M'),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'KMB:1:O:1', seq: 1, stopUid: 'S1'),
          RoutingRouteStop(routeUid: 'KMB:1:O:1', seq: 2, stopUid: 'S2'),
          RoutingRouteStop(routeUid: 'KMB:2:O:1', seq: 1, stopUid: 'S2'),
          RoutingRouteStop(routeUid: 'KMB:2:O:1', seq: 2, stopUid: 'S3'),
          RoutingRouteStop(routeUid: 'KMB:2:O:1', seq: 3, stopUid: 'S4'),
          RoutingRouteStop(routeUid: 'GMB:5:O:1', seq: 1, stopUid: 'S1'),
          RoutingRouteStop(routeUid: 'GMB:5:O:1', seq: 2, stopUid: 'S2'),
          RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 1, stopUid: 'S2'),
          RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 2, stopUid: 'S3'),
        ],
        fareStages: const [
          RoutingFareStage(routeUid: 'KMB:1:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 600),
          // One-way full $14.0 vs two-way short section S2->S3 $8.6
          RoutingFareStage(routeUid: 'KMB:2:O:1', fromSeq: 1, toSeq: 3, dayType: 'ALL', fareFullCents: 1400),
          RoutingFareStage(routeUid: 'KMB:2:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 860, isTwoWaySection: true),
          RoutingFareStage(routeUid: 'GMB:5:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 400),
          RoutingFareStage(routeUid: 'MTR:TWL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1060),
        ],
        explicitBbiDiscounts: const [
          ExplicitBbiDiscount(
            fromSchemeId: 'BUS_A',
            toSchemeId: 'BUS_B',
            discountCents: 420,
            discountOrder: BbiDiscountOrder.beforeConcession,
          ),
          ExplicitBbiDiscount(
            fromSchemeId: 'GMB_M',
            toSchemeId: 'MTR_M',
            discountCents: 50,
            discountOrder: BbiDiscountOrder.afterConcession,
          ),
        ],
      );

      final res = JourneyRouter(graph).plan(
        RoutingQuery(
          origin: VenueAnchor.centroid(id: 'o', nameEn: 'S1', lat: 22.3000, lon: 114.1700),
          destination: VenueAnchor.centroid(id: 'd', nameEn: 'S3', lat: 22.3200, lon: 114.1700),
          departureTime: DateTime(2026, 12, 28, 11, 0),
          fareProfile: FareProfile.joyYou,
          config: const RoutingConfig(enforceDominance: false),
        ),
      );

      final all = [...res.itineraries, ...res.fallbackItineraries];
      final busPath = all.firstWhere((it) =>
          it.transitLegs.length == 2 &&
          it.transitLegs[0].routeCode == '1' &&
          it.transitLegs[1].routeCode == '2');
      // Leg 1: $6.0 -> $2.0; Leg 2: two-way $8.6 - $4.2 = $4.4 -> $2.0; total = $4.0
      expect(busPath.transitLegs[0].fareCents, equals(200));
      expect(busPath.transitLegs[1].adultFareCents, equals(860));
      expect(busPath.transitLegs[1].fareCents, equals(200));
      expect(busPath.totalFareCents, equals(400));

      final mtrPath = all.firstWhere((it) =>
          it.transitLegs.length == 2 &&
          it.transitLegs[0].routeCode == '5' &&
          it.transitLegs[1].routeCode == 'TWL');
      // Leg 1: $4.0 -> $2.0; Leg 2: JoyYou($10.6)=$2.1 - $0.5 = $1.6; total = $3.6
      expect(mtrPath.transitLegs[0].fareCents, equals(200));
      expect(mtrPath.transitLegs[1].adultFareCents, equals(1060));
      expect(mtrPath.transitLegs[1].fareCents, equals(160));
      expect(mtrPath.totalFareCents, equals(360));
    });
  });

  group('JourneyPlannerScreen JoyYou toggle widget test', () {
    late Directory tempDir;
    late DatabaseManager dbManager;
    late TransitRepository repo;

    setUpAll(() {
      sqfliteFfiInit();
    });

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('hophk_t18b_ui_');
      final seedBytes = File('assets/seed/hophk_seed.db').readAsBytesSync();
      dbManager = DatabaseManager(
        dbFactory: databaseFactoryFfi,
        rootDirectory: tempDir,
        seedBytesLoader: () async => seedBytes,
      );
      await dbManager.initialize();
      repo = TransitRepository(dbManager);
    });

    tearDown(() async {
      await dbManager.close();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    testWidgets('defaults to Adult, toggles to JoyYou (\$2/20%), flags excluded AEL leg, shows BBI footnote', (tester) async {
      tester.view.physicalSize = const Size(412, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final graph = RoutingGraph(
        stops: const [
          RoutingStop(stopUid: 'MTR:HOK', operatorCode: 'MTR', mode: 'mtr', stopCode: 'HOK', nameZh: '香港', nameEn: 'Hong Kong', lat: 22.2850, lon: 114.1580),
          RoutingStop(stopUid: 'MTR:TSY', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TSY', nameZh: '青衣', nameEn: 'Tsing Yi', lat: 22.3585, lon: 114.1070),
          RoutingStop(stopUid: 'AEL:HOK', operatorCode: 'AEL', mode: 'ael', stopCode: 'HOK', nameZh: '香港機鐵', nameEn: 'Hong Kong AEL', lat: 22.2851, lon: 114.1581),
          RoutingStop(stopUid: 'AEL:TSY', operatorCode: 'AEL', mode: 'ael', stopCode: 'TSY', nameZh: '青衣機鐵', nameEn: 'Tsing Yi AEL', lat: 22.3586, lon: 114.1071),
        ],
        routes: const [
          RoutingRoute(routeUid: 'MTR:TCL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TCL', bound: 'O', svcType: '1'),
          RoutingRoute(routeUid: 'AEL:AEL:O:1', operatorCode: 'AEL', mode: 'ael', routeCode: 'AEL', bound: 'O', svcType: '1'),
        ],
        routeStops: const [
          RoutingRouteStop(routeUid: 'MTR:TCL:O:1', seq: 1, stopUid: 'MTR:HOK'),
          RoutingRouteStop(routeUid: 'MTR:TCL:O:1', seq: 2, stopUid: 'MTR:TSY'),
          RoutingRouteStop(routeUid: 'AEL:AEL:O:1', seq: 1, stopUid: 'AEL:HOK'),
          RoutingRouteStop(routeUid: 'AEL:AEL:O:1', seq: 2, stopUid: 'AEL:TSY'),
        ],
        fareStages: const [
          RoutingFareStage(routeUid: 'MTR:TCL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 1100),
          RoutingFareStage(routeUid: 'AEL:AEL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 6500),
        ],
      );

      final orig = const TransitStop(stopUid: 'MTR:HOK', operatorCode: 'MTR', mode: 'mtr', stopCode: 'HOK', nameZh: '香港', nameEn: 'Hong Kong', lat: 22.2850, lon: 114.1580);
      final dest = const TransitStop(stopUid: 'MTR:TSY', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TSY', nameZh: '青衣', nameEn: 'Tsing Yi', lat: 22.3585, lon: 114.1070);
      final etaCoord = EtaCoordinator(httpClient: MockClient((_) async => http.Response('err', 500)));
      addTearDown(etaCoord.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dbManager,
            repository: repo,
            etaCoordinator: etaCoord,
            initialGraph: graph,
            initialOrigin: orig,
            initialDestination: dest,
            initialDepartureTime: DateTime(2026, 12, 28, 11, 0),
            enableEtaEnrichment: false,
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('planner_go_button')));
      await tester.pumpAndSettle();

      // Default Adult shows $11.0; BBI gap notes live inside the ⓘ info dialog per T21.
      expect(find.text('\$11.0'), findsWidgets);
      expect(find.textContaining('長者優惠 \$'), findsNothing);
      await tester.scrollUntilVisible(
        find.byKey(const Key('planner_bbi_info_link')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.byKey(const Key('planner_bbi_info_link')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('planner_bbi_info_link')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('planner_info_dialog')), findsOneWidget);
      expect(
        find.textContaining('non-AMS GMB, MTR↔bus/AEL, kaito, Ferry'),
        findsOneWidget,
      );
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      // Select JoyYou ($2/20%) via planner_fare_dropdown -> auto re-plans.
      final fareDropdown = find.byKey(const Key('planner_fare_dropdown'));
      await tester.tap(fareDropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('長者').last);
      await tester.pumpAndSettle();

      await tester.drag(find.byType(ListView).first, const Offset(0, 600));
      await tester.pumpAndSettle();
      expect(find.text('長者優惠 \$2.2'), findsWidgets);
      expect(find.textContaining('長者優惠 (\$2/20%)'), findsWidgets);

      // Expand Fallback tile to verify AEL shows 全費（不適用優惠） and full $65.0.
      final fbTile = find.byKey(const Key('planner_fallbacks_tile'));
      await tester.scrollUntilVisible(
        fbTile,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(fbTile);
      await tester.pumpAndSettle();
      await tester.tap(fbTile);
      await tester.pumpAndSettle();
      final aelHeader = find.text('長者優惠 \$65.0');
      if (aelHeader.evaluate().isNotEmpty) {
        await tester.scrollUntilVisible(
          aelHeader.first,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(aelHeader.first);
        await tester.pumpAndSettle();
      }
      expect(find.text('全費（不適用優惠）'), findsWidgets);
    });
  });
}

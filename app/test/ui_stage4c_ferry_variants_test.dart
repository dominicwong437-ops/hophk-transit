import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/routing/ferry_variant_logic.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  const ordStd = FerryVariantOption(
    variantCode: 'ORD',
    fareClass: 'STD',
    label: '普通渡輪 · 普通位',
    fareCents: 1720,
    waitSec: 300,
    sailingSec: 3300, // 55m
    downstreamSec: 300,
    headwaySec: 1800,
    nextSailingLabel: '下班 10:05',
  );
  const ordDeluxe = FerryVariantOption(
    variantCode: 'ORD',
    fareClass: 'DELUXE',
    label: '普通渡輪 · 豪華位',
    fareCents: 2680,
    waitSec: 300,
    sailingSec: 3300, // 55m
    downstreamSec: 300,
    headwaySec: 1800,
    nextSailingLabel: '下班 10:05',
  );
  const fastStd = FerryVariantOption(
    variantCode: 'FAST',
    fareClass: 'STD',
    label: '高速船',
    fareCents: 3390,
    waitSec: 300,
    sailingSec: 2100, // 35m
    downstreamSec: 300,
    headwaySec: 1800,
    nextSailingLabel: '下班 10:15',
  );

  group('UI Stage 4c — filterFerryVariantsForRankMode (5 rules)', () {
    test('(a) cheapest returns ONLY the single cheapest class of cheapest vessel', () {
      final filtered = filterFerryVariantsForRankMode(
        options: const [ordStd, ordDeluxe, fastStd],
        rankMode: PlannerRankMode.cheapest,
      );
      expect(filtered.length, 1);
      expect(filtered.first.id, 'ORD_STD');
      expect(filtered.first.label, '普通渡輪 · 普通位');
    });

    test('(b) fastest when slow arrives earlier returns slow classes ONLY (普通位 + 豪華位, no fast)', () {
      // Slow leaves immediately (wait=60, sail=2400 -> 2460), fast waits long (wait=1800, sail=1800 -> 3600).
      const slowEarlierStd = FerryVariantOption(
        variantCode: 'ORD',
        fareClass: 'STD',
        label: '普通渡輪 · 普通位',
        fareCents: 1720,
        waitSec: 60,
        sailingSec: 2400,
        downstreamSec: 300,
      );
      const slowEarlierDeluxe = FerryVariantOption(
        variantCode: 'ORD',
        fareClass: 'DELUXE',
        label: '普通渡輪 · 豪華位',
        fareCents: 2680,
        waitSec: 60,
        sailingSec: 2400,
        downstreamSec: 300,
      );
      const fastLater = FerryVariantOption(
        variantCode: 'FAST',
        fareClass: 'STD',
        label: '高速船',
        fareCents: 3390,
        waitSec: 1800,
        sailingSec: 1800,
        downstreamSec: 300,
      );
      final filtered = filterFerryVariantsForRankMode(
        options: const [slowEarlierStd, slowEarlierDeluxe, fastLater],
        rankMode: PlannerRankMode.fastest,
      );
      expect(filtered.map((v) => v.id).toList(), ['ORD_STD', 'ORD_DELUXE']);
    });

    test('(c) fastest when fast arrives earlier returns fast ONLY', () {
      final filtered = filterFerryVariantsForRankMode(
        options: const [ordStd, ordDeluxe, fastStd],
        rankMode: PlannerRankMode.fastest,
      );
      expect(filtered.map((v) => v.id).toList(), ['FAST_STD']);
    });

    test('(d) fastest on exact arrival-time tie returns BOTH fast & slow and all classes', () {
      // Both arrive at 3000s total (slow: 0+2700+300; fast: 900+1800+300).
      const slowTieStd = FerryVariantOption(
        variantCode: 'ORD',
        fareClass: 'STD',
        label: '普通渡輪 · 普通位',
        fareCents: 1720,
        waitSec: 0,
        sailingSec: 2700,
        downstreamSec: 300,
      );
      const slowTieDeluxe = FerryVariantOption(
        variantCode: 'ORD',
        fareClass: 'DELUXE',
        label: '普通渡輪 · 豪華位',
        fareCents: 2680,
        waitSec: 0,
        sailingSec: 2700,
        downstreamSec: 300,
      );
      const fastTie = FerryVariantOption(
        variantCode: 'FAST',
        fareClass: 'STD',
        label: '高速船',
        fareCents: 3390,
        waitSec: 900,
        sailingSec: 1800,
        downstreamSec: 300,
      );
      final filtered = filterFerryVariantsForRankMode(
        options: const [slowTieStd, slowTieDeluxe, fastTie],
        rankMode: PlannerRankMode.fastest,
      );
      expect(
        filtered.map((v) => v.id).toList(),
        ['ORD_STD', 'ORD_DELUXE', 'FAST_STD'],
      );
    });

    test('(e) fewestTransfers and leastWalking return ALL unrestricted variants', () {
      final ft = filterFerryVariantsForRankMode(
        options: const [ordStd, ordDeluxe, fastStd],
        rankMode: PlannerRankMode.fewestTransfers,
      );
      final lw = filterFerryVariantsForRankMode(
        options: const [ordStd, ordDeluxe, fastStd],
        rankMode: PlannerRankMode.leastWalking,
      );
      expect(ft.map((v) => v.id).toList(), ['ORD_STD', 'ORD_DELUXE', 'FAST_STD']);
      expect(lw.map((v) => v.id).toList(), ['ORD_STD', 'ORD_DELUXE', 'FAST_STD']);
    });

    test('officialFerryVariantLabel preserves exact operator names incl. Star Ferry UPPER/LOWER', () {
      expect(officialFerryVariantLabel(variantCode: 'ORD', fareClass: 'STD'), '普通渡輪 · 普通位');
      expect(officialFerryVariantLabel(variantCode: 'ORD', fareClass: 'DELUXE'), '普通渡輪 · 豪華位');
      expect(officialFerryVariantLabel(variantCode: 'FAST', fareClass: 'STD'), '高速船');
      expect(officialFerryVariantLabel(variantCode: 'ORD', fareClass: 'UPPER', isStarFerry: true), '上層');
      expect(officialFerryVariantLabel(variantCode: 'ORD', fareClass: 'LOWER', isStarFerry: true), '下層');
    });

    test('loadFerryVariantsForRoute returns [] safely when ferry_variant table is absent (v3-LKG)', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      addTearDown(db.close);
      final res = await loadFerryVariantsForRoute(
        db,
        routeCode: '7005',
        bound: 'O',
        fromStopCode: 'CEN',
        toStopCode: 'CC',
        dayType: 'WEEKDAY',
      );
      expect(res, isEmpty);
    });
  });

  group('UI Stage 4c — Interactive Ferry Variant Pills Widget Test', () {
    testWidgets('switching 普通位 -> 豪華位 -> 高速船 updates duration, fare, arrival/timeline, ETA line, and 最快/最平 badges', (tester) async {
      // Tie arrival time so fastest mode shows ALL 3 variants (普通位, 豪華位, 高速船).
      const vOrdStd = FerryVariantOption(
        variantCode: 'ORD',
        fareClass: 'STD',
        label: '普通渡輪 · 普通位',
        fareCents: 1720,
        waitSec: 0,
        sailingSec: 2700, // 45m -> total 45m
        downstreamSec: 0,
        nextSailingLabel: '下班 10:00（普通）',
      );
      const vOrdDeluxe = FerryVariantOption(
        variantCode: 'ORD',
        fareClass: 'DELUXE',
        label: '普通渡輪 · 豪華位',
        fareCents: 2680,
        waitSec: 0,
        sailingSec: 2700, // 45m -> total 45m
        downstreamSec: 0,
        nextSailingLabel: '下班 10:00（豪華）',
      );
      const vFast = FerryVariantOption(
        variantCode: 'FAST',
        fareClass: 'STD',
        label: '高速船',
        fareCents: 3390,
        waitSec: 600, // 10m wait
        sailingSec: 2100, // 35m sail -> 45m total (exact tie!)
        downstreamSec: 0,
        nextSailingLabel: '下班 10:10（高速）',
      );

      // Ferry itinerary (45m, $17.2 initially) vs Bus itinerary (50m, $22.0).
      const ferryItin = JourneyItinerary(
        legs: [
          TransitLeg(
            routeUid: 'FERRY:7005:O:1',
            operatorCode: 'FERRY',
            mode: 'ferry',
            routeCode: '7005',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'PIER_CEN',
            fromStopName: '中環5號碼頭',
            fromSeq: 1,
            toStopUid: 'PIER_CC',
            toStopName: '長洲碼頭',
            toSeq: 2,
            waitSec: 0,
            inVehicleSec: 2700,
            fareCents: 1720,
            fareKnown: true,
          ),
        ],
        totalTimeSec: 2700,
        totalWalkMeters: 0,
        totalWalkSec: 0,
        totalFareCents: 1720,
        transfers: 0,
        signature: 'FERRY_7005',
      );
      const altItin = JourneyItinerary(
        legs: [
          TransitLeg(
            routeUid: 'KMB:ALT:O:1',
            operatorCode: 'KMB',
            mode: 'bus',
            routeCode: 'ALT',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'S1',
            fromStopName: '中環',
            fromSeq: 1,
            toStopUid: 'S2',
            toStopName: '東涌',
            toSeq: 2,
            waitSec: 0,
            inVehicleSec: 3000, // 50m
            fareCents: 2200, // $22.0
            fareKnown: true,
          ),
        ],
        totalTimeSec: 3000,
        totalWalkMeters: 0,
        totalWalkSec: 0,
        totalFareCents: 2200,
        transfers: 0,
        signature: 'ALT_BUS',
      );
      const result = RoutingResult(
        itineraries: [ferryItin, altItin],
        stats: RoutingStats(
          elapsedMicros: 100,
          expandedStates: 2,
          prunedSchedule: 0,
          prunedBacktrack: 0,
          prunedDominance: 0,
          walkCacheHits: 0,
          walkCacheMisses: 0,
          candidatesBeforePareto: 2,
        ),
      );

      final dm = DatabaseManager();
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dm,
            repository: TransitRepository(dm),
            etaCoordinator: EtaCoordinator(),
            initialDepartureTime: DateTime(2026, 12, 28, 10, 0),
            initialResult: result,
            initialFerryVariants: const {
              'FERRY_7005': [vOrdStd, vOrdDeluxe, vFast],
            },
            enableEtaEnrichment: false,
            autoRefreshInterval: Duration.zero,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Initially 普通位 ($17.2) is selected -> ferry card shows 最平 ($17.2 < $22.0) and 最快 (45m < 50m).
      expect(find.byKey(const Key('ferry_variant_selector')), findsOneWidget);
      expect(find.byKey(const Key('ferry_variant_pill_ORD_STD')), findsOneWidget);
      expect(find.byKey(const Key('ferry_variant_pill_ORD_DELUXE')), findsOneWidget);
      expect(find.byKey(const Key('ferry_variant_pill_FAST_STD')), findsOneWidget);
      expect(find.text('HK\$17.2'), findsWidgets);
      expect(find.textContaining('下班 10:00（普通）'), findsOneWidget);

      // Tap 豪華位 ($26.8): fare jumps to $26.8, ETA line updates, ALT bus ($22.0) becomes cheapest!
      await tester.scrollUntilVisible(
        find.byKey(const Key('ferry_variant_pill_ORD_DELUXE')),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ferry_variant_pill_ORD_DELUXE')));
      await tester.pumpAndSettle();
      expect(find.text('HK\$26.8'), findsWidgets);
      expect(find.textContaining('下班 10:00（豪華）'), findsOneWidget);

      // Tap 高速船 ($33.9, 10m wait + 35m sail = 45m -> boarding shifts to 10:10, arrival 10:45).
      await tester.scrollUntilVisible(
        find.byKey(const Key('ferry_variant_pill_FAST_STD')),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ferry_variant_pill_FAST_STD')));
      await tester.pumpAndSettle();
      expect(find.text('HK\$33.9'), findsWidgets);
      expect(find.textContaining('下班 10:10（高速）'), findsOneWidget);
      expect(find.text('10:00'), findsOneWidget);
      expect(find.text('10:45'), findsNWidgets(2));
      expect(find.text('45 分鐘 · 10:45 到達'), findsOneWidget);

      // Switch to 最平 rank mode -> only single cheapest class (普通位) allowed!
      await tester.scrollUntilVisible(
        find.byKey(const Key('planner_rank_cheapest')),
        -200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('planner_rank_cheapest')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('ferry_variant_pill_ORD_STD')), findsOneWidget);
      expect(find.byKey(const Key('ferry_variant_pill_ORD_DELUXE')), findsNothing);
      expect(find.byKey(const Key('ferry_variant_pill_FAST_STD')), findsNothing);
    });
  });
}

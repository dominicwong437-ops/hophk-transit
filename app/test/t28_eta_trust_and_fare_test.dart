import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/eta/eta_trust.dart';
import 'package:hophk_transit/places/place_models.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeEtaCoordinator extends EtaCoordinator {
  _FakeEtaCoordinator(this._handler);

  final Future<EtaResult> Function(EtaQuery query, int callIndex) _handler;
  int calls = 0;

  @override
  Future<EtaResult> fetchEta(EtaQuery query) {
    final idx = ++calls;
    return _handler(query, idx);
  }

  @override
  Future<List<EtaResult>> fetchBatch(List<EtaQuery> queries) async {
    return Future.wait(queries.map(fetchEta));
  }
}

TransitRoute _sampleRoute() => const TransitRoute(
      routeUid: 'KMB:1A:O:1',
      operatorCode: 'KMB',
      mode: 'bus',
      routeCode: '1A',
      bound: 'O',
      svcType: '1',
      isJointOp: false,
      origZh: '尖沙咀碼頭',
      origEn: 'Star Ferry',
      destZh: '中秀茂坪',
      destEn: 'Sau Mau Ping (Central)',
    );

RouteStopEntry _sampleStopEntry() => const RouteStopEntry(
      routeUid: 'KMB:1A:O:1',
      seq: 1,
      hasEta: true,
      stop: TransitStop(
        stopUid: 'KMB:S1',
        operatorCode: 'KMB',
        mode: 'bus',
        stopCode: 'S1',
        nameZh: '尖沙咀碼頭',
        nameEn: 'Star Ferry',
        lat: 22.2938,
        lon: 114.1687,
      ),
    );

EtaResult _liveResult({required DateTime ts, int etaMin = 5}) => EtaResult(
      operatorCode: 'KMB',
      status: EtaStatus.live,
      entries: [
        EtaEntry(
          etaTime: ts.add(Duration(minutes: etaMin)),
          minutes: etaMin,
          destinationEn: 'Sau Mau Ping',
          destinationZh: '中秀茂坪',
        ),
      ],
      fetchedAt: ts,
      dataTimestamp: ts,
      isStale: false,
    );

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('eta_trust helpers compute age, >120s staleness, labels, and source kind', () {
    final base = DateTime.utc(2026, 12, 27, 4, 0, 0);
    final fresh = _liveResult(ts: base);
    expect(etaAge(fresh, now: base.add(const Duration(seconds: 45))).inSeconds, 45);
    expect(isEtaTrustStale(fresh, now: base.add(const Duration(seconds: 120))), isFalse);
    expect(isEtaTrustStale(fresh, now: base.add(const Duration(seconds: 121))), isTrue);
    expect(formatEtaAgeLabel(const Duration(seconds: 45)), 'Updated 45s ago');
    expect(formatEtaAgeLabel(const Duration(minutes: 3)), 'Updated 3m ago');
    expect(etaSourceKindLabel(fresh), 'Live');
    expect(
      etaSourceKindLabel(EtaResult(
        operatorCode: 'FERRY',
        status: EtaStatus.staticOnly,
        entries: const [],
        fetchedAt: base,
      )),
      'Scheduled',
    );
    expect(
      etaSourceKindLabel(EtaResult(
        operatorCode: 'KMB',
        status: EtaStatus.stale,
        entries: const [],
        fetchedAt: base,
      )),
      'Stale',
    );
  });

  testWidgets('RouteDetailScreen renders live inline ETA and shows honest fallback on error', (tester) async {
    final now = DateTime.utc(2026, 12, 27, 4, 0, 0);
    final route = _sampleRoute();
    final stopEntry = _sampleStopEntry();

    final liveCoord = _FakeEtaCoordinator(
      (_, __) async => _liveResult(ts: now, etaMin: 4),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          initialRouteUid: route.routeUid,
          repository: TransitRepository(DatabaseManager()),
          etaCoordinator: liveCoord,
          nowFn: () => now,
          initialDetail: RouteDetail(
            route: route,
            stops: [stopEntry],
            firstLast: const [],
            siblingDirections: const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(liveCoord.calls, 1);
    expect(find.byKey(const Key('route_detail_inline_eta_1')), findsOneWidget);
    expect(find.text('4 分'), findsOneWidget);

    // Error response -> honest 班次未提供 (never fake countdowns or crash).
    final errCoord = _FakeEtaCoordinator(
      (_, __) async => EtaResult(
        operatorCode: 'KMB',
        status: EtaStatus.error,
        entries: const [],
        fetchedAt: now.add(const Duration(seconds: 2)),
        message: 'Temporary error',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        key: const ValueKey('err_case'),
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          initialRouteUid: route.routeUid,
          repository: TransitRepository(DatabaseManager()),
          etaCoordinator: errCoord,
          nowFn: () => now,
          initialDetail: RouteDetail(
            route: route,
            stops: [stopEntry],
            firstLast: const [],
            siblingDirections: const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('班次未提供'), findsOneWidget);
  });

  testWidgets('RouteDetailScreen styles stale (>120s) inline ETA with stale chip colors', (tester) async {
    final ts = DateTime.utc(2026, 12, 27, 4, 0, 0);
    final now = ts.add(const Duration(seconds: 150));
    final route = _sampleRoute();
    final stopEntry = _sampleStopEntry();
    final staleResult = EtaResult(
      operatorCode: 'KMB',
      status: EtaStatus.stale,
      isStale: true,
      fetchedAt: now,
      dataTimestamp: ts,
      entries: [
        EtaEntry(
          etaTime: now.add(const Duration(minutes: 6)),
          minutes: 6,
          destinationEn: 'Sau Mau Ping',
        ),
      ],
    );
    final coord = _FakeEtaCoordinator((_, __) async => staleResult);

    await tester.pumpWidget(
      MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          initialRouteUid: route.routeUid,
          repository: TransitRepository(DatabaseManager()),
          etaCoordinator: coord,
          nowFn: () => now,
          initialDetail: RouteDetail(
            route: route,
            stops: [stopEntry],
            firstLast: const [],
            siblingDirections: const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final chip = tester.widget<Container>(
      find.byKey(const Key('route_detail_inline_eta_1')),
    );
    final dec = chip.decoration! as BoxDecoration;
    expect(dec.color, HopHkColors.light.etaStaleBg);
    expect(find.text('6 分'), findsOneWidget);
  });

  testWidgets('JourneyPlannerScreen shows fare breakdown (BBI + JoyYou excluded + unknown!=0) and reverse preserves datetime', (tester) async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    late Directory tempDir;
    late DatabaseManager dm;
    await tester.runAsync(() async {
      tempDir = Directory.systemTemp.createTempSync('hophk_t28_');
      final seedBytes = await File('assets/seed/hophk_seed.db').readAsBytes();
      dm = DatabaseManager(
        dbFactory: databaseFactoryFfi,
        rootDirectory: tempDir,
        seedBytesLoader: () async => seedBytes,
      );
      await dm.initialize();
    });
    final repo = TransitRepository(dm);
    final coord = _FakeEtaCoordinator((_, __) async => _liveResult(ts: DateTime.utc(2026, 12, 27, 4, 0, 0)));

    const origPlace = PlaceResult(
      id: 'p1',
      nameEn: 'Origin Place',
      nameZh: '起點',
      addressEn: 'Addr 1',
      addressZh: '地址1',
      districtEn: 'Central',
      districtZh: '中環',
      lat: 22.2819,
      lon: 114.1580,
      sourceId: 'dpo_als_lookup',
      sourceLabel: 'ALS',
    );
    final destStop = _sampleStopEntry().stop;
    final fixedDt = DateTime(2026, 12, 27, 9, 30);

    const sampleItin = JourneyItinerary(
      legs: [
        TransitLeg(
          routeUid: 'FERRY:7005:O:1',
          operatorCode: 'FERRY',
          mode: 'ferry',
          routeCode: '7005',
          bound: 'O',
          routeClass: RouteClass.regular,
          fromStopUid: 'FERRY:P1',
          fromStopName: 'Central Pier 5',
          toStopUid: 'FERRY:CC',
          toStopName: 'Cheung Chau',
          fromSeq: 1,
          toSeq: 2,
          waitSec: 300,
          inVehicleSec: 2100,
          fareCents: 1480,
          fareKnown: true,
          bbiAppliedCents: 200,
          deluxeConcessionExcluded: true,
        ),
        TransitLeg(
          routeUid: 'KMB:999:O:1',
          operatorCode: 'KMB',
          mode: 'bus',
          routeCode: '999',
          bound: 'O',
          routeClass: RouteClass.regular,
          fromStopUid: 'KMB:A',
          fromStopName: 'Stop A',
          toStopUid: 'KMB:B',
          toStopName: 'Stop B',
          fromSeq: 1,
          toSeq: 3,
          waitSec: 240,
          inVehicleSec: 600,
          fareCents: null,
          fareKnown: false,
        ),
      ],
      totalTimeSec: 3240,
      totalWalkMeters: 120,
      totalWalkSec: 100,
      totalFareCents: null,
      fareStatus: FareStatus.unknown,
      fareProfile: FareProfile.joyYou,
      transfers: 1,
      signature: 't28-sample',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: JourneyPlannerScreen(
          databaseManager: dm,
          repository: repo,
          etaCoordinator: coord,
          initialOrigin: null,
          externalOriginPlace: origPlace,
          initialDestination: destStop,
          initialDepartureTime: fixedDt,
          initialResult: const RoutingResult(
            itineraries: [sampleItin],
            fallbackItineraries: [],
            stats: RoutingStats(
              elapsedMicros: 1000,
              expandedStates: 1,
              prunedSchedule: 0,
              prunedBacktrack: 0,
              prunedDominance: 0,
              walkCacheHits: 0,
              walkCacheMisses: 0,
              candidatesBeforePareto: 1,
            ),
          ),
          enableEtaEnrichment: false,
          autoRefreshInterval: Duration.zero,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Fare breakdown assertions
    expect(find.byKey(const Key('itinerary_fare_breakdown')), findsOneWidget);
    expect(find.byKey(const Key('fare_breakdown_bbi')), findsOneWidget);
    expect(find.text('已扣轉乘優惠 HK\$2.0'), findsOneWidget);
    expect(find.byKey(const Key('fare_breakdown_joyyou_excluded')), findsOneWidget);
    expect(find.textContaining('7005 豪華位'), findsOneWidget);
    expect(find.byKey(const Key('fare_breakdown_total')), findsOneWidget);
    expect(find.text('車費未提供'), findsWidgets);

    // One-tap reverse swap preserves datetime string (12/27 09:30)
    expect(find.textContaining('09:30'), findsWidgets);
    await tester.tap(find.byKey(const Key('planner_swap_button')));
    await tester.pumpAndSettle();
    expect(find.textContaining('09:30'), findsWidgets);
    expect(
      find.descendant(
        of: find.byKey(const Key('planner_dest_field')),
        matching: find.textContaining('Origin Place'),
      ),
      findsOneWidget,
    );

    await tester.runAsync(() => dm.close());
    tempDir.deleteSync(recursive: true);
  });

  testWidgets('T28-fix1: fare breakdown reconciles sum(legs) - BBI == total (Adult + JoyYou) and shows A-route exclusion', (tester) async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    late Directory tempDir;
    late DatabaseManager dm;
    await tester.runAsync(() async {
      tempDir = Directory.systemTemp.createTempSync('hophk_t28f1_');
      final seedBytes = await File('assets/seed/hophk_seed.db').readAsBytes();
      dm = DatabaseManager(
        dbFactory: databaseFactoryFfi,
        rootDirectory: tempDir,
        seedBytesLoader: () async => seedBytes,
      );
      await dm.initialize();
    });
    final repo = TransitRepository(dm);
    final coord = _FakeEtaCoordinator((_, __) async => _liveResult(ts: DateTime.utc(2026, 12, 27, 4, 0, 0)));

    // Case 1: Adult itinerary with BBI. Final displayed legs: 10.0 + 4.0 == 14.0; saving = 2.0.
    const adultItin = JourneyItinerary(
      legs: [
        TransitLeg(
          routeUid: 'KMB:1:O:1',
          operatorCode: 'KMB',
          mode: 'bus',
          routeCode: '1',
          bound: 'O',
          routeClass: RouteClass.regular,
          fromStopUid: 'KMB:A',
          fromStopName: 'Stop A',
          toStopUid: 'KMB:B',
          toStopName: 'Stop B',
          fromSeq: 1,
          toSeq: 2,
          waitSec: 120,
          inVehicleSec: 600,
          fareCents: 1000,
          adultFareCents: 1000,
          fareKnown: true,
        ),
        TransitLeg(
          routeUid: 'CTB:2:O:1',
          operatorCode: 'CTB',
          mode: 'bus',
          routeCode: '2',
          bound: 'O',
          routeClass: RouteClass.regular,
          fromStopUid: 'CTB:B',
          fromStopName: 'Stop B',
          toStopUid: 'CTB:C',
          toStopName: 'Stop C',
          fromSeq: 1,
          toSeq: 2,
          waitSec: 180,
          inVehicleSec: 600,
          fareCents: 400, // post-BBI (6.0 - 2.0)
          adultFareCents: 600,
          fareKnown: true,
          bbiAppliedCents: 200,
        ),
      ],
      totalTimeSec: 1500,
      totalWalkMeters: 50,
      totalWalkSec: 40,
      totalFareCents: 1400,
      fareStatus: FareStatus.known,
      fareProfile: FareProfile.adult,
      transfers: 1,
      signature: 't28f2-adult',
    );

    // Case 2: JoyYou beforeConcession BBI fixture (prod order):
    // A21 excluded (33.0) + 98D adult=1060, bbi=50, final=JoyYou(1010)=200 -> total=3500.
    // Counterfactual without BBI: JoyYou(1060)=210 -> effective saving = 210 - 200 = 10 (HK$0.1).
    const joyYouItin = JourneyItinerary(
      legs: [
        TransitLeg(
          routeUid: 'CTB:A21:O:1',
          operatorCode: 'CTB',
          mode: 'bus',
          routeCode: 'A21',
          bound: 'O',
          routeClass: RouteClass.airport,
          fromStopUid: 'CTB:X',
          fromStopName: 'Hung Hom',
          toStopUid: 'CTB:Y',
          toStopName: 'Airport',
          fromSeq: 1,
          toSeq: 5,
          waitSec: 300,
          inVehicleSec: 2400,
          fareCents: 3300,
          adultFareCents: 3300,
          fareKnown: true,
          concessionExcluded: true,
        ),
        TransitLeg(
          routeUid: 'KMB:98D:O:1',
          operatorCode: 'KMB',
          mode: 'bus',
          routeCode: '98D',
          bound: 'O',
          routeClass: RouteClass.regular,
          fromStopUid: 'KMB:Y',
          fromStopName: 'Y',
          toStopUid: 'KMB:Z',
          toStopName: 'Z',
          fromSeq: 1,
          toSeq: 3,
          waitSec: 180,
          inVehicleSec: 600,
          fareCents: 200, // JoyYou(1060 - 50 = 1010) = 200
          adultFareCents: 1060,
          fareKnown: true,
          concessionApplied: true,
          bbiAppliedCents: 50,
        ),
      ],
      totalTimeSec: 3480,
      totalWalkMeters: 80,
      totalWalkSec: 65,
      totalFareCents: 3500,
      fareStatus: FareStatus.known,
      fareProfile: FareProfile.joyYou,
      transfers: 1,
      signature: 't28f2-joyyou',
    );

    const stats = RoutingStats(
      elapsedMicros: 500,
      expandedStates: 2,
      prunedSchedule: 0,
      prunedBacktrack: 0,
      prunedDominance: 0,
      walkCacheHits: 0,
      walkCacheMisses: 0,
      candidatesBeforePareto: 2,
    );

    double parseHk(String s) => double.parse(s.replaceAll(RegExp(r'[^0-9.]'), ''));

    // Verify Adult arithmetic: sum(final legs) == total, saving == 2.0
    await tester.pumpWidget(
      MaterialApp(
        home: JourneyPlannerScreen(
          databaseManager: dm,
          repository: repo,
          etaCoordinator: coord,
          initialResult: const RoutingResult(itineraries: [adultItin], stats: stats),
          enableEtaEnrichment: false,
          autoRefreshInterval: Duration.zero,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final aLeg1 = parseHk(tester.widget<Text>(find.byKey(const Key('fare_breakdown_leg_1'))).data!);
    final aLeg2 = parseHk(tester.widget<Text>(find.byKey(const Key('fare_breakdown_leg_2'))).data!);
    final aBbiText = tester.widget<Text>(find.byKey(const Key('fare_breakdown_bbi'))).data!;
    final aTotal = parseHk(tester.widget<Text>(find.byKey(const Key('fare_breakdown_total'))).data!);
    expect(aLeg1 + aLeg2, closeTo(aTotal, 1e-6));
    expect(aBbiText, '已扣轉乘優惠 HK\$2.0');

    // Verify JoyYou beforeConcession math: 33.0 + 2.0 == 35.0; effective saving = 0.1 (NOT 0.5).
    await tester.pumpWidget(
      MaterialApp(
        home: JourneyPlannerScreen(
          key: const ValueKey('t28f2_joyyou'),
          databaseManager: dm,
          repository: repo,
          etaCoordinator: coord,
          initialResult: const RoutingResult(itineraries: [joyYouItin], stats: stats),
          enableEtaEnrichment: false,
          autoRefreshInterval: Duration.zero,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final jLeg1 = parseHk(tester.widget<Text>(find.byKey(const Key('fare_breakdown_leg_A21'))).data!);
    final jLeg2 = parseHk(tester.widget<Text>(find.byKey(const Key('fare_breakdown_leg_98D'))).data!);
    final jBbiText = tester.widget<Text>(find.byKey(const Key('fare_breakdown_bbi'))).data!;
    final jTotal = parseHk(tester.widget<Text>(find.byKey(const Key('fare_breakdown_total'))).data!);
    expect(jLeg1, closeTo(33.0, 1e-6));
    expect(jLeg2, closeTo(2.0, 1e-6));
    expect(jLeg1 + jLeg2, closeTo(jTotal, 1e-6));
    expect(jBbiText, '已扣轉乘優惠 HK\$0.1');
    expect(find.byKey(const Key('fare_breakdown_joyyou_excluded')), findsOneWidget);
    expect(find.textContaining('A21（除外路線）'), findsOneWidget);

    await tester.runAsync(() => dm.close());
    tempDir.deleteSync(recursive: true);
  });
}

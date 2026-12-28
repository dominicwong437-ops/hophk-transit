// T14 UI, 2-char CJK stop_alias LIKE search, fault-isolated live ETA enrichment,
// and golden screenshot tests for JourneyPlannerScreen.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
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

/// Allows minor FreeType/anti-aliasing rasterization jitter (<= 0.5%) between
/// local Linux and `ubuntu-latest` CI while still catching real layout diffs.
class _TolerantGoldenFileComparator extends LocalFileComparator {
  _TolerantGoldenFileComparator(super.testFile, {required this.maxDiffRatio});

  final double maxDiffRatio;

  @override
  Future<bool> compare(Uint8List imageBytes, Uri golden) async {
    final result = await GoldenFileComparator.compareLists(
      imageBytes,
      await getGoldenBytes(golden),
    );
    if (result.passed || result.diffPercent <= maxDiffRatio) {
      result.dispose();
      return true;
    }
    final error = await generateFailureOutput(result, golden, basedir);
    result.dispose();
    throw FlutterError(error);
  }
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 40));
  }
}

RoutingGraph _buildUiFixtureGraph() {
  return RoutingGraph(
    stops: const [
      RoutingStop(stopUid: 'MTR:CEN', operatorCode: 'MTR', mode: 'mtr', stopCode: 'CEN', nameZh: '中環', nameEn: 'Central', lat: 22.2819, lon: 114.1583),
      RoutingStop(stopUid: 'MTR:ADM', operatorCode: 'MTR', mode: 'mtr', stopCode: 'ADM', nameZh: '金鐘', nameEn: 'Admiralty', lat: 22.2790, lon: 114.1646),
      RoutingStop(stopUid: 'MTR:TST', operatorCode: 'MTR', mode: 'mtr', stopCode: 'TST', nameZh: '尖沙咀', nameEn: 'Tsim Sha Tsui', lat: 22.2975, lon: 114.1722),
      RoutingStop(stopUid: 'KMB+CTB:930X', operatorCode: 'KMB+CTB', mode: 'bus', stopCode: '930X', nameZh: '中環', nameEn: 'Central Pier', lat: 22.2820, lon: 114.1584),
      RoutingStop(stopUid: 'KMB+CTB:930X_D', operatorCode: 'KMB+CTB', mode: 'bus', stopCode: '930XD', nameZh: '尖沙咀', nameEn: 'TST Bus', lat: 22.2976, lon: 114.1723),
      RoutingStop(stopUid: 'MTR:OCP', operatorCode: 'MTR', mode: 'mtr', stopCode: 'OCP', nameZh: '海洋公園', nameEn: 'Ocean Park', lat: 22.2487, lon: 114.1749),
    ],
    routes: const [
      RoutingRoute(routeUid: 'MTR:TWL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'TWL', bound: 'O', svcType: '1'),
      RoutingRoute(routeUid: 'MTR:SIL:O:1', operatorCode: 'MTR', mode: 'mtr', routeCode: 'SIL', bound: 'O', svcType: '1'),
      RoutingRoute(routeUid: 'KMB+CTB:930X:O:1', operatorCode: 'KMB+CTB', mode: 'bus', routeCode: '930X', bound: 'O', svcType: '1', isJointOp: true),
    ],
    routeStops: const [
      RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 1, stopUid: 'MTR:CEN'),
      RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 2, stopUid: 'MTR:ADM'),
      RoutingRouteStop(routeUid: 'MTR:TWL:O:1', seq: 3, stopUid: 'MTR:TST'),
      RoutingRouteStop(routeUid: 'MTR:SIL:O:1', seq: 1, stopUid: 'MTR:ADM'),
      RoutingRouteStop(routeUid: 'MTR:SIL:O:1', seq: 2, stopUid: 'MTR:OCP'),
      RoutingRouteStop(routeUid: 'KMB+CTB:930X:O:1', seq: 1, stopUid: 'KMB+CTB:930X'),
      RoutingRouteStop(routeUid: 'KMB+CTB:930X:O:1', seq: 2, stopUid: 'KMB+CTB:930X_D'),
    ],
    fareStages: const [
      RoutingFareStage(routeUid: 'MTR:TWL:O:1', fromSeq: 1, toSeq: 3, dayType: 'ALL', fareFullCents: 1100),
      RoutingFareStage(routeUid: 'MTR:SIL:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 620),
      RoutingFareStage(routeUid: 'KMB+CTB:930X:O:1', fromSeq: 1, toSeq: 2, dayType: 'ALL', fareFullCents: 2580),
    ],
    frequencies: const [
      RoutingFrequency(routeUid: 'MTR:TWL:O:1', serviceId: 'ALL', startTime: '06:00:00', endTime: '23:59:00', headwaySec: 180),
      RoutingFrequency(routeUid: 'MTR:SIL:O:1', serviceId: 'ALL', startTime: '06:00:00', endTime: '23:59:00', headwaySec: 240),
      RoutingFrequency(routeUid: 'KMB+CTB:930X:O:1', serviceId: 'ALL', startTime: '06:00:00', endTime: '23:59:00', headwaySec: 600),
    ],
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  late Directory tempDir;
  late DatabaseManager dbManager;
  late TransitRepository repo;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('hophk_t14_ui_');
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

  test('2-char CJK stop_alias(alias_norm) LIKE search returns exact stops', () async {
    final central = await repo.searchStops(query: '中環');
    expect(central, isNotEmpty);
    expect(central.any((s) => s.nameZh.contains('中環')), isTrue);

    final tst = await repo.searchStops(query: '尖沙');
    expect(tst, isNotEmpty);
    expect(tst.any((s) => s.nameZh.contains('尖沙')), isTrue);

    final airport = await repo.searchStops(query: 'Airport');
    expect(airport, isNotEmpty);
  });

  testWidgets('JourneyPlannerScreen swap, toggles, collapsed fallback, ETA fault isolation & golden', (tester) async {
    tester.view.physicalSize = const Size(412, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // HTTP client deliberately returns 500 to verify fault-isolated ETA enrichment never blocks offline UI.
    final failingEtaClient = MockClient((_) async => http.Response('error', 500));
    final etaCoordinator = EtaCoordinator(httpClient: failingEtaClient);
    addTearDown(etaCoordinator.dispose);

    final graph = _buildUiFixtureGraph();
    const orig = TransitStop(
      stopUid: 'MTR:CEN',
      operatorCode: 'MTR',
      mode: 'mtr',
      stopCode: 'CEN',
      nameZh: '中環',
      nameEn: 'Central',
      lat: 22.2819,
      lon: 114.1583,
    );
    const dest = TransitStop(
      stopUid: 'MTR:TST',
      operatorCode: 'MTR',
      mode: 'mtr',
      stopCode: 'TST',
      nameZh: '尖沙咀',
      nameEn: 'Tsim Sha Tsui',
      lat: 22.2975,
      lon: 114.1722,
    );

    final initialResult = JourneyRouter(graph).plan(
      RoutingQuery(
        origin: VenueAnchor.centroid(id: 'o', nameEn: 'Central', lat: 22.2819, lon: 114.1583),
        destination: VenueAnchor.centroid(id: 'd', nameEn: 'Tsim Sha Tsui', lat: 22.2975, lon: 114.1722),
        departureTime: DateTime(2026, 12, 28, 9, 0),
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: JourneyPlannerScreen(
          databaseManager: dbManager,
          repository: repo,
          etaCoordinator: etaCoordinator,
          initialGraph: graph,
          initialOrigin: orig,
          initialDestination: dest,
          initialDepartureTime: DateTime(2026, 12, 28, 9, 0),
          initialResult: initialResult,
        ),
      ),
    );
    await _settle(tester);

    // Offline Pareto card renders cleanly with fare & est. arrival even when ETA returns HTTP 500 (no redundant Estimated chip per T21)!
    expect(find.text('Estimated'), findsNothing);
    expect(find.textContaining('HK\$11.0'), findsWidgets);
    expect(find.textContaining(' 到'), findsWidgets);
    expect(find.byKey(const Key('itinerary_proportional_bar')), findsWidgets);

    final prevComparator = goldenFileComparator;
    if (prevComparator is LocalFileComparator) {
      goldenFileComparator = _TolerantGoldenFileComparator(
        prevComparator.basedir.resolve('journey_planner_ui_test.dart'),
        maxDiffRatio: 0.005,
      );
    }
    try {
      await expectLater(
        find.byType(JourneyPlannerScreen),
        matchesGoldenFile('goldens/journey_planner_screen.png'),
      );
    } finally {
      goldenFileComparator = prevComparator;
    }

    // Scroll down to verify collapsed fallback tile is rendered below primary cards.
    await tester.scrollUntilVisible(
      find.byKey(const Key('planner_fallbacks_tile')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const Key('planner_fallbacks_tile')), findsOneWidget);

    // Scroll back up to toggle holiday & bad-weather chips and swap endpoints.
    await tester.scrollUntilVisible(
      find.byKey(const Key('planner_swap_button')),
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.byKey(const Key('planner_swap_button')));
    await tester.pumpAndSettle();
    // Public Holiday chip & walk speed dropdown are no longer on main planner screen.
    expect(find.byKey(const Key('planner_holiday_chip')), findsNothing);
    expect(find.byKey(const Key('planner_walk_speed_dropdown')), findsNothing);
    await tester.tap(find.byKey(const Key('planner_swap_button')));
    await tester.pump();
    // After swap, origin field should now show Tsim Sha Tsui.
    expect(
      find.descendant(
        of: find.byKey(const Key('planner_origin_field')),
        matching: find.textContaining('Tsim Sha Tsui'),
      ),
      findsOneWidget,
    );
  });
}

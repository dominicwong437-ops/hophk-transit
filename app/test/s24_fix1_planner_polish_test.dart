import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/timeline_formatters.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('S24-Fix-1 — Pure-Dart Colour Bar & Walk Step Formatters', () {
    test('formatTransitBadgeLabel & formatMtrLineName strip operator/港鐵 prefix', () {
      expect(formatMtrLineName('ISL'), '港島綫');
      expect(formatMtrLineName('TWL'), '荃灣綫');
      expect(formatMtrLineName('TML'), '屯馬綫');
      expect(formatMtrLineName('AEL'), '機場快綫');
      expect(formatTransitBadgeLabel(operatorCode: 'MTR', routeCode: 'ISL', mode: 'mtr'), '港島綫');
      expect(formatTransitBadgeLabel(operatorCode: 'MTR', routeCode: 'TWL', mode: 'mtr'), '荃灣綫');
      expect(formatTransitBadgeLabel(operatorCode: 'KMB', routeCode: '81', mode: 'bus'), '81');
      expect(formatTransitBadgeLabel(operatorCode: 'CTB', routeCode: '962X', mode: 'bus'), '962X');
      expect(formatTransitBadgeLabel(operatorCode: 'GMB', routeCode: '28K', mode: 'gmb'), '28K');
      expect(formatTransitBadgeLabel(operatorCode: 'LRT', routeCode: '505', mode: 'lrt'), '505');
      expect(formatTransitBadgeLabel(operatorCode: 'FERRY', routeCode: '7005', mode: 'ferry'), '7005');
      expect(formatTransitBadgeLabel(operatorCode: 'TRAM', routeCode: 'W-E', mode: 'tram'), 'W-E');
    });

    test('formatWalkStepLine2 produces consistent 步行 X 分鐘（約 Y 米） format', () {
      expect(
        formatWalkStepLine2(durationMinutes: 4, distanceMeters: 280),
        '步行 4 分鐘（約 280 米）',
      );
      expect(
        formatWalkStepLine2(
          durationMinutes: 3,
          distanceMeters: 210,
          transferLabel: '步行轉乘',
          extraHints: const ['含過馬路', '含天橋或隧道'],
        ),
        '步行 3 分鐘（約 210 米） · 步行轉乘 · 含過馬路 · 含天橋或隧道',
      );
    });
  });

  group('S24-Fix-1 — Colour Bar, Collapsed Header, Timeline & Dark Mode', () {
    testWidgets('renders strict Colour Bar (no minutes, no arrows, transparent walk icon, no operator/港鐵 text)', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: ItineraryCard(
              totalMinutes: 44,
              arrivalClockLabel: '10:58',
              fareLabel: 'HK\$12.4',
              isFastest: true,
              isCheapest: true,
              hasBbiDiscount: true,
              hasSectionFare: true,
              segments: [
                const ItineraryBarSegment(
                  durationSec: 240,
                  color: Colors.transparent,
                  isWalk: true,
                ),
                ItineraryBarSegment(
                  durationSec: 900,
                  color: HopHkTheme.operatorColor('KMB'),
                  foregroundColor: HopHkTheme.operatorForeground('KMB'),
                  label: formatTransitBadgeLabel(operatorCode: 'KMB', routeCode: '81', mode: 'bus'),
                  icon: transitModeIcon(operatorCode: 'KMB', mode: 'bus'),
                ),
                ItineraryBarSegment(
                  durationSec: 1200,
                  color: HopHkTheme.mtrLineColor('ISL'),
                  foregroundColor: HopHkTheme.mtrLineForeground('ISL'),
                  label: formatTransitBadgeLabel(operatorCode: 'MTR', routeCode: 'ISL', mode: 'mtr'),
                  icon: transitModeIcon(operatorCode: 'MTR', mode: 'mtr'),
                ),
              ],
              statusTone: ServiceStatusTone.normal,
              countdownLabel: '3 分鐘後',
              boardingStopName: '沙田站',
              transferCount: 1,
              expanded: false,
              onToggleExpanded: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('44 分鐘 · 10:58 到達'), findsOneWidget);
      expect(find.text('最快'), findsOneWidget);
      expect(find.text('最平'), findsOneWidget);
      expect(find.text('轉乘優惠'), findsOneWidget);
      expect(find.text('分段'), findsOneWidget);
      expect(find.text('3 分鐘後 · 於 沙田站 上車'), findsOneWidget);

      final bar = find.byKey(const Key('itinerary_proportional_bar'));
      expect(bar, findsOneWidget);
      expect(find.descendant(of: bar, matching: find.byIcon(Icons.directions_walk_rounded)), findsOneWidget);
      expect(find.descendant(of: bar, matching: find.text('81')), findsOneWidget);
      expect(find.descendant(of: bar, matching: find.text('港島綫')), findsOneWidget);
      // Strict negative rules: no minutes, no arrows, no operator names, no 港鐵.
      expect(find.descendant(of: bar, matching: find.textContaining('分鐘')), findsNothing);
      expect(find.descendant(of: bar, matching: find.textContaining('min')), findsNothing);
      expect(find.descendant(of: bar, matching: find.textContaining('→')), findsNothing);
      expect(find.descendant(of: bar, matching: find.textContaining('九巴')), findsNothing);
      expect(find.descendant(of: bar, matching: find.textContaining('城巴')), findsNothing);
      expect(find.descendant(of: bar, matching: find.textContaining('專線小巴')), findsNothing);
      expect(find.descendant(of: bar, matching: find.textContaining('港鐵')), findsNothing);

      // Walk segment icon container must have transparent background.
      final walkIcon = find.descendant(of: bar, matching: find.byIcon(Icons.directions_walk_rounded));
      final walkContainer = tester.widget<Container>(
        find.ancestor(of: walkIcon, matching: find.byType(Container)).first,
      );
      expect(walkContainer.color, Colors.transparent);
    });

    testWidgets('expanded timeline uses consistent walk rows (Line 1 前往 above Line 2 步行), transfer step, and final destination pin', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: ItineraryCard(
                totalMinutes: 35,
                arrivalClockLabel: '10:35',
                departureClockLabel: '10:00',
                destinationLabel: '中環站',
                fareLabel: 'HK\$10.2',
                segments: const [
                  ItineraryBarSegment(durationSec: 180, color: Colors.transparent, isWalk: true),
                  ItineraryBarSegment(durationSec: 900, color: Color(0xFFC62828), label: '81', icon: Icons.directions_bus_rounded),
                ],
                statusTone: ServiceStatusTone.normal,
                countdownLabel: '即將到站',
                boardingStopName: '禾輋',
                transferCount: 1,
                expanded: true,
                onToggleExpanded: () {},
                timelineLegs: [
                  ItineraryTimelineLeg(
                    startTimeLabel: '10:00',
                    endTimeLabel: '10:03',
                    color: const Color(0xFF94A3B8),
                    isWalk: true,
                    badgeLabel: '步行',
                    fareLabel: '',
                    directionLabel: '',
                    durationLabel: formatWalkStepLine2(durationMinutes: 3, distanceMeters: 220),
                    fromStopName: '起點',
                    toStopName: '禾輋巴士站',
                    onTapWalk: () {},
                  ),
                  const ItineraryTimelineLeg(
                    startTimeLabel: '10:03',
                    endTimeLabel: '10:18',
                    color: Color(0xFFC62828),
                    isWalk: false,
                    badgeLabel: '81',
                    fareLabel: 'HK\$6.8',
                    directionLabel: '往 佐敦',
                    durationLabel: '15 分鐘',
                    fromStopName: '禾輋巴士站',
                    toStopName: '旺角站',
                    stopCount: 4,
                  ),
                  ItineraryTimelineLeg(
                    startTimeLabel: '10:18',
                    endTimeLabel: '10:21',
                    color: const Color(0xFF94A3B8),
                    isWalk: true,
                    badgeLabel: '步行',
                    fareLabel: '',
                    transferLabel: '步行轉乘',
                    directionLabel: '',
                    durationLabel: formatWalkStepLine2(
                      durationMinutes: 3,
                      distanceMeters: 150,
                      transferLabel: '步行轉乘',
                      extraHints: const ['含過馬路'],
                    ),
                    fromStopName: '旺角站',
                    toStopName: '旺角港鐵站',
                    onTapWalk: () {},
                  ),
                  const ItineraryTimelineLeg(
                    startTimeLabel: '10:21',
                    endTimeLabel: '10:35',
                    color: Color(0xFFD71920),
                    isWalk: false,
                    badgeLabel: '荃灣綫',
                    fareLabel: 'HK\$3.4',
                    directionLabel: '往 中環',
                    durationLabel: '14 分鐘',
                    fromStopName: '旺角（2 號月台）',
                    toStopName: '中環站',
                    stopCount: 5,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      // Initial walk & transfer walk both show Line 1 (前往 <target>) ABOVE Line 2 (步行 X 分鐘（約 Y 米）).
      final line1 = find.text('前往 禾輋巴士站');
      final line2 = find.text('步行 3 分鐘（約 220 米）');
      expect(line1, findsOneWidget);
      expect(line2, findsOneWidget);
      expect(tester.getTopLeft(line1).dy, lessThan(tester.getTopLeft(line2).dy));

      final tLine1 = find.text('前往 旺角港鐵站');
      final tLine2 = find.text('步行 3 分鐘（約 150 米） · 步行轉乘 · 含過馬路');
      expect(tLine1, findsOneWidget);
      expect(tLine2, findsOneWidget);
      expect(tester.getTopLeft(tLine1).dy, lessThan(tester.getTopLeft(tLine2).dy));

      // Final destination pin row.
      expect(find.byKey(const Key('timeline_final_destination_row')), findsOneWidget);
      expect(find.text('到達 中環站'), findsOneWidget);

      // Dark mode text contrast check: primary text uses HopHkDarkTokens.textPrimary (#F1F5F9).
      final destText = tester.widget<Text>(find.text('到達 中環站'));
      expect(destText.style?.color, HopHkDarkTokens.textPrimary);
    });

    testWidgets('JourneyPlannerScreen surfaces 成人/長者 & 即時出發/自訂時間 and synthesizes transfer walk between consecutive transit legs', (tester) async {
      late Directory tempDir;
      late DatabaseManager dbMgr;
      await tester.runAsync(() async {
        tempDir = Directory.systemTemp.createTempSync('hophk_s24fix1_');
        final seedBytes = File('assets/seed/hophk_seed.db').readAsBytesSync();
        dbMgr = DatabaseManager(
          dbFactory: databaseFactoryFfi,
          rootDirectory: tempDir,
          seedBytesLoader: () async => seedBytes,
        );
        await dbMgr.initialize();
      });
      addTearDown(() async {
        await dbMgr.close();
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final repo = TransitRepository(dbMgr);
      const itin = JourneyItinerary(
        legs: [
          TransitLeg(
            routeUid: 'KMB:81:O:1',
            operatorCode: 'KMB',
            mode: 'bus',
            routeCode: '81',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'S1',
            fromStopName: '禾輋',
            fromSeq: 1,
            toStopUid: 'S2',
            toStopName: '旺角',
            toSeq: 3,
            waitSec: 180,
            inVehicleSec: 600,
            fareCents: 680,
            fareKnown: true,
          ),
          TransitLeg(
            routeUid: 'MTR:TWL:O:1',
            operatorCode: 'MTR',
            mode: 'mtr',
            routeCode: 'TWL',
            bound: 'O',
            routeClass: RouteClass.regular,
            fromStopUid: 'MTR:MOK',
            fromStopName: '旺角站',
            fromSeq: 1,
            toStopUid: 'MTR:CEN',
            toStopName: '中環站',
            toSeq: 5,
            waitSec: 120,
            inVehicleSec: 720,
            fareCents: 1120,
            fareKnown: true,
          ),
        ],
        totalTimeSec: 1620,
        totalWalkMeters: 0,
        totalWalkSec: 0,
        transfers: 1,
        totalFareCents: 1800,
        signature: 's24fix1_consecutive_transit',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dbMgr,
            repository: repo,
            etaCoordinator: EtaCoordinator(),
            initialResult: const RoutingResult(
              itineraries: [itin],
              fallbackItineraries: [],
              stats: RoutingStats(
                elapsedMicros: 1000,
                expandedStates: 10,
                prunedSchedule: 0,
                prunedBacktrack: 0,
                prunedDominance: 0,
                walkCacheHits: 0,
                walkCacheMisses: 0,
                candidatesBeforePareto: 1,
              ),
            ),
            initialDepartureTime: DateTime(2026, 12, 28, 10, 0),
            enableEtaEnrichment: false,
            autoRefreshInterval: Duration.zero,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Top compact controls: 成人 / 長者 / 即時出發 / 自訂時間.
      expect(find.byKey(const Key('planner_compact_controls')), findsOneWidget);
      expect(find.text('成人'), findsOneWidget);
      expect(find.text('長者'), findsOneWidget);
      expect(find.text('即時出發'), findsOneWidget);
      expect(find.textContaining('自訂時間'), findsOneWidget);

      // Synthesized transfer walk step appears between consecutive transit legs!
      await tester.drag(find.byType(ListView).first, const Offset(0, -400));
      await tester.pumpAndSettle();
      expect(find.text('前往 旺角站'), findsOneWidget);
      expect(find.textContaining('步行轉乘'), findsOneWidget);

      // MTR line name rendered without 港鐵 prefix in both colour bar and timeline.
      expect(find.text('荃灣綫'), findsWidgets);
      expect(find.textContaining('港鐵'), findsNothing);
    });

    testWidgets('S24-Fix-1b empty state & top controls are 100% Traditional Chinese with zero dev clutter', (tester) async {
      late Directory tempDir;
      late DatabaseManager dbMgr;
      await tester.runAsync(() async {
        tempDir = Directory.systemTemp.createTempSync('hophk_s24fix1b_');
        final seedBytes = File('assets/seed/hophk_seed.db').readAsBytesSync();
        dbMgr = DatabaseManager(
          dbFactory: databaseFactoryFfi,
          rootDirectory: tempDir,
          seedBytesLoader: () async => seedBytes,
        );
        await dbMgr.initialize();
      });
      addTearDown(() async {
        await dbMgr.close();
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final repo = TransitRepository(dbMgr);
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: JourneyPlannerScreen(
            databaseManager: dbMgr,
            repository: repo,
            etaCoordinator: EtaCoordinator(),
            enableEtaEnrichment: false,
            autoRefreshInterval: Duration.zero,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Traditional Chinese UI present.
      expect(find.text('路線規劃'), findsOneWidget);
      expect(find.text('起點'), findsOneWidget);
      expect(find.text('輸入起點或地點...'), findsOneWidget);
      expect(find.text('目的地'), findsOneWidget);
      expect(find.text('輸入目的地或地點...'), findsOneWidget);
      expect(find.text('規劃路線'), findsOneWidget);
      expect(find.text('輸入起點及目的地即可規劃路線'), findsOneWidget);
      expect(find.text('成人'), findsOneWidget);
      expect(find.text('長者'), findsOneWidget);
      expect(find.text('即時出發'), findsOneWidget);
      expect(find.text('自訂時間'), findsOneWidget);
      expect(find.text('最快'), findsOneWidget);
      expect(find.text('最平'), findsOneWidget);
      expect(find.text('少轉車'), findsOneWidget);
      expect(find.text('少步行'), findsOneWidget);

      // Zero English dev clutter & removed AppBar buttons.
      expect(find.text('Journey Planner'), findsNothing);
      expect(find.text('Plan Journey'), findsNothing);
      expect(find.text('Public Holiday'), findsNothing);
      expect(find.text('1.2 m/s'), findsNothing);
      expect(find.textContaining('Tier-A'), findsNothing);
      expect(find.byKey(const Key('planner_toggle_large_text_button')), findsNothing);
      expect(find.byKey(const Key('planner_info_button')), findsNothing);
      expect(find.byKey(const Key('planner_holiday_chip')), findsNothing);
      expect(find.byKey(const Key('planner_walk_speed_dropdown')), findsNothing);
    });
  });
}

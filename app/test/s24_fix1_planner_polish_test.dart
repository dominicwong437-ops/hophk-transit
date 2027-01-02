import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/routing/hk_public_holidays.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/timeline_formatters.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('S24-Fix-1c — Pure-Dart Formatters & HK Public Holidays', () {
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

    test('isHkPublicHolidayOrSunday detects Sundays and 2026–2027 HKSAR gazetted holidays', () {
      // Sundays
      expect(isHkPublicHolidayOrSunday(DateTime(2026, 12, 27)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2027, 1, 3)), isTrue);
      // 2026 holidays
      expect(isHkPublicHolidayOrSunday(DateTime(2026, 1, 1)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2026, 2, 17)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2026, 4, 3)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2026, 7, 1)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2026, 10, 1)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2026, 12, 25)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2026, 12, 26)), isTrue);
      // 2027 holidays
      expect(isHkPublicHolidayOrSunday(DateTime(2027, 1, 1)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2027, 2, 6)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2027, 5, 13)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2027, 10, 8)), isTrue);
      expect(isHkPublicHolidayOrSunday(DateTime(2027, 12, 27)), isTrue);
      // Regular weekdays
      expect(isHkPublicHolidayOrSunday(DateTime(2026, 12, 28)), isFalse);
      expect(isHkPublicHolidayOrSunday(DateTime(2027, 1, 4)), isFalse);
    });
  });

  group('S24-Fix-1c — Compact Leg Strip, Expanded Timeline & Dark Mode', () {
    testWidgets('collapsed card renders compact leg strip (3\', 60X · 25\', 港島綫 · 8\', ferry 35\'), zero arrows, 1-line summary & chevron', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: Scaffold(
            body: ItineraryCard(
              totalMinutes: 44,
              arrivalClockLabel: '10:58',
              fareLabel: '\$20.0',
              isFastest: true,
              hasBbiDiscount: true,
              hasSectionFare: true,
              summaryLineOverride: '3 分鐘到河旺街 · 3 分鐘後有車 · 轉乘 1 次',
              segments: [
                const ItineraryBarSegment(
                  durationSec: 180,
                  color: Colors.transparent,
                  isWalk: true,
                ),
                ItineraryBarSegment(
                  durationSec: 1500,
                  color: HopHkTheme.operatorColor('KMB'),
                  foregroundColor: HopHkTheme.operatorForeground('KMB'),
                  label: '60X',
                  icon: Icons.directions_bus_rounded,
                ),
                ItineraryBarSegment(
                  durationSec: 480,
                  color: HopHkTheme.mtrLineColor('ISL'),
                  foregroundColor: HopHkTheme.mtrLineForeground('ISL'),
                  label: '港島綫',
                  icon: Icons.train_rounded,
                ),
                ItineraryBarSegment(
                  durationSec: 2100,
                  color: HopHkTheme.operatorColor('FERRY'),
                  isFerry: true,
                  icon: Icons.directions_boat_rounded,
                ),
              ],
              statusTone: ServiceStatusTone.normal,
              countdownLabel: '3 分鐘後有車',
              boardingStopName: '河旺街',
              transferCount: 1,
              expanded: false,
              onToggleExpanded: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('44 分鐘 · 10:58 到達'), findsOneWidget);
      expect(find.text('\$20.0'), findsOneWidget);
      expect(find.byIcon(Icons.keyboard_arrow_down_rounded), findsOneWidget);
      expect(find.text('轉乘優惠'), findsOneWidget);
      expect(find.text('分段'), findsOneWidget);
      expect(find.text('3 分鐘到河旺街 · 3 分鐘後有車 · 轉乘 1 次'), findsOneWidget);

      final bar = find.byKey(const Key('itinerary_proportional_bar'));
      expect(find.descendant(of: bar, matching: find.text('3 分')), findsOneWidget);
      expect(find.descendant(of: bar, matching: find.text('60X · 25 分')), findsOneWidget);
      expect(find.descendant(of: bar, matching: find.text('港島綫 · 8 分')), findsOneWidget);
      expect(find.descendant(of: bar, matching: find.text('35 分')), findsOneWidget);
      expect(find.descendant(of: bar, matching: find.textContaining('→')), findsNothing);
      expect(find.descendant(of: bar, matching: find.textContaining('九巴')), findsNothing);
      expect(find.descendant(of: bar, matching: find.textContaining('港鐵')), findsNothing);
    });

    testWidgets('expanded timeline renders dotted walk row w/ chevron, ETA pills, final destination dot, and dark mode contrast', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: ItineraryCard(
                totalMinutes: 44,
                arrivalClockLabel: '10:58',
                originLabel: '河旺街 · 大興花園第1期外',
                destinationLabel: '尖沙咀碼頭',
                fareLabel: '\$20.0',
                segments: const [
                  ItineraryBarSegment(durationSec: 180, color: Colors.transparent, isWalk: true),
                  ItineraryBarSegment(durationSec: 1500, color: Color(0xFFE65100), label: '60X', icon: Icons.directions_bus_rounded),
                ],
                statusTone: ServiceStatusTone.normal,
                countdownLabel: '3 分鐘後有車',
                boardingStopName: '河旺街',
                transferCount: 0,
                expanded: true,
                onToggleExpanded: () {},
                timelineLegs: [
                  ItineraryTimelineLeg(
                    startTimeLabel: '10:14',
                    endTimeLabel: '10:17',
                    color: const Color(0xFF94A3B8),
                    isWalk: true,
                    badgeLabel: '步行',
                    fareLabel: '',
                    directionLabel: '',
                    durationLabel: '步行 3 分鐘（約 210 米）',
                    fromStopName: '河旺街 · 大興花園第1期外',
                    toStopName: '河旺街',
                    onTapWalk: () {},
                  ),
                  const ItineraryTimelineLeg(
                    startTimeLabel: '10:17',
                    endTimeLabel: '10:58',
                    color: Color(0xFFE65100),
                    isWalk: false,
                    badgeLabel: '60X',
                    fareLabel: '\$14.8',
                    directionLabel: '往 佐敦',
                    durationLabel: '25 分鐘',
                    fromStopName: '河旺街',
                    toStopName: '尖沙咀碼頭',
                    stopCount: 7,
                    etaPrefix: 'ETA',
                    etaPills: ["3'", "6'", "9'"],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.keyboard_arrow_up_rounded), findsOneWidget);
      expect(find.text('河旺街 · 大興花園第1期外'), findsOneWidget);
      expect(find.text('步行 3 分鐘（約 210 米）'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('timeline_walk_leg_0')),
          matching: find.byIcon(Icons.chevron_right_rounded),
        ),
        findsOneWidget,
      );
      expect(find.text('ETA'), findsNothing);
      expect(find.byIcon(Icons.sensors_rounded), findsOneWidget);
      expect(find.text("3'"), findsWidgets);
      expect(find.text("6'"), findsOneWidget);
      expect(find.text("9'"), findsOneWidget);
      expect(find.byKey(const Key('timeline_final_destination_row')), findsOneWidget);
      final destText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('timeline_final_destination_row')),
          matching: find.text('尖沙咀碼頭'),
        ),
      );
      expect(destText.style?.color, HopHkDarkTokens.textPrimary);
      // Zero hardcoded fake exit or platform numbers.
      expect(find.textContaining('出口 A'), findsNothing);
      expect(find.textContaining('號月台'), findsNothing);
    });

    testWidgets('JourneyPlannerScreen renders equal-width boxes, centered swap, in-box GPS/stars, dropdowns, unified rank bar, and keeps top controls visible', (tester) async {
      late Directory tempDir;
      late DatabaseManager dbMgr;
      await tester.runAsync(() async {
        tempDir = Directory.systemTemp.createTempSync('hophk_s24fix1c_');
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

      // Equal-width Origin & Destination boxes!
      final originRect = tester.getRect(find.byKey(const Key('planner_origin_field')));
      final destRect = tester.getRect(find.byKey(const Key('planner_dest_field')));
      expect(originRect.width, closeTo(destRect.width, 0.5));

      // In-box GPS & Favourite Stars + centered Swap button.
      expect(find.byKey(const Key('planner_origin_locate_button')), findsOneWidget);
      expect(find.byKey(const Key('planner_origin_fav_button')), findsOneWidget);
      expect(find.byKey(const Key('planner_dest_fav_button')), findsOneWidget);
      expect(find.byKey(const Key('planner_swap_button')), findsOneWidget);

      // Dropdowns + unified 4-option ranking bar + sleek teal button.
      expect(find.byKey(const Key('planner_fare_dropdown')), findsOneWidget);
      expect(find.byKey(const Key('planner_departure_dropdown')), findsOneWidget);
      expect(find.byKey(const Key('planner_go_button')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_bar')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_fastest')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_cheapest')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_transfers')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_walk')), findsOneWidget);

      // Traditional Chinese copy & zero dev clutter.
      expect(find.text('路線規劃'), findsOneWidget);
      expect(find.text('規劃路線'), findsOneWidget);
      expect(find.text('輸入起點及目的地即可規劃路線'), findsOneWidget);
      expect(find.text('Journey Planner'), findsNothing);
      expect(find.text('Plan Journey'), findsNothing);
      expect(find.text('Public Holiday'), findsNothing);
      expect(find.text('1.2 m/s'), findsNothing);
      expect(find.textContaining('Tier-A'), findsNothing);
      expect(find.byKey(const Key('planner_toggle_large_text_button')), findsNothing);
      expect(find.byKey(const Key('planner_info_button')), findsNothing);
      expect(find.byKey(const Key('planner_holiday_chip')), findsNothing);
      expect(find.byKey(const Key('planner_walk_speed_dropdown')), findsNothing);

      // Tapping empty fav star shows a gentle SnackBar hint.
      await tester.tap(find.byKey(const Key('planner_origin_fav_button')));
      await tester.pump();
      expect(find.text('請先選擇起點車站'), findsOneWidget);
    });
  });
}

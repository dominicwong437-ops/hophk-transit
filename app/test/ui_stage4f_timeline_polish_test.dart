import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/timeline_formatters.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';
import 'package:hophk_transit/ui/widgets/walk_leg_map_sheet.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('UI Stage 4f — Pure-Dart Timeline Formatters', () {
    test('1. rich section-fare callout formats comparison or falls back gracefully', () {
      expect(
        formatSectionFareNote(legFareCents: 640, fullRouteFareCents: 1120),
        '此站分段收費 \$6.4（本線全程 \$11.2）',
      );
      expect(
        formatSectionFareNote(legFareCents: 640, fullRouteFareCents: null),
        '分段收費',
      );
      expect(
        formatSectionFareNote(legFareCents: 640, fullRouteFareCents: 640),
        '分段收費',
      );
    });

    test('2. explicit 5-state next-departures fallback ladder', () {
      // State 1: catchable live ETAs (up to 3, >= minEtaMinutes).
      expect(
        formatNextDeparturesLabel(
          isCustomDeparture: false,
          etaChecked: true,
          liveEtaMinutes: const [1, 4, 9, 14, 20],
          minEtaMinutes: 3,
          estimatedWaitMinutes: 5,
        ),
        '下個班次 4 · 9 · 14 分鐘',
      );

      // State 2: custom departure suppresses live ETAs (copy removed in BATCH F).
      expect(
        formatNextDeparturesLabel(
          isCustomDeparture: true,
          etaChecked: true,
          liveEtaMinutes: const [4, 9],
          minEtaMinutes: 0,
          estimatedWaitMinutes: 7,
        ),
        isNull,
      );

      // State 3a: live ETAs exist but none catchable, headway estimate available.
      expect(
        formatNextDeparturesLabel(
          isCustomDeparture: false,
          etaChecked: true,
          liveEtaMinutes: const [1, 2],
          minEtaMinutes: 5,
          estimatedWaitMinutes: 6,
          headwayEstimateMinutes: 10,
        ),
        '約 10 分鐘（估算）',
      );

      // State 3b: live ETAs exist but none catchable, no headway estimate.
      expect(
        formatNextDeparturesLabel(
          isCustomDeparture: false,
          etaChecked: true,
          liveEtaMinutes: const [1, 2],
          minEtaMinutes: 5,
          estimatedWaitMinutes: 6,
        ),
        '超出預報範圍（抵站時班次尚未公佈）',
      );

      // State 4: ETA checked, empty result.
      expect(
        formatNextDeparturesLabel(
          isCustomDeparture: false,
          etaChecked: true,
          liveEtaMinutes: const [],
          minEtaMinutes: 0,
          estimatedWaitMinutes: 8,
        ),
        '暫無即時班次 · 預計候車約 8 分鐘',
      );

      // State 5: Ferry timetable / schedule note.
      expect(
        formatNextDeparturesLabel(
          isCustomDeparture: false,
          etaChecked: true,
          liveEtaMinutes: const [4, 9],
          minEtaMinutes: 0,
          estimatedWaitMinutes: 5,
          ferryScheduleNote: '高速船 · 下一班 14:30',
        ),
        '高速船 · 下一班 14:30',
      );
    });

    test('3. explicit 轉乘免費 + same-stop vs walking transfer guard', () {
      expect(
        formatTransitLegFareLabel(
          fareKnown: true,
          fareCents: 0,
          bbiAppliedCents: 680,
        ),
        '轉乘免費',
      );
      expect(
        formatTransitLegFareLabel(
          fareKnown: true,
          fareCents: 680,
          bbiAppliedCents: 0,
        ),
        'HK\$6.8',
      );
      expect(
        formatTransitLegFareLabel(
          fareKnown: false,
          fareCents: null,
        ),
        '車費未提供',
      );

      expect(
        formatTransferLabel(
          isMtrInterchange: true,
          isSameStopGroup: false,
          fromStopId: 'MTR:ADM:1',
          toStopId: 'MTR:ADM:2',
        ),
        '站內轉乘',
      );
      expect(
        formatTransferLabel(
          isMtrInterchange: false,
          isSameStopGroup: false,
          fromStopId: 'KMB:123',
          toStopId: 'KMB:123',
        ),
        '同站轉乘',
      );
      expect(
        formatTransferLabel(
          isMtrInterchange: false,
          isSameStopGroup: true,
          fromStopId: 'KMB:123',
          toStopId: 'CTB:456',
        ),
        '同站轉乘',
      );
      expect(
        formatTransferLabel(
          isMtrInterchange: false,
          isSameStopGroup: false,
          fromStopId: 'KMB:123',
          toStopId: 'CTB:999',
        ),
        '步行轉乘',
      );
    });

    test('4. 時間緊迫 threshold strictly 0–119s vs >=120s', () {
      expect(isTightTransferWait(null), isFalse);
      expect(isTightTransferWait(-1), isFalse);
      expect(isTightTransferWait(0), isTrue);
      expect(isTightTransferWait(60), isTrue);
      expect(isTightTransferWait(119), isTrue);
      expect(isTightTransferWait(120), isFalse);
      expect(isTightTransferWait(300), isFalse);
    });

    test('5. MTR platform number formatting', () {
      expect(
        formatMtrBoardingStopWithPlatform(
          '沙田',
          platform: '2',
          isRail: true,
        ),
        '沙田（2 號月台）',
      );
      expect(
        formatMtrBoardingStopWithPlatform(
          '沙田（2 號月台）',
          platform: '2',
          isRail: true,
        ),
        '沙田（2 號月台）',
      );
      expect(
        formatMtrBoardingStopWithPlatform(
          '沙田',
          platform: '',
          isRail: true,
        ),
        '沙田',
      );
      expect(
        formatMtrBoardingStopWithPlatform(
          '沙田總站',
          platform: '2',
          isRail: false,
        ),
        '沙田總站',
      );
    });

    test('6. walk leg distance + crossing/vertical/slope hints', () {
      expect(
        formatWalkLegHint(distanceMeters: 210),
        '約 210 米',
      );
      expect(
        formatWalkLegHint(
          distanceMeters: 340,
          crossingPenaltySec: 25,
          verticalPenaltySec: 30,
          hardSlope: true,
        ),
        '約 340 米 · 含過馬路 · 含天橋或隧道 · 斜路或梯級',
      );
    });
  });

  group('UI Stage 4f — ItineraryCard Widget Tests', () {
    testWidgets('renders rich section fare, 轉乘免費, inline 時間緊迫 pill, MTR platform, and walk hint cleanly at 360dp', (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: ItineraryCard(
                totalMinutes: 32,
                arrivalClockLabel: '14:52',
                fareLabel: 'HK\$6.4',
                departureClockLabel: '14:20',
                hasSectionFare: true,
                segments: const [
                  ItineraryBarSegment(
                    durationSec: 240,
                    color: Color(0xFF94A3B8),
                    isWalk: true,
                  ),
                  ItineraryBarSegment(
                    durationSec: 900,
                    color: Color(0xFF53B7E8),
                  ),
                  ItineraryBarSegment(
                    durationSec: 780,
                    color: Color(0xFFC62828),
                  ),
                ],
                statusTone: ServiceStatusTone.normal,
                countdownLabel: '4 分鐘後',
                boardingStopName: '沙田站',
                transferCount: 1,
                expanded: true,
                onToggleExpanded: () {},
                timelineLegs: [
                  ItineraryTimelineLeg(
                    startTimeLabel: '14:20',
                    endTimeLabel: '14:24',
                    color: const Color(0xFF94A3B8),
                    isWalk: true,
                    badgeLabel: '步行',
                    fareLabel: '步行轉乘',
                    directionLabel: '步行轉乘',
                    durationLabel: '4 分鐘',
                    fromStopName: '沙田大會堂',
                    toStopName: '沙田站',
                    walkHint: formatWalkLegHint(
                      distanceMeters: 280,
                      crossingPenaltySec: 20,
                      verticalPenaltySec: 30,
                    ),
                    isTight: true,
                  ),
                  ItineraryTimelineLeg(
                    startTimeLabel: '14:24',
                    endTimeLabel: '14:39',
                    color: const Color(0xFF53B7E8),
                    isWalk: false,
                    badgeLabel: 'EAL',
                    fareLabel: formatTransitLegFareLabel(
                      fareKnown: true,
                      fareCents: 640,
                    ),
                    directionLabel: '往 金鐘',
                    durationLabel: '15 分鐘',
                    fromStopName: formatMtrBoardingStopWithPlatform(
                      '沙田',
                      platform: '3',
                      isRail: true,
                    ),
                    toStopName: '九龍塘',
                    stopCount: 3,
                    sectionFareNote: formatSectionFareNote(
                      legFareCents: 640,
                      fullRouteFareCents: 1120,
                    ),
                    nextDeparturesLabel: formatNextDeparturesLabel(
                      isCustomDeparture: false,
                      etaChecked: true,
                      liveEtaMinutes: const [4, 7, 11],
                      minEtaMinutes: 2,
                      estimatedWaitMinutes: 4,
                    ),
                  ),
                  ItineraryTimelineLeg(
                    startTimeLabel: '14:40',
                    endTimeLabel: '14:52',
                    color: const Color(0xFFC62828),
                    isWalk: false,
                    badgeLabel: '81',
                    fareLabel: formatTransitLegFareLabel(
                      fareKnown: true,
                      fareCents: 0,
                      bbiAppliedCents: 740,
                    ),
                    directionLabel: '往 佐敦',
                    durationLabel: '12 分鐘',
                    fromStopName: '九龍塘',
                    toStopName: '佐敦',
                    stopCount: 6,
                    isTight: isTightTransferWait(60),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('此站分段收費 \$6.4（本線全程 \$11.2）'), findsOneWidget);
      expect(find.text('轉乘免費'), findsOneWidget);
      expect(find.byKey(const Key('timeline_tight_badge')), findsNWidgets(2));
      expect(find.text('沙田（3 號月台） → 九龍塘'), findsOneWidget);
      expect(find.textContaining('約 280 米 · 含過馬路 · 含天橋或隧道'), findsOneWidget);
      expect(find.text('下個班次 4 · 7 · 11 分鐘'), findsOneWidget);
    });
  });

  group('UI Stage 4f-2 — Interactive Route Badge & Honest Offline Walk-Leg Map', () {
    test('canShowWalkLegMap allows outdoor walks with valid coords and blocks MTR interchange / same-stop / 0m / missing coords', () {
      expect(
        canShowWalkLegMap(
          isMtrInterchange: false,
          fromStopId: 'A',
          toStopId: 'B',
          distanceMeters: 280,
          startLat: 22.3820,
          startLon: 114.1870,
          endLat: 22.3835,
          endLon: 114.1890,
        ),
        isTrue,
      );
      expect(
        canShowWalkLegMap(
          isMtrInterchange: true,
          fromStopId: 'MTR:ADM:1',
          toStopId: 'MTR:ADM:2',
          distanceMeters: 120,
          startLat: 22.279,
          startLon: 114.165,
          endLat: 22.280,
          endLon: 114.166,
        ),
        isFalse,
      );
      expect(
        canShowWalkLegMap(
          isMtrInterchange: false,
          fromStopId: 'KMB:1',
          toStopId: 'KMB:1',
          distanceMeters: 50,
          startLat: 22.279,
          startLon: 114.165,
          endLat: 22.279,
          endLon: 114.165,
        ),
        isFalse,
      );
      expect(
        canShowWalkLegMap(
          isMtrInterchange: false,
          fromStopId: 'A',
          toStopId: 'B',
          distanceMeters: 0,
          startLat: 22.279,
          startLon: 114.165,
          endLat: 22.280,
          endLon: 114.166,
        ),
        isFalse,
      );
      expect(
        canShowWalkLegMap(
          isMtrInterchange: false,
          fromStopId: 'A',
          toStopId: 'B',
          distanceMeters: 180,
          startLat: null,
          startLon: 114.165,
          endLat: 22.280,
          endLon: 114.166,
        ),
        isFalse,
      );
    });

    testWidgets('tapping timeline route badge fires onTapStops; outdoor walk opens WalkLegMapSheet with 示意步行方向; indoor leg hides affordance', (tester) async {
      var badgeTapped = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: Builder(
              builder: (context) => SingleChildScrollView(
                padding: const EdgeInsets.all(12),
                child: ItineraryCard(
                  totalMinutes: 20,
                  arrivalClockLabel: '15:20',
                  fareLabel: 'HK\$6.4',
                  departureClockLabel: '15:00',
                  segments: const [
                    ItineraryBarSegment(
                      durationSec: 240,
                      color: Color(0xFF94A3B8),
                      isWalk: true,
                    ),
                    ItineraryBarSegment(
                      durationSec: 960,
                      color: Color(0xFF53B7E8),
                    ),
                  ],
                  statusTone: ServiceStatusTone.normal,
                  countdownLabel: '4 分鐘後',
                  boardingStopName: '沙田站',
                  transferCount: 0,
                  expanded: true,
                  onToggleExpanded: () {},
                  timelineLegs: [
                    ItineraryTimelineLeg(
                      startTimeLabel: '15:00',
                      endTimeLabel: '15:04',
                      color: const Color(0xFF94A3B8),
                      isWalk: true,
                      badgeLabel: '步行',
                      fareLabel: '',
                      directionLabel: '步行',
                      durationLabel: '4 分鐘 · 280m',
                      fromStopName: '沙田大會堂',
                      toStopName: '沙田站',
                      walkHint: '約 280 米 · 含過馬路',
                      onTapWalk: () => showModalBottomSheet<void>(
                        context: context,
                        isScrollControlled: true,
                        builder: (_) => const WalkLegMapSheet(
                          fromLabel: '沙田大會堂',
                          toLabel: '沙田站',
                          start: LatLng(22.3812, 114.1870),
                          end: LatLng(22.3827, 114.1880),
                          durationMinutes: 4,
                          distanceMeters: 280,
                          hint: '約 280 米 · 含過馬路',
                        ),
                      ),
                    ),
                    ItineraryTimelineLeg(
                      startTimeLabel: '15:04',
                      endTimeLabel: '15:06',
                      color: const Color(0xFF94A3B8),
                      isWalk: true,
                      badgeLabel: '步行',
                      fareLabel: '站內轉乘',
                      directionLabel: '港鐵轉乘',
                      durationLabel: '2 分鐘',
                      fromStopName: '沙田站',
                      toStopName: '沙田站',
                      // Indoor / same-stop -> null hides map affordance.
                      onTapWalk: null,
                    ),
                    ItineraryTimelineLeg(
                      startTimeLabel: '15:06',
                      endTimeLabel: '15:20',
                      color: const Color(0xFF53B7E8),
                      isWalk: false,
                      badgeLabel: 'EAL',
                      fareLabel: 'HK\$6.4',
                      directionLabel: '往 金鐘',
                      durationLabel: '14 分鐘',
                      fromStopName: '沙田',
                      toStopName: '九龍塘',
                      stopCount: 3,
                      onTapStops: () => badgeTapped++,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Indoor leg hides map affordance.
      expect(find.byKey(const Key('timeline_walk_leg_0')), findsOneWidget);
      expect(find.byKey(const Key('timeline_walk_leg_1')), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('timeline_walk_leg_0')),
          matching: find.byIcon(Icons.chevron_right_rounded),
        ),
        findsOneWidget,
      );

      // Tapping route badge calls onTapStops.
      await tester.tap(find.byKey(const Key('timeline_route_badge_2')));
      await tester.pumpAndSettle();
      expect(badgeTapped, 1);

      // Tapping outdoor walk leg opens WalkLegMapSheet with 示意步行方向.
      await tester.tap(find.byKey(const Key('timeline_walk_leg_0')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('walk_leg_map_title')), findsOneWidget);
      expect(find.byKey(const Key('walk_leg_schematic_badge')), findsOneWidget);
      expect(find.text('示意步行方向'), findsWidgets);
      expect(find.text('約 4 分鐘 · 約 280 米'), findsOneWidget);
      expect(find.text('約 280 米 · 含過馬路'), findsWidgets);
    });
  });
}

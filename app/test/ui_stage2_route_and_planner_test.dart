import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_service_status.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _forbiddenWords = [
  '服務正常',
  '服務中',
  '延誤或部分受阻',
  '暫停服務或嚴重受阻',
  '不在服務時間',
];

void _assertNoForbiddenWords(String text) {
  for (final w in _forbiddenWords) {
    expect(text.contains(w), isFalse, reason: 'Found forbidden status word "$w" in "$text"');
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('UI Stage 2 — computeRouteServiceStatus (service day / 營運日)', () {
    const fl = [
      FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:15:00', lastTime: '00:30:00'),
    ];
    const freqs = [
      FrequencyInfo(serviceId: 'W', startTime: '06:15:00', endTime: '09:00:00', headwaySec: 480), // 8m
      FrequencyInfo(serviceId: 'W', startTime: '09:00:00', endTime: '00:30:00', headwaySec: 720), // 12m
    ];

    test('planRoute Scenario 1: before first bus (within 1h and >1h)', () {
      final soon = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 28, 5, 40),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(soon.tone, ServiceStatusTone.grey);
      expect(soon.copy, '首班車 06:15 · 約 8 分鐘一班');
      _assertNoForbiddenWords(soon.copy);

      final far = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 28, 4, 30),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(far.tone, ServiceStatusTone.grey);
      expect(far.copy, '首班車 06:15 · 約 8 分鐘一班');
      _assertNoForbiddenWords(far.copy);
    });

    test('planRoute Scenario 2: in service uses matched frequency window', () {
      final res = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 28, 10, 15),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(res.tone, ServiceStatusTone.normal);
      expect(res.copy, '約 12 分鐘一班');
      _assertNoForbiddenWords(res.copy);
    });

    test('planRoute Scenario 3: preceding stop 1 ETA -> 尾班車; preceding stop 2 ETAs -> NOT 尾班車', () {
      final lastBus = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 28, 23, 55),
        firstLastRows: fl,
        frequencies: freqs,
        etaRouteUid: 'KMB:81:O:1',
        etaDirection: 'O',
        routeDirection: 'O',
        boardingStopEtaCount: 1,
        precedingStopsMaxEtaCount: 1,
      );
      expect(lastBus.tone, ServiceStatusTone.amber);
      expect(lastBus.copy, '尾班車');
      expect(lastBus.isLastBus, isTrue);
      _assertNoForbiddenWords(lastBus.copy);

      final notLastBus = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 28, 23, 55),
        firstLastRows: fl,
        frequencies: freqs,
        etaRouteUid: 'KMB:81:O:1',
        etaDirection: 'O',
        routeDirection: 'O',
        boardingStopEtaCount: 1,
        precedingStopsMaxEtaCount: 2,
      );
      expect(notLastBus.isLastBus, isFalse);
      expect(notLastBus.tone, ServiceStatusTone.normal);
      expect(notLastBus.copy, '約 12 分鐘一班');
      _assertNoForbiddenWords(notLastBus.copy);
    });

    test('planRoute Scenario 4: overnight service day boundary after last bus', () {
      final res = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 29, 1, 10),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(res.tone, ServiceStatusTone.grey);
      expect(res.copy, '06:15-00:30 · 本日服務完結');
      _assertNoForbiddenWords(res.copy);
    });

    test('searchRoute in service, pre-first, post-last, and disruption overrides', () {
      final active = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 28, 7, 30),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(active.tone, ServiceStatusTone.normal);
      expect(active.copy, '06:15-00:30 · 約 8 分鐘一班');
      _assertNoForbiddenWords(active.copy);

      final pre = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 28, 5, 0),
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(pre.tone, ServiceStatusTone.grey);
      expect(pre.copy, '首班車 06:15 · 約 8 分鐘一班');
      _assertNoForbiddenWords(pre.copy);

      final amber = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 28, 12, 0),
        firstLastRows: fl,
        frequencies: freqs,
        disruptionTone: ServiceStatusTone.amber,
      );
      expect(amber.tone, ServiceStatusTone.amber);
      _assertNoForbiddenWords(amber.copy);

      final red = computeRouteServiceStatus(
        routeUid: 'KMB:81:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 28, 12, 0),
        firstLastRows: fl,
        frequencies: freqs,
        disruptionTone: ServiceStatusTone.red,
      );
      expect(red.tone, ServiceStatusTone.red);
      _assertNoForbiddenWords(red.copy);
    });
  });

  group('UI Stage 2 — RouteDetailScreen widget tests', () {
    testWidgets('renders slim 全程車費 bar, inline 分段收費起點 divider strictly between stops, 上車/落車 badges, and NO share button', (tester) async {
      const route = TransitRoute(
        routeUid: 'KMB:81:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '81',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '禾輋',
        origEn: 'Wo Che',
        destZh: '佐敦',
        destEn: 'Jordan',
        active: true,
      );
      const stops = [
        RouteStopEntry(
          routeUid: 'KMB:81:O:1',
          seq: 1,
          hasEta: true,
          stop: TransitStop(
            stopUid: 'S1',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: '001',
            nameZh: '沙田市中心總站',
            nameEn: 'Sha Tin Central',
            lat: 22.3820,
            lon: 114.1880,
          ),
        ),
        RouteStopEntry(
          routeUid: 'KMB:81:O:1',
          seq: 2,
          hasEta: true,
          stop: TransitStop(
            stopUid: 'S2',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: '002',
            nameZh: '大圍站',
            nameEn: 'Tai Wai Station',
            lat: 22.3730,
            lon: 114.1780,
          ),
        ),
        RouteStopEntry(
          routeUid: 'KMB:81:O:1',
          seq: 3,
          hasEta: true,
          stop: TransitStop(
            stopUid: 'S3',
            operatorCode: 'KMB',
            mode: 'bus',
            stopCode: '003',
            nameZh: '太子站',
            nameEn: 'Prince Edward',
            lat: 22.3245,
            lon: 114.1683,
          ),
        ),
      ];
      const detail = RouteDetail(
        route: route,
        stops: stops,
        siblingDirections: [route],
        minFareCents: 680,
        maxFareCents: 990,
        firstLast: [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:00:00', lastTime: '23:50:00'),
        ],
        frequencies: [
          FrequencyInfo(serviceId: 'W', startTime: '06:00:00', endTime: '23:50:00', headwaySec: 600),
        ],
        sectionFares: [
          SectionFareInfo(fromSeq: 1, toSeq: 3, fareFullCents: 990),
          SectionFareInfo(fromSeq: 3, toSeq: 3, fareFullCents: 680),
        ],
      );
      const shape = RouteShape(
        routeUid: 'KMB:81:O:1',
        polyline: 'dummy',
        points: [LatLng(22.3820, 114.1880), LatLng(22.3730, 114.1780), LatLng(22.3245, 114.1683)],
        sourceType: 'csdi',
        pointCount: 3,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: route.routeUid,
            repository: TransitRepository(DatabaseManager()),
            etaCoordinator: EtaCoordinator(),
            entrySource: RouteDetailEntrySource.planRoute,
            estimatedBoardTime: DateTime(2026, 12, 28, 10, 0),
            boardingStopUid: 'S1',
            alightingStopUid: 'S3',
            initialDetail: detail,
            initialRouteShape: shape,
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('route_detail_full_fare_bar')), findsOneWidget);
      expect(find.text('全程車費'), findsOneWidget);
      expect(find.text('\$9.9'), findsOneWidget);

      // Section-fare divider sits strictly between seq 2 (大圍站) and seq 3 (太子站).
      final stop2Y = tester.getTopLeft(find.text('大圍站')).dy;
      final dividerY = tester.getTopLeft(find.byKey(const Key('section_fare_divider_3'))).dy;
      final stop3Y = tester.getTopLeft(find.text('太子站')).dy;
      expect(dividerY, greaterThan(stop2Y));
      expect(dividerY, lessThan(stop3Y));

      expect(find.byKey(const Key('route_detail_boarding_badge')), findsOneWidget);
      expect(find.byKey(const Key('route_detail_alighting_badge')), findsOneWidget);
      expect(find.text('上車'), findsOneWidget);
      expect(find.text('落車'), findsOneWidget);
      expect(find.byIcon(Icons.share), findsNothing);
      expect(find.textContaining('分享'), findsNothing);
      _assertNoForbiddenWords(
        tester.widget<Text>(find.byKey(const Key('route_detail_status_copy'))).data ?? '',
      );
    });
  });

  group('UI Stage 2 — JourneyPlannerScreen & ItineraryCard', () {
    testWidgets('renders 4 ranking chips ONLY and omits weather/mode/radius/piggy/leaf clutter', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: JourneyPlannerScreen(
            databaseManager: DatabaseManager(),
            repository: TransitRepository(DatabaseManager()),
            etaCoordinator: EtaCoordinator(),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('planner_rank_fastest')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_cheapest')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_transfers')), findsOneWidget);
      expect(find.byKey(const Key('planner_rank_walk')), findsOneWidget);
      expect(find.text('交通工具'), findsNothing);
      expect(find.textContaining('半徑 400m'), findsNothing);
      expect(find.textContaining('避雨'), findsNothing);
      expect(find.byKey(const Key('planner_weather_chip')), findsNothing);
      expect(find.byIcon(Icons.eco), findsNothing);
      expect(find.byIcon(Icons.savings), findsNothing);
    });

    testWidgets('ItineraryCard collapsed omits redundant route number next to dot; expanded shows timestamps, next departures, and 落車提醒', (tester) async {
      var expanded = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => ListView(
                children: [
                  ItineraryCard(
                    totalMinutes: 29,
                    arrivalClockLabel: '22:17',
                    fareLabel: '\$17.1',
                    isFastest: true,
                    hasSectionFare: true,
                    segments: [
                      const ItineraryBarSegment(durationSec: 180, color: Color(0xFF94A3B8), isWalk: true),
                      ItineraryBarSegment(durationSec: 900, color: HopHkTheme.mtrLineColor('EAL')),
                      ItineraryBarSegment(durationSec: 600, color: HopHkTheme.operatorColor('KMB')),
                    ],
                    statusTone: ServiceStatusTone.normal,
                    countdownLabel: '即將到站',
                    boardingStopName: '沙田站',
                    transferCount: 1,
                    expanded: expanded,
                    onToggleExpanded: () => setState(() => expanded = !expanded),
                    departureClockLabel: '21:48',
                    onRefreshEta: () {},
                    onSetAlightingReminder: () {},
                    timelineLegs: [
                      ItineraryTimelineLeg(
                        startTimeLabel: '21:48',
                        endTimeLabel: '22:04',
                        color: HopHkTheme.mtrLineColor('EAL'),
                        isWalk: false,
                        badgeLabel: 'EAL',
                        fareLabel: '\$8.5',
                        directionLabel: '往 金鐘',
                        durationLabel: '16 分鐘',
                        fromStopName: '沙田站',
                        toStopName: '紅磡站',
                        stopCount: 5,
                        nextDeparturesLabel: '下個班次 2 · 6 · 10 分鐘',
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.text('29 分鐘'), findsOneWidget);
      expect(find.text('22:17 到'), findsOneWidget);
      expect(find.text('分段'), findsOneWidget);
      expect(find.byKey(const Key('itinerary_proportional_bar')), findsOneWidget);
      // Boarding line omits redundant route number/line name next to status dot.
      final boardingText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('itinerary_boarding_line')),
          matching: find.byType(Text),
        ).first,
      );
      expect(boardingText.data, '即將到站 · 沙田站上車');
      expect(boardingText.data!.contains('EAL'), isFalse);

      // Expand timeline.
      await tester.tap(find.text('29 分鐘'));
      await tester.pumpAndSettle();
      expect(find.text('21:48'), findsOneWidget);
      expect(find.text('22:04'), findsOneWidget);
      expect(find.text('下個班次 2 · 6 · 10 分鐘'), findsOneWidget);
      expect(find.byKey(const Key('itinerary_alighting_reminder_button')), findsOneWidget);
    });
  });
}

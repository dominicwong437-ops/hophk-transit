import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/traffic_news_filter.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/disruptions/disruption_coordinator.dart';
import 'package:hophk_transit/disruptions/disruption_models.dart';
import 'package:hophk_transit/disruptions/td_traffic_news_parser.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_service_status.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/traffic_news_screen.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

class _MapRepository extends Fake implements TransitRepository {
  _MapRepository(this.details, this.shapes);

  final Map<String, RouteDetail> details;
  final Map<String, RouteShape> shapes;

  @override
  Future<RouteDetail?> getRouteDetail(String routeUid) async =>
      details[routeUid];

  @override
  Future<RouteShape?> loadRouteShape(String routeUid) async =>
      shapes[routeUid];
}

class _RecordingEtaCoordinator extends EtaCoordinator {
  final List<String> fetchedStopUids = [];

  @override
  Future<EtaResult> fetchEta(EtaQuery query) async {
    fetchedStopUids.add(query.stopUid);
    return EtaResult(
      operatorCode: query.operatorCode,
      status: EtaStatus.live,
      entries: [
        EtaEntry(minutes: 4, destinationZh: query.destZh),
      ],
      fetchedAt: DateTime.utc(2026, 12, 29, 7, 0),
    );
  }
}

TransitStop _stop(String uid, String zh, String en, double lat, double lon,
    {String op = 'CTB', String mode = 'bus', String code = ''}) {
  return TransitStop(
    stopUid: uid,
    operatorCode: op,
    mode: mode,
    stopCode: code.isEmpty ? uid : code,
    nameZh: zh,
    nameEn: en,
    lat: lat,
    lon: lon,
  );
}

void main() {
  group('Batch G Item 2: News feed volume, HSR/mainland filter & special arrangements', () {
    test('merges v2 and v1 feeds, filters HSR/mainland only, and flags special arrangements', () async {
      final now = DateTime.utc(2026, 12, 29, 7, 20); // 15:20 HKT
      const v2Xml = '''<?xml version="1.0" encoding="UTF-8"?>
<list>
  <message>
    <INCIDENT_NUMBER>IN-26-09557</INCIDENT_NUMBER>
    <INCIDENT_HEADING_CN>道路事故</INCIDENT_HEADING_CN>
    <INCIDENT_DETAIL_CN>交通意外</INCIDENT_DETAIL_CN>
    <LOCATION_CN>粉嶺公路</LOCATION_CN>
    <ANNOUNCEMENT_DATE>2026-12-29T14:56:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_CN>最新情況</INCIDENT_STATUS_CN>
    <CONTENT_CN>因交通意外，粉嶺公路部份行車線現已封閉。</CONTENT_CN>
  </message>
</list>''';
      const v1Xml = '''<?xml version="1.0" encoding="utf-8"?>
<body xmlns="http://data.one.gov.hk/td">
  <message>
    <msgID>101</msgID>
    <CurrentStatus>3</CurrentStatus>
    <ChinText>因緊急維修，南灣隧道慢線現已封閉。</ChinText>
    <ReferenceDate>2026/12/29 下午 03:10:00</ReferenceDate>
  </message>
  <message>
    <msgID>102</msgID>
    <CurrentStatus>3</CurrentStatus>
    <ChinText>除夕（12月31日）港鐵東鐵綫加強列車服務，加開班次。</ChinText>
    <ReferenceDate>2026/12/29 上午 09:00:00</ReferenceDate>
  </message>
  <message>
    <msgID>103</msgID>
    <CurrentStatus>3</CurrentStatus>
    <ChinText>配合客運需求，高速鐵路將加開由香港西九龍站前往福田站車次。</ChinText>
    <ReferenceDate>2026/12/29 下午 03:00:00</ReferenceDate>
  </message>
  <message>
    <msgID>104</msgID>
    <CurrentStatus>3</CurrentStatus>
    <ChinText>中國內地鐵路單位通知，部份高鐵班次暫停停站。</ChinText>
    <ReferenceDate>2026/12/29 下午 03:00:00</ReferenceDate>
  </message>
  <message>
    <msgID>105</msgID>
    <CurrentStatus>3</CurrentStatus>
    <ChinText>因水管維修，新柳街部份行車線現已封閉。</ChinText>
    <ReferenceDate>2026/12/29 下午 03:05:00</ReferenceDate>
  </message>
</body>''';

      final mockClient = MockClient((req) async {
        final url = req.url.toString();
        if (url.contains('resource.data.one.gov.hk')) {
          return http.Response(v1Xml, 200,
              headers: {'content-type': 'application/xml; charset=utf-8'});
        }
        return http.Response(v2Xml, 200,
            headers: {'content-type': 'application/xml; charset=utf-8'});
      });

      final coord = DisruptionCoordinator(
        httpClient: mockClient,
        now: () => now,
      );
      final snap = await coord.refresh(force: true);
      final hk = filterHkLocalIncidents(snap.activeAt(now));

      // 4 HK-local items (v2 Fanling Hwy + v1 Nam Wan Tunnel + v1 EAL NYE + v1 San Lau St).
      // 2 HSR/mainland items (103, 104) filtered out.
      expect(hk.length, 4);
      final eal = hk.firstWhere((i) => i.id == 'td_v1:102');
      expect(eal.isSpecialArrangement, isTrue);
      expect(eal.matchesRailLine('EAL'), isTrue);
      expect(eal.toRoutingNotice(), isNull); // No false delay penalty in routing.
    });

    testWidgets('special arrangement surfaces in BOTH TrafficNewsScreen and RouteDetailScreen',
        (tester) async {
      final now = DateTime.utc(2026, 12, 29, 7, 20);
      final inc = TdTrafficNewsParser.parseXml(
        '''<body xmlns="http://data.one.gov.hk/td">
  <message>
    <msgID>202</msgID>
    <CurrentStatus>3</CurrentStatus>
    <ChinText>為方便乘客外出歡度佳節，東鐵綫除夕加強列車服務及延長服務時間。</ChinText>
    <ReferenceDate>2026/12/29 下午 03:00:00</ReferenceDate>
  </message>
</body>''',
        fetchedAtUtc: now,
        nowUtc: now,
        sourceId: 'td_special_traffic_news_v1',
      );
      final snap = DisruptionSnapshot(fetchedAtUtc: now, incidents: inc);

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: TrafficNewsScreen(
            initialSnapshot: snap,
            nowFn: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Visible in News list AND on EAL MTR line card (not plain normal).
      expect(find.byKey(const Key('traffic_news_card_td_v1:202')), findsOneWidget);
      expect(find.text('特別服務安排'), findsAtLeastNWidgets(2));

      // Also surfaces on RouteDetailScreen for EAL.
      const ealRoute = TransitRoute(
        routeUid: 'MTR:EAL:O:1',
        operatorCode: 'MTR',
        mode: 'rail',
        routeCode: 'EAL',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '金鐘',
        origEn: 'Admiralty',
        destZh: '羅湖',
        destEn: 'Lo Wu',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: ealRoute.routeUid,
            repository: _MapRepository(const {}, const {}),
            etaCoordinator: _RecordingEtaCoordinator(),
            initialDetail: RouteDetail(
              route: ealRoute,
              stops: [
                RouteStopEntry(
                  routeUid: ealRoute.routeUid,
                  seq: 1,
                  hasEta: false,
                  stop: _stop('MTR:ADM', '金鐘', 'Admiralty', 22.279, 114.165,
                      op: 'MTR', mode: 'rail'),
                ),
              ],
              siblingDirections: const [ealRoute],
            ),
            disruptionSnapshot: snap,
            nowFn: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final statusCopy = tester
          .widget<Text>(find.byKey(const Key('route_detail_status_copy')))
          .data;
      expect(statusCopy, contains('特別服務安排'));
      final indicator = tester.widget<ServiceStatusIndicator>(
        find.byKey(const Key('route_detail_status_indicator')),
      );
      expect(indicator.tone, ServiceStatusTone.amber);
    });
  });

  group('Batch G Item 3: Windowed ETA loading (~12 stops) + tap-to-load', () {
    testWidgets('fetches 12 stops centered on selected stop and fetches outside stop on tap',
        (tester) async {
      const route = TransitRoute(
        routeUid: 'CTB:99:O:1',
        operatorCode: 'CTB',
        mode: 'bus',
        routeCode: '99',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '西營盤',
        origEn: 'Sai Ying Pun',
        destZh: '海怡半島',
        destEn: 'South Horizons',
      );
      final stops = List.generate(
        30,
        (i) => RouteStopEntry(
          routeUid: route.routeUid,
          seq: i + 1,
          hasEta: true,
          stop: _stop(
            'CTB:S${i + 1}',
            '車站${i + 1}',
            'Stop ${i + 1}',
            22.28 + i * 0.001,
            114.15 + i * 0.001,
          ),
        ),
      );
      final eta = _RecordingEtaCoordinator();

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: route.routeUid,
            repository: _MapRepository(const {}, const {}),
            etaCoordinator: eta,
            selectedStopUid: 'CTB:S15',
            initialDetail: RouteDetail(
              route: route,
              stops: stops,
              siblingDirections: const [route],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Centered window of exactly 12 stops (around index 14 -> stops 9..20).
      expect(eta.fetchedStopUids.length, 12);
      expect(eta.fetchedStopUids, contains('CTB:S15'));
      expect(eta.fetchedStopUids, isNot(contains('CTB:S1')));
      expect(eta.fetchedStopUids, isNot(contains('CTB:S30')));

      // Stop 1 is outside window and shows honest tap-to-load affordance.
      final stop1EtaChip = find.byKey(const Key('route_detail_inline_eta_1'));
      expect(
        find.descendant(of: stop1EtaChip, matching: find.text('點擊載入')),
        findsOneWidget,
      );

      // Tapping stop 1 triggers single-stop ETA fetch.
      await tester.tap(find.byKey(const Key('route_detail_stop_row_1')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(eta.fetchedStopUids.length, 13);
      expect(eta.fetchedStopUids.last, 'CTB:S1');
    });
  });

  group('Batch G Item 4: Direction toggle header, status, shape & stops switch cleanly', () {
    Future<void> verifyTogglePair(
      WidgetTester tester, {
      required TransitRoute routeO,
      required TransitRoute routeI,
      required String expectedDestO,
      required String expectedDestI,
      required String op,
      required String mode,
      required String firstO,
      required String lastO,
      required String firstI,
      required String lastI,
      required String flO,
      required String flI,
    }) async {
      final stopsO = [
        RouteStopEntry(
          routeUid: routeO.routeUid,
          seq: 1,
          hasEta: false,
          stop: _stop('${op}:O1', firstO, firstO, 22.39, 113.97, op: op, mode: mode),
        ),
        RouteStopEntry(
          routeUid: routeO.routeUid,
          seq: 2,
          hasEta: false,
          stop: _stop('${op}:O2', lastO, lastO, 22.49, 113.95, op: op, mode: mode),
        ),
      ];
      final stopsI = [
        RouteStopEntry(
          routeUid: routeI.routeUid,
          seq: 1,
          hasEta: false,
          stop: _stop('${op}:I1', firstI, firstI, 22.49, 113.95, op: op, mode: mode),
        ),
        RouteStopEntry(
          routeUid: routeI.routeUid,
          seq: 2,
          hasEta: false,
          stop: _stop('${op}:I2', lastI, lastI, 22.39, 113.97, op: op, mode: mode),
        ),
      ];
      final detailO = RouteDetail(
        route: routeO,
        stops: stopsO,
        siblingDirections: [routeO, routeI],
        firstLast: [FirstLastInfo(dayType: 'ALL', firstTime: flO, lastTime: '23:00')],
      );
      final detailI = RouteDetail(
        route: routeI,
        stops: stopsI,
        siblingDirections: [routeO, routeI],
        firstLast: [FirstLastInfo(dayType: 'ALL', firstTime: flI, lastTime: '23:50')],
      );
      final repo = _MapRepository(
        {routeO.routeUid: detailO, routeI.routeUid: detailI},
        {
          routeO.routeUid: RouteShape(
            routeUid: routeO.routeUid,
            polyline: '',
            sourceType: 'csdi',
            points: const [LatLng(22.39, 113.97), LatLng(22.49, 113.95)],
            pointCount: 2,
          ),
          routeI.routeUid: RouteShape(
            routeUid: routeI.routeUid,
            polyline: '',
            sourceType: 'schematic',
            points: const [LatLng(22.49, 113.95), LatLng(22.39, 113.97)],
            pointCount: 2,
          ),
        },
      );

      final fixedNow = DateTime(2026, 12, 29, 10, 0);
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: routeO.routeUid,
            repository: repo,
            etaCoordinator: _RecordingEtaCoordinator(),
            nowFn: () => fixedNow,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Direction A (O)
      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_header_dest'))).data,
        '往 $expectedDestO',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_status_copy'))).data,
        contains(flO),
      );

      // Toggle A -> B (I)
      await tester.tap(find.byKey(const Key('route_detail_reverse_btn')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_header_dest'))).data,
        '往 $expectedDestI',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_status_copy'))).data,
        contains(flI),
      );
      expect(find.textContaining('示意路線'), findsOneWidget);

      // Toggle B -> A (O)
      await tester.tap(find.byKey(const Key('route_detail_reverse_btn')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_header_dest'))).data,
        '往 $expectedDestO',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_status_copy'))).data,
        contains(flO),
      );
    }

    testWidgets('CTB B3A duplicate-dest DB bug resolves distinct headers A -> B -> A',
        (tester) async {
      await verifyTogglePair(
        tester,
        routeO: const TransitRoute(
          routeUid: 'CTB:B3A:O:1',
          operatorCode: 'CTB',
          mode: 'bus',
          routeCode: 'B3A',
          bound: 'O',
          svcType: '1',
          isJointOp: false,
          origZh: '山景邨',
          origEn: 'Shan King Estate',
          destZh: '深圳灣口岸',
          destEn: 'Shenzhen Bay Port',
        ),
        routeI: const TransitRoute(
          routeUid: 'CTB:B3A:I:1',
          operatorCode: 'CTB',
          mode: 'bus',
          routeCode: 'B3A',
          bound: 'I',
          svcType: '1',
          isJointOp: false,
          origZh: '山景邨',
          origEn: 'Shan King Estate',
          destZh: '深圳灣口岸', // Actual live DB bug!
          destEn: 'Shenzhen Bay Port',
        ),
        expectedDestO: '深圳灣口岸',
        expectedDestI: '山景邨',
        op: 'CTB',
        mode: 'bus',
        firstO: '山景邨景麗樓, 石排頭路',
        lastO: '深圳灣口岸',
        firstI: '深圳灣口岸',
        lastI: '山景邨景麗樓, 石排頭路',
        flO: '06:00',
        flI: '06:50',
      );
    });

    testWidgets('GMB, Tram, CTB, and LWB pairs switch header, status, shape & stops cleanly',
        (tester) async {
      // GMB
      await verifyTogglePair(
        tester,
        routeO: const TransitRoute(
          routeUid: 'GMB:NT-807K:O:1',
          operatorCode: 'GMB',
          mode: 'minibus',
          routeCode: 'NT-807K',
          bound: 'O',
          svcType: '1',
          isJointOp: false,
          origZh: '大學站',
          origEn: 'University Station',
          destZh: '井頭',
          destEn: 'Tseng Tau',
        ),
        routeI: const TransitRoute(
          routeUid: 'GMB:NT-807K:I:1',
          operatorCode: 'GMB',
          mode: 'minibus',
          routeCode: 'NT-807K',
          bound: 'I',
          svcType: '1',
          isJointOp: false,
          origZh: '井頭',
          origEn: 'Tseng Tau',
          destZh: '大學站',
          destEn: 'University Station',
        ),
        expectedDestO: '井頭',
        expectedDestI: '大學站',
        op: 'GMB',
        mode: 'minibus',
        firstO: '大學站',
        lastO: '井頭',
        firstI: '井頭',
        lastI: '大學站',
        flO: '06:15',
        flI: '06:30',
      );

      // TRAM (duplicate dest in live DB)
      await verifyTogglePair(
        tester,
        routeO: const TransitRoute(
          routeUid: 'TRAM:4001:O:1',
          operatorCode: 'TRAM',
          mode: 'tram',
          routeCode: '4001',
          bound: 'O',
          svcType: '1',
          isJointOp: false,
          origZh: '堅尼地城',
          origEn: 'Kennedy Town',
          destZh: '跑馬地',
          destEn: 'Happy Valley',
        ),
        routeI: const TransitRoute(
          routeUid: 'TRAM:4001:I:1',
          operatorCode: 'TRAM',
          mode: 'tram',
          routeCode: '4001',
          bound: 'I',
          svcType: '1',
          isJointOp: false,
          origZh: '堅尼地城',
          origEn: 'Kennedy Town',
          destZh: '跑馬地',
          destEn: 'Happy Valley',
        ),
        expectedDestO: '跑馬地',
        expectedDestI: '堅尼地城',
        op: 'TRAM',
        mode: 'tram',
        firstO: '堅尼地城總站',
        lastO: '跑馬地總站',
        firstI: '跑馬地總站',
        lastI: '堅尼地城總站',
        flO: '05:40',
        flI: '06:05',
      );

      // LWB
      await verifyTogglePair(
        tester,
        routeO: const TransitRoute(
          routeUid: 'LWB:A31:O:1',
          operatorCode: 'LWB',
          mode: 'bus',
          routeCode: 'A31',
          bound: 'O',
          svcType: '1',
          isJointOp: false,
          origZh: '荃灣（如心廣場）',
          origEn: 'Tsuen Wan',
          destZh: '機場（地面運輸中心）',
          destEn: 'Airport',
        ),
        routeI: const TransitRoute(
          routeUid: 'LWB:A31:I:1',
          operatorCode: 'LWB',
          mode: 'bus',
          routeCode: 'A31',
          bound: 'I',
          svcType: '1',
          isJointOp: false,
          origZh: '機場（地面運輸中心）',
          origEn: 'Airport',
          destZh: '荃灣（如心廣場）',
          destEn: 'Tsuen Wan',
        ),
        expectedDestO: '機場（地面運輸中心）',
        expectedDestI: '荃灣（如心廣場）',
        op: 'LWB',
        mode: 'bus',
        firstO: '荃灣如心廣場',
        lastO: '機場地面運輸中心',
        firstI: '機場地面運輸中心',
        lastI: '荃灣如心廣場',
        flO: '05:20',
        flI: '06:00',
      );
    });

    test('circular route keeps 循環線 header with no fake destination', () {
      const circ = TransitRoute(
        routeUid: 'CTB:5B:C:1',
        operatorCode: 'CTB',
        mode: 'bus',
        routeCode: '5B',
        bound: 'C',
        svcType: '1',
        isJointOp: false,
        origZh: '堅尼地城',
        origEn: 'Kennedy Town',
        destZh: '銅鑼灣（循環線）',
        destEn: 'Causeway Bay (Circular)',
      );
      expect(resolveRouteHeaderDestination(circ, const [circ], const []), '循環線');
    });
  });

  group('Batch G Items 5 & 6: Real-timetable headway & shared 時間表 view', () {
    final freqsO = const [
      FrequencyInfo(serviceId: '31', startTime: '07:00:00', endTime: '09:00:00', headwaySec: 300, dayType: 'WEEKDAY'),
      FrequencyInfo(serviceId: '31', startTime: '09:00:00', endTime: '17:00:00', headwaySec: 900, dayType: 'WEEKDAY'),
      FrequencyInfo(serviceId: '288', startTime: '08:00:00', endTime: '18:00:00', headwaySec: 1200, dayType: 'SAT'),
      FrequencyInfo(serviceId: '448', startTime: '08:00:00', endTime: '18:00:00', headwaySec: 1500, dayType: 'SUN_PH'),
    ];
    final freqsI = const [
      FrequencyInfo(serviceId: '31', startTime: '07:00:00', endTime: '09:00:00', headwaySec: 600, dayType: 'WEEKDAY'),
      FrequencyInfo(serviceId: '31', startTime: '09:00:00', endTime: '17:00:00', headwaySec: 1200, dayType: 'WEEKDAY'),
    ];
    final fl = const [
      FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:00:00', lastTime: '23:00:00'),
      FirstLastInfo(dayType: 'SAT', firstTime: '06:30:00', lastTime: '23:00:00'),
      FirstLastInfo(dayType: 'SUN_PH', firstTime: '07:00:00', lastTime: '22:30:00'),
    ];

    test('peak vs off-peak vs uncovered time render distinct, honest values', () {
      // Tuesday 08:00 (Weekday peak -> 5 min)
      final peak = computeRouteServiceStatus(
        routeUid: 'CTB:1:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 29, 8, 0),
        firstLastRows: fl,
        frequencies: freqsO,
      );
      expect(peak.copy, contains('約 5 分鐘一班'));

      // Tuesday 11:00 (Weekday off-peak -> 15 min)
      final offPeak = computeRouteServiceStatus(
        routeUid: 'CTB:1:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 29, 11, 0),
        firstLastRows: fl,
        frequencies: freqsO,
      );
      expect(offPeak.copy, contains('約 15 分鐘一班'));

      // Tuesday 20:00 (Uncovered band within first/last -> honest 暫無班次資料)
      final uncovered = computeRouteServiceStatus(
        routeUid: 'CTB:1:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 29, 20, 0),
        firstLastRows: fl,
        frequencies: freqsO,
      );
      expect(uncovered.copy, contains('暫無班次資料'));
      expect(uncovered.copy, isNot(contains('約')));

      // Saturday 11:00 (Sat -> 20 min)
      final sat = computeRouteServiceStatus(
        routeUid: 'CTB:1:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2027, 1, 2, 11, 0),
        firstLastRows: fl,
        frequencies: freqsO,
      );
      expect(sat.copy, contains('約 20 分鐘一班'));
    });

    testWidgets('時間表 view shows day-type sections, highlights active band, switches per direction & falls back honestly for first/last-only',
        (tester) async {
      const routeO = TransitRoute(
        routeUid: 'CTB:1:O:1',
        operatorCode: 'CTB',
        mode: 'bus',
        routeCode: '1',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '堅尼地城',
        origEn: 'Kennedy Town',
        destZh: '跑馬地',
        destEn: 'Happy Valley',
      );
      const routeI = TransitRoute(
        routeUid: 'CTB:1:I:1',
        operatorCode: 'CTB',
        mode: 'bus',
        routeCode: '1',
        bound: 'I',
        svcType: '1',
        isJointOp: false,
        origZh: '跑馬地',
        origEn: 'Happy Valley',
        destZh: '堅尼地城',
        destEn: 'Kennedy Town',
      );
      final detailO = RouteDetail(
        route: routeO,
        stops: [
          RouteStopEntry(
            routeUid: routeO.routeUid,
            seq: 1,
            hasEta: false,
            stop: _stop('S1', '堅尼地城', 'KT', 22.28, 114.13),
          ),
        ],
        siblingDirections: const [routeO, routeI],
        firstLast: fl,
        frequencies: freqsO,
      );
      final detailI = RouteDetail(
        route: routeI,
        stops: [
          RouteStopEntry(
            routeUid: routeI.routeUid,
            seq: 1,
            hasEta: false,
            stop: _stop('S2', '跑馬地', 'HV', 22.27, 114.18),
          ),
        ],
        siblingDirections: const [routeO, routeI],
        firstLast: fl,
        frequencies: freqsI,
      );
      final refTime = DateTime(2026, 12, 29, 8, 15); // Tue 08:15 peak

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: routeO.routeUid,
            repository: _MapRepository(
              {routeO.routeUid: detailO, routeI.routeUid: detailI},
              const {},
            ),
            etaCoordinator: _RecordingEtaCoordinator(),
            nowFn: () => refTime,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Status row reads 5 min (from activeFrequencyBand).
      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_status_copy'))).data,
        contains('約 5 分鐘一班'),
      );

      // Open 時間表 view.
      await tester.tap(find.byKey(const Key('route_detail_timetable_btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('route_timetable_tab_WEEKDAY')), findsOneWidget);
      expect(find.byKey(const Key('route_timetable_tab_SAT')), findsOneWidget);
      expect(find.byKey(const Key('route_timetable_tab_SUN_PH')), findsOneWidget);
      expect(find.byKey(const Key('route_timetable_section_WEEKDAY')), findsOneWidget);
      expect(find.textContaining('星期一至五'), findsWidgets);
      expect(find.text('星期六'), findsOneWidget);
      expect(find.text('星期日及公眾假期'), findsOneWidget);
      // Active band highlighted matches status row (5 min).
      expect(
        find.byKey(const Key('route_timetable_active_band_WEEKDAY_0')),
        findsOneWidget,
      );
      expect(find.text('目前時段'), findsOneWidget);

      // Toggle direction -> both status row AND timetable switch to I (10 min peak, SAT/SUN first/last-only).
      await tester.tap(find.byKey(const Key('route_detail_reverse_btn')));
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_status_copy'))).data,
        contains('約 10 分鐘一班'),
      );
      await tester.tap(find.byKey(const Key('route_timetable_tab_SAT')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('route_timetable_first_last_only_SAT')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('route_timetable_tab_SUN_PH')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('route_timetable_first_last_only_SUN_PH')),
        findsOneWidget,
      );
    });
  });
}

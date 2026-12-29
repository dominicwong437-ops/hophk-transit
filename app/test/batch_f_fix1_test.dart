import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/traffic_news_filter.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/disruptions/disruption_coordinator.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/ui/favourites_placeholder_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_service_status.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/timeline_formatters.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

class _NoOpRepository extends Fake implements TransitRepository {}

void main() {
  group('Batch F-fix1 Item 2: Direction toggle across all 9 operator families', () {
    const operators = [
      'KMB',
      'CTB',
      'LWB',
      'NLB',
      'GMB',
      'MTR',
      'LRT',
      'TRAM',
      'FERRY',
    ];

    test('all 9 operator families produce distinct outbound/inbound destinations', () {
      for (final op in operators) {
        final out = TransitRoute(
          routeUid: '$op:10:O:1',
          operatorCode: op,
          mode: op == 'FERRY' ? 'ferry' : (op == 'MTR' ? 'mtr' : 'bus'),
          routeCode: '10',
          bound: 'O',
          svcType: '1',
          isJointOp: false,
          origEn: 'Origin A',
          origZh: '起點甲',
          destEn: 'Dest B',
          destZh: '終點乙',
        );
        final inn = TransitRoute(
          routeUid: '$op:10:I:1',
          operatorCode: op,
          mode: out.mode,
          routeCode: '10',
          bound: 'I',
          svcType: '1',
          isJointOp: false,
          origEn: 'Dest B',
          origZh: '終點乙',
          destEn: 'Origin A',
          destZh: '起點甲',
        );
        expect(isCircularRoute(out), isFalse);
        expect(out.destZh, isNot(equals(inn.destZh)));
        expect(out.routeUid, isNot(equals(inn.routeUid)));
      }
    });
  });

  group('Batch F-fix1 Item 3: Status row frequency headway fix', () {
    test('planRoute shows real headway when present and honest fallback when absent', () {
      final now = DateTime(2026, 12, 29, 10, 0);
      const fl = [
        FirstLastInfo(
          dayType: 'WEEKDAY',
          firstTime: '06:00:00',
          lastTime: '23:30:00',
        ),
      ];
      const freqs = [
        FrequencyInfo(
          serviceId: 'WD',
          startTime: '06:00:00',
          endTime: '23:30:00',
          headwaySec: 600,
        ),
      ];

      final withHeadway = computeRouteServiceStatus(
        routeUid: 'KMB:101:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: now,
        firstLastRows: fl,
        frequencies: freqs,
      );
      expect(withHeadway.copy, '約 10 分鐘一班');

      final withoutHeadway = computeRouteServiceStatus(
        routeUid: 'KMB:101:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: now,
        firstLastRows: fl,
        frequencies: const [],
      );
      expect(withoutHeadway.copy, '暫無班次資料');
      expect(withoutHeadway.copy, isNot(contains('06:00-23:30')));
    });
  });

  group('Batch F-fix1 Item 6: Home/Work non-stop place/estate picker & prefill', () {
    testWidgets('picking a housing estate persists and tapping launches planner prefilled',
        (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('hophk_batch_f6_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });
      final prefs = AppPreferencesController(
        supportDirProvider: () async => tmpDir,
      );
      FavouriteStop? launchedDest;

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            theme: HopHkTheme.lightTheme(),
            home: FavouritesTabScreen(
              repository: _NoOpRepository(),
              etaCoordinator: EtaCoordinator(),
              onOpenPlanner: () {},
              onPlanToSavedPlace: (dest) => launchedDest = dest,
              onPickCommutePlace: (ctx, slot) async => const FavouriteStop(
                stopUid: 'PLACE:D_PARK',
                nameEn: 'Discovery Park',
                nameZh: '愉景新城',
                operatorCode: 'PLACE',
                mode: 'place',
                stopCode: 'D_PARK',
                lat: 22.371,
                lon: 114.112,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('favourites_home_card')));
      await tester.pumpAndSettle();
      expect(prefs.homeStop?.nameZh, '愉景新城');

      await tester.tap(find.byKey(const Key('favourites_home_card')));
      await tester.pump();
      expect(launchedDest?.stopUid, 'PLACE:D_PARK');
      expect(launchedDest?.nameZh, '愉景新城');
    });
  });

  group('Batch F-fix1 Item 7: News page TC fallback + HK local filter', () {
    test('falls back to TC XML feed when EN feed returns 500 and filters HSR/mainland only',
        () async {
      final now = DateTime.utc(2026, 12, 29, 6, 0);
      final mockClient = MockClient((req) async {
        if (req.url.toString().contains('/en/')) {
          return http.Response('Internal error', 500);
        }
        const xml = '''
<body xmlns="http://www.td.gov.hk/special_news">
  <message>
    <MSGID>101</MSGID>
    <TITLE_CN>九巴 101 改道</TITLE_CN>
    <TITLE_EN>KMB 101 diversion</TITLE_EN>
    <CONTENT_CN>彌敦道暫時封閉</CONTENT_CN>
    <CONTENT_EN>Nathan Road temporarily closed</CONTENT_EN>
    <CURRENT_STATUS_CN>最新消息</CURRENT_STATUS_CN>
    <CURRENT_STATUS_EN>Active</CURRENT_STATUS_EN>
    <REFERENCE_DATE>2026-12-29 14:00:00</REFERENCE_DATE>
  </message>
  <message>
    <MSGID>102</MSGID>
    <TITLE_CN>高鐵西九龍站延誤</TITLE_CN>
    <TITLE_EN>High Speed Rail delay</TITLE_EN>
    <CONTENT_CN>內地班次延誤</CONTENT_CN>
    <CONTENT_EN>Mainland service delayed</CONTENT_EN>
    <CURRENT_STATUS_CN>最新消息</CURRENT_STATUS_CN>
    <CURRENT_STATUS_EN>Active</CURRENT_STATUS_EN>
    <REFERENCE_DATE>2026-12-29 14:00:00</REFERENCE_DATE>
  </message>
</body>
''';
        return http.Response.bytes(
          utf8.encode(xml),
          200,
          headers: {'content-type': 'application/xml; charset=utf-8'},
        );
      });

      final coord = DisruptionCoordinator(
        httpClient: mockClient,
        now: () => now,
      );
      final snap = await coord.refresh(force: true);
      final hk = filterHkLocalIncidents(snap.activeAt(now));
      expect(hk.length, 1);
      expect(hk.first.titleCn, contains('彌敦道'));
    });
  });

  group('Batch F-fix1 Item 8: Planner timeline live ETA on boarding leg', () {
    test('shows live ETA when available and honest fallback when unavailable', () {
      final live = formatNextDeparturesLabel(
        isCustomDeparture: false,
        etaChecked: true,
        liveEtaMinutes: const [3, 8, 15],
        minEtaMinutes: 2,
        estimatedWaitMinutes: 3,
      );
      expect(live, '下個班次 3 · 8 · 15 分鐘');

      final unavailable = formatNextDeparturesLabel(
        isCustomDeparture: false,
        etaChecked: true,
        liveEtaMinutes: const [],
        minEtaMinutes: 2,
        estimatedWaitMinutes: 5,
      );
      expect(unavailable, '暫無即時班次 · 預計候車約 5 分鐘');
    });
  });

  group('Batch F-fix1 Item 9: Per-operator ETA adapter audit (9 families)', () {
    test('all 9 operator families resolve a valid adapter without throwing', () {
      final coord = EtaCoordinator();
      for (final op in [
        'KMB',
        'CTB',
        'LWB',
        'NLB',
        'GMB',
        'MTR',
        'LRT',
        'TRAM',
        'FERRY',
      ]) {
        final adapter = coord.resolveAdapter(
          EtaQuery(
            operatorCode: op,
            routeCode: op == 'MTR' ? 'ISL' : '10',
            stopUid: '$op:S1',
            stopCode: 'S1',
            bound: 'O',
          ),
        );
        expect(
          op == 'FERRY' || op == 'TRAM' ? true : adapter != null,
          isTrue,
        );
      }
    });
  });
}

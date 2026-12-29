import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/disruptions/disruption_coordinator.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/ui/favourites_placeholder_screen.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_service_status.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

class _MapRepo extends Fake implements TransitRepository {
  _MapRepo(this.details);
  final Map<String, RouteDetail> details;

  @override
  Future<RouteDetail?> getRouteDetail(String routeUid) async => details[routeUid];

  @override
  Future<RouteShape?> loadRouteShape(String routeUid) async => null;
}

class _FixedCountEtaCoordinator extends EtaCoordinator {
  _FixedCountEtaCoordinator(this.countsByStopUid);
  final Map<String, int> countsByStopUid;

  @override
  Future<EtaResult> fetchEta(EtaQuery query) async {
    final c = countsByStopUid[query.stopUid] ?? 0;
    return EtaResult(
      operatorCode: query.operatorCode,
      status: EtaStatus.live,
      entries: List.generate(
        c,
        (i) => EtaEntry(minutes: (i + 1) * 5, destinationZh: query.destZh),
      ),
      fetchedAt: DateTime.utc(2026, 12, 29, 14, 0),
    );
  }
}

TransitStop _stop(String uid, String zh, double lat, double lon,
    {String op = 'MTR', String mode = 'rail'}) {
  return TransitStop(
    stopUid: uid,
    operatorCode: op,
    mode: mode,
    stopCode: uid,
    nameZh: zh,
    nameEn: uid,
    lat: lat,
    lon: lon,
  );
}

void main() {
  group('Batch G-fix1 Bug 1: Scenario 3 last-bus (ETA counts + terminus-no-ETA)', () {
    test('terminus boarding with 1 live ETA and no preceding stops triggers Scenario 3', () {
      final res = computeRouteServiceStatus(
        routeUid: 'KMB:1A:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 29, 23, 20),
        firstLastRows: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:00', lastTime: '23:30'),
        ],
        frequencies: const [],
        boardingStopEtaCount: 1,
        precedingStopsMaxEtaCount: null,
        isTerminusBoarding: true,
      );
      expect(res.isLastBus, isTrue);
      expect(res.tone, ServiceStatusTone.amber);
      expect(res.copy, '尾班車');
    });

    testWidgets('RouteDetailScreen derives Scenario 3 from loaded _stopEtas on planRoute',
        (tester) async {
      const route = TransitRoute(
        routeUid: 'KMB:1A:O:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '1A',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origZh: '中秀茂坪',
        origEn: 'Sau Mau Ping',
        destZh: '尖沙咀碼頭',
        destEn: 'Tsim Sha Tsui',
      );
      final stops = [
        RouteStopEntry(
          routeUid: route.routeUid,
          seq: 1,
          hasEta: true,
          stop: _stop('KMB:S1', '總站', 22.32, 114.23, op: 'KMB', mode: 'bus'),
        ),
        RouteStopEntry(
          routeUid: route.routeUid,
          seq: 2,
          hasEta: true,
          stop: _stop('KMB:S2', '中途站', 22.31, 114.22, op: 'KMB', mode: 'bus'),
        ),
      ];
      final detail = RouteDetail(
        route: route,
        stops: stops,
        siblingDirections: const [route],
        firstLast: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:00', lastTime: '23:55'),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: route.routeUid,
            repository: _MapRepo({route.routeUid: detail}),
            etaCoordinator: _FixedCountEtaCoordinator(const {
              'KMB:S1': 1,
              'KMB:S2': 1,
            }),
            entrySource: RouteDetailEntrySource.planRoute,
            boardingStopUid: 'KMB:S2',
            estimatedBoardTime: DateTime(2026, 12, 29, 23, 40),
            nowFn: () => DateTime(2026, 12, 29, 23, 40),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_status_copy'))).data,
        '尾班車',
      );
      expect(
        tester
            .widget<ServiceStatusIndicator>(
              find.byKey(const Key('route_detail_status_indicator')),
            )
            .tone,
        ServiceStatusTone.amber,
      );
    });
  });

  group('Batch G-fix1 Bug 2: disruptionTone wired across non-planner entry points', () {
    Future<DisruptionCoordinator> buildEalSpecialCoord(DateTime nowUtc) async {
      const v1Xml = '''<body xmlns="http://data.one.gov.hk/td">
  <message>
    <msgID>901</msgID>
    <CurrentStatus>3</CurrentStatus>
    <ChinText>東鐵綫除夕加強列車服務及延長服務時間。</ChinText>
    <ReferenceDate>2026/12/29 下午 03:00:00</ReferenceDate>
  </message>
</body>''';
      final coord = DisruptionCoordinator(
        httpClient: MockClient((_) async => http.Response(
              v1Xml,
              200,
              headers: {'content-type': 'application/xml; charset=utf-8'},
            )),
        now: () => nowUtc,
      );
      await coord.refresh(force: true);
      return coord;
    }

    testWidgets('FavouritesTabScreen forwards disruptionCoordinator to RouteDetailScreen',
        (tester) async {
      final nowUtc = DateTime.utc(2026, 12, 29, 7, 30);
      final coord = await buildEalSpecialCoord(nowUtc);
      final tmp = Directory.systemTemp.createTempSync('hophk_gfix1_fav_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final prefs = AppPreferencesController(supportDirProvider: () async => tmp);
      await tester.runAsync(() async {
        await prefs.toggleFavouriteRoute(
          const FavouriteRoute(
            routeUid: 'MTR:EAL:O:1',
            operatorCode: 'MTR',
            routeCode: 'EAL',
            destEn: 'Lo Wu',
            destZh: '羅湖',
          ),
        );
      });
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
      final repo = _MapRepo({
        ealRoute.routeUid: RouteDetail(
          route: ealRoute,
          stops: [
            RouteStopEntry(
              routeUid: ealRoute.routeUid,
              seq: 1,
              hasEta: false,
              stop: _stop('MTR:ADM', '金鐘', 22.279, 114.165),
            ),
          ],
          siblingDirections: const [ealRoute],
        ),
      });

      await tester.pumpWidget(
        AppPreferencesScope(
          controller: prefs,
          child: MaterialApp(
            theme: HopHkTheme.lightTheme(),
            home: FavouritesTabScreen(
              repository: repo,
              etaCoordinator: _FixedCountEtaCoordinator(const {}),
              disruptionCoordinator: coord,
              onOpenPlanner: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('fav_route_MTR:EAL:O:1')));
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_status_copy'))).data,
        contains('特別服務安排'),
      );
      expect(
        tester
            .widget<ServiceStatusIndicator>(
              find.byKey(const Key('route_detail_status_indicator')),
            )
            .tone,
        ServiceStatusTone.amber,
      );
    });

    testWidgets('HomeMapFirstScreen forwards disruptionCoordinator to RouteDetailScreen',
        (tester) async {
      final nowUtc = DateTime.utc(2026, 12, 29, 7, 30);
      final coord = await buildEalSpecialCoord(nowUtc);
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
      final adm = _stop('MTR:ADM', '金鐘', 22.279, 114.165);
      final repo = _MapRepo({
        ealRoute.routeUid: RouteDetail(
          route: ealRoute,
          stops: [
            RouteStopEntry(
              routeUid: ealRoute.routeUid,
              seq: 1,
              hasEta: false,
              stop: adm,
            ),
          ],
          siblingDirections: const [ealRoute],
        ),
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: HomeMapFirstScreen(
            repository: repo,
            etaCoordinator: _FixedCountEtaCoordinator(const {}),
            disruptionCoordinator: coord,
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenOfflineMap: () {},
            initialDepartures: [
              NearbyDepartureRow(
                stop: adm,
                route: ealRoute,
                distanceMeters: 120,
                walkMinutes: 2,
                etaLabel: '3 分',
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('金鐘').first);
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('route_detail_status_copy'))).data,
        contains('特別服務安排'),
      );
    });
  });

  group('Batch G-fix1 Bug 3: pickHeadway window-boundary logic', () {
    const freqs = [
      FrequencyInfo(serviceId: '31', startTime: '07:00:00', endTime: '09:00:00', headwaySec: 300, dayType: 'WEEKDAY'),
      FrequencyInfo(serviceId: '31', startTime: '11:00:00', endTime: '13:00:00', headwaySec: 720, dayType: 'WEEKDAY'),
    ];

    test('in-window, between-windows picks next upcoming window, after last window returns null', () {
      // In first window (08:00) -> 5 min
      expect(
        pickHeadwayMinutes(freqs, refSec: 8 * 3600, serviceDate: DateTime(2026, 12, 29, 8, 0)),
        5,
      );
      // Between windows (10:00, between 09:00 and 11:00) -> picks NEXT window (12 min)
      expect(
        pickHeadwayMinutes(freqs, refSec: 10 * 3600, serviceDate: DateTime(2026, 12, 29, 10, 0)),
        12,
      );
      // After last window (15:00, even while before last bus) -> null (no carry-over)
      expect(
        pickHeadwayMinutes(freqs, refSec: 15 * 3600, serviceDate: DateTime(2026, 12, 29, 15, 0)),
        isNull,
      );
    });
  });

  group('Batch G-fix1 Bug 4: Public-holiday day-type support', () {
    test('HK gazetted public holidays map to SUN_PH / 星期日及公眾假期', () {
      // 2027-01-01 is Friday (New Year's Day public holiday in HK)
      final nyDay = DateTime(2027, 1, 1, 10, 0);
      expect(resolveDayTypeForDate(nyDay), 'SUN_PH');
      expect(dayTypeLabelZh(resolveDayTypeForDate(nyDay)), '星期日及公眾假期');

      // 2026-12-25 is Friday (Christmas Day)
      final xmas = DateTime(2026, 12, 25, 10, 0);
      expect(resolveDayTypeForDate(xmas), 'SUN_PH');

      final fl = selectFirstLastForDay(const [
        FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:00', lastTime: '23:00'),
        FirstLastInfo(dayType: 'SUN_PH', firstTime: '07:30', lastTime: '22:00'),
      ], nyDay);
      expect(fl?.dayType, 'SUN_PH');
      expect(fl?.firstTime, '07:30');
    });
  });

  group('Batch G-fix1 Bug 5: First-bus < 04:00 overnight wrap (+24h)', () {
    test('early-morning route starting 03:30 evaluates 10:00 as in-service, not before first bus', () {
      final res = computeRouteServiceStatus(
        routeUid: 'N121:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 29, 10, 0),
        firstLastRows: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '03:30:00', lastTime: '23:30:00'),
        ],
        frequencies: const [
          FrequencyInfo(
            serviceId: 'WK',
            startTime: '03:30:00',
            endTime: '23:30:00',
            headwaySec: 900,
            dayType: 'WEEKDAY',
          ),
        ],
      );
      expect(res.tone, ServiceStatusTone.normal);
      expect(res.copy, contains('約 15 分鐘一班'));
      expect(res.copy, isNot(contains('首班車')));
    });

    test('overnight route 00:30-05:00 evaluates 01:00 as in-service', () {
      final res = computeRouteServiceStatus(
        routeUid: 'N122:O:1',
        entrySource: RouteDetailEntrySource.searchRoute,
        referenceTime: DateTime(2026, 12, 30, 1, 0),
        firstLastRows: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '00:30:00', lastTime: '05:00:00'),
        ],
        frequencies: const [
          FrequencyInfo(
            serviceId: 'WK',
            startTime: '00:30:00',
            endTime: '05:00:00',
            headwaySec: 1200,
            dayType: 'WEEKDAY',
          ),
        ],
      );
      expect(res.tone, ServiceStatusTone.normal);
      expect(res.copy, contains('約 20 分鐘一班'));
    });
  });

  group('Batch G-fix1 Bug 6: Scenario 2 interval display', () {
    test('amber disruption status always renders interval (or honest 暫無班次資料)', () {
      final withBand = computeRouteServiceStatus(
        routeUid: 'KMB:101:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 29, 8, 30),
        firstLastRows: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:00', lastTime: '23:30'),
        ],
        frequencies: const [
          FrequencyInfo(serviceId: 'WK', startTime: '07:00', endTime: '10:00', headwaySec: 600, dayType: 'WEEKDAY'),
        ],
        disruptionTone: ServiceStatusTone.amber,
      );
      expect(withBand.tone, ServiceStatusTone.amber);
      expect(withBand.copy, contains('約 10 分鐘一班'));

      final withoutBand = computeRouteServiceStatus(
        routeUid: 'KMB:101:O:1',
        entrySource: RouteDetailEntrySource.planRoute,
        referenceTime: DateTime(2026, 12, 29, 15, 30),
        firstLastRows: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:00', lastTime: '23:30'),
        ],
        frequencies: const [
          FrequencyInfo(serviceId: 'WK', startTime: '07:00', endTime: '10:00', headwaySec: 600, dayType: 'WEEKDAY'),
        ],
        disruptionTone: ServiceStatusTone.amber,
      );
      expect(withoutBand.tone, ServiceStatusTone.amber);
      expect(withoutBand.copy, contains('暫無班次資料'));
    });
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/data/update_manager.dart';
import 'package:hophk_transit/disruptions/disruption_coordinator.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/reminders/journey_reminder_service.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/route_shape_map_card.dart';
import 'package:hophk_transit/ui/widgets/route_timetable_view.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeDbManager extends Fake implements DatabaseManager {
  _FakeDbManager(this._db, {String version = '20261228T013334Z'})
      : _info = DatabaseVersionInfo(
          dataVersion: version,
          path: '/tmp/hophk_audit/hophk.db',
          sha256: 'audit',
          isSeed: false,
          hasLastKnownGood: false,
        );

  final Database _db;
  final DatabaseVersionInfo _info;

  @override
  Database get database => _db;

  @override
  DatabaseVersionInfo get currentVersionInfo => _info;
}

class _FakeUpdateManager extends Fake implements UpdateManager {}

class _FakePermissionSource extends Fake implements NotificationPermissionSource {}

class _FakeRouteRepo extends Fake implements TransitRepository {
  _FakeRouteRepo(this.details, this.shapes);
  final Map<String, RouteDetail> details;
  final Map<String, RouteShape> shapes;

  @override
  Future<RouteDetail?> getRouteDetail(String routeUid) async => details[routeUid];

  @override
  Future<RouteShape?> loadRouteShape(String routeUid) async => shapes[routeUid];
}

class _FakeNearbyRepo extends Fake implements TransitRepository {
  _FakeNearbyRepo(this.stops, {Map<String, List<TransitRoute>>? routesByStop})
      : routesByStop = routesByStop ?? const {};

  final List<NearbyStopInfo> stops;
  final Map<String, List<TransitRoute>> routesByStop;
  int calls = 0;

  @override
  Future<List<NearbyStopInfo>> findNearbyStops({
    required double lat,
    required double lon,
    double radiusMeters = 500,
    int limit = 20,
    String? modeFilter,
    bool includeRoutes = false,
    bool excludeTerminating = false,
  }) async {
    calls++;
    return stops;
  }

  @override
  Future<Map<String, List<TransitRoute>>> getServingRoutesForStops(
    List<String> stopUids, {
    bool excludeTerminating = false,
  }) async {
    return {
      for (final uid in stopUids) uid: routesByStop[uid] ?? const [],
    };
  }

  @override
  Future<RouteDetail?> getRouteDetail(String routeUid) async {
    return RouteDetail(
      route: _route(uid: routeUid, op: 'GMB', code: 'NT-45', mode: 'GMB'),
      stops: [
        RouteStopEntry(
          routeUid: routeUid,
          seq: 1,
          hasEta: true,
          stop: _stop('GMB:S1', '荃灣站', 22.37, 114.11, op: 'GMB', mode: 'GMB'),
        ),
      ],
      siblingDirections: const [],
      firstLast: const [],
      frequencies: const [],
    );
  }

  @override
  Future<RouteShape?> loadRouteShape(String routeUid) async => null;
}

class _CountingEtaCoordinator extends EtaCoordinator {
  int calls = 0;

  @override
  Future<EtaResult> fetchEta(EtaQuery query) async {
    calls++;
    return EtaResult(
      operatorCode: query.operatorCode,
      status: EtaStatus.live,
      entries: [EtaEntry(minutes: 4, destinationZh: query.destZh)],
      fetchedAt: DateTime.utc(2026, 12, 29, 8, 0),
    );
  }
}

TransitStop _stop(
  String uid,
  String zh,
  double lat,
  double lon, {
  String op = 'KMB',
  String mode = 'BUS',
}) =>
    TransitStop(
      stopUid: uid,
      operatorCode: op,
      mode: mode,
      stopCode: uid,
      nameZh: zh,
      nameEn: uid,
      lat: lat,
      lon: lon,
    );

TransitRoute _route({
  required String uid,
  required String op,
  required String code,
  String bound = 'O',
  String mode = 'BUS',
  String origZh = '中環',
  String destZh = '旺角',
}) =>
    TransitRoute(
      routeUid: uid,
      operatorCode: op,
      mode: mode,
      routeCode: code,
      bound: bound,
      svcType: '1',
      isJointOp: op.contains('+'),
      origZh: origZh,
      origEn: origZh,
      destZh: destZh,
      destEn: destZh,
    );

void main() {
  sqfliteFfiInit();

  group('Batch J Item 1: Status Detail Sheet Shows Actual Notice Text', () {
    testWidgets('RouteDetailScreen displays exact coordinator notice inside sheet',
        (tester) async {
      final nowUtc = DateTime.utc(2026, 12, 29, 7, 30);
      final mockClient = MockClient((req) async {
        const xml = '''
<trafficnews>
  <message>
    <INCIDENT_NUMBER>J-EAL-NYE</INCIDENT_NUMBER>
    <INCIDENT_HEADING_CN>特別交通安排</INCIDENT_HEADING_CN>
    <CONTENT_CN>除夕夜東鐵綫金鐘往來羅湖將加開特別通宵班次。</CONTENT_CN>
    <CONTENT_EN>East Rail Line will operate extra overnight trains on NYE.</CONTENT_EN>
    <ANNOUNCEMENT_DATE>2026-12-29T15:00:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_EN>ACTIVE</INCIDENT_STATUS_EN>
  </message>
</trafficnews>
''';
        return http.Response.bytes(
          utf8.encode(xml),
          200,
          headers: {'content-type': 'application/xml; charset=utf-8'},
        );
      });
      final coord = DisruptionCoordinator(
        httpClient: mockClient,
        now: () => nowUtc,
      );
      await coord.refresh(force: true);

      final detail = RouteDetail(
        route: _route(
          uid: 'MTR:EAL:O:1',
          op: 'MTR',
          code: 'EAL',
          mode: 'RAIL',
          origZh: '金鐘',
          destZh: '羅湖',
        ),
        stops: [
          RouteStopEntry(
            routeUid: 'MTR:EAL:O:1',
            seq: 1,
            hasEta: true,
            stop: _stop('MTR:ADM', '金鐘', 22.279, 114.165, op: 'MTR', mode: 'RAIL'),
          ),
        ],
        siblingDirections: const [],
        firstLast: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '05:30', lastTime: '23:30'),
        ],
        frequencies: const [
          FrequencyInfo(
            serviceId: '287',
            startTime: '06:00:00',
            endTime: '23:00:00',
            headwaySec: 360,
            dayType: 'WEEKDAY',
          ),
        ],
      );

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          initialRouteUid: detail.route.routeUid,
          initialDetail: detail,
          repository: _FakeRouteRepo({detail.route.routeUid: detail}, const {}),
          etaCoordinator: _CountingEtaCoordinator(),
          disruptionCoordinator: coord,
          nowFn: () => nowUtc.toLocal(),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('route_detail_status_row')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('route_detail_status_sheet')), findsOneWidget);
      expect(
        find.textContaining('除夕夜東鐵綫金鐘往來羅湖將加開特別通宵班次。'),
        findsOneWidget,
      );
      expect(find.textContaining('此路線目前未有特別交通安排'), findsNothing);
    });
  });

  group('Batch J Item 2: Direction Toggle Reloads Distinct Non-Schematic Shape', () {
    testWidgets('O -> I toggle updates RouteShapeMapCard with toggled direction CSDI geometry',
        (tester) async {
      final rO = _route(uid: 'CTB:10:O:1', op: 'CTB', code: '10', bound: 'O', origZh: '堅尼地城', destZh: '北角碼頭');
      final rI = _route(uid: 'CTB:10:I:1', op: 'CTB', code: '10', bound: 'I', origZh: '北角碼頭', destZh: '堅尼地城');
      final dO = RouteDetail(
        route: rO,
        stops: [
          RouteStopEntry(routeUid: rO.routeUid, seq: 1, hasEta: true, stop: _stop('CTB:S1', '堅尼地城', 22.281, 114.128, op: 'CTB')),
        ],
        siblingDirections: [rO, rI],
        firstLast: const [],
        frequencies: const [],
      );
      final dI = RouteDetail(
        route: rI,
        stops: [
          RouteStopEntry(routeUid: rI.routeUid, seq: 1, hasEta: true, stop: _stop('CTB:S2', '北角碼頭', 22.292, 114.199, op: 'CTB')),
        ],
        siblingDirections: [rO, rI],
        firstLast: const [],
        frequencies: const [],
      );
      final shapeO = RouteShape(
        routeUid: rO.routeUid,
        polyline: '',
        sourceType: 'csdi',
        pointCount: 3,
        points: const [LatLng(22.281, 114.128), LatLng(22.285, 114.160), LatLng(22.292, 114.199)],
        lengthM: 7800,
      );
      final shapeI = RouteShape(
        routeUid: rI.routeUid,
        polyline: '',
        sourceType: 'csdi',
        pointCount: 3,
        points: const [LatLng(22.292, 114.199), LatLng(22.280, 114.155), LatLng(22.281, 114.128)],
        lengthM: 8100,
      );

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          initialRouteUid: rO.routeUid,
          initialDetail: dO,
          initialRouteShape: shapeO,
          repository: _FakeRouteRepo(
            {rO.routeUid: dO, rI.routeUid: dI},
            {rO.routeUid: shapeO, rI.routeUid: shapeI},
          ),
          etaCoordinator: _CountingEtaCoordinator(),
        ),
      ));
      await tester.pumpAndSettle();

      final cardO = tester.widget<RouteShapeMapCard>(find.byType(RouteShapeMapCard));
      expect(cardO.shape.sourceType, 'csdi');
      expect(cardO.shape.points.first.latitude, 22.281);

      await tester.tap(find.byKey(const Key('route_detail_reverse_btn')));
      await tester.pumpAndSettle();

      final cardI = tester.widget<RouteShapeMapCard>(find.byType(RouteShapeMapCard));
      expect(cardI.shape.sourceType, 'csdi');
      expect(cardI.shape.points.first.latitude, 22.292);
      expect(cardI.shape.points, isNot(equals(cardO.shape.points)));
    });
  });

  group('Batch J Item 3: Timetable Tabs Default Today & Zero Highlight on Non-Today Tabs', () {
    testWidgets('Tuesday defaults to WEEKDAY with highlight; SAT/SUN_PH have ZERO highlight',
        (tester) async {
      final tuesday = DateTime(2026, 12, 29, 10, 0); // Tuesday
      final freqs = const [
        FrequencyInfo(serviceId: 'WK', startTime: '07:00:00', endTime: '12:00:00', headwaySec: 600, dayType: 'WEEKDAY'),
        FrequencyInfo(serviceId: 'SAT', startTime: '07:00:00', endTime: '12:00:00', headwaySec: 900, dayType: 'SAT'),
        FrequencyInfo(serviceId: 'SUN', startTime: '07:00:00', endTime: '12:00:00', headwaySec: 1200, dayType: 'SUN_PH'),
      ];

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: Scaffold(
          body: RouteTimetableView(
            frequencies: freqs,
            firstLast: const [],
            referenceTime: tuesday,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('route_timetable_section_WEEKDAY')), findsOneWidget);
      expect(find.byKey(const Key('route_timetable_active_band_WEEKDAY_0')), findsOneWidget);
      expect(find.text('目前時段'), findsOneWidget);

      await tester.tap(find.byKey(const Key('route_timetable_tab_SAT')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('route_timetable_section_SAT')), findsOneWidget);
      expect(find.byKey(const Key('route_timetable_active_band_SAT_0')), findsNothing);
      expect(find.text('目前時段'), findsNothing);

      await tester.tap(find.byKey(const Key('route_timetable_tab_SUN_PH')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('route_timetable_section_SUN_PH')), findsOneWidget);
      expect(find.byKey(const Key('route_timetable_active_band_SUN_PH_0')), findsNothing);
      expect(find.text('目前時段'), findsNothing);
    });
  });

  group('Batch J Item 4: Refresh ETA Button Visible & Hit-Testable at 390x844', () {
    testWidgets('button fits within 390x844 viewport and triggers ETA refresh',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final detail = RouteDetail(
        route: _route(uid: 'KMB:101:O:1', op: 'KMB', code: '101', destZh: '堅尼地城（經紅磡海底隧道）'),
        stops: [
          RouteStopEntry(routeUid: 'KMB:101:O:1', seq: 1, hasEta: true, stop: _stop('KMB:S1', '觀塘', 22.31, 114.22)),
        ],
        siblingDirections: const [],
        firstLast: const [],
        frequencies: const [],
      );
      final eta = _CountingEtaCoordinator();

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          initialRouteUid: detail.route.routeUid,
          initialDetail: detail,
          repository: _FakeRouteRepo({detail.route.routeUid: detail}, const {}),
          etaCoordinator: eta,
        ),
      ));
      await tester.pumpAndSettle();

      final btn = find.byKey(const Key('route_detail_refresh_eta_button'));
      expect(btn, findsOneWidget);
      final rect = tester.getRect(btn);
      expect(rect.left >= 0, isTrue);
      expect(rect.top >= 0, isTrue);
      expect(rect.right <= 390, isTrue);
      expect(rect.bottom <= 844, isTrue);

      final before = eta.calls;
      await tester.tap(btn);
      await tester.pumpAndSettle();
      expect(eta.calls, before + 1);
    });
  });

  group('Batch J Item 5: RouteSearchScreen UI-Level Live-DB Path (route / stop / category)', () {
    testWidgets('RouteSearchScreen fast UI results on live 52MB DB when present', (tester) async {
      final dbFile = File('/tmp/hophk_audit/hophk.db');
      if (!dbFile.existsSync()) return;

      final db = await tester.runAsync(() => databaseFactoryFfi.openDatabase(
            dbFile.path,
            options: OpenDatabaseOptions(readOnly: true),
          ));
      expect(db, isNotNull);
      final dbMgr = _FakeDbManager(db!);
      final repo = TransitRepository(dbMgr);

      // Verify BUS filter includes joint-op cross-harbour routes (e.g. KMB+CTB 101).
      expect(TransitRepository.operatorsForSearchFilter('BUS'), contains('KMB+CTB'));
      expect(TransitRepository.operatorsForSearchFilter('BUS'), contains('LRTFeeder'));

      Future<void> pumpRealAsync() async {
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
          await tester.pump();
        }
      }

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteSearchScreen(
          databaseManager: dbMgr,
          repository: repo,
          updateManager: _FakeUpdateManager(),
          etaCoordinator: _CountingEtaCoordinator(),
          permissionSource: _FakePermissionSource(),
        ),
      ));
      await pumpRealAsync();

      // (a) Route code query: 101
      final swRoute = Stopwatch()..start();
      await tester.enterText(find.byKey(const Key('route_search_input')), '101');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await pumpRealAsync();
      swRoute.stop();
      expect(find.textContaining('條路線'), findsOneWidget);
      final routeCountText = tester
          .widget<Text>(find.textContaining('條路線'))
          .data!;
      // ignore: avoid_print
      print('BATCH_J_UI_BENCH route_code="101" elapsed=${swRoute.elapsedMilliseconds}ms label="$routeCountText"');

      // (b) Stop name query: 荃灣
      final swStop = Stopwatch()..start();
      await tester.enterText(find.byKey(const Key('route_search_input')), '荃灣');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await pumpRealAsync();
      swStop.stop();
      final stopCountText = tester
          .widget<Text>(find.textContaining('條路線'))
          .data!;
      // ignore: avoid_print
      print('BATCH_J_UI_BENCH stop_name="荃灣" elapsed=${swStop.elapsedMilliseconds}ms label="$stopCountText"');

      // (c) Category pill tap: 巴士 (BUS)
      final swCat = Stopwatch()..start();
      await tester.tap(find.byKey(const Key('op_filter_BUS')));
      await pumpRealAsync();
      swCat.stop();
      expect(find.text('巴士'), findsOneWidget);
      final catCountText = tester
          .widget<Text>(find.textContaining('條路線'))
          .data!;
      // ignore: avoid_print
      print('BATCH_J_UI_BENCH category="巴士(BUS)"+query="荃灣" elapsed=${swCat.elapsedMilliseconds}ms label="$catCountText"');

      expect(catCountText, isNot('0 條路線'));
      await tester.runAsync(() => db.close());
    });
  });

  group('Batch J Items 6 & 7: Panning Crosshair & Tappable Map Stop Dots', () {
    testWidgets('tap stop dot shows cleaned name + route badges and opens RouteDetailScreen',
        (tester) async {
      HomeMapFirstScreen.lastViewedCenter = const LatLng(22.370, 114.115);
      final stop = _stop('GMB:S1', '[GMB] 荃灣站（巴士總站）', 22.370, 114.115, op: 'GMB', mode: 'GMB');
      final serving = _route(uid: 'GMB:NT-45:O:1', op: 'GMB', code: 'NT-45', mode: 'GMB', destZh: '荃灣站');
      final repo = _FakeNearbyRepo(
        [NearbyStopInfo(stop: stop, distanceMeters: 50, servingRoutes: [serving])],
        routesByStop: {stop.stopUid: [serving]},
      );

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: Scaffold(
          body: HomeMapFirstScreen(
            repository: repo,
            etaCoordinator: _CountingEtaCoordinator(),
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenOfflineMap: () {},
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // Pan >=150m -> crosshair & button visible.
      final mapWidget = tester.widget<FlutterMap>(find.byKey(const Key('home_map_first_flutter_map')));
      mapWidget.mapController?.move(const LatLng(22.374, 114.115), 15.0);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('home_pan_crosshair')), findsOneWidget);
      expect(find.byKey(const Key('home_search_this_area_button')), findsOneWidget);

      await tester.tap(find.byKey(const Key('home_search_this_area_button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('home_search_center_marker')), findsOneWidget);
      expect(find.byKey(const Key('home_search_area_ring')), findsNothing);

      // Move map camera so stop dot (22.370, 114.115) sits cleanly in open map space.
      mapWidget.mapController?.move(const LatLng(22.367, 114.120), 15.0);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('home_stop_dot_GMB:S1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('home_stop_detail_sheet')), findsOneWidget);
      expect(find.byKey(const Key('home_stop_sheet_name')), findsOneWidget);
      expect(find.text('45'), findsWidgets); // GMB region prefix stripped.

      await tester.tap(find.byKey(const Key('home_stop_sheet_route_GMB:NT-45:O:1')));
      await tester.pumpAndSettle();
      expect(find.byType(RouteDetailScreen), findsOneWidget);
    });
  });
}

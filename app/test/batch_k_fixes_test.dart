import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/disruptions/disruption_models.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/routing/disruption_overlay.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/traffic_news_screen.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

class _FakeRouteRepo extends Fake implements TransitRepository {
  _FakeRouteRepo(this.details);
  final Map<String, RouteDetail> details;

  @override
  Future<RouteDetail?> getRouteDetail(String routeUid) async => details[routeUid];

  @override
  Future<RouteShape?> loadRouteShape(String routeUid) async => null;
}

class _TrackingEtaCoordinator extends EtaCoordinator {
  final List<String> fetchedStopUids = <String>[];

  @override
  Future<EtaResult> fetchEta(EtaQuery query) async {
    fetchedStopUids.add(query.stopUid);
    return EtaResult(
      operatorCode: query.operatorCode,
      status: EtaStatus.live,
      entries: [EtaEntry(minutes: 5, destinationZh: query.destZh)],
      fetchedAt: DateTime.utc(2026, 12, 29, 9, 0),
    );
  }
}

class _BatchKNearbyRepo extends Fake implements TransitRepository {
  _BatchKNearbyRepo({
    required this.nearbyStops,
    required this.fullRoutesByStop,
  });

  final List<NearbyStopInfo> nearbyStops;
  final Map<String, List<TransitRoute>> fullRoutesByStop;
  final List<LatLng> searchedCenters = <LatLng>[];
  final List<List<String>> queriedStopUids = <List<String>>[];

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
    searchedCenters.add(LatLng(lat, lon));
    return nearbyStops;
  }

  @override
  Future<Map<String, List<TransitRoute>>> getServingRoutesForStops(
    List<String> stopUids, {
    bool excludeTerminating = false,
  }) async {
    queriedStopUids.add(List<String>.from(stopUids));
    return {
      for (final uid in stopUids) uid: fullRoutesByStop[uid] ?? const [],
    };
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
  String svcType = '1',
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
      svcType: svcType,
      isJointOp: op.contains('+'),
      origZh: origZh,
      origEn: origZh,
      destZh: destZh,
      destEn: destZh,
    );

void main() {
  group('Batch K Item 1: News Page Special Arrangement Tap/Expand Shows Actual Content', () {
    testWidgets('tapping TD special-arrangement card expands full exact text; MTR card opens sheet',
        (tester) async {
      final nowUtc = DateTime.utc(2026, 12, 29, 9, 0);
      const exactBody =
          '除夕夜東鐵綫金鐘往來羅湖將加開特別通宵班次，頭尾班車時間會按客流調整。請乘客預早計劃行程並留意車站廣播及指示牌。';
      final incident = TrafficIncident(
        id: 'K-EAL-SPECIAL',
        titleCn: '港鐵除夕夜特別服務安排',
        titleEn: 'MTR NYE Special Service Arrangement',
        contentCn: exactBody,
        contentEn: 'East Rail Line special overnight service.',
        statusCn: '生效',
        statusEn: 'ACTIVE',
        severity: DisruptionSeverity.delayed,
        observedAtUtc: nowUtc.subtract(const Duration(minutes: 5)),
        expiresAtUtc: nowUtc.add(const Duration(hours: 6)),
        operatorCode: 'MTR',
        routeCode: 'EAL',
        isRail: true,
        isCleared: false,
        isSpecialArrangement: true,
      );
      final snapshot = DisruptionSnapshot(
        incidents: [incident],
        fetchedAtUtc: nowUtc,
      );

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: TrafficNewsScreen(
          initialSnapshot: snapshot,
          nowFn: () => nowUtc,
        ),
      ));
      await tester.pumpAndSettle();

      // TD news card collapsed initially -> tap to expand full exact text.
      final contentFinder = find.byKey(const Key('traffic_news_content_K-EAL-SPECIAL'));
      expect(contentFinder, findsOneWidget);
      final collapsedWidget = tester.widget<Text>(contentFinder);
      expect(collapsedWidget.maxLines, 2);

      await tester.tap(find.byKey(const Key('traffic_news_card_K-EAL-SPECIAL')));
      await tester.pumpAndSettle();

      final expandedWidget = tester.widget<Text>(contentFinder);
      expect(expandedWidget.maxLines, isNull);
      expect(expandedWidget.data, exactBody);
      expect(find.text('收合'), findsOneWidget);

      // Tap affected MTR line card -> sheet shows exact same notice body.
      await tester.tap(find.byKey(const Key('mtr_line_card_EAL')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('traffic_news_line_sheet')), findsOneWidget);
      final sheetText = tester.widget<Text>(
        find.byKey(const Key('traffic_news_line_sheet_content')),
      );
      expect(sheetText.data, exactBody);
    });
  });

  group('Batch K Item 2: Refresh-All ETA Reloads ALL Stops', () {
    testWidgets('refresh-all button fetches ETA for all 20 stops (not just 12-stop window)',
        (tester) async {
      final stops = <RouteStopEntry>[
        for (var i = 1; i <= 20; i++)
          RouteStopEntry(
            routeUid: 'KMB:101:O:1',
            seq: i,
            hasEta: true,
            stop: _stop('KMB:S$i', '車站 $i', 22.30 + i * 0.001, 114.17),
          ),
      ];
      final detail = RouteDetail(
        route: _route(uid: 'KMB:101:O:1', op: 'KMB', code: '101', destZh: '堅尼地城'),
        stops: stops,
        siblingDirections: const [],
        firstLast: const [],
        frequencies: const [],
      );
      final eta = _TrackingEtaCoordinator();

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          initialRouteUid: detail.route.routeUid,
          initialDetail: detail,
          repository: _FakeRouteRepo({detail.route.routeUid: detail}),
          etaCoordinator: eta,
        ),
      ));
      await tester.pumpAndSettle();

      // Initial load stays windowed to 12 stops.
      expect(eta.fetchedStopUids.toSet().length, 12);

      // Tap refresh-all -> ALL 20 stops must be fetched.
      eta.fetchedStopUids.clear();
      await tester.tap(find.byKey(const Key('route_detail_refresh_eta_button')));
      await tester.pumpAndSettle();

      expect(eta.fetchedStopUids.toSet().length, 20);
      expect(eta.fetchedStopUids, contains('KMB:S1'));
      expect(eta.fetchedStopUids, contains('KMB:S20'));
    });
  });

  group('Batch K Item 3: Crosshair Offset == True Visible-Band Search Centre', () {
    testWidgets('tapping 搜尋此區域 searches exact projected crosshair coordinates and pins there',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      HomeMapFirstScreen.lastViewedCenter = const LatLng(22.2819, 114.1581);
      final repo = _BatchKNearbyRepo(nearbyStops: const [], fullRoutesByStop: const {});

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: Scaffold(
          body: HomeMapFirstScreen(
            repository: repo,
            etaCoordinator: _TrackingEtaCoordinator(),
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenOfflineMap: () {},
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final mapWidget = tester.widget<FlutterMap>(
        find.byKey(const Key('home_map_first_flutter_map')),
      );
      mapWidget.mapController?.move(const LatLng(22.2900, 114.1700), 15.0);
      await tester.pumpAndSettle();

      final crosshairFinder = find.byKey(const Key('home_pan_crosshair'));
      expect(crosshairFinder, findsOneWidget);
      final crosshairCenter = tester.getCenter(crosshairFinder);
      final cam = mapWidget.mapController!.camera;
      final expectedLatLng = cam.screenOffsetToLatLng(crosshairCenter);

      // Must NOT equal raw hidden camera center (behind bottom sheet).
      expect((expectedLatLng.latitude - cam.center.latitude).abs(), greaterThan(0.001));

      await tester.tap(find.byKey(const Key('home_search_this_area_button')));
      await tester.pumpAndSettle();

      final searched = repo.searchedCenters.last;
      expect(searched.latitude, closeTo(expectedLatLng.latitude, 1e-5));
      expect(searched.longitude, closeTo(expectedLatLng.longitude, 1e-5));

      final pinFinder = find.byKey(const Key('home_search_center_marker'));
      expect(pinFinder, findsOneWidget);
      final pinCenter = tester.getCenter(pinFinder);
      expect(pinCenter.dx, closeTo(crosshairCenter.dx, 1.5));
      expect(pinCenter.dy, closeTo(crosshairCenter.dy, 1.5));
    });
  });

  group('Batch K Item 4: Stop-Dot Sheet Complete Serving Routes from route_stop', () {
    testWidgets('shows complete routes from route_stop beyond nearby-departures subset',
        (tester) async {
      HomeMapFirstScreen.lastViewedCenter = const LatLng(22.370, 114.115);
      final stop = _stop('KMB:S1', '荃灣站', 22.370, 114.115, op: 'KMB', mode: 'BUS');
      final subsetRoute = _route(uid: 'KMB:40:O:1', op: 'KMB', code: '40', bound: 'O');
      final extraCtb = _route(uid: 'CTB:930:O:1', op: 'CTB', code: '930', bound: 'O');
      final extraGmb = _route(
        uid: 'GMB:NT-86:I:1',
        op: 'GMB',
        code: 'NT-86',
        bound: 'I',
        mode: 'GMB',
      );
      final dupSvcType = _route(
        uid: 'KMB:40:O:2',
        op: 'KMB',
        code: '40',
        bound: 'O',
        svcType: '2',
      );

      final repo = _BatchKNearbyRepo(
        nearbyStops: [
          NearbyStopInfo(stop: stop, distanceMeters: 40, servingRoutes: [subsetRoute]),
        ],
        fullRoutesByStop: {
          stop.stopUid: [subsetRoute, dupSvcType, extraCtb, extraGmb],
        },
      );

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: Scaffold(
          body: HomeMapFirstScreen(
            repository: repo,
            etaCoordinator: _TrackingEtaCoordinator(),
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenOfflineMap: () {},
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // Pan slightly so stop dot sits in open top map band above sheet.
      final mapWidget = tester.widget<FlutterMap>(
        find.byKey(const Key('home_map_first_flutter_map')),
      );
      mapWidget.mapController?.move(const LatLng(22.367, 114.115), 15.0);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('home_stop_dot_KMB:S1')));
      await tester.pumpAndSettle();

      expect(repo.queriedStopUids, isNotEmpty);
      expect(repo.queriedStopUids.last, ['KMB:S1']);
      expect(find.byKey(const Key('home_stop_detail_sheet')), findsOneWidget);
      expect(find.byKey(const Key('home_stop_sheet_route_KMB:40:O:1')), findsOneWidget);
      expect(find.byKey(const Key('home_stop_sheet_route_KMB:40:O:2')), findsNothing);
      expect(find.byKey(const Key('home_stop_sheet_route_CTB:930:O:1')), findsOneWidget);
      expect(find.byKey(const Key('home_stop_sheet_route_GMB:NT-86:I:1')), findsOneWidget);
    });
  });
}

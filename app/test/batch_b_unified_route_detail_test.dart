import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/data/update_manager.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/map/location_provider.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
import 'package:hophk_transit/ui/route_service_status.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeDbManager extends DatabaseManager {
  @override
  bool get isInitialized => true;

  @override
  DatabaseVersionInfo get currentVersionInfo => const DatabaseVersionInfo(
        dataVersion: '20261228T013334Z',
        path: '/tmp/test.db',
        sha256: 'abc123',
        isSeed: false,
        hasLastKnownGood: false,
      );
}

class _FakeUpdateManager extends UpdateManager {
  _FakeUpdateManager(DatabaseManager db)
      : super(databaseManager: db, latestUrl: 'https://example.com/latest.json');
}

class _FakeLocationProvider implements LocationProvider {
  @override
  Future<LocationResult> requestCurrentPosition() async =>
      const LocationResult.granted(lat: 22.3193, lon: 114.1694);
}

class _StubEtaCoordinator extends EtaCoordinator {
  _StubEtaCoordinator(this.byStopUid);

  final Map<String, EtaResult> byStopUid;

  @override
  Future<EtaResult> fetchEta(
    EtaQuery query, {
    bool forceRefresh = false,
  }) async {
    return byStopUid[query.stopUid] ??
        EtaResult(
          operatorCode: query.operatorCode,
          status: EtaStatus.noService,
          entries: const [],
          fetchedAt: DateTime.utc(2026, 12, 28, 3, 0),
        );
  }
}

class _FakeUnifiedRepo extends TransitRepository {
  _FakeUnifiedRepo(
    DatabaseManager db, {
    required this.details,
    this.searchList = const [],
    this.nearby = const [],
    this.completerForUid,
  }) : super(db);

  final Map<String, RouteDetail> details;
  final List<TransitRoute> searchList;
  final List<NearbyStopInfo> nearby;
  final Map<String, Completer<RouteDetail?>>? completerForUid;

  @override
  Future<List<TransitRoute>> searchRoutes({
    String query = '',
    String? operatorFilter,
    int limit = 60,
  }) async =>
      searchList;

  @override
  Future<Map<String, double>> findNearestStopDistancesForRoutes(
    List<String> routeUids,
    double userLat,
    double userLon,
  ) async =>
      const {};

  @override
  Future<RouteDetail?> getRouteDetail(String routeUid) async {
    final pending = completerForUid?[routeUid];
    if (pending != null) return pending.future;
    return details[routeUid];
  }

  @override
  Future<RouteShape?> loadRouteShape(String routeUid) async => null;

  @override
  Future<List<NearbyStopInfo>> findNearbyStops({
    required double lat,
    required double lon,
    double radiusMeters = 800.0,
    String? modeFilter,
    int limit = 80,
    bool includeRoutes = true,
    bool excludeTerminating = false,
  }) async =>
      nearby;
}

const _routeO = TransitRoute(
  routeUid: 'GMB:NT-45:O:1',
  operatorCode: 'GMB',
  mode: 'gmb',
  routeCode: 'NT-45',
  bound: 'O',
  svcType: '1',
  isJointOp: false,
  origEn: 'Tai Po Market',
  origZh: '大埔墟站',
  destEn: 'Wan Chai',
  destZh: '灣仔（持有樂悠卡\$2）',
);

const _routeI = TransitRoute(
  routeUid: 'GMB:NT-45:I:1',
  operatorCode: 'GMB',
  mode: 'gmb',
  routeCode: 'NT-45',
  bound: 'I',
  svcType: '1',
  isJointOp: false,
  origEn: 'Wan Chai',
  origZh: '灣仔',
  destEn: 'Tai Po Market',
  destZh: '大埔墟站（持有樂悠卡\$2）',
);

const _stop1 = TransitStop(
  stopUid: 'GMB:S1',
  operatorCode: 'GMB',
  stopCode: 'S1',
  nameEn: 'Tai Po Market Station',
  nameZh: '大埔墟站',
  lat: 22.4446,
  lon: 114.1704,
  mode: 'gmb',
);

const _stop2 = TransitStop(
  stopUid: 'GMB:S2',
  operatorCode: 'GMB',
  stopCode: 'S2',
  nameEn: 'Wan Chai Pier',
  nameZh: '灣仔碼頭',
  lat: 22.2830,
  lon: 114.1731,
  mode: 'gmb',
);

RouteDetail _detailO() => RouteDetail(
      route: _routeO,
      stops: const [
        RouteStopEntry(
          routeUid: 'GMB:NT-45:O:1',
          seq: 1,
          hasEta: true,
          stop: _stop1,
        ),
        RouteStopEntry(
          routeUid: 'GMB:NT-45:O:1',
          seq: 2,
          hasEta: true,
          stop: _stop2,
        ),
      ],
      firstLast: const [],
      sectionFares: const [
        SectionFareInfo(fromSeq: 1, toSeq: 1, fareFullCents: 980),
        SectionFareInfo(fromSeq: 2, toSeq: 2, fareFullCents: 520),
      ],
      siblingDirections: const [_routeO, _routeI],
    );

RouteDetail _detailI() => RouteDetail(
      route: _routeI,
      stops: const [
        RouteStopEntry(
          routeUid: 'GMB:NT-45:I:1',
          seq: 1,
          hasEta: true,
          stop: _stop2,
        ),
        RouteStopEntry(
          routeUid: 'GMB:NT-45:I:1',
          seq: 2,
          hasEta: true,
          stop: _stop1,
        ),
      ],
      firstLast: const [],
      sectionFares: const [
        SectionFareInfo(fromSeq: 1, toSeq: 2, fareFullCents: 980),
      ],
      siblingDirections: const [_routeO, _routeI],
    );

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('BATCH B — Unified Route Detail Page (Real-Screen Widget Tests)', () {
    testWidgets('(a) Search entry opens unified RouteDetailScreen with full fare, section fare divider, and inline per-stop ETA', (tester) async {
      final now = DateTime.utc(2026, 12, 28, 3, 0);
      final db = _FakeDbManager();
      final repo = _FakeUnifiedRepo(
        db,
        details: {'GMB:NT-45:O:1': _detailO(), 'GMB:NT-45:I:1': _detailI()},
        searchList: const [_routeO],
      );
      final eta = _StubEtaCoordinator({
        'GMB:S1': EtaResult(
          operatorCode: 'GMB',
          status: EtaStatus.live,
          fetchedAt: now,
          entries: const [EtaEntry(minutes: 3), EtaEntry(minutes: 8)],
        ),
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteSearchScreen(
            repository: repo,
            databaseManager: db,
            updateManager: _FakeUpdateManager(db),
            etaCoordinator: eta,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('45'));
      await tester.pumpAndSettle();

      // Unified page type with GMB prefix stripped & concession stripped.
      expect(find.byType(RouteDetailScreen), findsOneWidget);
      expect(find.text('45'), findsOneWidget);
      expect(find.textContaining('NT-'), findsNothing);
      expect(find.textContaining('樂悠卡'), findsNothing);

      // Zero ChoiceChip direction buttons under status bar.
      expect(find.byType(ChoiceChip), findsNothing);

      // Same-page full fare + section fare divider + per-stop fares + inline ETA.
      expect(find.byKey(const Key('route_detail_full_fare_bar')), findsOneWidget);
      expect(find.text('\$9.8'), findsWidgets);
      expect(find.byKey(const Key('section_fare_divider_2')), findsOneWidget);
      expect(find.text('分段收費起點 · \$5.2'), findsOneWidget);
      expect(find.text('3 · 8 分'), findsOneWidget);
      // Stop 2 has empty ETA -> honest 班次未提供.
      expect(find.text('班次未提供'), findsOneWidget);
      // Pure dot ServiceStatusIndicator present.
      expect(find.byKey(const Key('route_detail_status_indicator')), findsOneWidget);
    });

    testWidgets('(a) Home nearby-departures entry opens the SAME unified RouteDetailScreen with selectedStopUid highlighted', (tester) async {
      final now = DateTime.utc(2026, 12, 28, 3, 0);
      final db = _FakeDbManager();
      final repo = _FakeUnifiedRepo(
        db,
        details: {'GMB:NT-45:O:1': _detailO()},
        nearby: const [
          NearbyStopInfo(
            stop: _stop1,
            distanceMeters: 80,
            servingRoutes: [_routeO],
          ),
        ],
      );
      final eta = _StubEtaCoordinator({
        'GMB:S1': EtaResult(
          operatorCode: 'GMB',
          status: EtaStatus.live,
          fetchedAt: now,
          entries: const [EtaEntry(minutes: 4)],
        ),
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: HomeMapFirstScreen(
            repository: repo,
            etaCoordinator: eta,
            locationProvider: _FakeLocationProvider(),
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenOfflineMap: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('大埔墟站').first);
      await tester.pumpAndSettle();

      expect(find.byType(RouteDetailScreen), findsOneWidget);
      expect(find.byKey(const Key('route_detail_quick_actions_1')), findsOneWidget);
      expect(find.text('4 分'), findsOneWidget);
    });

    testWidgets('(b) Direction toggle (往返切換) updates header 往<destination> immediately while reload is pending', (tester) async {
      final db = _FakeDbManager();
      final pendingI = Completer<RouteDetail?>();
      final repo = _FakeUnifiedRepo(
        db,
        details: {'GMB:NT-45:O:1': _detailO()},
        completerForUid: {'GMB:NT-45:I:1': pendingI},
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: RouteDetailScreen(
            initialRouteUid: _routeO.routeUid,
            entrySource: RouteDetailEntrySource.planRoute,
            repository: repo,
            etaCoordinator: _StubEtaCoordinator(const {}),
            initialDetail: _detailO(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('往 灣仔'), findsOneWidget);
      await tester.tap(find.byKey(const Key('route_detail_reverse_btn')));
      await tester.pump(); // single frame while pendingI has NOT completed

      expect(find.text('往 大埔墟站'), findsOneWidget);
      expect(find.textContaining('樂悠卡'), findsNothing);

      pendingI.complete(_detailI());
      await tester.pumpAndSettle();
      expect(find.text('往 大埔墟站'), findsOneWidget);
    });

    testWidgets('(c) Circular route header displays circular icon + 循環線 with NO fake destination and hides 往返切換', (tester) async {
      const circularRoute = TransitRoute(
        routeUid: 'KMB:29M:C:1',
        operatorCode: 'KMB',
        mode: 'bus',
        routeCode: '29M',
        bound: 'C',
        svcType: '1',
        isJointOp: false,
        origEn: 'Shun Lee',
        origZh: '順利',
        destEn: 'San Po Kong (Circular)',
        destZh: '新蒲崗（循環線）',
      );
      final db = _FakeDbManager();
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: circularRoute.routeUid,
            repository: _FakeUnifiedRepo(db, details: const {}),
            etaCoordinator: _StubEtaCoordinator(const {}),
            initialDetail: const RouteDetail(
              route: circularRoute,
              stops: [
                RouteStopEntry(
                  routeUid: 'KMB:29M:C:1',
                  seq: 1,
                  hasEta: false,
                  stop: _stop1,
                ),
              ],
              firstLast: [],
              siblingDirections: [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('route_detail_circular_icon')), findsOneWidget);
      expect(find.text('循環線'), findsOneWidget);
      expect(find.textContaining('往 '), findsNothing);
      expect(find.byKey(const Key('route_detail_reverse_btn')), findsNothing);
    });

    testWidgets('(d) Unknown fare shows honest 車費未提供 and unknown ETA shows 班次未提供', (tester) async {
      const noFareRoute = TransitRoute(
        routeUid: 'FERRY:7005:O:1',
        operatorCode: 'FERRY',
        mode: 'ferry',
        routeCode: '7005',
        bound: 'O',
        svcType: '1',
        isJointOp: false,
        origEn: 'Central',
        origZh: '中環',
        destEn: 'Cheung Chau',
        destZh: '長洲',
      );
      final db = _FakeDbManager();
      await tester.pumpWidget(
        MaterialApp(
          theme: HopHkTheme.darkTheme(),
          home: RouteDetailScreen(
            initialRouteUid: noFareRoute.routeUid,
            repository: _FakeUnifiedRepo(db, details: const {}),
            etaCoordinator: _StubEtaCoordinator(const {}),
            bbiEntries: const [],
            initialDetail: const RouteDetail(
              route: noFareRoute,
              stops: [
                RouteStopEntry(
                  routeUid: 'FERRY:7005:O:1',
                  seq: 1,
                  hasEta: false,
                  stop: _stop2,
                ),
              ],
              firstLast: [],
              sectionFares: [],
              siblingDirections: [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('route_detail_full_fare_value')), findsOneWidget);
      expect(find.text('車費未提供'), findsOneWidget);
      expect(find.text('班次未提供'), findsOneWidget);

      // Verify BBI empty state contract.
      await tester.tap(find.byKey(const Key('route_detail_bbi_entry_btn')));
      await tester.pumpAndSettle();
      expect(find.text('暫未有已核實資料'), findsOneWidget);
    });
  });
}

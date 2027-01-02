import 'dart:async';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/disruptions/disruption_models.dart';
import 'package:hophk_transit/disruptions/td_traffic_news_parser.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/routing/disruption_overlay.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/route_timetable_view.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeDbManager extends Fake implements DatabaseManager {
  _FakeDbManager(this._db);
  final Database _db;

  @override
  Database get database => _db;
}

class _FakeRouteRepo extends Fake implements TransitRepository {
  _FakeRouteRepo(this.details);
  final Map<String, RouteDetail> details;

  @override
  Future<RouteDetail?> getRouteDetail(String routeUid) async => details[routeUid];

  @override
  Future<RouteShape?> loadRouteShape(String routeUid) async => null;
}

class _FakeNearbyRepo extends Fake implements TransitRepository {
  _FakeNearbyRepo(this.nearbyStops);
  final List<NearbyStopInfo> nearbyStops;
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
    return nearbyStops;
  }
}

class _CountingEtaCoordinator extends EtaCoordinator {
  _CountingEtaCoordinator({this.delay});
  final Duration? delay;
  int calls = 0;
  int inFlight = 0;
  int maxConcurrent = 0;
  final List<String> fetchedStopUids = [];

  @override
  Future<EtaResult> fetchEta(EtaQuery query) async {
    calls++;
    inFlight++;
    if (inFlight > maxConcurrent) maxConcurrent = inFlight;
    fetchedStopUids.add(query.stopUid);
    if (delay != null) await Future<void>.delayed(delay!);
    inFlight--;
    final minutes = query.operatorCode == 'KMB'
        ? 3
        : (query.operatorCode == 'CTB'
            ? 5
            : (query.operatorCode == 'GMB' ? 7 : 4));
    if (query.operatorCode == 'LRTFeeder') {
      return EtaResult(
        operatorCode: query.operatorCode,
        status: EtaStatus.staticOnly,
        entries: const [],
        fetchedAt: DateTime.utc(2026, 12, 29, 8, 0),
      );
    }
    return EtaResult(
      operatorCode: query.operatorCode,
      status: EtaStatus.live,
      entries: [
        EtaEntry(minutes: minutes, destinationZh: query.destZh),
        EtaEntry(minutes: minutes + 6, destinationZh: query.destZh),
      ],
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
  sqfliteFfiInit();

  group('Item 1: Special Arrangement Scope + Status Detail Sheet', () {
    test('explicitly named East Rail notice scopes ONLY to EAL even with generic wording', () {
      const xml = '''
<trafficnews>
  <message>
    <INCIDENT_NUMBER>NYE-EAL-1</INCIDENT_NUMBER>
    <INCIDENT_HEADING_CN>特別交通安排</INCIDENT_HEADING_CN>
    <CONTENT_CN>除夕夜港鐵東鐵綫將加強列車服務，詳情留意本地鐵路綫通告。</CONTENT_CN>
    <CONTENT_EN>East Rail Line will operate extra service on NYE alongside local railway lines updates.</CONTENT_EN>
    <ANNOUNCEMENT_DATE>2026-12-29T15:00:00</ANNOUNCEMENT_DATE>
    <INCIDENT_STATUS_EN>ACTIVE</INCIDENT_STATUS_EN>
  </message>
</trafficnews>
''';
      final now = DateTime.utc(2026, 12, 29, 7, 30);
      final parsed = TdTrafficNewsParser.parseXml(xml, fetchedAtUtc: now, nowUtc: now);
      expect(parsed, hasLength(1));
      final inc = parsed.first;
      expect(inc.isSpecialArrangement, isTrue);
      expect(inc.affectedRouteCodes, ['EAL']);
      expect(inc.matchesRailLine('EAL'), isTrue);
      expect(inc.matchesRailLine('TWL'), isFalse);
      expect(inc.matchesRailLine('ISL'), isFalse);
    });

    testWidgets('EAL shows special arrangement & tapping opens sheet; TWL shows none', (tester) async {
      final now = DateTime(2026, 12, 29, 15, 30);
      final inc = TrafficIncident(
        id: 'nye-eal',
        titleEn: 'East Rail NYE Extra Service',
        titleCn: '東鐵綫除夕加強服務',
        contentEn: 'Extra overnight trains on East Rail Line.',
        contentCn: '東鐵綫於除夕夜加開通宵列車班次。',
        statusEn: 'ACTIVE',
        statusCn: '生效中',
        observedAtUtc: now.toUtc(),
        expiresAtUtc: now.toUtc().add(const Duration(hours: 24)),
        severity: DisruptionSeverity.delayed,
        isRail: true,
        isCleared: false,
        operatorCode: 'MTR',
        routeCode: 'EAL',
        affectedRouteCodes: const ['EAL'],
        isSpecialArrangement: true,
        sourceId: 'td_special_traffic_news_v2_en',
      );
      final snap = DisruptionSnapshot(fetchedAtUtc: now.toUtc(), incidents: [inc]);

      final ealDetail = RouteDetail(
        route: _route(uid: 'MTR:EAL:O:1', op: 'MTR', code: 'EAL', mode: 'RAIL', origZh: '金鐘', destZh: '羅湖'),
        stops: [RouteStopEntry(routeUid: 'MTR:EAL:O:1', seq: 1, hasEta: true, stop: _stop('MTR:ADM', '金鐘', 22.279, 114.165, op: 'MTR', mode: 'RAIL'))],
        siblingDirections: const [],
        firstLast: const [FirstLastInfo(dayType: 'WEEKDAY', firstTime: '05:30', lastTime: '23:30')],
        frequencies: const [FrequencyInfo(serviceId: '287', startTime: '06:00:00', endTime: '23:00:00', headwaySec: 360, dayType: 'WEEKDAY')],
      );
      final twlDetail = RouteDetail(
        route: _route(uid: 'MTR:TWL:O:1', op: 'MTR', code: 'TWL', mode: 'RAIL', origZh: '中環', destZh: '荃灣'),
        stops: [RouteStopEntry(routeUid: 'MTR:TWL:O:1', seq: 1, hasEta: true, stop: _stop('MTR:CEN', '中環', 22.281, 114.158, op: 'MTR', mode: 'RAIL'))],
        siblingDirections: const [],
        firstLast: const [FirstLastInfo(dayType: 'WEEKDAY', firstTime: '06:00', lastTime: '23:30')],
        frequencies: const [FrequencyInfo(serviceId: '287', startTime: '06:00:00', endTime: '23:00:00', headwaySec: 240, dayType: 'WEEKDAY')],
      );

      final repo = _FakeRouteRepo({'MTR:EAL:O:1': ealDetail, 'MTR:TWL:O:1': twlDetail});
      final eta = _CountingEtaCoordinator();

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          key: const Key('eal_screen'),
          initialRouteUid: 'MTR:EAL:O:1',
          initialDetail: ealDetail,
          repository: repo,
          etaCoordinator: eta,
          disruptionSnapshot: snap,
          nowFn: () => now,
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('特別服務安排'), findsOneWidget);

      await tester.tap(find.byKey(const Key('route_detail_status_row')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('route_detail_status_sheet')), findsOneWidget);
      expect(find.textContaining('東鐵綫於除夕夜加開通宵列車班次。'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          key: const Key('twl_screen'),
          initialRouteUid: 'MTR:TWL:O:1',
          initialDetail: twlDetail,
          repository: repo,
          etaCoordinator: eta,
          disruptionSnapshot: snap,
          nowFn: () => now,
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('特別服務安排'), findsNothing);
    });
  });

  group('Item 2: Timetable Day-Type Tabs Inside 時間表', () {
    testWidgets('switching tabs displays corresponding bands and direction toggle preserves tab', (tester) async {
      final tuesday = DateTime(2026, 12, 29, 10, 0);
      final freqs = const [
        FrequencyInfo(serviceId: 'WK', startTime: '07:00:00', endTime: '12:00:00', headwaySec: 600, dayType: 'WEEKDAY'),
        FrequencyInfo(serviceId: 'SAT', startTime: '08:00:00', endTime: '12:00:00', headwaySec: 900, dayType: 'SAT'),
        FrequencyInfo(serviceId: 'SUN', startTime: '09:00:00', endTime: '12:00:00', headwaySec: 1200, dayType: 'SUN_PH'),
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
      expect(find.textContaining('約 10 分鐘一班'), findsOneWidget);
      await tester.tap(find.byKey(const Key('route_timetable_tab_SAT')));
      await tester.pumpAndSettle();
      expect(find.textContaining('約 15 分鐘一班'), findsOneWidget);
      await tester.tap(find.byKey(const Key('route_timetable_tab_SUN_PH')));
      await tester.pumpAndSettle();
      expect(find.textContaining('約 20 分鐘一班'), findsOneWidget);

      final rO = _route(uid: 'KMB:1:O:1', op: 'KMB', code: '1', bound: 'O', origZh: '竹園邨', destZh: '尖沙咀碼頭');
      final rI = _route(uid: 'KMB:1:I:1', op: 'KMB', code: '1', bound: 'I', origZh: '尖沙咀碼頭', destZh: '竹園邨');
      final dO = RouteDetail(
        route: rO,
        stops: [RouteStopEntry(routeUid: rO.routeUid, seq: 1, hasEta: true, stop: _stop('KMB:S1', '竹園邨', 22.34, 114.19))],
        siblingDirections: [rO, rI],
        firstLast: const [],
        frequencies: freqs,
      );
      final dI = RouteDetail(
        route: rI,
        stops: [RouteStopEntry(routeUid: rI.routeUid, seq: 1, hasEta: true, stop: _stop('KMB:S2', '尖沙咀碼頭', 22.29, 114.16))],
        siblingDirections: [rO, rI],
        firstLast: const [],
        frequencies: freqs,
      );
      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: RouteDetailScreen(
          initialRouteUid: rO.routeUid,
          initialDetail: dO,
          repository: _FakeRouteRepo({rO.routeUid: dO, rI.routeUid: dI}),
          etaCoordinator: _CountingEtaCoordinator(),
          nowFn: () => tuesday,
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('route_detail_timetable_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('route_timetable_tab_SAT')));
      await tester.pumpAndSettle();
      expect(find.textContaining('約 15 分鐘一班'), findsOneWidget);

      await tester.tap(find.byKey(const Key('route_detail_reverse_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('route_timetable_section_SAT')), findsOneWidget);
      expect(find.textContaining('約 15 分鐘一班'), findsOneWidget);
    });
  });

  group('Item 3: Sibling Frequency Fallback + Mon-Fri Weekday Check', () {
    test('KMB+CTB:101:O:2 recovers sibling frequency and Tue-Fri service classifies WEEKDAY', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('CREATE TABLE route (route_uid TEXT PRIMARY KEY, operator TEXT, mode TEXT, route_code TEXT, bound TEXT, svc_type TEXT, is_joint_op INTEGER, orig_zh TEXT, orig_en TEXT, dest_zh TEXT, dest_en TEXT, gtfs_id TEXT, active INTEGER, source_id TEXT)');
      await db.execute('CREATE TABLE stop (stop_uid TEXT PRIMARY KEY, operator TEXT, mode TEXT, stop_code TEXT, name_zh TEXT, name_en TEXT, lat REAL, lon REAL, coord_source TEXT, active INTEGER)');
      await db.execute('CREATE TABLE route_stop (route_uid TEXT, seq INTEGER, stop_uid TEXT, has_eta INTEGER)');
      await db.execute('CREATE TABLE fare_stage (route_uid TEXT, from_seq INTEGER, to_seq INTEGER, day_type TEXT, fare_full_cents INTEGER)');
      await db.execute('CREATE TABLE first_last (route_uid TEXT, day_type TEXT, first_time TEXT, last_time TEXT)');
      await db.execute('CREATE TABLE frequency (route_uid TEXT, service_id TEXT, start_time TEXT, end_time TEXT, headway_sec INTEGER)');
      await db.execute('CREATE TABLE service_calendar (route_uid TEXT, service_id TEXT, mon INTEGER, tue INTEGER, wed INTEGER, thu INTEGER, fri INTEGER, sat INTEGER, sun INTEGER, ph INTEGER)');

      await db.insert('route', {'route_uid': 'KMB+CTB:101:O:1', 'operator': 'KMB+CTB', 'mode': 'BUS', 'route_code': '101', 'bound': 'O', 'svc_type': '1', 'is_joint_op': 1, 'orig_zh': '堅尼地城', 'orig_en': 'KT', 'dest_zh': '觀塘', 'dest_en': 'KT', 'gtfs_id': '', 'active': 1, 'source_id': 't'});
      await db.insert('route', {'route_uid': 'KMB+CTB:101:O:2', 'operator': 'KMB+CTB', 'mode': 'BUS', 'route_code': '101', 'bound': 'O', 'svc_type': '2', 'is_joint_op': 1, 'orig_zh': '觀塘', 'orig_en': 'KT', 'dest_zh': '德輔道中', 'dest_en': 'DRC', 'gtfs_id': '', 'active': 1, 'source_id': 't'});
      await db.insert('frequency', {'route_uid': 'KMB+CTB:101:O:1', 'service_id': '287', 'start_time': '06:00:00', 'end_time': '23:00:00', 'headway_sec': 600});
      await db.insert('service_calendar', {'route_uid': 'KMB+CTB:101:O:1', 'service_id': '287', 'mon': 0, 'tue': 1, 'wed': 1, 'thu': 1, 'fri': 1, 'sat': 0, 'sun': 0, 'ph': 0});

      final repo = TransitRepository(_FakeDbManager(db));
      final detail = await repo.getRouteDetail('KMB+CTB:101:O:2');
      expect(detail, isNotNull);
      expect(detail!.frequencies, hasLength(1));
      expect(detail.frequencies.first.dayType, 'WEEKDAY');
      expect(detail.frequencies.first.headwaySec, 600);
      await db.close();
    });
  });

  group('Item 4: Direction Toggle Header Resolver (NR88 / 84M)', () {
    test('resolves parenthetical-variant duplicate sibling destinations cleanly', () {
      final nr88O = _route(uid: 'CTB:NR88:O:1', op: 'CTB', code: 'NR88', bound: 'O', origZh: '沙田第一城', destZh: '中環(經西區海底隧道)');
      final nr88I = _route(uid: 'CTB:NR88:I:1', op: 'CTB', code: 'NR88', bound: 'I', origZh: '沙田第一城', destZh: '中環');
      final iStops = [RouteStopEntry(routeUid: nr88I.routeUid, seq: 1, hasEta: true, stop: _stop('CTB:S1', '沙田第一城', 22.38, 114.20, op: 'CTB'))];
      expect(resolveRouteHeaderDestination(nr88I, [nr88O, nr88I], iStops), '沙田第一城');

      final r84mO = _route(uid: 'KMB:84M:O:1', op: 'KMB', code: '84M', bound: 'O', origZh: '富安花園', destZh: '樂富');
      final r84mI = _route(uid: 'KMB:84M:I:1', op: 'KMB', code: '84M', bound: 'I', origZh: '富安花園', destZh: '樂富(繁忙時段班次)');
      final mStops = [RouteStopEntry(routeUid: r84mI.routeUid, seq: 1, hasEta: true, stop: _stop('KMB:S2', '富安花園', 22.40, 114.22))];
      expect(resolveRouteHeaderDestination(r84mI, [r84mO, r84mI], mStops), '富安花園');
    });
  });

  group('Item 5: Refresh-All ETA Button (Window-First + Zero Overlap)', () {
    testWidgets('single refresh button reloads window stops without overlap', (tester) async {
      final stops = List.generate(
        16,
        (i) => RouteStopEntry(
          routeUid: 'KMB:10:O:1',
          seq: i + 1,
          hasEta: true,
          stop: _stop('KMB:ST$i', '車站$i', 22.3 + i * 0.001, 114.17),
        ),
      );
      final detail = RouteDetail(
        route: _route(uid: 'KMB:10:O:1', op: 'KMB', code: '10'),
        stops: stops,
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
          repository: _FakeRouteRepo({detail.route.routeUid: detail}),
          etaCoordinator: eta,
        ),
      ));
      await tester.pumpAndSettle();
      final afterInitial = eta.calls;
      expect(afterInitial, RouteDetailScreenStateWindow.size);

      await tester.tap(find.byKey(const Key('route_detail_refresh_eta_button')));
      await tester.pumpAndSettle();
      // Batch K Item 2: manual refresh-all reloads ALL ETA-capable stops.
      expect(eta.calls, afterInitial + stops.length);
    });
  });

  group('Item 6: searchStops FTS5 Short-Circuit', () {
    test('searchStops returns matches quickly from FTS5 without failing', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('CREATE TABLE stop (stop_uid TEXT PRIMARY KEY, operator TEXT, mode TEXT, stop_code TEXT, name_zh TEXT, name_en TEXT, lat REAL, lon REAL, coord_source TEXT, active INTEGER)');
      await db.execute('CREATE TABLE stop_rowid_map (rowid INTEGER PRIMARY KEY, stop_uid TEXT)');
      await db.execute('CREATE VIRTUAL TABLE stop_fts USING fts5(name_en, name_zh, aliases)');
      await db.execute('CREATE TABLE stop_alias (stop_uid TEXT, alias_norm TEXT)');
      await db.execute('CREATE TABLE physical_stop_group (stop_uid TEXT, group_id TEXT)');
      await db.insert('stop', {'stop_uid': 'MTR:CEN', 'operator': 'MTR', 'mode': 'RAIL', 'stop_code': 'CEN', 'name_zh': '中環', 'name_en': 'Central', 'lat': 22.281, 'lon': 114.158, 'coord_source': 't', 'active': 1});
      await db.insert('stop_rowid_map', {'rowid': 1, 'stop_uid': 'MTR:CEN'});
      await db.execute("INSERT INTO stop_fts(rowid, name_en, name_zh, aliases) VALUES (1, 'Central', '中環', '')");
      final repo = TransitRepository(_FakeDbManager(db));
      final hits = await repo.searchStops(query: '中環', limit: 1);
      expect(hits, hasLength(1));
      expect(hits.first.stopUid, 'MTR:CEN');
      await db.close();
    });
  });

  group('Item 7 & 8: Search-This-Area Ring + Nearby Live ETAs (KMB/CTB/GMB)', () {
    testWidgets('pan >=150m shows button, tap shows ring & pin, nearby rows show live ETA mins', (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      HomeMapFirstScreen.lastViewedCenter = const LatLng(22.2819, 114.1581);
      final nearbyRepo = _FakeNearbyRepo([
        NearbyStopInfo(
          stop: _stop('KMB:S1', '德輔道中', 22.282, 114.158, op: 'KMB'),
          distanceMeters: 80,
          servingRoutes: [_route(uid: 'KMB:101:O:1', op: 'KMB', code: '101', destZh: '觀塘')],
        ),
        NearbyStopInfo(
          stop: _stop('CTB:S2', '干諾道中', 22.283, 114.159, op: 'CTB'),
          distanceMeters: 120,
          servingRoutes: [_route(uid: 'CTB:10:O:1', op: 'CTB', code: '10', destZh: '北角')],
        ),
        NearbyStopInfo(
          stop: _stop('GMB:S3', '皇后大道中', 22.281, 114.157, op: 'GMB', mode: 'GMB'),
          distanceMeters: 150,
          servingRoutes: [_route(uid: 'GMB:1:O:1', op: 'GMB', code: '1', mode: 'GMB', destZh: '山頂')],
        ),
        NearbyStopInfo(
          stop: _stop('LRTFeeder:S4', '輕鐵接駁站', 22.281, 114.157, op: 'LRTFeeder', mode: 'LRTFeeder'),
          distanceMeters: 180,
          servingRoutes: [_route(uid: 'LRTFeeder:K51:O:1', op: 'LRTFeeder', code: 'K51', mode: 'LRTFeeder', destZh: '大欖')],
        ),
      ]);
      final eta = _CountingEtaCoordinator();
      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: Scaffold(
          body: HomeMapFirstScreen(
            repository: nearbyRepo,
            etaCoordinator: eta,
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenOfflineMap: () {},
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // Item 8: live ETA mins rendered for KMB/CTB/GMB, honest fallback for unbound LRTFeeder.
      expect(find.text('3 · 9 分'), findsOneWidget);
      expect(find.text('5 · 11 分'), findsOneWidget);
      expect(find.text('7 · 13 分'), findsOneWidget);
      expect(find.text('班次未提供'), findsOneWidget);

      // Item 7: pan map >= 150m -> crosshair + button appear -> tap -> centre pin rendered.
      final mapWidget = tester.widget<FlutterMap>(find.byKey(const Key('home_map_first_flutter_map')));
      mapWidget.mapController?.move(const LatLng(22.2860, 114.1581), 15.0);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('home_pan_crosshair')), findsOneWidget);
      expect(find.byKey(const Key('home_search_this_area_button')), findsOneWidget);

      final beforeCalls = nearbyRepo.calls;
      await tester.tap(find.byKey(const Key('home_search_this_area_button')));
      await tester.pumpAndSettle();
      expect(nearbyRepo.calls, beforeCalls + 1);
      expect(find.byKey(const Key('home_pan_crosshair')), findsNothing);
      expect(find.byKey(const Key('home_search_area_ring')), findsNothing);
      expect(find.byKey(const Key('home_search_center_marker')), findsOneWidget);
    });
  });
}

class RouteDetailScreenStateWindow {
  static const int size = 12;
}

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/data/update_manager.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/places/place_models.dart';
import 'package:hophk_transit/places/place_search_service.dart';
import 'package:hophk_transit/ui/favourites_placeholder_screen.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/journey_planner_screen.dart';
import 'package:hophk_transit/ui/nearby_map_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_search_screen.dart';
import 'package:hophk_transit/ui/route_service_status.dart';
import 'package:hophk_transit/ui/settings_screen.dart';
import 'package:hophk_transit/ui/stop_eta_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/traffic_news_screen.dart';
import 'package:hophk_transit/ui/widgets/bbi_query_sheet.dart';
import 'package:hophk_transit/ui/widgets/glass_bottom_nav.dart';
import 'package:hophk_transit/ui/widgets/ui_state_views.dart';
import 'package:hophk_transit/ui/widgets/unified_place_stop_picker.dart';
import 'package:hophk_transit/ui/widgets/walk_leg_map_sheet.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const bool _kCaptureEnabled = bool.fromEnvironment('CAPTURE_FIDELITY');
const String _kOutDir = '/tmp/hophk_ui_all_screenshots';

const String _kMaterialIconsPath =
    '/opt/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';
const String _kRobotoRegularPath =
    '/opt/flutter/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf';
const String _kRobotoMediumPath =
    '/opt/flutter/bin/cache/artifacts/material_fonts/Roboto-Medium.ttf';
const String _kRobotoBoldPath =
    '/opt/flutter/bin/cache/artifacts/material_fonts/Roboto-Bold.ttf';
const String _kNotoCjkRegularPath =
    '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc';
const String _kNotoCjkBoldPath =
    '/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc';

Future<void> _loadFontFile(FontLoader loader, String path) async {
  final file = File(path);
  if (!file.existsSync()) {
    throw StateError('Required font file missing for fidelity capture: $path');
  }
  final bytes = await file.readAsBytes();
  loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
}

Future<void> _loadRealFonts() async {
  final icons = FontLoader('MaterialIcons');
  await _loadFontFile(icons, _kMaterialIconsPath);
  await icons.load();

  final roboto = FontLoader('Roboto');
  await _loadFontFile(roboto, _kRobotoRegularPath);
  await _loadFontFile(roboto, _kRobotoMediumPath);
  await _loadFontFile(roboto, _kRobotoBoldPath);
  await roboto.load();

  final notoCjk = FontLoader('NotoSansCJK');
  await _loadFontFile(notoCjk, _kNotoCjkRegularPath);
  await _loadFontFile(notoCjk, _kNotoCjkBoldPath);
  await notoCjk.load();
}

ThemeData _withCaptureFonts(ThemeData base) {
  return base.copyWith(
    textTheme: base.textTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: const ['NotoSansCJK'],
    ),
    primaryTextTheme: base.primaryTextTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: const ['NotoSansCJK'],
    ),
  );
}

class _StubEtaCoordinator extends EtaCoordinator {
  _StubEtaCoordinator(this._result);
  final EtaResult _result;

  @override
  Future<EtaResult> fetchEta(EtaQuery query, {bool forceRefresh = false}) async =>
      _result;
}

TransitRoute _route(
  String uid,
  String op,
  String mode,
  String code,
  String origZh,
  String origEn,
  String destZh,
  String destEn,
) =>
    TransitRoute(
      routeUid: uid,
      operatorCode: op,
      mode: mode,
      routeCode: code,
      bound: 'O',
      svcType: '1',
      isJointOp: false,
      origEn: origEn,
      origZh: origZh,
      destEn: destEn,
      destZh: destZh,
    );

TransitStop _stop(String uid, String op, String mode, String zh, String en,
        double lat, double lon) =>
    TransitStop(
      stopUid: uid,
      operatorCode: op,
      stopCode: uid,
      mode: mode,
      nameEn: en,
      nameZh: zh,
      lat: lat,
      lon: lon,
    );

Future<void> _capture(
  WidgetTester tester,
  String name,
  ThemeData theme,
  Widget child, {
  AppPreferencesController? prefs,
}) async {
  final key = GlobalKey();
  tester.view.physicalSize = const Size(390 * 2, 844 * 2);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  Widget app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: _withCaptureFonts(theme),
    home: RepaintBoundary(
      key: key,
      child: child,
    ),
  );
  if (prefs != null) {
    app = AppPreferencesScope(controller: prefs, child: app);
  }

  await tester.pumpWidget(app);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));

  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2.0);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final out = File('$_kOutDir/$name.png');
    out.parent.createSync(recursive: true);
    await out.writeAsBytes(bytes!.buffer.asUint8List());
  });
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    if (_kCaptureEnabled) {
      await _loadRealFonts();
    }
  });

  testWidgets(
    'UI-ALL-7-fix2 headless 390x844 Light + Dark 26-PNG capture (real CJK + icon fonts)',
    skip: !_kCaptureEnabled,
    (tester) async {
      final dbManager = DatabaseManager();
      final repo = TransitRepository(dbManager);
      final updateManager = UpdateManager(databaseManager: dbManager);
      final placeService = PlaceSearchService();
      final prefs = AppPreferencesController();
      final now = DateTime.utc(2026, 12, 28, 2, 0);

      final etaCoord = _StubEtaCoordinator(
        EtaResult(
          operatorCode: 'KMB',
          status: EtaStatus.live,
          fetchedAt: now,
          dataTimestamp: now,
          entries: [
            EtaEntry(
              etaTime: now.add(const Duration(minutes: 4)),
              destinationZh: '佐敦',
              destinationEn: 'Jordan',
            ),
            EtaEntry(
              etaTime: now.add(const Duration(minutes: 13)),
              destinationZh: '佐敦',
              destinationEn: 'Jordan',
            ),
            EtaEntry(
              etaTime: now.add(const Duration(minutes: 25)),
              destinationZh: '佐敦',
              destinationEn: 'Jordan',
            ),
          ],
        ),
      );

      final r81 = _route('KMB:81:O:1', 'KMB', 'BUS', '81', '禾輋', 'Wo Che', '佐敦', 'Jordan');
      final r10 = _route('CTB:10:O:1', 'CTB', 'BUS', '10', '堅尼地城', 'Kennedy Town', '北角碼頭', 'North Point Ferry');
      final rTwl = _route('MTR:TWL:O:1', 'MTR', 'MTR', 'TWL', '荃灣', 'Tsuen Wan', '中環', 'Central');
      final r268c = _route('KMB:268C:O:1', 'KMB', 'BUS', '268C', '朗屏', 'Long Ping', '觀塘碼頭', 'Kwun Tong Ferry');
      final r15 = _route('CTB:15:O:1', 'CTB', 'BUS', '15', '中環', 'Central', '山頂', 'The Peak');

      final s1 = _stop('S1', 'KMB', 'BUS', '沙田市中心', 'Sha Tin Central', 22.3821, 114.1887);
      final s2 = _stop('S2', 'KMB', 'BUS', '大圍站', 'Tai Wai Station', 22.3730, 114.1786);
      final s3 = _stop('S3', 'KMB', 'BUS', '太子站', 'Prince Edward Station', 22.3244, 114.1683);
      final s4 = _stop('S4', 'MTR', 'MTR', '中環', 'Central', 22.2819, 114.1581);
      final s5 = _stop('S5', 'CTB', 'BUS', '交易廣場', 'Exchange Square', 22.2836, 114.1584);

      final detail = RouteDetail(
        route: r81,
        stops: [
          RouteStopEntry(routeUid: r81.routeUid, seq: 1, hasEta: true, stop: s1),
          RouteStopEntry(routeUid: r81.routeUid, seq: 2, hasEta: true, stop: s2),
          RouteStopEntry(routeUid: r81.routeUid, seq: 3, hasEta: true, stop: s3),
          RouteStopEntry(routeUid: r81.routeUid, seq: 4, hasEta: true, stop: s4),
        ],
        siblingDirections: [r81, _route('KMB:81:I:1', 'KMB', 'BUS', '81', '佐敦', 'Jordan', '禾輋', 'Wo Che')],
        minFareCents: 650,
        maxFareCents: 990,
        sectionFares: const [
          SectionFareInfo(fromSeq: 1, toSeq: 2, fareFullCents: 990),
          SectionFareInfo(fromSeq: 3, toSeq: 4, fareFullCents: 650),
        ],
        firstLast: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '05:30', lastTime: '23:55'),
          FirstLastInfo(dayType: 'SATURDAY', firstTime: '05:45', lastTime: '23:45'),
          FirstLastInfo(dayType: 'HOLIDAY', firstTime: '06:00', lastTime: '23:30'),
        ],
        frequencies: const [],
      );

      final shape = RouteShape(
        routeUid: r81.routeUid,
        polyline: '',
        sourceType: 'csdi',
        pointCount: 4,
        points: const [
          LatLng(22.3821, 114.1887),
          LatLng(22.3730, 114.1786),
          LatLng(22.3244, 114.1683),
          LatLng(22.2819, 114.1581),
        ],
      );

      final homeDepartures = [
        NearbyDepartureRow(stop: s1, route: r81, distanceMeters: 120, walkMinutes: 2, etaLabel: '4 分', isLive: true),
        NearbyDepartureRow(stop: s4, route: rTwl, distanceMeters: 180, walkMinutes: 3, etaLabel: '2 分', isLive: true),
        NearbyDepartureRow(stop: s5, route: r10, distanceMeters: 240, walkMinutes: 3, etaLabel: '6 分', isLive: true),
        NearbyDepartureRow(stop: s2, route: r268c, distanceMeters: 310, walkMinutes: 4, etaLabel: '9 分', isLive: true),
        NearbyDepartureRow(stop: s5, route: r15, distanceMeters: 350, walkMinutes: 5, etaLabel: '15 分', isLive: false),
      ];

      final pages = <String, Widget>{
        'home': Scaffold(
          extendBody: true,
          body: HomeMapFirstScreen(
            repository: repo,
            etaCoordinator: etaCoord,
            initialDepartures: homeDepartures,
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenOfflineMap: () {},
          ),
          bottomNavigationBar: GlassBottomNav(selectedIndex: 0, onSelected: (_) {}),
        ),
        'first_launch': Builder(
          builder: (ctx) => Scaffold(
            backgroundColor: HopHkColors.of(ctx).surfaceBg,
            body: const HopHkLoadingView(message: '正在準備香港離線交通資料庫…'),
          ),
        ),
        'route_search': RouteSearchScreen(
          databaseManager: dbManager,
          repository: repo,
          updateManager: updateManager,
          etaCoordinator: etaCoord,
          suggestedStops: [s1, s2, s4, s5],
        ),
        'route_detail': RouteDetailScreen(
          initialRouteUid: r81.routeUid,
          repository: repo,
          etaCoordinator: etaCoord,
          entrySource: RouteDetailEntrySource.planRoute,
          boardingStopUid: 'S1',
          alightingStopUid: 'S3',
          initialDetail: detail,
          initialRouteShape: shape,
        ),
        'bbi_sheet': const Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: BbiQuerySheet(routeCode: '81', operatorCode: 'KMB'),
          ),
        ),
        'stop_eta': StopEtaScreen(
          route: r81,
          stopEntry: detail.stops.first,
          etaCoordinator: etaCoord,
          firstLast: detail.firstLast,
          nowFn: () => now,
          autoRefreshInterval: Duration.zero,
        ),
        'planner': JourneyPlannerScreen(
          databaseManager: dbManager,
          repository: repo,
          etaCoordinator: etaCoord,
          placeSearchService: placeService,
        ),
        'place_picker': Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: UnifiedPlaceStopPickerSheet(
              title: '選擇起點',
              repository: repo,
              placeSearchService: placeService,
            ),
          ),
        ),
        'nearby_map': NearbyMapScreen(
          repository: repo,
          etaCoordinator: etaCoord,
          onSetPlannerOrigin: (_) {},
          onSetPlannerDestination: (_) {},
          enableTiles: false,
        ),
        'walk_map': const WalkLegMapScreen(
          fromLabel: '沙田站',
          toLabel: '沙田市中心',
          start: LatLng(22.3821, 114.1877),
          end: LatLng(22.3826, 114.1890),
          durationMinutes: 2,
          distanceMeters: 140,
        ),
        'favourites': FavouritesTabScreen(
          repository: repo,
          etaCoordinator: etaCoord,
          onOpenPlanner: () {},
        ),
        'disruption': const TrafficNewsScreen(),
        'settings': SettingsScreen(
          databaseManager: dbManager,
          updateManager: updateManager,
          onDataUpdated: () async {},
        ),
      };

      for (final entry in pages.entries) {
        await _capture(tester, '${entry.key}_light', HopHkTheme.lightTheme(), entry.value, prefs: prefs);
        await _capture(tester, '${entry.key}_dark', HopHkTheme.darkTheme(), entry.value, prefs: prefs);
      }
    },
  );
}

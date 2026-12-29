import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/eta/eta_models.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/ui/favourites_placeholder_screen.dart';
import 'package:hophk_transit/ui/home_map_first_screen.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_service_status.dart';
import 'package:hophk_transit/ui/stop_eta_screen.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/traffic_news_screen.dart';
import 'package:hophk_transit/ui/widgets/bbi_query_sheet.dart';
import 'package:hophk_transit/ui/widgets/glass_bottom_nav.dart';
import 'package:hophk_transit/ui/widgets/itinerary_card.dart';
import 'package:hophk_transit/ui/widgets/ui_state_views.dart';
import 'package:hophk_transit/ui/widgets/walk_leg_map_sheet.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const bool _kCaptureEnabled = bool.fromEnvironment('CAPTURE_FIDELITY');
const String _kOutDir = '/tmp/hophk_ui_all_screenshots';

class _StubEtaCoordinator extends EtaCoordinator {
  _StubEtaCoordinator(this._result);
  final EtaResult _result;

  @override
  Future<EtaResult> fetchEta(EtaQuery query, {bool forceRefresh = false}) async =>
      _result;
}

TransitRoute _sampleRoute() => const TransitRoute(
      routeUid: 'KMB:81:O:1',
      operatorCode: 'KMB',
      mode: 'BUS',
      routeCode: '81',
      bound: 'O',
      svcType: '1',
      isJointOp: false,
      origEn: 'Wo Che',
      origZh: '禾輋',
      destEn: 'Jordan',
      destZh: '佐敦',
    );

TransitStop _stop(String uid, String zh, String en, double lat, double lon) =>
    TransitStop(
      stopUid: uid,
      operatorCode: 'KMB',
      stopCode: uid,
      mode: 'BUS',
      nameEn: en,
      nameZh: zh,
      lat: lat,
      lon: lon,
    );

Future<void> _capture(
  WidgetTester tester,
  String name,
  ThemeData theme,
  Widget child,
) async {
  final key = GlobalKey();
  tester.view.physicalSize = const Size(390 * 2, 844 * 2);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      home: RepaintBoundary(
        key: key,
        child: child,
      ),
    ),
  );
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
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets(
    'UI-ALL-7-fix1 headless 390x844 Light + Dark screenshot capture',
    skip: !_kCaptureEnabled,
    (tester) async {
      final repo = TransitRepository(DatabaseManager());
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
          ],
        ),
      );
      final s1 = _stop('S1', '沙田市中心', 'Sha Tin Central', 22.3821, 114.1887);
      final s2 = _stop('S2', '大圍站', 'Tai Wai Station', 22.3730, 114.1786);
      final s3 = _stop('S3', '太子站', 'Prince Edward Station', 22.3244, 114.1683);
      final detail = RouteDetail(
        route: _sampleRoute(),
        stops: [
          RouteStopEntry(routeUid: 'KMB:81:O:1', seq: 1, hasEta: true, stop: s1),
          RouteStopEntry(routeUid: 'KMB:81:O:1', seq: 2, hasEta: true, stop: s2),
          RouteStopEntry(routeUid: 'KMB:81:O:1', seq: 3, hasEta: true, stop: s3),
        ],
        siblingDirections: [_sampleRoute()],
        minFareCents: 650,
        maxFareCents: 990,
        sectionFares: const [
          SectionFareInfo(fromSeq: 1, toSeq: 2, fareFullCents: 990),
          SectionFareInfo(fromSeq: 3, toSeq: 3, fareFullCents: 650),
        ],
        firstLast: const [
          FirstLastInfo(dayType: 'WEEKDAY', firstTime: '05:30', lastTime: '23:55'),
        ],
        frequencies: const [],
      );
      final shape = RouteShape(
        routeUid: 'KMB:81:O:1',
        polyline: '',
        sourceType: 'csdi',
        pointCount: 3,
        points: const [
          LatLng(22.3821, 114.1887),
          LatLng(22.3730, 114.1786),
          LatLng(22.3244, 114.1683),
        ],
      );

      final pages = <String, Widget>{
        'home': Scaffold(
          extendBody: true,
          body: HomeMapFirstScreen(
            repository: repo,
            etaCoordinator: etaCoord,
            initialDepartures: [
              NearbyDepartureRow(
                stop: s1,
                route: _sampleRoute(),
                distanceMeters: 150,
                walkMinutes: 2,
                etaLabel: '4 分',
                isLive: true,
              ),
              NearbyDepartureRow(
                stop: s2,
                route: _sampleRoute(),
                distanceMeters: 320,
                walkMinutes: 4,
                etaLabel: '13 分',
                isLive: true,
              ),
            ],
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenOfflineMap: () {},
          ),
          bottomNavigationBar: GlassBottomNav(
            selectedIndex: 0,
            onSelected: (_) {},
          ),
        ),
        'first_launch': Builder(
          builder: (ctx) => Scaffold(
            backgroundColor: HopHkColors.of(ctx).surfaceBg,
            body: const HopHkLoadingView(message: '正在準備香港離線交通資料庫…'),
          ),
        ),
        'route_detail': RouteDetailScreen(
          initialRouteUid: 'KMB:81:O:1',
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
          route: _sampleRoute(),
          stopEntry: detail.stops.first,
          etaCoordinator: etaCoord,
          firstLast: detail.firstLast,
          nowFn: () => now,
          autoRefreshInterval: Duration.zero,
        ),
        'planner_card': Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: ItineraryCard(
              totalMinutes: 28,
              arrivalClockLabel: '10:28',
              fareLabel: '\$9.9',
              statusTone: ServiceStatusTone.normal,
              countdownLabel: '4 分鐘',
              boardingStopName: '沙田市中心',
              transferCount: 0,
              expanded: false,
              onToggleExpanded: () {},
              segments: const [
                ItineraryBarSegment(
                  durationSec: 1680,
                  label: '81',
                  color: Color(0xFFDC2626),
                ),
              ],
              timelineLegs: const [],
            ),
          ),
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
      };

      for (final entry in pages.entries) {
        await _capture(tester, '${entry.key}_light', HopHkTheme.lightTheme(), entry.value);
        await _capture(tester, '${entry.key}_dark', HopHkTheme.darkTheme(), entry.value);
      }
    },
  );
}

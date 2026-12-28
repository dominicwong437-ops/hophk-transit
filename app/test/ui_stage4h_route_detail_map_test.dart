import 'dart:io';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/app_preferences.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:hophk_transit/eta/eta_coordinator.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/ui/route_detail_screen.dart';
import 'package:hophk_transit/ui/route_service_status.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  RouteDetail buildSampleDetail() {
    const route = TransitRoute(
      routeUid: 'CTB:10:O:1',
      operatorCode: 'CTB',
      mode: 'bus',
      routeCode: '10',
      bound: 'O',
      svcType: '1',
      origEn: 'Kennedy Town',
      origZh: '堅尼地城',
      destEn: 'North Point Ferry Pier',
      destZh: '北角碼頭',
      gtfsId: '1000',
      isJointOp: false,
    );
    const stops = [
      RouteStopEntry(
        routeUid: 'CTB:10:O:1',
        seq: 1,
        hasEta: true,
        stop: TransitStop(
          stopUid: 'CTB:S1',
          operatorCode: 'CTB',
          mode: 'bus',
          stopCode: '001',
          nameZh: '堅尼地城',
          nameEn: 'Kennedy Town',
          lat: 22.2819,
          lon: 114.1286,
        ),
      ),
      RouteStopEntry(
        routeUid: 'CTB:10:O:1',
        seq: 2,
        hasEta: true,
        stop: TransitStop(
          stopUid: 'CTB:S2',
          operatorCode: 'CTB',
          mode: 'bus',
          stopCode: '002',
          nameZh: '上環街市',
          nameEn: 'Sheung Wan Market',
          lat: 22.2869,
          lon: 114.1499,
        ),
      ),
      RouteStopEntry(
        routeUid: 'CTB:10:O:1',
        seq: 3,
        hasEta: true,
        stop: TransitStop(
          stopUid: 'CTB:S3',
          operatorCode: 'CTB',
          mode: 'bus',
          stopCode: '003',
          nameZh: '銅鑼灣',
          nameEn: 'Causeway Bay',
          lat: 22.2804,
          lon: 114.1846,
        ),
      ),
    ];
    return const RouteDetail(
      route: route,
      stops: stops,
      siblingDirections: [route],
      minFareCents: 490,
      maxFareCents: 490,
      firstLast: [
        FirstLastInfo(
          dayType: 'WEEKDAY',
          firstTime: '06:00:00',
          lastTime: '23:50:00',
        ),
      ],
      frequencies: [
        FrequencyInfo(
          serviceId: 'W',
          startTime: '06:00:00',
          endTime: '23:50:00',
          headwaySec: 600,
        ),
      ],
    );
  }

  const shape = RouteShape(
    routeUid: 'CTB:10:O:1',
    polyline: 'dummy',
    points: [
      LatLng(22.2819, 114.1286),
      LatLng(22.2869, 114.1499),
      LatLng(22.2804, 114.1846),
    ],
    sourceType: 'csdi',
    pointCount: 3,
  );

  testWidgets(
      'UI-S4h: bidirectional stop selection, casing polyline, map controls, and quick actions',
      (tester) async {
    final tmpDir = Directory.systemTemp.createTempSync('hophk_s4h_test_');
    addTearDown(() => tmpDir.deleteSync(recursive: true));

    final prefs = AppPreferencesController(
      supportDirProvider: () async => tmpDir,
    );
    TransitStop? chosenOrigin;
    TransitStop? chosenDest;

    await tester.pumpWidget(
      AppPreferencesScope(
        controller: prefs,
        child: MaterialApp(
          theme: HopHkTheme.lightTheme(),
          home: RouteDetailScreen(
            initialRouteUid: 'CTB:10:O:1',
            repository: TransitRepository(DatabaseManager()),
            etaCoordinator: EtaCoordinator(),
            entrySource: RouteDetailEntrySource.searchRoute,
            initialDetail: buildSampleDetail(),
            initialRouteShape: shape,
            onSetPlannerOrigin: (s) => chosenOrigin = s,
            onSetPlannerDestination: (s) => chosenDest = s,
          ),
        ),
      ),
    );
    await tester.pump();

    // Locked UI rules: no share icon, slim 全程車費 bar, zero online TileLayer
    expect(find.byIcon(Icons.share), findsNothing);
    expect(find.byIcon(Icons.share_outlined), findsNothing);
    expect(find.byKey(const Key('route_detail_full_fare_bar')), findsOneWidget);
    expect(find.byType(TileLayer), findsNothing);

    // CSDI dark casing + Citybus yellow solid polyline
    final polyLayer = tester.widget<PolylineLayer>(
      find.byKey(const Key('route_shape_polyline_layer')),
    );
    expect(polyLayer.polylines.length, 2);
    expect(polyLayer.polylines[0].color, const Color(0xFF1E293B));
    expect(polyLayer.polylines[1].color, HopHkTheme.operatorColor('CTB'));

    // Numbered stop markers & floating controls exist
    expect(find.byKey(const Key('route_map_stop_marker_1')), findsOneWidget);
    expect(find.byKey(const Key('route_map_stop_marker_2')), findsOneWidget);
    expect(find.byKey(const Key('route_map_stop_marker_3')), findsOneWidget);
    expect(find.byKey(const Key('route_map_compass_btn')), findsOneWidget);
    expect(find.byKey(const Key('route_map_locate_btn')), findsOneWidget);
    expect(find.byKey(const Key('route_map_zoom_in_btn')), findsOneWidget);
    expect(find.byKey(const Key('route_map_zoom_out_btn')), findsOneWidget);
    expect(find.byKey(const Key('route_map_fit_bounds_btn')), findsOneWidget);

    // Initially no quick action row expanded
    expect(find.byKey(const Key('route_detail_quick_actions_2')), findsNothing);

    // Tap map marker 2 -> selects & expands stop row 2 with 3 quick actions
    await tester.tap(find.byKey(const Key('route_map_stop_marker_2')));
    await tester.pump();
    expect(find.byKey(const Key('route_detail_quick_actions_2')), findsOneWidget);
    expect(find.byKey(const Key('route_detail_set_origin_2')), findsOneWidget);
    expect(find.byKey(const Key('route_detail_set_dest_2')), findsOneWidget);
    expect(find.byKey(const Key('route_detail_fav_stop_2')), findsOneWidget);
    expect(find.text('設為起點'), findsOneWidget);
    expect(find.text('設為目的地'), findsOneWidget);
    expect(find.text('收藏車站'), findsOneWidget);

    // Trigger quick actions on stop 2
    await tester.tap(find.byKey(const Key('route_detail_set_origin_2')));
    await tester.pump();
    expect(chosenOrigin?.stopUid, 'CTB:S2');

    await tester.tap(find.byKey(const Key('route_detail_set_dest_2')));
    await tester.pump();
    expect(chosenDest?.stopUid, 'CTB:S2');

    expect(prefs.isFavouriteStop('CTB:S2'), isFalse);
    await tester.tap(find.byKey(const Key('route_detail_fav_stop_2')));
    await tester.pump();
    expect(prefs.isFavouriteStop('CTB:S2'), isTrue);

    // Tap stop row 3 -> shifts selection to stop 3 and enlarges marker 3 on map
    await tester.ensureVisible(find.byKey(const Key('route_detail_stop_row_3')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('route_detail_stop_row_3')));
    await tester.pump();
    expect(find.byKey(const Key('route_detail_quick_actions_2')), findsNothing);
    expect(find.byKey(const Key('route_detail_quick_actions_3')), findsOneWidget);

    final markers = tester
        .widget<MarkerLayer>(find.byKey(const Key('route_shape_marker_layer')))
        .markers;
    expect(markers[1].width, 22.0);
    expect(markers[2].width, 30.0);
  });
}

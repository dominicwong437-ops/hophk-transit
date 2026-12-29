import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/map/stop_dot_declutter.dart';
import 'package:hophk_transit/ui/theme/hophk_theme.dart';
import 'package:hophk_transit/ui/widgets/route_shape_map_card.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

RouteStopEntry _stopEntry(int seq, double lat, double lon) => RouteStopEntry(
      routeUid: 'CTB:10:O:1',
      seq: seq,
      hasEta: true,
      stop: TransitStop(
        stopUid: 'CTB:S$seq',
        operatorCode: 'CTB',
        mode: 'BUS',
        stopCode: 'S$seq',
        nameZh: '車站 $seq',
        nameEn: 'Stop $seq',
        lat: lat,
        lon: lon,
      ),
    );

void main() {
  group('Batch L Item 1: Zoom-Dependent Stop-Dot Declutter', () {
    test('declutterRouteStopMarkers hides overlaps at low zoom and keeps priority stops', () {
      final stops = <RouteStopEntry>[
        for (var i = 1; i <= 25; i++)
          _stopEntry(i, 22.2800 + i * 0.0012, 114.1300 + i * 0.0020),
      ];

      final lowZoom = declutterRouteStopMarkers(
        stops,
        zoom: 12.0,
        selectedStopSeq: 10,
        boardingStopUid: 'CTB:S11',
        alightingStopUid: 'CTB:S12',
      );
      // Must prevent illegible overlap at low zoom.
      expect(lowZoom.length, lessThan(stops.length));
      // Priority invariants: terminals, selected, boarding, alighting.
      final seqs = lowZoom.map((e) => e.seq).toSet();
      expect(seqs, containsAll([1, 10, 11, 12, 25]));

      // Zoomed in >= 14.5: ALL stops rendered cleanly.
      final highZoom = declutterRouteStopMarkers(
        stops,
        zoom: 15.0,
        selectedStopSeq: 10,
        boardingStopUid: 'CTB:S11',
        alightingStopUid: 'CTB:S12',
      );
      expect(highZoom.length, stops.length);
    });

    test('declutterHomeStopDots hides overlaps at low zoom and shows all when zoomed in', () {
      final stops = <TransitStop>[
        for (var i = 1; i <= 15; i++)
          TransitStop(
            stopUid: 'KMB:H$i',
            operatorCode: 'KMB',
            mode: 'BUS',
            stopCode: 'H$i',
            nameZh: '站 $i',
            nameEn: 'Stop $i',
            lat: 22.3000 + i * 0.0004,
            lon: 114.1700 + i * 0.0004,
          ),
      ];

      final low = declutterHomeStopDots(stops, zoom: 12.0);
      expect(low.length, lessThan(stops.length));
      expect(low, isNotEmpty);

      final high = declutterHomeStopDots(stops, zoom: 15.0);
      expect(high.length, stops.length);
    });

    testWidgets('RouteShapeMapCard declutters dense route while keeping selected/boarding/terminals',
        (tester) async {
      final stops = <RouteStopEntry>[
        for (var i = 1; i <= 20; i++)
          _stopEntry(i, 22.2800 + i * 0.0020, 114.1200 + i * 0.0040),
      ];
      final shape = RouteShape(
        routeUid: 'CTB:10:O:1',
        polyline: '',
        sourceType: 'csdi',
        pointCount: stops.length,
        points: [for (final s in stops) LatLng(s.stop.lat, s.stop.lon)],
        lengthM: 12000,
      );

      await tester.pumpWidget(MaterialApp(
        theme: HopHkTheme.lightTheme(),
        home: Scaffold(
          body: SizedBox(
            width: 390,
            child: RouteShapeMapCard(
              shape: shape,
              stops: stops,
              selectedStopSeq: 8,
              boardingStopUid: 'CTB:S9',
              height: 220,
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // Count rendered stop markers (route_map_stop_marker_<seq>).
      var rendered = 0;
      for (var i = 1; i <= 20; i++) {
        if (find.byKey(Key('route_map_stop_marker_$i')).evaluate().isNotEmpty) {
          rendered++;
        }
      }
      expect(rendered, lessThan(20));
      expect(find.byKey(const Key('route_map_stop_marker_1')), findsOneWidget);
      expect(find.byKey(const Key('route_map_stop_marker_8')), findsOneWidget);
      expect(find.byKey(const Key('route_map_stop_marker_9')), findsOneWidget);
      expect(find.byKey(const Key('route_map_stop_marker_20')), findsOneWidget);
    });
  });
}

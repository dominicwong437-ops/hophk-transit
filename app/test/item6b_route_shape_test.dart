import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/models.dart';
import 'package:hophk_transit/map/route_shape.dart';
import 'package:hophk_transit/ui/widgets/route_shape_map_card.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Item 6b — decodePolyline5 & RouteShape loader', () {
    test('decodes exact AEL:AEL:I:1 and CTB:10:I:1 strings from route_shape_seed.json', () {
      const aelEncoded = 'mwfgC{imvT|d@lb@ciGwf`@zmIyuIf}B`U';
      final aelPts = decodePolyline5(aelEncoded);
      expect(aelPts.length, 5);
      // HK bounds sanity
      for (final p in aelPts) {
        expect(p.latitude, inInclusiveRange(22.14, 22.58));
        expect(p.longitude, inInclusiveRange(113.82, 114.45));
      }

      const ctbEncoded =
          r'_dagCo_`xT[kEnBYrBjPnEo@fEp]`D|DrJpHlKH`J|@lHpCnOrWz@tDWfCtBj@zELvBlB?nAwBxFHrAxFtOhGtEz@bBaAlJrChN@hG{@~EaSj_@{AhOqGdPe@\aDy@c@RuE~XgRlNqFhLoAnJuB_@[ZuCbQAtAlBrC_A~g@|Ff\cCdRt@xAdJnEfJxLxB|SvBE|AnO}Ah@n@|Cn@QUcA';
      final ctbPts = decodePolyline5(ctbEncoded);
      expect(ctbPts.length, 55);
      for (final p in ctbPts) {
        expect(p.latitude, inInclusiveRange(22.14, 22.58));
        expect(p.longitude, inInclusiveRange(113.82, 114.45));
      }
    });

    test('v3-LKG absent route_shape table returns null without throwing', () async {
      final db = await openDatabase(
        inMemoryDatabasePath,
        version: 1,
        onCreate: (db, _) async {
          await db.execute('CREATE TABLE route (route_uid TEXT PRIMARY KEY);');
        },
      );
      addTearDown(db.close);

      final shape = await loadRouteShape(db, 'KMB:1:O:1');
      expect(shape, isNull);

      final fallback = resolveRouteShapeOrFallback(
        loaded: shape,
        routeUid: 'KMB:1:O:1',
        stopPoints: const [LatLng(22.30, 114.17), LatLng(22.31, 114.18)],
      );
      expect(fallback, isNotNull);
      expect(fallback!.isSchematic, isTrue);
      expect(fallback.sourceType, 'schematic');
      expect(fallback.points.length, 2);
    });

    test('loads csdi and schematic rows accurately from route_shape table', () async {
      final db = await openDatabase(
        inMemoryDatabasePath,
        version: 1,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE route_shape (
              route_uid TEXT PRIMARY KEY,
              polyline TEXT NOT NULL,
              source_type TEXT NOT NULL CHECK (source_type IN ('csdi', 'schematic')),
              point_count INT NOT NULL CHECK (point_count >= 2),
              length_m REAL
            );
          ''');
        },
      );
      addTearDown(db.close);

      const aelEncoded = 'mwfgC{imvT|d@lb@ciGwf`@zmIyuIf}B`U';
      await db.insert('route_shape', {
        'route_uid': 'KMB:1:O:1',
        'polyline': aelEncoded,
        'source_type': 'csdi',
        'point_count': 5,
        'length_m': 10200.5,
      });
      await db.insert('route_shape', {
        'route_uid': 'MTR:ISL:O:1',
        'polyline': aelEncoded,
        'source_type': 'schematic',
        'point_count': 5,
        'length_m': 16000.0,
      });

      final csdi = await loadRouteShape(db, 'KMB:1:O:1');
      expect(csdi, isNotNull);
      expect(csdi!.isCsdi, isTrue);
      expect(csdi.isSchematic, isFalse);
      expect(csdi.pointCount, 5);
      expect(csdi.points.length, 5);
      expect(csdi.lengthM, 10200.5);

      final schematic = await loadRouteShape(db, 'MTR:ISL:O:1');
      expect(schematic, isNotNull);
      expect(schematic!.isSchematic, isTrue);
      expect(schematic.isCsdi, isFalse);

      final missing = await loadRouteShape(db, 'NO:SUCH:ROUTE:1');
      expect(missing, isNull);
    });
  });

  group('Item 6b — RouteShapeMapCard widget tests', () {
    const pts = [
      LatLng(22.28191, 114.15813),
      LatLng(22.29500, 114.17000),
      LatLng(22.31000, 114.18000),
    ];

    testWidgets(
        'csdi renders dark casing + solid operator polyline without schematic badge and shows attribution',
        (tester) async {
      const shape = RouteShape(
        routeUid: 'CTB:10:O:1',
        polyline: 'dummy',
        points: pts,
        sourceType: 'csdi',
        pointCount: 3,
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: RouteShapeMapCard(
              shape: shape,
              lineColor: Color(0xFFF59E0B),
            ),
          ),
        ),
      );
      await tester.pump();

      final layer = tester.widget<PolylineLayer>(
        find.byKey(const Key('route_shape_polyline_layer')),
      );
      expect(layer.polylines.length, 2);
      // Casing underneath
      expect(layer.polylines[0].color, const Color(0xFF1E293B));
      expect(layer.polylines[0].strokeWidth, 7.0);
      expect(layer.polylines[0].pattern, const StrokePattern.solid());
      // Main operator-colored polyline on top
      expect(layer.polylines[1].color, const Color(0xFFF59E0B));
      expect(layer.polylines[1].strokeWidth, 4.5);
      expect(layer.polylines[1].pattern, const StrokePattern.solid());

      expect(find.byType(TileLayer), findsNothing);
      expect(find.byKey(const Key('route_shape_schematic_badge')), findsNothing);
      expect(find.textContaining('Schematic'), findsNothing);
      expect(find.text(kRouteShapeAttribution), findsOneWidget);
    });

    testWidgets('schematic renders dashed polyline with schematic badge and attribution',
        (tester) async {
      const shape = RouteShape(
        routeUid: 'MTR:ISL:O:1',
        polyline: 'dummy',
        points: pts,
        sourceType: 'schematic',
        pointCount: 3,
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: RouteShapeMapCard(shape: shape)),
        ),
      );
      await tester.pump();

      final layer = tester.widget<PolylineLayer>(
        find.byKey(const Key('route_shape_polyline_layer')),
      );
      expect(layer.polylines.length, 1);
      expect(
        layer.polylines.first.pattern,
        isNot(equals(const StrokePattern.solid())),
      );
      expect(find.byType(TileLayer), findsNothing);
      expect(find.byKey(const Key('route_shape_schematic_badge')), findsOneWidget);
      expect(find.textContaining(kRouteShapeSchematicBadgeZh), findsOneWidget);
      expect(find.textContaining(kRouteShapeSchematicBadgeEn), findsOneWidget);
      expect(find.text(kRouteShapeAttribution), findsOneWidget);
    });

    testWidgets(
        'renders numbered stop markers, selection highlight, tap callback, and right-side map controls',
        (tester) async {
      const shape = RouteShape(
        routeUid: 'KMB:1:O:1',
        polyline: 'dummy',
        points: pts,
        sourceType: 'csdi',
        pointCount: 3,
      );
      final stops = [
        RouteStopEntry(
          routeUid: 'KMB:1:O:1',
          seq: 1,
          hasEta: true,
          stop: const TransitStop(
            stopUid: 'KMB:S1',
            operatorCode: 'KMB',
            stopCode: 'S1',
            nameEn: 'Central',
            nameZh: '中環',
            lat: 22.28191,
            lon: 114.15813,
            mode: 'BUS',
          ),
        ),
        RouteStopEntry(
          routeUid: 'KMB:1:O:1',
          seq: 2,
          hasEta: true,
          stop: const TransitStop(
            stopUid: 'KMB:S2',
            operatorCode: 'KMB',
            stopCode: 'S2',
            nameEn: 'Tsim Sha Tsui',
            nameZh: '尖沙咀',
            lat: 22.29500,
            lon: 114.17000,
            mode: 'BUS',
          ),
        ),
      ];
      int? tappedSeq;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RouteShapeMapCard(
              shape: shape,
              stops: stops,
              selectedStopSeq: 2,
              onStopSelected: (seq) => tappedSeq = seq,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('route_map_stop_marker_1')), findsOneWidget);
      expect(find.byKey(const Key('route_map_stop_marker_2')), findsOneWidget);
      expect(find.byKey(const Key('route_map_compass_btn')), findsOneWidget);
      expect(find.byKey(const Key('route_map_locate_btn')), findsOneWidget);
      expect(find.byKey(const Key('route_map_zoom_in_btn')), findsOneWidget);
      expect(find.byKey(const Key('route_map_zoom_out_btn')), findsOneWidget);
      expect(find.byKey(const Key('route_map_fit_bounds_btn')), findsOneWidget);
      expect(find.byType(TileLayer), findsNothing);

      // Selected marker (2) is larger than unselected (1)
      final markerLayer = tester.widget<MarkerLayer>(
        find.byKey(const Key('route_shape_marker_layer')),
      );
      expect(markerLayer.markers[0].width, 22.0);
      expect(markerLayer.markers[1].width, 30.0);

      await tester.tap(find.byKey(const Key('route_map_stop_marker_1')));
      await tester.pump();
      expect(tappedSeq, 1);
    });
  });
}

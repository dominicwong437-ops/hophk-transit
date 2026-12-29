import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/map/route_shape.dart';

void main() {
  const samplePolyline = '_p~iF~ps|U_ulLnnqC';

  group('RouteShape.fromRow forward compatibility', () {
    test('parses csdi, waypoints, and schematic explicitly', () {
      final csdi = RouteShape.fromRow({
        'route_uid': 'KMB:1A:O:1',
        'polyline': samplePolyline,
        'source_type': 'csdi',
        'point_count': 2,
        'length_m': 1234.5,
      });
      expect(csdi.isCsdi, isTrue);
      expect(csdi.isWaypoints, isFalse);
      expect(csdi.isSchematic, isFalse);
      expect(csdi.points.length, 2);

      final wp = RouteShape.fromRow({
        'route_uid': 'MTR:TWL:O:1',
        'polyline': samplePolyline,
        'source_type': 'waypoints',
        'point_count': 2,
      });
      expect(wp.isWaypoints, isTrue);
      expect(wp.isCsdi, isFalse);
      expect(wp.isSchematic, isFalse);
      expect(wp.points.length, 2);

      final sch = RouteShape.fromRow({
        'route_uid': 'FERRY:7005:O:1',
        'polyline': samplePolyline,
        'source_type': 'schematic',
        'point_count': 2,
      });
      expect(sch.isSchematic, isTrue);
      expect(sch.isCsdi, isFalse);
      expect(sch.isWaypoints, isFalse);
      expect(sch.points.length, 2);
    });

    test('unknown future source_type falls back to schematic without throwing', () {
      final future = RouteShape.fromRow({
        'route_uid': 'MTR:ISL:O:1',
        'polyline': samplePolyline,
        'source_type': 'future_x',
        'point_count': 2,
      });
      expect(future.sourceType, 'schematic');
      expect(future.isSchematic, isTrue);
      expect(future.isCsdi, isFalse);
      expect(future.isWaypoints, isFalse);
      expect(future.points.length, 2);

      final nullType = RouteShape.fromRow({
        'route_uid': 'MTR:ISL:I:1',
        'polyline': samplePolyline,
        'source_type': null,
        'point_count': 2,
      });
      expect(nullType.sourceType, 'schematic');
      expect(nullType.isSchematic, isTrue);
    });
  });
}

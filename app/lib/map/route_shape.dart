// Route shape model, Google Encoded Polyline 5dp decoder, and v3-LKG safe loader.
//
// Attribution: Route geometry: Government of HKSAR / CSDI Portal / Transport Department
// Licence: CSDI Terms and Conditions of Use, cl. 3 (Tier A).
// - source_type == 'csdi': road-snapped geometry fetched directly from CSDI.
// - source_type == 'schematic': ordered station-to-station fallback polyline.
// - ZERO GPL code/geometry (never hkbus/route-waypoints).

import 'package:latlong2/latlong.dart';
import 'package:sqflite/sqflite.dart';

const String kRouteShapeAttribution =
    'Route geometry: Government of HKSAR / CSDI Portal / Transport Department';
const String kWaypointsAttributionZh =
    '部分鐵路及渡輪路線幾何：hkbus/route-waypoints（GPL-2.0）';
const String kOsmRouteShapeAttributionZh =
    '部分電車、港鐵巴士及渡輪路線幾何：© OpenStreetMap contributors（ODbL 1.0）';
const String kRouteShapeSchematicBadgeEn = 'Schematic';
const String kRouteShapeSchematicBadgeZh = '示意路線';

/// Decoded route polyline backed by the optional `route_shape` SQLite table.
class RouteShape {
  const RouteShape({
    required this.routeUid,
    required this.polyline,
    required this.points,
    required this.sourceType,
    required this.pointCount,
    this.lengthM,
  });

  final String routeUid;
  final String polyline;
  final List<LatLng> points;
  final String sourceType;
  final int pointCount;
  final double? lengthM;

  bool get isCsdi => sourceType == 'csdi';
  bool get isWaypoints => sourceType == 'waypoints';
  bool get isOsm => sourceType == 'osm';
  bool get isSchematic => sourceType == 'schematic';

  factory RouteShape.fromRow(Map<String, Object?> row) {
    final routeUid = row['route_uid'] as String;
    final polyline = row['polyline'] as String;
    final rawSourceType = (row['source_type'] as String?) ?? '';
    final sourceType = (rawSourceType == 'csdi' ||
            rawSourceType == 'waypoints' ||
            rawSourceType == 'osm' ||
            rawSourceType == 'schematic')
        ? rawSourceType
        : 'schematic';
    final decoded = decodePolyline5(polyline);
    final rawCount = row['point_count'];
    final pointCount = rawCount is num ? rawCount.toInt() : decoded.length;
    final rawLen = row['length_m'];
    final lengthM = rawLen is num ? rawLen.toDouble() : null;
    return RouteShape(
      routeUid: routeUid,
      polyline: polyline,
      points: decoded,
      sourceType: sourceType,
      pointCount: pointCount,
      lengthM: lengthM,
    );
  }
}

/// Pure-Dart Google Encoded Polyline Algorithm (5dp, `1e5` scale) decoder.
///
/// Mirrors `pipeline/etl/route_shape.py:decode_polyline`.
List<LatLng> decodePolyline5(String encoded) {
  final coords = <LatLng>[];
  var index = 0;
  var lat = 0;
  var lng = 0;
  final len = encoded.length;

  while (index < len) {
    for (var isLng = 0; isLng < 2; isLng++) {
      var shift = 0;
      var result = 0;
      while (true) {
        if (index >= len) {
          throw const FormatException('Truncated encoded polyline');
        }
        final b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1F) << shift;
        shift += 5;
        if (b < 0x20) break;
      }
      final delta = (result & 1) != 0 ? ~(result >> 1) : (result >> 1);
      if (isLng == 0) {
        lat += delta;
      } else {
        lng += delta;
      }
    }
    coords.add(LatLng(lat / 1e5, lng / 1e5));
  }
  return coords;
}

/// v3-LKG safe loader for a single route's shape.
///
/// Checks `sqlite_master` for the optional `route_shape` table and returns
/// `null` safely when the table or row is absent (never throws on v3-LKG DBs).
Future<RouteShape?> loadRouteShape(
  DatabaseExecutor db,
  String routeUid,
) async {
  final tableRows = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' AND name='route_shape' LIMIT 1",
  );
  if (tableRows.isEmpty) return null;

  final rows = await db.rawQuery(
    'SELECT route_uid, polyline, source_type, point_count, length_m '
    'FROM route_shape WHERE route_uid = ? LIMIT 1',
    [routeUid],
  );
  if (rows.isEmpty) return null;
  return RouteShape.fromRow(rows.first);
}

/// Returns [loaded] when usable (>=2 points), otherwise constructs a
/// `source_type='schematic'` stop-to-stop fallback from [stopPoints].
RouteShape? resolveRouteShapeOrFallback({
  RouteShape? loaded,
  required String routeUid,
  required List<LatLng> stopPoints,
}) {
  if (loaded != null && loaded.points.length >= 2) {
    return loaded;
  }
  if (stopPoints.length < 2) {
    return null;
  }
  return RouteShape(
    routeUid: routeUid,
    polyline: '',
    points: List<LatLng>.unmodifiable(stopPoints),
    sourceType: 'schematic',
    pointCount: stopPoints.length,
  );
}

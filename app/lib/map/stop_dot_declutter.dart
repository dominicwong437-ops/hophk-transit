import 'dart:math' as math;

import '../data/models.dart';

/// Zoom level at or above which ALL stop dots render without decluttering.
const double kStopDotFullDetailZoom = 14.5;

/// Minimum screen-pixel centre-to-centre spacing for regular route-detail stop
/// markers below [kStopDotFullDetailZoom].
const double kRouteShapeMinSpacingPx = 28.0;

/// Minimum screen-pixel centre-to-centre spacing for Home map stop dots below
/// [kStopDotFullDetailZoom].
const double kHomeMapMinSpacingPx = 22.0;

/// Projects WGS84 `(lat, lon)` to global Web Mercator pixel coordinates at [zoom].
///
/// Works identically before and after `MapController` attaches, enabling
/// deterministic decluttering on initial render and in headless widget tests.
(double, double) mercatorWorldPixel(double lat, double lon, double zoom) {
  final scale = 256.0 * math.pow(2.0, zoom);
  final clampedLat = lat.clamp(-85.05112878, 85.05112878);
  final rad = clampedLat * math.pi / 180.0;
  final x = (lon + 180.0) / 360.0 * scale;
  final y = (1.0 -
          math.log(math.tan(rad) + 1.0 / math.cos(rad)) / math.pi) *
      0.5 *
      scale;
  return (x, y);
}

double _pixelDist((double, double) a, (double, double) b) {
  final dx = a.$1 - b.$1;
  final dy = a.$2 - b.$2;
  return math.sqrt(dx * dx + dy * dy);
}

/// Declutters route-detail stop markers below [fullDetailZoom] while strictly
/// preserving:
/// - Selected stop (`selectedStopSeq`)
/// - Boarding stop (`boardingStopUid`)
/// - Alighting stop (`alightingStopUid`)
/// - Terminal endpoints (`stops.first` and `stops.last`)
///
/// At or above [fullDetailZoom], all [stops] are returned unchanged.
List<RouteStopEntry> declutterRouteStopMarkers(
  List<RouteStopEntry> stops, {
  required double zoom,
  int? selectedStopSeq,
  String? boardingStopUid,
  String? alightingStopUid,
  double fullDetailZoom = kStopDotFullDetailZoom,
  double minSpacingPx = kRouteShapeMinSpacingPx,
}) {
  if (stops.length <= 2 || zoom >= fullDetailZoom) {
    return stops;
  }

  final keptIndices = <int>{};
  final keptPixels = <(double, double)>[];

  bool isAlwaysVisible(int i) {
    final entry = stops[i];
    if (i == 0 || i == stops.length - 1) return true;
    if (selectedStopSeq != null && entry.seq == selectedStopSeq) return true;
    if (boardingStopUid != null && entry.stop.stopUid == boardingStopUid) {
      return true;
    }
    if (alightingStopUid != null && entry.stop.stopUid == alightingStopUid) {
      return true;
    }
    return false;
  }

  // Pass 1: always-visible priority stops.
  for (var i = 0; i < stops.length; i++) {
    if (isAlwaysVisible(i)) {
      keptIndices.add(i);
      keptPixels.add(mercatorWorldPixel(stops[i].stop.lat, stops[i].stop.lon, zoom));
    }
  }

  // Pass 2: greedily include intermediate stops spaced >= minSpacingPx apart.
  for (var i = 0; i < stops.length; i++) {
    if (keptIndices.contains(i)) continue;
    final px = mercatorWorldPixel(stops[i].stop.lat, stops[i].stop.lon, zoom);
    var overlaps = false;
    for (final existing in keptPixels) {
      if (_pixelDist(px, existing) < minSpacingPx) {
        overlaps = true;
        break;
      }
    }
    if (!overlaps) {
      keptIndices.add(i);
      keptPixels.add(px);
    }
  }

  return [
    for (var i = 0; i < stops.length; i++)
      if (keptIndices.contains(i)) stops[i],
  ];
}

/// Declutters Home map stop dots below [fullDetailZoom] using screen-pixel
/// spacing so dense clusters do not overlap illegibly at low zoom.
///
/// At or above [fullDetailZoom], all [stops] are returned unchanged.
List<TransitStop> declutterHomeStopDots(
  List<TransitStop> stops, {
  required double zoom,
  String? selectedStopUid,
  double fullDetailZoom = kStopDotFullDetailZoom,
  double minSpacingPx = kHomeMapMinSpacingPx,
}) {
  if (stops.length <= 1 || zoom >= fullDetailZoom) {
    return stops;
  }

  final keptIndices = <int>{};
  final keptPixels = <(double, double)>[];

  if (selectedStopUid != null) {
    for (var i = 0; i < stops.length; i++) {
      if (stops[i].stopUid == selectedStopUid) {
        keptIndices.add(i);
        keptPixels.add(mercatorWorldPixel(stops[i].lat, stops[i].lon, zoom));
      }
    }
  }

  for (var i = 0; i < stops.length; i++) {
    if (keptIndices.contains(i)) continue;
    final px = mercatorWorldPixel(stops[i].lat, stops[i].lon, zoom);
    var overlaps = false;
    for (final existing in keptPixels) {
      if (_pixelDist(px, existing) < minSpacingPx) {
        overlaps = true;
        break;
      }
    }
    if (!overlaps) {
      keptIndices.add(i);
      keptPixels.add(px);
    }
  }

  return [
    for (var i = 0; i < stops.length; i++)
      if (keptIndices.contains(i)) stops[i],
  ];
}

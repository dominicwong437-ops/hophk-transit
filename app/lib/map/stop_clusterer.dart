// Pure-Dart deterministic zoom/screen-space grid clusterer for physical transit poles (T15).
//
// Rules:
// - Never merges physical poles inside the data layer; same-name poles keep distinct `stopUid`s.
// - Below [exactPoleZoomThreshold] (default 16.0), nearby poles falling in the same Web Mercator
//   screen-space grid cell cluster together with count + mode mix.
// - At or above [exactPoleZoomThreshold], every physical pole is emitted individually.
// - Output ordering is 100% deterministic regardless of input list order.

import 'dart:isolate';
import 'dart:math' as math;

import '../data/models.dart';

const double kExactPoleZoomThreshold = 16.0;
const double kDefaultClusterCellSizePx = 56.0;

class StopCluster {
  StopCluster({
    required this.id,
    required this.lat,
    required this.lon,
    required List<TransitStop> stops,
    required Map<String, int> modeCounts,
  }) : stops = List.unmodifiable(stops),
       modeCounts = Map.unmodifiable(modeCounts);

  final String id;
  final double lat;
  final double lon;

  /// Exact physical poles in this marker (sorted deterministically by `stopUid`).
  final List<TransitStop> stops;

  /// Count of poles per uppercased mode key (sorted deterministically by key).
  final Map<String, int> modeCounts;

  bool get isCluster => stops.length > 1;
  int get count => stops.length;
  TransitStop get representative => stops.first;
  bool get hasMultipleModes => modeCounts.length > 1;

  String get primaryMode {
    String bestMode = 'MULTI';
    var bestCount = -1;
    for (final entry in modeCounts.entries) {
      if (entry.value > bestCount ||
          (entry.value == bestCount && entry.key.compareTo(bestMode) < 0)) {
        bestMode = entry.key;
        bestCount = entry.value;
      }
    }
    return bestMode;
  }
}

class StopClusterer {
  StopClusterer._();

  static bool isValidCoordinate(double lat, double lon) {
    return lat.isFinite &&
        lon.isFinite &&
        lat >= -90.0 &&
        lat <= 90.0 &&
        lon >= -180.0 &&
        lon <= 180.0;
  }

  /// Deterministically clusters [stops] in Web Mercator screen-space pixels.
  ///
  /// When [zoom] >= [exactPoleZoom], every valid unique `stopUid` is emitted as a
  /// singleton [StopCluster] preserving exact pole coordinates (same-name poles never merge).
  static List<StopCluster> cluster(
    Iterable<TransitStop> stops, {
    required double zoom,
    double cellSizePx = kDefaultClusterCellSizePx,
    double exactPoleZoom = kExactPoleZoomThreshold,
  }) {
    final byUid = <String, TransitStop>{};
    for (final stop in stops) {
      if (stop.stopUid.isEmpty) continue;
      if (!isValidCoordinate(stop.lat, stop.lon)) continue;
      byUid[stop.stopUid] = stop;
    }
    if (byUid.isEmpty) return const [];

    final sortedStops = byUid.values.toList()
      ..sort((a, b) => a.stopUid.compareTo(b.stopUid));

    final showExactPoles = !zoom.isFinite ||
        zoom >= exactPoleZoom ||
        !cellSizePx.isFinite ||
        cellSizePx <= 0;
    if (showExactPoles) {
      return sortedStops
          .map((stop) {
            final modeKey = _normalizeModeKey(stop.mode);
            return StopCluster(
              id: 'pole:${stop.stopUid}',
              lat: stop.lat,
              lon: stop.lon,
              stops: [stop],
              modeCounts: {modeKey: 1},
            );
          })
          .toList(growable: false);
    }

    final clampedZoom = zoom.clamp(0.0, 22.0).toDouble();
    final worldSize = 256.0 * math.pow(2.0, clampedZoom).toDouble();
    final buckets = <(int, int), List<TransitStop>>{};

    for (final stop in sortedStops) {
      final px = _projectX(stop.lon, worldSize);
      final py = _projectY(stop.lat, worldSize);
      final gx = (px / cellSizePx).floor();
      final gy = (py / cellSizePx).floor();
      buckets.putIfAbsent((gx, gy), () => []).add(stop);
    }

    final zoomKey = clampedZoom.toStringAsFixed(1);
    final out = <StopCluster>[];
    for (final entry in buckets.entries) {
      final members = entry.value;
      final modeCountsRaw = <String, int>{};
      for (final s in members) {
        final mk = _normalizeModeKey(s.mode);
        modeCountsRaw[mk] = (modeCountsRaw[mk] ?? 0) + 1;
      }
      final sortedModeKeys = modeCountsRaw.keys.toList()..sort();
      final modeCounts = <String, int>{
        for (final k in sortedModeKeys) k: modeCountsRaw[k]!,
      };

      if (members.length == 1) {
        final s = members.first;
        out.add(
          StopCluster(
            id: 'pole:${s.stopUid}',
            lat: s.lat,
            lon: s.lon,
            stops: members,
            modeCounts: modeCounts,
          ),
        );
      } else {
        final (meanLat, meanLon) = _meanCenter(members);
        final (gx, gy) = entry.key;
        out.add(
          StopCluster(
            id: 'cluster:$zoomKey:$gx:$gy',
            lat: meanLat,
            lon: meanLon,
            stops: members,
            modeCounts: modeCounts,
          ),
        );
      }
    }

    out.sort((a, b) => a.id.compareTo(b.id));
    return out;
  }

  static String _normalizeModeKey(String raw) {
    final up = raw.trim().toUpperCase();
    return up.isEmpty ? 'MULTI' : up;
  }

  static double _projectX(double lon, double worldSize) {
    return ((lon + 180.0) / 360.0) * worldSize;
  }

  static double _projectY(double lat, double worldSize) {
    final latRad = lat * math.pi / 180.0;
    final sinLat = math.sin(latRad).clamp(-0.9999, 0.9999);
    final yNorm =
        0.5 - math.log((1.0 + sinLat) / (1.0 - sinLat)) / (4.0 * math.pi);
    return yNorm * worldSize;
  }

  static (double, double) _meanCenter(List<TransitStop> stops) {
    var sumLat = 0.0;
    var minLon = double.infinity;
    var maxLon = double.negativeInfinity;
    var sumLon = 0.0;
    var sumSin = 0.0;
    var sumCos = 0.0;

    for (final s in stops) {
      sumLat += s.lat;
      sumLon += s.lon;
      if (s.lon < minLon) minLon = s.lon;
      if (s.lon > maxLon) maxLon = s.lon;
      final rad = s.lon * math.pi / 180.0;
      sumSin += math.sin(rad);
      sumCos += math.cos(rad);
    }

    final meanLat = sumLat / stops.length;
    final double meanLon;
    if (maxLon - minLon > 180.0) {
      // Antimeridian-safe circular mean.
      meanLon = math.atan2(sumSin, sumCos) * 180.0 / math.pi;
    } else {
      meanLon = sumLon / stops.length;
    }
    return (meanLat, meanLon);
  }
}

List<StopCluster> _clusterStopsInIsolate((List<TransitStop>, double) args) {
  final (stops, zoom) = args;
  return StopClusterer.cluster(stops, zoom: zoom);
}

/// Top-level isolate dispatcher so the closure passed to [Isolate.run] captures
/// ONLY the sendable [args] record and NEVER `State`/`BuildContext`/completers.
Future<List<StopCluster>> clusterStopsInIsolate(
  (List<TransitStop>, double) args,
) =>
    Isolate.run(() => _clusterStopsInIsolate(args));

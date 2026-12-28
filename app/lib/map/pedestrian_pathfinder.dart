import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:latlong2/latlong.dart';

/// Result returned by [PedestrianPathfinder.findPath].
class WalkPathResult {
  const WalkPathResult({
    required this.points,
    required this.distanceMeters,
    required this.isActualFootpath,
  });

  final List<LatLng> points;
  final double distanceMeters;
  final bool isActualFootpath;
}

/// Pure-Dart parser and local A* pathfinder for the compact `HPED` v1 binary
/// pedestrian footpath graph (`hk_pedestrian_graph.bin.gz`).
///
/// Format (little-endian):
/// - Header (16 bytes): `HPED`, `uint16 version=1`, `uint16 reserved=0`,
///   `uint32 node_count`, `uint32 edge_count`.
/// - Nodes (`node_count * 8` bytes): `int32 lat_e6`, `int32 lon_e6`.
/// - Edges (`edge_count * 11` bytes): `uint32 u`, `uint32 v`,
///   `uint16 length_m`, `uint8 flags`.
class PedestrianPathfinder {
  PedestrianPathfinder._({
    required this.nodeCount,
    required this.edgeCount,
    required Float64List lats,
    required Float64List lons,
    required Int32List adjOffsets,
    required Int32List adjTargets,
    required Uint16List adjWeights,
    required Map<int, List<int>> grid,
  })  : _lats = lats,
        _lons = lons,
        _adjOffsets = adjOffsets,
        _adjTargets = adjTargets,
        _adjWeights = adjWeights,
        _grid = grid;

  static const int headerBytes = 16;
  static const int nodeRecordBytes = 8;
  static const int edgeRecordBytes = 11;
  static const int supportedVersion = 1;
  static const double maxSnapDistanceMeters = 150.0;
  static const double _gridCellDeg = 0.002; // ~220m lat cell

  final int nodeCount;
  final int edgeCount;
  final Float64List _lats;
  final Float64List _lons;
  final Int32List _adjOffsets;
  final Int32List _adjTargets;
  final Uint16List _adjWeights;
  final Map<int, List<int>> _grid;

  /// Fast header check on raw (already decompressed) `HPED` bytes.
  static bool isValidHeader(Uint8List rawBytes) {
    if (rawBytes.length < headerBytes) return false;
    if (rawBytes[0] != 0x48 || // H
        rawBytes[1] != 0x50 || // P
        rawBytes[2] != 0x45 || // E
        rawBytes[3] != 0x44) {
      return false;
    }
    final bd = ByteData.sublistView(rawBytes);
    final version = bd.getUint16(4, Endian.little);
    final nodeCount = bd.getUint32(8, Endian.little);
    final edgeCount = bd.getUint32(12, Endian.little);
    if (version != supportedVersion) return false;
    final expected =
        headerBytes + nodeCount * nodeRecordBytes + edgeCount * edgeRecordBytes;
    return rawBytes.length == expected && nodeCount >= 2 && edgeCount >= 1;
  }

  /// Decompresses gzip bytes and validates the `HPED` v1 header without building
  /// adjacency lists (used during download verification / startup sanity check).
  static bool validateGzippedBytes(List<int> gzBytes) {
    try {
      final raw = Uint8List.fromList(gzip.decode(gzBytes));
      return isValidHeader(raw);
    } catch (_) {
      return false;
    }
  }

  /// Parses a gzipped `hk_pedestrian_graph.bin.gz` byte payload.
  static PedestrianPathfinder fromGzippedBytes(List<int> gzBytes) {
    final raw = Uint8List.fromList(gzip.decode(gzBytes));
    return fromRawBytes(raw);
  }

  /// Parses raw (uncompressed) `HPED` v1 bytes into a CSR adjacency structure.
  static PedestrianPathfinder fromRawBytes(Uint8List raw) {
    if (!isValidHeader(raw)) {
      throw const FormatException('Invalid HPED v1 pedestrian graph bytes');
    }
    final bd = ByteData.sublistView(raw);
    final nodeCount = bd.getUint32(8, Endian.little);
    final edgeCount = bd.getUint32(12, Endian.little);

    final lats = Float64List(nodeCount);
    final lons = Float64List(nodeCount);
    final grid = <int, List<int>>{};

    var pos = headerBytes;
    for (var i = 0; i < nodeCount; i++) {
      final lat = bd.getInt32(pos, Endian.little) / 1e6;
      final lon = bd.getInt32(pos + 4, Endian.little) / 1e6;
      lats[i] = lat;
      lons[i] = lon;
      final key = _cellKey(lat, lon);
      (grid[key] ??= <int>[]).add(i);
      pos += nodeRecordBytes;
    }

    // Two-pass CSR construction for undirected edges.
    final deg = Int32List(nodeCount);
    final edgeStart = pos;
    for (var e = 0; e < edgeCount; e++) {
      final u = bd.getUint32(pos, Endian.little);
      final v = bd.getUint32(pos + 4, Endian.little);
      if (u >= nodeCount || v >= nodeCount) {
        throw FormatException('Edge $e references out-of-range node ($u, $v)');
      }
      deg[u]++;
      deg[v]++;
      pos += edgeRecordBytes;
    }

    final offsets = Int32List(nodeCount + 1);
    for (var i = 0; i < nodeCount; i++) {
      offsets[i + 1] = offsets[i] + deg[i];
    }
    final totalDir = offsets[nodeCount];
    final targets = Int32List(totalDir);
    final weights = Uint16List(totalDir);
    final cursor = Int32List.fromList(offsets.sublist(0, nodeCount));

    pos = edgeStart;
    for (var e = 0; e < edgeCount; e++) {
      final u = bd.getUint32(pos, Endian.little);
      final v = bd.getUint32(pos + 4, Endian.little);
      final w = bd.getUint16(pos + 8, Endian.little);
      final iu = cursor[u]++;
      targets[iu] = v;
      weights[iu] = w;
      final iv = cursor[v]++;
      targets[iv] = u;
      weights[iv] = w;
      pos += edgeRecordBytes;
    }

    return PedestrianPathfinder._(
      nodeCount: nodeCount,
      edgeCount: edgeCount,
      lats: lats,
      lons: lons,
      adjOffsets: offsets,
      adjTargets: targets,
      adjWeights: weights,
      grid: grid,
    );
  }

  static int _cellKey(double lat, double lon) {
    final cy = (lat / _gridCellDeg).floor();
    final cx = (lon / _gridCellDeg).floor();
    return ((cy + 100000) << 20) ^ (cx + 100000);
  }

  static double haversineMeters(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const r = 6371000.0;
    final p1 = lat1 * math.pi / 180.0;
    final p2 = lat2 * math.pi / 180.0;
    final dp = (lat2 - lat1) * math.pi / 180.0;
    final dl = (lon2 - lon1) * math.pi / 180.0;
    final a = math.sin(dp / 2.0) * math.sin(dp / 2.0) +
        math.cos(p1) *
            math.cos(p2) *
            math.sin(dl / 2.0) *
            math.sin(dl / 2.0);
    return 2.0 * r * math.asin(math.min(1.0, math.sqrt(a)));
  }

  /// Snaps [point] to the nearest graph node within [maxSnapMeters].
  int? findNearestNode(
    LatLng point, {
    double maxSnapMeters = maxSnapDistanceMeters,
  }) {
    final cy0 = (point.latitude / _gridCellDeg).floor();
    final cx0 = (point.longitude / _gridCellDeg).floor();
    var bestNode = -1;
    var bestDist = maxSnapMeters;
    for (var dy = -1; dy <= 1; dy++) {
      for (var dx = -1; dx <= 1; dx++) {
        final key = ((cy0 + dy + 100000) << 20) ^ (cx0 + dx + 100000);
        final bucket = _grid[key];
        if (bucket == null) continue;
        for (final idx in bucket) {
          final d = haversineMeters(
            point.latitude,
            point.longitude,
            _lats[idx],
            _lons[idx],
          );
          if (d <= bestDist) {
            bestDist = d;
            bestNode = idx;
          }
        }
      }
    }
    return bestNode >= 0 ? bestNode : null;
  }

  /// Runs local A* between [start] and [end].
  ///
  /// Falls back cleanly to `[start, end]` with `isActualFootpath: false` if:
  /// - either endpoint cannot snap within 150m,
  /// - no connected path exists, or
  /// - the graph path is an implausible detour (`> max(3.5 * d, d + 250)`).
  WalkPathResult findPath(LatLng start, LatLng end) {
    final straightM = haversineMeters(
      start.latitude,
      start.longitude,
      end.latitude,
      end.longitude,
    );
    final fallback = WalkPathResult(
      points: [start, end],
      distanceMeters: straightM,
      isActualFootpath: false,
    );

    final startNode = findNearestNode(start);
    final endNode = findNearestNode(end);
    if (startNode == null || endNode == null) {
      return fallback;
    }
    if (startNode == endNode) {
      final pts = <LatLng>[start, LatLng(_lats[startNode], _lons[startNode]), end];
      return WalkPathResult(
        points: pts,
        distanceMeters: straightM,
        isActualFootpath: true,
      );
    }

    final maxAllowedDetour = math.max(3.5 * straightM, straightM + 250.0);
    final endLat = _lats[endNode];
    final endLon = _lons[endNode];

    final gScore = <int, double>{startNode: 0.0};
    final cameFrom = <int, int>{};
    final closed = <int>{};
    final heap = _MinHeap();
    heap.push(
      startNode,
      haversineMeters(_lats[startNode], _lons[startNode], endLat, endLon),
    );

    var found = false;
    var iterations = 0;
    const maxIterations = 60000;

    while (heap.isNotEmpty && iterations < maxIterations) {
      iterations++;
      final cur = heap.pop();
      final u = cur.node;
      if (closed.contains(u)) continue;
      if (u == endNode) {
        found = true;
        break;
      }
      closed.add(u);
      final gu = gScore[u] ?? double.infinity;
      if (gu > maxAllowedDetour) {
        continue;
      }
      final from = _adjOffsets[u];
      final to = _adjOffsets[u + 1];
      for (var ei = from; ei < to; ei++) {
        final v = _adjTargets[ei];
        if (closed.contains(v)) continue;
        final tentative = gu + _adjWeights[ei];
        if (tentative > maxAllowedDetour) continue;
        final prevG = gScore[v];
        if (prevG == null || tentative < prevG) {
          gScore[v] = tentative;
          cameFrom[v] = u;
          final h = haversineMeters(_lats[v], _lons[v], endLat, endLon);
          heap.push(v, tentative + h);
        }
      }
    }

    if (!found) {
      return fallback;
    }

    final graphDist = gScore[endNode] ?? double.infinity;
    final snapStartM = haversineMeters(
      start.latitude,
      start.longitude,
      _lats[startNode],
      _lons[startNode],
    );
    final snapEndM = haversineMeters(
      _lats[endNode],
      _lons[endNode],
      end.latitude,
      end.longitude,
    );
    final totalDist = graphDist + snapStartM + snapEndM;
    if (!totalDist.isFinite || totalDist > maxAllowedDetour) {
      return fallback;
    }

    final pathNodes = <LatLng>[];
    var cur = endNode;
    pathNodes.add(LatLng(_lats[cur], _lons[cur]));
    while (cameFrom.containsKey(cur)) {
      cur = cameFrom[cur]!;
      pathNodes.add(LatLng(_lats[cur], _lons[cur]));
    }
    final ordered = pathNodes.reversed.toList(growable: true);
    if (snapStartM > 2.0) {
      ordered.insert(0, start);
    }
    if (snapEndM > 2.0) {
      ordered.add(end);
    }

    return WalkPathResult(
      points: ordered,
      distanceMeters: totalDist,
      isActualFootpath: true,
    );
  }
}

class _HeapEntry {
  const _HeapEntry(this.node, this.priority);
  final int node;
  final double priority;
}

class _MinHeap {
  final List<_HeapEntry> _data = [];

  bool get isNotEmpty => _data.isNotEmpty;

  void push(int node, double priority) {
    _data.add(_HeapEntry(node, priority));
    var i = _data.length - 1;
    while (i > 0) {
      final p = (i - 1) >> 1;
      if (_data[p].priority <= _data[i].priority) break;
      final tmp = _data[p];
      _data[p] = _data[i];
      _data[i] = tmp;
      i = p;
    }
  }

  _HeapEntry pop() {
    final top = _data[0];
    final last = _data.removeLast();
    if (_data.isNotEmpty) {
      _data[0] = last;
      var i = 0;
      final n = _data.length;
      while (true) {
        final l = (i << 1) + 1;
        final r = l + 1;
        var smallest = i;
        if (l < n && _data[l].priority < _data[smallest].priority) {
          smallest = l;
        }
        if (r < n && _data[r].priority < _data[smallest].priority) {
          smallest = r;
        }
        if (smallest == i) break;
        final tmp = _data[i];
        _data[i] = _data[smallest];
        _data[smallest] = tmp;
        i = smallest;
      }
    }
    return top;
  }
}

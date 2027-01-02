import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import 'pedestrian_pathfinder.dart';

/// Official Traditional Chinese attribution for LandsD 3D Pedestrian Network / PedRoute.
const String kPedRouteAttributionZh = '地政總署三維行人路網';

/// Official LandsD PedRoute NAServer REST endpoint (`outSR=4326`).
const String kPedRouteEndpointUrl =
    'https://mapapi.hkmapservice.gov.hk/PedRoute/NAServer/route/solve';

/// Outcome of a lazy on-demand PedRoute fetch (with anomaly guard & cache status).
class PedRouteLookupResult {
  const PedRouteLookupResult({
    required this.path,
    required this.fromPedRoute,
    this.fromCache = false,
    this.rejectedReason,
  });

  final WalkPathResult path;
  final bool fromPedRoute;
  final bool fromCache;
  final String? rejectedReason;
}

class _CacheEntry {
  _CacheEntry({
    required this.isNegative,
    required this.expiresAtMs,
    this.points = const [],
    this.distanceMeters = 0,
    this.climbMeters = 0,
    this.descentMeters = 0,
    this.hasElevationProfile = false,
  });

  final bool isNegative;
  final int expiresAtMs;
  final List<LatLng> points;
  final double distanceMeters;
  final double climbMeters;
  final double descentMeters;
  final bool hasElevationProfile;

  Map<String, dynamic> toJson() => {
        'neg': isNegative,
        'exp': expiresAtMs,
        'd': distanceMeters,
        if (hasElevationProfile) 'up': climbMeters,
        if (hasElevationProfile) 'dn': descentMeters,
        if (!isNegative)
          'pts': [
            for (final p in points) [p.latitude, p.longitude],
          ],
      };

  static _CacheEntry? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final exp = (raw['exp'] as num?)?.toInt();
    final isNeg = raw['neg'] == true;
    if (exp == null) return null;
    if (isNeg) {
      return _CacheEntry(isNegative: true, expiresAtMs: exp);
    }
    final dist = (raw['d'] as num?)?.toDouble() ?? 0.0;
    final up = (raw['up'] as num?)?.toDouble();
    final dn = (raw['dn'] as num?)?.toDouble();
    final ptsRaw = raw['pts'];
    if (ptsRaw is! List || ptsRaw.length < 2) return null;
    final pts = <LatLng>[];
    for (final item in ptsRaw) {
      if (item is List && item.length >= 2) {
        final lat = (item[0] as num?)?.toDouble();
        final lon = (item[1] as num?)?.toDouble();
        if (lat != null && lon != null && lat.isFinite && lon.isFinite) {
          pts.add(LatLng(lat, lon));
        }
      }
    }
    if (pts.length < 2) return null;
    return _CacheEntry(
      isNegative: false,
      expiresAtMs: exp,
      points: pts,
      distanceMeters: dist,
      climbMeters: up ?? 0.0,
      descentMeters: dn ?? 0.0,
      hasElevationProfile: up != null || dn != null,
    );
  }
}

/// Lazy, serialized, LRU-cached client for LandsD PedRoute NAServer (`outSR=4326`).
///
/// Guarantees:
/// - **Lazy**: fetches strictly on demand when a user opens a walk-leg map.
/// - **Serialized**: requests execute sequentially via an internal queue.
/// - **Disk LRU + negative cache**: avoids redundant network calls and storms.
/// - **Anomaly guard**: rejects divergent geometry vs expected walk meters.
/// - **Honest fallback**: returns straight-line schematic path on any error.
class PedRouteService {
  PedRouteService({
    http.Client? httpClient,
    this.cacheFile,
    this.maxCacheEntries = 128,
    this.positiveTtl = const Duration(days: 7),
    this.negativeTtl = const Duration(minutes: 10),
    this.requestTimeout = const Duration(seconds: 6),
    DateTime Function()? nowFn,
  })  : _httpClient = httpClient ?? http.Client(),
        _nowFn = nowFn ?? DateTime.now;

  static final PedRouteService shared = PedRouteService();

  final http.Client _httpClient;
  final File? cacheFile;
  File? _runtimeCacheFile;
  final int maxCacheEntries;
  final Duration positiveTtl;
  final Duration negativeTtl;
  final Duration requestTimeout;
  final DateTime Function() _nowFn;

  final LinkedHashMap<String, _CacheEntry> _lru = LinkedHashMap<String, _CacheEntry>();
  bool _diskLoaded = false;
  Future<void> _serialTail = Future<void>.value();

  File? get _effectiveCacheFile => _runtimeCacheFile ?? cacheFile;

  /// Configures a persistent disk LRU cache file on [PedRouteService.shared] at app boot.
  void configureCacheFile(File file) {
    if (_runtimeCacheFile?.path == file.path) return;
    _runtimeCacheFile = file;
    _diskLoaded = false;
  }

  static String buildCacheKey(LatLng start, LatLng end) {
    String q(double v) => v.toStringAsFixed(5);
    return '${q(start.latitude)},${q(start.longitude)}->${q(end.latitude)},${q(end.longitude)}';
  }

  static double computePolylineLengthMeters(List<LatLng> points) {
    if (points.length < 2) return 0.0;
    const dist = Distance();
    var total = 0.0;
    for (var i = 0; i < points.length - 1; i++) {
      total += dist.as(LengthUnit.Meter, points[i], points[i + 1]);
    }
    return total;
  }

  static bool _isInHkBounds(LatLng p) {
    return p.latitude.isFinite &&
        p.longitude.isFinite &&
        p.latitude >= 22.10 &&
        p.latitude <= 22.60 &&
        p.longitude >= 113.80 &&
        p.longitude <= 114.50;
  }

  /// Parses an ArcGIS NAServer `route/solve` JSON response (`outSR=4326`).
  ///
  /// Returns `null` if the response is malformed or contains `< 2` valid vertices.
  static List<LatLng>? parsePedRouteResponse(String body) {
    dynamic decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    if (decoded['error'] != null) return null;
    final routes = decoded['routes'];
    if (routes is! Map) return null;
    final features = routes['features'];
    if (features is! List || features.isEmpty) return null;
    final first = features.first;
    if (first is! Map) return null;
    final geom = first['geometry'];
    if (geom is! Map) return null;
    final paths = geom['paths'];
    if (paths is! List || paths.isEmpty) return null;

    final out = <LatLng>[];
    for (final seg in paths) {
      if (seg is! List) continue;
      for (final pt in seg) {
        if (pt is List && pt.length >= 2) {
          final lon = (pt[0] as num?)?.toDouble();
          final lat = (pt[1] as num?)?.toDouble();
          if (lat == null || lon == null || !lat.isFinite || !lon.isFinite) {
            return null;
          }
          final ll = LatLng(lat, lon);
          if (!_isInHkBounds(ll)) return null;
          if (out.isEmpty || out.last != ll) {
            out.add(ll);
          }
        }
      }
    }
    return out.length >= 2 ? out : null;
  }

  /// Extracts cumulative uphill climb & descent (meters) from ArcGIS 3D `paths` Z values.
  static ({double climbM, double descentM, bool hasZ}) parsePedRouteElevation(
    String body,
  ) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return (climbM: 0, descentM: 0, hasZ: false);
      final routes = decoded['routes'];
      final features = routes is Map ? routes['features'] : null;
      if (features is! List || features.isEmpty) {
        return (climbM: 0, descentM: 0, hasZ: false);
      }
      final geom = (features.first as Map?)?['geometry'];
      final paths = geom is Map ? geom['paths'] : null;
      if (paths is! List) return (climbM: 0, descentM: 0, hasZ: false);
      var climb = 0.0;
      var descent = 0.0;
      var hasZ = false;
      double? prevZ;
      for (final seg in paths) {
        if (seg is! List) continue;
        for (final pt in seg) {
          if (pt is List && pt.length >= 3) {
            final z = (pt[2] as num?)?.toDouble();
            if (z != null && z.isFinite && z >= -100.0 && z <= 1500.0) {
              if (prevZ != null) {
                hasZ = true;
                final dz = z - prevZ;
                if (dz > 0) {
                  climb += dz;
                } else {
                  descent += -dz;
                }
              }
              prevZ = z;
            }
          }
        }
      }
      return (climbM: climb, descentM: descent, hasZ: hasZ);
    } catch (_) {
      return (climbM: 0, descentM: 0, hasZ: false);
    }
  }

  /// Rejects PedRoute geometry that diverges wildly from [expectedDistanceMeters].
  /// Uses a 6x / +1200m upper bound so genuine hilly HK paths (e.g. Lai Ping Rd -> CUHK)
  /// are accepted rather than falsely rejected and reverted to straight lines.
  static String? checkAnomaly({
    required double actualMeters,
    required double expectedDistanceMeters,
  }) {
    if (!actualMeters.isFinite || actualMeters <= 0) {
      return 'invalid_length';
    }
    if (expectedDistanceMeters <= 0) return null;
    final minAllowed = math.max(expectedDistanceMeters * 0.35, 10.0);
    final maxAllowed =
        math.max(expectedDistanceMeters * 6.0, expectedDistanceMeters + 1200.0);
    if (actualMeters < minAllowed) {
      return 'too_short:${actualMeters.round()}<${minAllowed.round()}';
    }
    if (actualMeters > maxAllowed) {
      return 'too_long:${actualMeters.round()}>${maxAllowed.round()}';
    }
    return null;
  }

  static Uri buildRequestUri(LatLng start, LatLng end) {
    final stopsJson = jsonEncode({
      'type': 'features',
      'features': [
        {
          'geometry': {
            'x': start.longitude,
            'y': start.latitude,
            'spatialReference': {'wkid': 4326},
          },
        },
        {
          'geometry': {
            'x': end.longitude,
            'y': end.latitude,
            'spatialReference': {'wkid': 4326},
          },
        },
      ],
    });
    return Uri.parse(kPedRouteEndpointUrl).replace(
      queryParameters: {
        'stops': stopsJson,
        'outSR': '4326',
        'returnRoutes': 'true',
        'returnDirections': 'false',
        'f': 'json',
      },
    );
  }

  Future<void> _ensureDiskLoaded() async {
    if (_diskLoaded) return;
    _diskLoaded = true;
    final file = _effectiveCacheFile;
    if (file == null || !await file.exists()) return;
    try {
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) return;
      final nowMs = _nowFn().toUtc().millisecondsSinceEpoch;
      for (final entry in raw.entries) {
        final parsed = _CacheEntry.fromJson(entry.value);
        if (parsed != null && parsed.expiresAtMs > nowMs) {
          _lru[entry.key.toString()] = parsed;
        }
      }
      _trimLru();
    } catch (_) {
      // Ignore corrupt cache files and start clean.
    }
  }

  void _trimLru() {
    while (_lru.length > maxCacheEntries) {
      _lru.remove(_lru.keys.first);
    }
  }

  Future<void> _putCache(String key, _CacheEntry entry) async {
    _lru.remove(key);
    _lru[key] = entry;
    _trimLru();
    final file = _effectiveCacheFile;
    if (file == null) return;
    try {
      await file.parent.create(recursive: true);
      final encoded = jsonEncode({
        for (final e in _lru.entries) e.key: e.value.toJson(),
      });
      await file.writeAsString(encoded);
    } catch (_) {
      // Disk cache failure must never break walk rendering.
    }
  }

  /// Lazily resolves a walking path via the serialized queue + LRU/negative cache.
  Future<PedRouteLookupResult> fetchRoute(
    LatLng start,
    LatLng end, {
    required double expectedDistanceMeters,
  }) {
    final completer = Completer<PedRouteLookupResult>();
    _serialTail = _serialTail.then((_) async {
      try {
        final res = await _fetchRouteInternal(
          start,
          end,
          expectedDistanceMeters: expectedDistanceMeters,
        );
        completer.complete(res);
      } catch (e) {
        completer.complete(
          PedRouteLookupResult(
            path: WalkPathResult(
              points: [start, end],
              distanceMeters: expectedDistanceMeters,
              isActualFootpath: false,
            ),
            fromPedRoute: false,
            rejectedReason: 'exception:$e',
          ),
        );
      }
    });
    return completer.future;
  }

  Future<PedRouteLookupResult> _fetchRouteInternal(
    LatLng start,
    LatLng end, {
    required double expectedDistanceMeters,
  }) async {
    WalkPathResult fallback() => WalkPathResult(
          points: [start, end],
          distanceMeters: expectedDistanceMeters,
          isActualFootpath: false,
        );

    await _ensureDiskLoaded();
    final key = buildCacheKey(start, end);
    final nowMs = _nowFn().toUtc().millisecondsSinceEpoch;
    final cached = _lru[key];
    if (cached != null) {
      if (cached.expiresAtMs > nowMs) {
        // Refresh LRU recency.
        _lru.remove(key);
        _lru[key] = cached;
        if (cached.isNegative) {
          return PedRouteLookupResult(
            path: fallback(),
            fromPedRoute: false,
            fromCache: true,
            rejectedReason: 'negative_cache',
          );
        }
        final anomaly = checkAnomaly(
          actualMeters: cached.distanceMeters,
          expectedDistanceMeters: expectedDistanceMeters,
        );
        if (anomaly != null) {
          return PedRouteLookupResult(
            path: fallback(),
            fromPedRoute: false,
            fromCache: true,
            rejectedReason: anomaly,
          );
        }
        return PedRouteLookupResult(
          path: WalkPathResult(
            points: cached.points,
            distanceMeters: cached.distanceMeters,
            isActualFootpath: true,
            cumulativeClimbMeters: cached.climbMeters,
            cumulativeDescentMeters: cached.descentMeters,
            hasElevationProfile: cached.hasElevationProfile,
          ),
          fromPedRoute: true,
          fromCache: true,
        );
      } else {
        _lru.remove(key);
      }
    }

    Future<PedRouteLookupResult> negative(String reason) async {
      await _putCache(
        key,
        _CacheEntry(
          isNegative: true,
          expiresAtMs: nowMs + negativeTtl.inMilliseconds,
        ),
      );
      return PedRouteLookupResult(
        path: fallback(),
        fromPedRoute: false,
        rejectedReason: reason,
      );
    }

    final uri = buildRequestUri(start, end);
    http.Response resp;
    try {
      resp = await _httpClient.get(uri).timeout(requestTimeout);
    } catch (_) {
      return negative('network_error');
    }
    if (resp.statusCode != 200) {
      return negative('http_${resp.statusCode}');
    }
    final points = parsePedRouteResponse(resp.body);
    if (points == null) {
      return negative('parse_failed');
    }
    final lengthM = computePolylineLengthMeters(points);
    final anomaly = checkAnomaly(
      actualMeters: lengthM,
      expectedDistanceMeters: expectedDistanceMeters,
    );
    if (anomaly != null) {
      return negative('anomaly:$anomaly');
    }
    final elev = parsePedRouteElevation(resp.body);

    await _putCache(
      key,
      _CacheEntry(
        isNegative: false,
        expiresAtMs: nowMs + positiveTtl.inMilliseconds,
        points: points,
        distanceMeters: lengthM,
        climbMeters: elev.climbM,
        descentMeters: elev.descentM,
        hasElevationProfile: elev.hasZ,
      ),
    );
    return PedRouteLookupResult(
      path: WalkPathResult(
        points: points,
        distanceMeters: lengthM,
        isActualFootpath: true,
        cumulativeClimbMeters: elev.climbM,
        cumulativeDescentMeters: elev.descentM,
        hasElevationProfile: elev.hasZ,
      ),
      fromPedRoute: true,
    );
  }
}

import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Persisted UI accessibility preferences for HopHK Transit (T23).
///
/// Uses a lightweight JSON file in the app support directory (via existing
/// `path_provider`, zero extra dependencies) with safe in-memory fallback.
class AppPreferencesController extends ChangeNotifier {
  AppPreferencesController({
    bool initialLargeTextMode = false,
    double initialWalkSpeedMps = defaultWalkSpeedMps,
    Future<Directory> Function()? supportDirProvider,
  }) : _largeTextMode = initialLargeTextMode,
       _walkSpeedMps = clampWalkSpeed(initialWalkSpeedMps),
       _supportDirProvider = supportDirProvider ?? getApplicationSupportDirectory;

  static const String _fileName = 'app_preferences.json';
  static const double largeTextScaleFactor = 1.4;
  static const double defaultWalkSpeedMps = 1.2;
  static const double minWalkSpeedMps = 0.6;
  static const double maxWalkSpeedMps = 2.0;

  static double clampWalkSpeed(double speedMps) =>
      speedMps.clamp(minWalkSpeedMps, maxWalkSpeedMps).toDouble();

  /// Estimate walk minutes from straight-line distance using user walking speed.
  static int estimateWalkMinutes(
    double distanceMeters,
    double walkSpeedMps, {
    double detourFactor = 1.30,
  }) {
    final speed = clampWalkSpeed(walkSpeedMps);
    final sec = (distanceMeters * detourFactor) / speed;
    return (sec / 60.0).ceil().clamp(1, 999);
  }

  final Future<Directory> Function() _supportDirProvider;
  bool _largeTextMode;
  double _walkSpeedMps;
  FavouriteStop? _homeStop;
  final List<FavouriteStop> _favouriteStops = [];
  final List<FavouriteRoute> _favouriteRoutes = [];
  bool _loaded = false;

  bool get largeTextMode => _largeTextMode;
  double get walkSpeedMps => _walkSpeedMps;
  bool get isLoaded => _loaded;
  FavouriteStop? get homeStop => _homeStop;
  List<FavouriteStop> get favouriteStops => List.unmodifiable(_favouriteStops);
  List<FavouriteRoute> get favouriteRoutes => List.unmodifiable(_favouriteRoutes);

  bool isFavouriteStop(String stopUid) =>
      _favouriteStops.any((s) => s.stopUid == stopUid);

  bool isFavouriteRoute(String routeUid) =>
      _favouriteRoutes.any((r) => r.routeUid == routeUid);

  Future<File?> _resolveFile() async {
    try {
      final dir = await _supportDirProvider();
      return File(p.join(dir.path, _fileName));
    } catch (_) {
      return null;
    }
  }

  Future<void> _persist() async {
    final file = await _resolveFile();
    if (file == null) return;
    try {
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      await file.writeAsString(
        jsonEncode({
          'largeTextMode': _largeTextMode,
          'walkSpeedMps': _walkSpeedMps,
          'homeStop': _homeStop?.toJson(),
          'favouriteStops': _favouriteStops.map((s) => s.toJson()).toList(),
          'favouriteRoutes': _favouriteRoutes.map((r) => r.toJson()).toList(),
        }),
        flush: true,
      );
    } catch (_) {
      // Keep in-memory state even if persistence fails.
    }
  }

  Future<void> load() async {
    final file = await _resolveFile();
    if (file != null && file.existsSync()) {
      try {
        final decoded = jsonDecode(file.readAsStringSync());
        if (decoded is Map<String, dynamic>) {
          final v = decoded['largeTextMode'];
          if (v is bool) {
            _largeTextMode = v;
          }
          final ws = decoded['walkSpeedMps'];
          if (ws is num && ws.isFinite) {
            _walkSpeedMps = clampWalkSpeed(ws.toDouble());
          }
          final home = decoded['homeStop'];
          if (home is Map<String, dynamic>) {
            _homeStop = FavouriteStop.fromJson(home);
          }
          final stops = decoded['favouriteStops'];
          if (stops is List) {
            _favouriteStops
              ..clear()
              ..addAll(
                stops
                    .whereType<Map<String, dynamic>>()
                    .map(FavouriteStop.fromJson)
                    .where((s) => s.stopUid.isNotEmpty),
              );
          }
          final routes = decoded['favouriteRoutes'];
          if (routes is List) {
            _favouriteRoutes
              ..clear()
              ..addAll(
                routes
                    .whereType<Map<String, dynamic>>()
                    .map(FavouriteRoute.fromJson)
                    .where((r) => r.routeUid.isNotEmpty),
              );
          }
        }
      } catch (_) {
        // Ignore corrupt prefs file and keep default.
      }
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> setLargeTextMode(bool enabled) async {
    if (_largeTextMode == enabled) return;
    _largeTextMode = enabled;
    notifyListeners();
    await _persist();
  }

  Future<void> setWalkSpeedMps(double speedMps) async {
    final clamped = clampWalkSpeed(speedMps);
    if ((_walkSpeedMps - clamped).abs() < 1e-6) return;
    _walkSpeedMps = clamped;
    notifyListeners();
    await _persist();
  }

  Future<void> toggleLargeTextMode() => setLargeTextMode(!_largeTextMode);

  Future<void> setHomeStop(FavouriteStop? stop) async {
    _homeStop = stop;
    notifyListeners();
    await _persist();
  }

  /// Toggles a favourite stop bound to its exact physical pole (`stopUid`).
  /// Never merges distinct poles that share the same name.
  Future<void> toggleFavouriteStop(FavouriteStop stop) async {
    final idx = _favouriteStops.indexWhere((s) => s.stopUid == stop.stopUid);
    if (idx >= 0) {
      _favouriteStops.removeAt(idx);
    } else {
      _favouriteStops.add(stop);
    }
    notifyListeners();
    await _persist();
  }

  Future<void> toggleFavouriteRoute(FavouriteRoute route) async {
    final idx = _favouriteRoutes.indexWhere((r) => r.routeUid == route.routeUid);
    if (idx >= 0) {
      _favouriteRoutes.removeAt(idx);
    } else {
      _favouriteRoutes.add(route);
    }
    notifyListeners();
    await _persist();
  }
}

/// Exact physical pole favourite (keyed strictly by `stopUid`).
class FavouriteStop {
  const FavouriteStop({
    required this.stopUid,
    required this.nameEn,
    required this.nameZh,
    required this.operatorCode,
    required this.mode,
    this.stopCode,
    this.lat,
    this.lon,
  });

  final String stopUid;
  final String nameEn;
  final String nameZh;
  final String operatorCode;
  final String mode;
  final String? stopCode;
  final double? lat;
  final double? lon;

  String get displayName => nameEn.isNotEmpty ? nameEn : nameZh;

  Map<String, dynamic> toJson() => {
        'stopUid': stopUid,
        'nameEn': nameEn,
        'nameZh': nameZh,
        'operatorCode': operatorCode,
        'mode': mode,
        'stopCode': stopCode,
        if (lat != null) 'lat': lat,
        if (lon != null) 'lon': lon,
      };

  static FavouriteStop fromJson(Map<String, dynamic> json) => FavouriteStop(
        stopUid: (json['stopUid'] as String?) ?? '',
        nameEn: (json['nameEn'] as String?) ?? '',
        nameZh: (json['nameZh'] as String?) ?? '',
        operatorCode: (json['operatorCode'] as String?) ?? '',
        mode: (json['mode'] as String?) ?? '',
        stopCode: json['stopCode'] as String?,
        lat: (json['lat'] as num?)?.toDouble(),
        lon: (json['lon'] as num?)?.toDouble(),
      );
}

/// Favourite route (keyed strictly by `routeUid`).
class FavouriteRoute {
  const FavouriteRoute({
    required this.routeUid,
    required this.operatorCode,
    required this.routeCode,
    required this.destEn,
    required this.destZh,
  });

  final String routeUid;
  final String operatorCode;
  final String routeCode;
  final String destEn;
  final String destZh;

  Map<String, dynamic> toJson() => {
        'routeUid': routeUid,
        'operatorCode': operatorCode,
        'routeCode': routeCode,
        'destEn': destEn,
        'destZh': destZh,
      };

  static FavouriteRoute fromJson(Map<String, dynamic> json) => FavouriteRoute(
        routeUid: (json['routeUid'] as String?) ?? '',
        operatorCode: (json['operatorCode'] as String?) ?? '',
        routeCode: (json['routeCode'] as String?) ?? '',
        destEn: (json['destEn'] as String?) ?? '',
        destZh: (json['destZh'] as String?) ?? '',
      );
}

/// Inherited notifier exposing [AppPreferencesController] across screens.
class AppPreferencesScope extends InheritedNotifier<AppPreferencesController> {
  const AppPreferencesScope({
    super.key,
    required AppPreferencesController controller,
    required super.child,
  }) : super(notifier: controller);

  static AppPreferencesController? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<AppPreferencesScope>()
        ?.notifier;
  }
}

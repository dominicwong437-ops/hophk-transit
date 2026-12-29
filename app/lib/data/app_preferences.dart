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
  static const int maxRecentSearches = 8;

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
  bool _notificationsEnabled = true;
  bool _autoUpdateData = true;
  bool _gpsEnabled = true;
  double _fontScale = 1.0;
  ThemeMode _themeMode = ThemeMode.light;
  String? _plannerOriginLabel;
  String? _plannerDestLabel;
  String _plannerDepartMode = 'now';
  String _plannerFareProfile = 'adult';
  String _plannerRankingFilter = 'fastest';
  int _plannerResetSeq = 0;
  final List<String> _recentSearches = [];
  FavouriteStop? _homeStop;
  FavouriteStop? _workStop;
  final List<FavouriteStop> _favouriteStops = [];
  final List<FavouriteRoute> _favouriteRoutes = [];
  bool _loaded = false;

  bool get largeTextMode => _largeTextMode;
  double get walkSpeedMps => _walkSpeedMps;
  bool get notificationsEnabled => _notificationsEnabled;
  bool get autoUpdateData => _autoUpdateData;
  bool get gpsEnabled => _gpsEnabled;
  double get fontScale => _fontScale;
  ThemeMode get themeMode => _themeMode;
  String? get plannerOriginLabel => _plannerOriginLabel;
  String? get plannerDestLabel => _plannerDestLabel;
  String get plannerDepartMode => _plannerDepartMode;
  String get plannerFareProfile => _plannerFareProfile;
  String get plannerRankingFilter => _plannerRankingFilter;
  int get plannerResetSeq => _plannerResetSeq;
  List<String> get recentSearches => List.unmodifiable(_recentSearches);
  bool get isLoaded => _loaded;
  FavouriteStop? get homeStop => _homeStop;
  FavouriteStop? get workStop => _workStop;
  List<FavouriteStop> get favouriteStops => List.unmodifiable(_favouriteStops);
  List<FavouriteRoute> get favouriteRoutes => List.unmodifiable(_favouriteRoutes);

  static ThemeMode _parseThemeMode(Object? raw) {
    switch (raw) {
      case 'dark':
        return ThemeMode.dark;
      case 'system':
        return ThemeMode.system;
      default:
        return ThemeMode.light;
    }
  }

  static String _themeModeName(ThemeMode mode) {
    switch (mode) {
      case ThemeMode.dark:
        return 'dark';
      case ThemeMode.system:
        return 'system';
      case ThemeMode.light:
        return 'light';
    }
  }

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
          'notificationsEnabled': _notificationsEnabled,
          'autoUpdateData': _autoUpdateData,
          'gpsEnabled': _gpsEnabled,
          'fontScale': _fontScale,
          'themeMode': _themeModeName(_themeMode),
          'plannerOriginLabel': _plannerOriginLabel,
          'plannerDestLabel': _plannerDestLabel,
          'plannerDepartMode': _plannerDepartMode,
          'plannerFareProfile': _plannerFareProfile,
          'plannerRankingFilter': _plannerRankingFilter,
          'recentSearches': _recentSearches,
          'homeStop': _homeStop?.toJson(),
          'workStop': _workStop?.toJson(),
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
          final notif = decoded['notificationsEnabled'];
          if (notif is bool) {
            _notificationsEnabled = notif;
          }
          final autoUpd = decoded['autoUpdateData'];
          if (autoUpd is bool) {
            _autoUpdateData = autoUpd;
          }
          final gps = decoded['gpsEnabled'];
          if (gps is bool) {
            _gpsEnabled = gps;
          }
          final fs = decoded['fontScale'];
          if (fs is num && fs.isFinite) {
            _fontScale = fs.toDouble().clamp(1.0, 1.4).toDouble();
          }
          if (decoded.containsKey('themeMode')) {
            _themeMode = _parseThemeMode(decoded['themeMode']);
          }
          if (decoded['plannerOriginLabel'] is String) {
            _plannerOriginLabel = decoded['plannerOriginLabel'] as String;
          }
          if (decoded['plannerDestLabel'] is String) {
            _plannerDestLabel = decoded['plannerDestLabel'] as String;
          }
          if (decoded['plannerDepartMode'] is String) {
            _plannerDepartMode = decoded['plannerDepartMode'] as String;
          }
          if (decoded['plannerFareProfile'] is String) {
            _plannerFareProfile = decoded['plannerFareProfile'] as String;
          }
          if (decoded['plannerRankingFilter'] is String) {
            _plannerRankingFilter = decoded['plannerRankingFilter'] as String;
          }
          final recents = decoded['recentSearches'];
          if (recents is List) {
            _recentSearches
              ..clear()
              ..addAll(
                recents
                    .whereType<String>()
                    .map((s) => s.trim())
                    .where((s) => s.isNotEmpty)
                    .take(maxRecentSearches),
              );
          }
          final home = decoded['homeStop'];
          if (home is Map<String, dynamic>) {
            _homeStop = FavouriteStop.fromJson(home);
          }
          final work = decoded['workStop'];
          if (work is Map<String, dynamic>) {
            _workStop = FavouriteStop.fromJson(work);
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

  Future<void> setNotificationsEnabled(bool enabled) async {
    if (_notificationsEnabled == enabled) return;
    _notificationsEnabled = enabled;
    notifyListeners();
    await _persist();
  }

  Future<void> setAutoUpdateData(bool enabled) async {
    if (_autoUpdateData == enabled) return;
    _autoUpdateData = enabled;
    notifyListeners();
    await _persist();
  }

  Future<void> setGpsEnabled(bool enabled) async {
    if (_gpsEnabled == enabled) return;
    _gpsEnabled = enabled;
    notifyListeners();
    await _persist();
  }

  Future<void> setFontScale(double scale) async {
    final clamped = scale.clamp(1.0, 1.4).toDouble();
    if ((_fontScale - clamped).abs() < 1e-6) return;
    _fontScale = clamped;
    notifyListeners();
    await _persist();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    if (_themeMode == mode) return;
    _themeMode = mode;
    notifyListeners();
    await _persist();
  }

  Future<void> setPlannerState({
    String? originLabel,
    String? destLabel,
    String? departMode,
    String? fareProfile,
    String? rankingFilter,
  }) async {
    _plannerOriginLabel = originLabel;
    _plannerDestLabel = destLabel;
    if (departMode != null) _plannerDepartMode = departMode;
    if (fareProfile != null) _plannerFareProfile = fareProfile;
    if (rankingFilter != null) _plannerRankingFilter = rankingFilter;
    notifyListeners();
    await _persist();
  }

  /// Resets all persisted Journey Planner inputs & filters back to defaults:
  /// origin/dest cleared, depart mode = 'now', fare profile = 'adult',
  /// ranking filter = 'fastest'.
  Future<void> resetPlannerDefaults() async {
    _plannerOriginLabel = null;
    _plannerDestLabel = null;
    _plannerDepartMode = 'now';
    _plannerFareProfile = 'adult';
    _plannerRankingFilter = 'fastest';
    _plannerResetSeq++;
    notifyListeners();
    await _persist();
  }

  /// Adds [query] to the front of recent searches (deduped, case-insensitive, max 8).
  Future<void> addRecentSearch(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    _recentSearches.removeWhere(
      (s) => s.toLowerCase() == trimmed.toLowerCase(),
    );
    _recentSearches.insert(0, trimmed);
    if (_recentSearches.length > maxRecentSearches) {
      _recentSearches.removeRange(maxRecentSearches, _recentSearches.length);
    }
    notifyListeners();
    await _persist();
  }

  Future<void> clearRecentSearches() async {
    if (_recentSearches.isEmpty) return;
    _recentSearches.clear();
    notifyListeners();
    await _persist();
  }

  Future<void> toggleLargeTextMode() => setLargeTextMode(!_largeTextMode);

  Future<void> setHomeStop(FavouriteStop? stop) async {
    _homeStop = stop;
    notifyListeners();
    await _persist();
  }

  Future<void> setWorkStop(FavouriteStop? stop) async {
    _workStop = stop;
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

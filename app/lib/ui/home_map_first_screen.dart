import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../disruptions/disruption_coordinator.dart';
import '../eta/eta_coordinator.dart';
import '../eta/eta_models.dart';
import '../map/building_label_overlay.dart';
import '../map/location_provider.dart';
import '../map/offline_map_manager.dart';
import '../map/offline_pmtiles_theme.dart';
import '../map/offline_vector_map_adapter.dart';
import '../map/stop_dot_declutter.dart';
import '../places/smart_search_utils.dart';
import '../service/service_status_resolver.dart';
import 'route_detail_screen.dart';
import 'theme/hophk_theme.dart';
import 'timeline_formatters.dart';
import 'widgets/operator_badge.dart';
import 'widgets/ui_state_views.dart';

/// Default Hong Kong Central fallback when location permission is denied and no
/// prior map position has been viewed.
const LatLng kDefaultCentralFallback = LatLng(22.2819, 114.1581);

/// Maximum walking distance for the Home nearby departures list (New #4).
const double kNearbyDeparturesRadiusMeters = 200.0;

/// Visual-only merged map marker representing one physical stop or a cluster
/// of stops sharing the exact same `stop_group_id` (New #4).
///
/// The underlying SQLite `stop` / `route_stop` records remain unmerged.
class MergedMapStopMarker {
  const MergedMapStopMarker({
    required this.representativeStop,
    required this.displayStop,
    required this.memberStopUids,
    required this.servingRoutes,
    this.groupId,
    this.groupDisplayName,
  });

  final TransitStop representativeStop;
  final TransitStop displayStop;
  final List<String> memberStopUids;
  final List<TransitRoute> servingRoutes;
  final String? groupId;
  final String? groupDisplayName;

  bool get isMergedGroup => groupId != null && memberStopUids.length > 1;
}

/// Visually merges nearby stops that share the same non-empty `stop_group_id`
/// into a single centroid map marker while leaving the data layer unmerged.
List<MergedMapStopMarker> mergeMapStopsByGroupId(List<NearbyStopInfo> stops) {
  final buckets = <String, List<NearbyStopInfo>>{};
  final order = <String>[];
  for (final info in stops) {
    final gid = info.group?.groupId.trim() ?? '';
    final key = gid.isNotEmpty ? 'gid:$gid' : 'uid:${info.stop.stopUid}';
    if (!buckets.containsKey(key)) {
      buckets[key] = <NearbyStopInfo>[];
      order.add(key);
    }
    buckets[key]!.add(info);
  }

  final merged = <MergedMapStopMarker>[];
  for (final key in order) {
    final members = buckets[key]!;
    members.sort((a, b) => a.distanceMeters.compareTo(b.distanceMeters));
    final first = members.first;
    final gid = first.group?.groupId.trim() ?? '';
    final allUids = <String>{};
    final allRoutes = <TransitRoute>[];
    final seenRouteUids = <String>{};
    var sumLat = 0.0;
    var sumLon = 0.0;
    var coordCount = 0;

    for (final m in members) {
      if (m.groupStopUids.isNotEmpty) {
        allUids.addAll(m.groupStopUids);
      } else {
        allUids.add(m.stop.stopUid);
      }
      for (final r in m.servingRoutes) {
        if (seenRouteUids.add(r.routeUid)) {
          allRoutes.add(r);
        }
      }
      if (m.stop.lat != 0 || m.stop.lon != 0) {
        sumLat += m.stop.lat;
        sumLon += m.stop.lon;
        coordCount++;
      }
    }

    final grp = first.group;
    final useCentroid = members.length > 1 && coordCount > 0;
    final markerLat = useCentroid ? sumLat / coordCount : first.stop.lat;
    final markerLon = useCentroid ? sumLon / coordCount : first.stop.lon;

    final displayStop = (markerLat == first.stop.lat &&
            markerLon == first.stop.lon)
        ? first.stop
        : TransitStop(
            stopUid: first.stop.stopUid,
            operatorCode: first.stop.operatorCode,
            mode: first.stop.mode,
            stopCode: first.stop.stopCode,
            nameZh: first.stop.nameZh,
            nameEn: first.stop.nameEn,
            lat: markerLat,
            lon: markerLon,
            coordSource: first.stop.coordSource,
          );

    final groupName = grp != null && grp.nameZh.trim().isNotEmpty
        ? grp.nameZh.trim()
        : null;

    merged.add(
      MergedMapStopMarker(
        representativeStop: first.stop,
        displayStop: displayStop,
        memberStopUids: allUids.toList(growable: false),
        servingRoutes: allRoutes,
        groupId: gid.isNotEmpty ? gid : null,
        groupDisplayName: members.length > 1 ? groupName : null,
      ),
    );
  }
  return merged;
}

/// Display model for a nearby departure row in the B Map-First Home sheet.
class NearbyDepartureRow {
  const NearbyDepartureRow({
    required this.stop,
    required this.route,
    required this.distanceMeters,
    required this.walkMinutes,
    required this.etaLabel,
    this.statusTone = ServiceStatusTone.normal,
    this.isLive = true,
  });

  final TransitStop stop;
  final TransitRoute route;
  final int distanceMeters;
  final int walkMinutes;
  final String etaLabel;
  final ServiceStatusTone statusTone;
  final bool isLive;
}

/// Page 1: B Map-First Home (`搜尋` tab).
///
/// Layout locked by Doll:
/// - Top `45%` uncluttered map (remembers last viewed center, Central fallback)
///   with floating Traditional Chinese search pill + single Settings gear +
///   floating GPS locate button above the sheet.
/// - Bottom `55%` draggable nearby departures sheet (`附近班次` + `即時` chip).
/// - ZERO excluded features (no subsidy, widget, barrier-free, voice, share).
class HomeMapFirstScreen extends StatefulWidget {
  const HomeMapFirstScreen({
    super.key,
    required this.repository,
    required this.etaCoordinator,
    required this.onOpenSearch,
    required this.onOpenSettings,
    required this.onOpenOfflineMap,
    this.offlineMapManager,
    this.disruptionCoordinator,
    this.locationProvider = const GeolocatorLocationProvider(),
    this.onLocatePressed,
    this.initialDepartures,
    this.dbRevision = 0,
    this.onSetPlannerOrigin,
    this.onSetPlannerDestination,
  });

  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;
  final VoidCallback onOpenSearch;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenOfflineMap;
  final OfflineMapManager? offlineMapManager;
  final DisruptionCoordinator? disruptionCoordinator;
  final LocationProvider locationProvider;
  final VoidCallback? onLocatePressed;
  final ValueChanged<TransitStop>? onSetPlannerOrigin;
  final ValueChanged<TransitStop>? onSetPlannerDestination;

  /// Optional injected rows for deterministic offline widget tests.
  final List<NearbyDepartureRow>? initialDepartures;
  final int dbRevision;

  /// Remembers last viewed map center across tab switches / rebuilds.
  static LatLng? lastViewedCenter;

  @override
  State<HomeMapFirstScreen> createState() => _HomeMapFirstScreenState();
}

/// Deduplicates nearby departure rows where `(routeCode, stopUid, destination)`
/// are identical (e.g. duplicate `A34` rows), keeping the freshest/live row
/// while preserving distinct stops or directions.
List<NearbyDepartureRow> deduplicateNearbyDepartures(
  List<NearbyDepartureRow> rows,
) {
  final byKey = <String, NearbyDepartureRow>{};
  for (final row in rows) {
    final dest = (row.route.destZh.isNotEmpty
            ? row.route.destZh
            : row.route.destEn)
        .trim();
    final key =
        '${row.route.routeCode.trim().toUpperCase()}|${row.stop.stopUid.trim()}|$dest';
    final existing = byKey[key];
    if (existing == null) {
      byKey[key] = row;
    } else if (!existing.isLive && row.isLive) {
      byKey[key] = row;
    } else if (existing.etaLabel == '— 分' && row.etaLabel != '— 分') {
      byKey[key] = row;
    }
  }
  return byKey.values.toList(growable: false);
}

class _HomeMapFirstScreenState extends State<HomeMapFirstScreen> {
  static const double _kSearchThisAreaThresholdMeters = 150.0;
  static const double _kInitialSheetFraction = 0.55;
  static const double _kTopChromeBelowSafeAreaPx = 66.0;
  static const double _kCrosshairSize = 34.0;

  final MapController _mapController = MapController();
  late LatLng _center;
  late LatLng _lastSearchedCenter;
  LatLng? _userLocation;
  double _sheetFraction = _kInitialSheetFraction;
  double _currentZoom = 15.0;
  bool _showSearchThisArea = false;
  bool _hasSearchedCustomArea = false;
  List<TransitStop> _nearbyStops = const [];
  Map<String, List<TransitRoute>> _servingRoutesByStopUid = const {};
  Map<String, List<String>> _groupStopUidsByRepUid = const {};
  Map<String, String> _groupDisplayNameByRepUid = const {};
  List<BuildingLabelInfo> _buildingLabels = const [];
  Timer? _buildingLabelDebounce;
  int _buildingLabelSeq = 0;
  List<NearbyDepartureRow> _departures = const [];
  bool _loading = true;
  LocalPmTilesVectorTileProvider? _pmTilesProvider;
  String? _loadedPmTilesPath;

  @override
  void initState() {
    super.initState();
    _center = HomeMapFirstScreen.lastViewedCenter ?? kDefaultCentralFallback;
    HomeMapFirstScreen.lastViewedCenter ??= _center;
    _lastSearchedCenter = _center;
    widget.offlineMapManager?.addListener(_syncPmTiles);
    _syncPmTiles();
    if (widget.initialDepartures != null) {
      _departures = widget.initialDepartures!;
      _nearbyStops = widget.initialDepartures!.map((e) => e.stop).toList();
      _loading = false;
    } else {
      _loadNearby();
    }
  }

  @override
  void didUpdateWidget(covariant HomeMapFirstScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.offlineMapManager != widget.offlineMapManager) {
      oldWidget.offlineMapManager?.removeListener(_syncPmTiles);
      widget.offlineMapManager?.addListener(_syncPmTiles);
      _syncPmTiles();
    }
    if (oldWidget.dbRevision != widget.dbRevision &&
        widget.initialDepartures == null) {
      _loadNearby(resetSearchCenter: false);
    }
  }

  @override
  void dispose() {
    _buildingLabelDebounce?.cancel();
    widget.offlineMapManager?.removeListener(_syncPmTiles);
    _pmTilesProvider?.dispose();
    super.dispose();
  }

  void _syncPmTiles() {
    final mgr = widget.offlineMapManager;
    if (mgr == null) return;
    final st = mgr.state;
    if (!st.isReady || st.packPath == null) {
      if (_pmTilesProvider != null && mounted) {
        _pmTilesProvider?.dispose();
        setState(() {
          _pmTilesProvider = null;
          _loadedPmTilesPath = null;
        });
      }
      return;
    }
    if (_loadedPmTilesPath == st.packPath && _pmTilesProvider != null) return;
    final path = st.packPath!;
    _loadedPmTilesPath = path;
    unawaited(
      LocalPmTilesVectorTileProvider.fromSource(path).then((provider) {
        if (!mounted || _loadedPmTilesPath != path) {
          provider.dispose();
          return;
        }
        _pmTilesProvider?.dispose();
        setState(() => _pmTilesProvider = provider);
      }).catchError((_) {
        if (!mounted || _loadedPmTilesPath != path) return;
        setState(() => _pmTilesProvider = null);
      }),
    );
  }

  double _approxDistanceM(LatLng a, LatLng b) {
    const r = 6371000.0;
    final dLat = (b.latitude - a.latitude) * math.pi / 180.0;
    final dLon = (b.longitude - a.longitude) * math.pi / 180.0;
    final lat1 = a.latitude * math.pi / 180.0;
    final lat2 = b.latitude * math.pi / 180.0;
    final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) *
            math.cos(lat2) *
            math.sin(dLon / 2) *
            math.sin(dLon / 2);
    return 2 * r * math.asin(math.min(1.0, math.sqrt(h)));
  }

  int _nearbyLoadSeq = 0;

  String _formatNearbyEtaMinutes(EtaResult result) {
    final mins = <int>[];
    final now = DateTime.now().toUtc();
    for (final e in result.entries) {
      int? m = e.minutes;
      if (m == null && e.etaTime != null) {
        final diffSec = e.etaTime!.toUtc().difference(now).inSeconds;
        m = (diffSec / 60.0).round();
      }
      if (m == null) continue;
      if (m < -1) continue;
      mins.add(m < 0 ? 0 : m);
      if (mins.length >= 2) break;
    }
    if (mins.isEmpty) return '班次未提供';
    if (mins.first == 0) {
      return mins.length > 1 ? '即將 · ${mins[1]} 分' : '即將到達';
    }
    return '${mins.join(' · ')} 分';
  }

  EtaQuery _etaQueryForNearbyRow(NearbyDepartureRow row) => EtaQuery(
        operatorCode: row.route.operatorCode,
        routeCode: row.route.routeCode,
        bound: row.route.bound,
        stopCode: row.stop.stopCode,
        stopUid: row.stop.stopUid,
        svcType: row.route.svcType,
        hasEta: true,
        origEn: row.route.origEn,
        destEn: row.route.destEn,
        origZh: row.route.origZh,
        destZh: row.route.destZh,
      );

  Offset _visibleMapBandCenterPoint(Size size, EdgeInsets padding) {
    final visibleBottom = (size.height * (1.0 - _sheetFraction)).clamp(0.0, size.height);
    final rawTop = padding.top + _kTopChromeBelowSafeAreaPx;
    final visibleTop = rawTop < visibleBottom ? rawTop : 0.0;
    return Offset(size.width * 0.5, (visibleTop + visibleBottom) * 0.5);
  }

  LatLng _crosshairLatLng({MapCamera? camera}) {
    try {
      final cam = camera ?? _mapController.camera;
      final size = MediaQuery.sizeOf(context);
      final padding = MediaQuery.paddingOf(context);
      return cam.screenOffsetToLatLng(_visibleMapBandCenterPoint(size, padding));
    } catch (_) {
      return _center;
    }
  }

  Future<void> _loadNearby({
    bool isCustomAreaSearch = false,
    bool resetSearchCenter = true,
  }) async {
    final seq = ++_nearbyLoadSeq;
    final targetCenter =
        isCustomAreaSearch ? _crosshairLatLng() : _center;
    setState(() {
      _loading = true;
      if (resetSearchCenter || isCustomAreaSearch) {
        _lastSearchedCenter = targetCenter;
        _showSearchThisArea = false;
      }
      if (isCustomAreaSearch) {
        _hasSearchedCustomArea = true;
      }
    });
    try {
      final prefs = AppPreferencesScope.maybeOf(context);
      final walkSpeed = prefs?.walkSpeedMps ?? 1.2;
      final nearby = await widget.repository.findNearbyStops(
        lat: targetCenter.latitude,
        lon: targetCenter.longitude,
        radiusMeters: 600,
        limit: 80,
        includeRoutes: true,
        excludeTerminating: true,
      );
      if (!mounted || seq != _nearbyLoadSeq) return;
      // Exclude orphan stops that have zero active routes (#1).
      final activeNearby = nearby
          .where((info) => info.servingRoutes.isNotEmpty)
          .toList(growable: false);
      // Narrow nearby departures list strictly to routes within 200m (New #4).
      final displayStops = activeNearby
          .where((info) => info.distanceMeters <= kNearbyDeparturesRadiusMeters)
          .toList(growable: false);
      // Visually merge map dots that share the same stop_group_id while
      // keeping physical stops unmerged in the data layer (New #4).
      final mergedMapStops = mergeMapStopsByGroupId(activeNearby);

      final rows = <NearbyDepartureRow>[];
      for (final info in displayStops) {
        final dist = info.distanceMeters.round().clamp(0, 9999);
        final walkMin = math.max(1, (dist / (walkSpeed * 60.0)).ceil());
        for (final route in info.servingRoutes) {
          final poleStop = info.servingStopByRouteUid[route.routeUid] ?? info.stop;
          final draft = NearbyDepartureRow(
            stop: poleStop,
            route: route,
            distanceMeters: dist,
            walkMinutes: walkMin,
            etaLabel: '班次未提供',
            statusTone: ServiceStatusTone.grey,
            isLive: false,
          );
          final isBound =
              widget.etaCoordinator.resolveAdapter(_etaQueryForNearbyRow(draft)) !=
                  null;
          rows.add(
            NearbyDepartureRow(
              stop: poleStop,
              route: route,
              distanceMeters: dist,
              walkMinutes: walkMin,
              etaLabel: isBound ? '載入中…' : '班次未提供',
              statusTone: ServiceStatusTone.grey,
              isLive: isBound,
            ),
          );
          if (rows.length >= 300) break;
        }
        if (rows.length >= 300) break;
      }
      final dedupedRaw = deduplicateNearbyDepartures(rows);
      Map<String,
          ({List<FirstLastInfo> firstLast, List<FrequencyInfo> frequencies})>
          schedules = const {};
      try {
        schedules = await widget.repository.getScheduleSummariesForRoutes(
          dedupedRaw.map((r) => r.route.routeUid),
        );
      } catch (_) {
        // Fake/legacy repositories may not implement batched schedules; stay grey.
      }
      if (!mounted || seq != _nearbyLoadSeq) return;
      final now = DateTime.now();
      final dedupedRows = [
        for (final row in dedupedRaw)
          () {
            final summary = schedules[row.route.routeUid];
            final incidents = widget.disruptionCoordinator?.incidentsForRoute(
                  row.route.operatorCode,
                  row.route.routeCode,
                ) ??
                const [];
            final resolved = ServiceStatusResolver.resolve(
              routeUid: row.route.routeUid,
              mode: row.route.mode,
              referenceTime: now,
              firstLastRows: summary?.firstLast ?? const [],
              frequencies: summary?.frequencies ?? const [],
              incidents: incidents,
            );
            return NearbyDepartureRow(
              stop: row.stop,
              route: row.route,
              distanceMeters: row.distanceMeters,
              walkMinutes: row.walkMinutes,
              etaLabel: row.etaLabel,
              statusTone: resolved.tone,
              isLive: row.isLive,
            );
          }(),
      ];
      final routesMap = <String, List<TransitRoute>>{
        for (final m in mergedMapStops)
          m.displayStop.stopUid: m.servingRoutes,
      };
      final groupUidsMap = <String, List<String>>{
        for (final m in mergedMapStops)
          m.displayStop.stopUid: m.memberStopUids,
      };
      final groupNameMap = <String, String>{
        for (final m in mergedMapStops)
          if (m.groupDisplayName != null)
            m.displayStop.stopUid: m.groupDisplayName!,
      };
      setState(() {
        _nearbyStops =
            mergedMapStops.map((m) => m.displayStop).toList(growable: false);
        _servingRoutesByStopUid = routesMap;
        _groupStopUidsByRepUid = groupUidsMap;
        _groupDisplayNameByRepUid = groupNameMap;
        _departures = dedupedRows;
        _loading = false;
      });
      _scheduleBuildingLabelRefresh();

      // Fetch live ETAs concurrently for every bound nearby row.
      final boundIndices = <int>[];
      final queries = <EtaQuery>[];
      for (var i = 0; i < dedupedRows.length; i++) {
        final q = _etaQueryForNearbyRow(dedupedRows[i]);
        if (widget.etaCoordinator.resolveAdapter(q) != null) {
          boundIndices.add(i);
          queries.add(q);
        }
      }
      if (queries.isEmpty) return;

      final results = await widget.etaCoordinator.fetchBatch(queries);
      if (!mounted || seq != _nearbyLoadSeq) return;
      final updated = [...dedupedRows];
      for (var k = 0; k < boundIndices.length; k++) {
        final idx = boundIndices[k];
        final prev = updated[idx];
        final res = results[k];
        final hasArrivals = (res.status == EtaStatus.live ||
                res.status == EtaStatus.scheduled) &&
            res.entries.isNotEmpty;
        if (hasArrivals) {
          final nextTone = prev.statusTone == ServiceStatusTone.grey
              ? ServiceStatusTone.normal
              : prev.statusTone;
          updated[idx] = NearbyDepartureRow(
            stop: prev.stop,
            route: prev.route,
            distanceMeters: prev.distanceMeters,
            walkMinutes: prev.walkMinutes,
            etaLabel: _formatNearbyEtaMinutes(res),
            statusTone: nextTone,
            isLive: res.status == EtaStatus.live,
          );
        } else {
          updated[idx] = NearbyDepartureRow(
            stop: prev.stop,
            route: prev.route,
            distanceMeters: prev.distanceMeters,
            walkMinutes: prev.walkMinutes,
            etaLabel: '班次未提供',
            statusTone: prev.statusTone,
            isLive: false,
          );
        }
      }
      setState(() => _departures = updated);
    } catch (_) {
      if (!mounted || seq != _nearbyLoadSeq) return;
      setState(() => _loading = false);
    }
  }

  void _scheduleBuildingLabelRefresh() {
    _buildingLabelDebounce?.cancel();
    if (_currentZoom < kBuildingLabelMinZoom) {
      if (_buildingLabels.isNotEmpty && mounted) {
        setState(() => _buildingLabels = const []);
      }
      return;
    }
    _buildingLabelDebounce = Timer(const Duration(milliseconds: 160), () {
      unawaited(_refreshBuildingLabels());
    });
  }

  Future<void> _refreshBuildingLabels() async {
    if (!mounted || _currentZoom < kBuildingLabelMinZoom) return;
    final seq = ++_buildingLabelSeq;
    try {
      double minLat;
      double maxLat;
      double minLon;
      double maxLon;
      try {
        final bounds = _mapController.camera.visibleBounds;
        minLat = bounds.south;
        maxLat = bounds.north;
        minLon = bounds.west;
        maxLon = bounds.east;
      } catch (_) {
        const dLat = 0.0045;
        const dLon = 0.0050;
        minLat = _center.latitude - dLat;
        maxLat = _center.latitude + dLat;
        minLon = _center.longitude - dLon;
        maxLon = _center.longitude + dLon;
      }
      final labels = await widget.repository.findBuildingLabelsInBounds(
        minLat: minLat,
        maxLat: maxLat,
        minLon: minLon,
        maxLon: maxLon,
        limit: 120,
      );
      if (!mounted || seq != _buildingLabelSeq) return;
      setState(() => _buildingLabels = labels);
    } catch (_) {
      // Safe fallback when using older DBs without building_label or test fakes.
    }
  }

  void _onMapEvent(MapEvent event) {
    final c = event.camera.center;
    final z = event.camera.zoom;
    HomeMapFirstScreen.lastViewedCenter = c;
    _center = c;
    final zoomChanged = (z - _currentZoom).abs() >= 0.05;
    if (zoomChanged) {
      _currentZoom = z;
    }
    _scheduleBuildingLabelRefresh();
    final crosshairCenter = _crosshairLatLng(camera: event.camera);
    if (event is MapEventNonRotatedSizeChange && !_hasSearchedCustomArea) {
      _lastSearchedCenter = crosshairCenter;
      if (_showSearchThisArea && mounted) {
        setState(() => _showSearchThisArea = false);
      }
      return;
    }
    final moved = _approxDistanceM(crosshairCenter, _lastSearchedCenter) >=
        _kSearchThisAreaThresholdMeters;
    if ((moved != _showSearchThisArea || zoomChanged) && mounted) {
      setState(() => _showSearchThisArea = moved);
    }
  }

  Future<void> _openStopRoutesSheet(TransitStop stop) async {
    // Query across ALL physical poles in this stop_group (excluding terminating
    // routes) so multi-bay hubs like Tuen Mun Station show all boarding routes (#13).
    final queryStopUids = _groupStopUidsByRepUid[stop.stopUid] ?? [stop.stopUid];
    List<TransitRoute> routes;
    try {
      final fetched = await widget.repository.getServingRoutesForStops(
        queryStopUids,
        excludeTerminating: true,
      );
      routes = [
        for (final uid in queryStopUids)
          ...(fetched[uid] ?? const <TransitRoute>[]),
      ];
    } catch (_) {
      routes = _servingRoutesByStopUid[stop.stopUid] ?? const [];
    }
    if (!mounted) return;
    final colors = HopHkColors.of(context);
    final mergedName = _groupDisplayNameByRepUid[stop.stopUid];
    final rawName = (mergedName != null && mergedName.isNotEmpty)
        ? mergedName
        : (stop.nameZh.isNotEmpty ? stop.nameZh : stop.nameEn);
    final cleanName =
        simplifyTransitDisplayName(stripConcessionParenthetical(rawName));
    // Deduplicate identical (operator, routeCode, bound) badges.
    final seen = <String>{};
    final uniqueRoutes = <TransitRoute>[];
    for (final r in routes) {
      final k = '${r.operatorCode}|${r.routeCode}|${r.bound}';
      if (seen.add(k)) uniqueRoutes.add(r);
    }

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: colors.cardSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            key: const Key('home_stop_detail_sheet'),
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: colors.cardBorder,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Row(
                  children: [
                    Icon(
                      Icons.place_rounded,
                      color: HopHkTheme.operatorColor(stop.operatorCode),
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        cleanName,
                        key: const Key('home_stop_sheet_name'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                          color: colors.textPrimary,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: Icon(Icons.close_rounded, color: colors.textMuted),
                      onPressed: () => Navigator.of(sheetCtx).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (uniqueRoutes.isEmpty)
                  Text(
                    '此車站暫無路線資料。',
                    style: TextStyle(
                      fontSize: 13.5,
                      color: colors.textSecondary,
                    ),
                  )
                else
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final r in uniqueRoutes)
                        InkWell(
                          key: Key('home_stop_sheet_route_${r.routeUid}'),
                          borderRadius: BorderRadius.circular(8),
                          onTap: () {
                            Navigator.of(sheetCtx).pop();
                            Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) => RouteDetailScreen(
                                  initialRouteUid: r.routeUid,
                                  selectedStopUid: stop.stopUid,
                                  repository: widget.repository,
                                  etaCoordinator: widget.etaCoordinator,
                                  offlineMapManager: widget.offlineMapManager,
                                  disruptionCoordinator:
                                      widget.disruptionCoordinator,
                                  locationProvider: widget.locationProvider,
                                  onSetPlannerOrigin: widget.onSetPlannerOrigin,
                                  onSetPlannerDestination:
                                      widget.onSetPlannerDestination,
                                ),
                              ),
                            );
                          },
                          child: OperatorRouteBadge(
                            operatorCode: r.operatorCode,
                            routeCode: r.routeCode,
                            compact: true,
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _locateUser() async {
    widget.onLocatePressed?.call();
    final prefs = AppPreferencesScope.maybeOf(context);
    if (prefs != null && !prefs.gpsEnabled) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('GPS 定位已關閉，請於「設定」開啟')),
      );
      return;
    }
    final res = await widget.locationProvider.requestCurrentPosition();
    if (!mounted) return;
    if (!res.hasValidCoordinates) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message ?? '無法取得目前位置，已保留現有位置')),
      );
      return;
    }
    final pos = LatLng(res.lat!, res.lon!);
    HomeMapFirstScreen.lastViewedCenter = pos;
    _center = pos;
    _userLocation = pos;
    _hasSearchedCustomArea = false;
    try {
      _mapController.move(pos, 15.0);
    } catch (_) {
      // Safe when MapController isn't yet attached in headless tests.
    }
    await _loadNearby();
  }

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final liveChip = HopHkTheme.etaChipColorsOf(context, EtaTrustStyle.live);
    final mapBg = isDark ? const Color(0xFF0E1726) : const Color(0xFFEBF1F6);
    final mapAbsent = _pmTilesProvider == null;

    return Stack(
      children: [
        // Top 45% uncluttered map (background fills behind rounded draggable sheet).
        Positioned.fill(
          child: FlutterMap(
            key: const Key('home_map_first_flutter_map'),
            mapController: _mapController,
            options: MapOptions(
              initialCenter: _center,
              initialZoom: 15.0,
              minZoom: kOfflineMapMinZoom,
              maxZoom: kOfflineMapMaxZoom,
              onMapEvent: _onMapEvent,
              backgroundColor: mapBg,
            ),
            children: [
              // 100% offline: local PMTiles when ready, neutral grid fallback otherwise.
              if (_pmTilesProvider != null)
                HopHkOfflineVectorLayer(
                  key: const Key('home_map_first_pmtiles_layer'),
                  provider: _pmTilesProvider!,
                )
              else
                _OfflineNeutralGridLayer(isDark: isDark),
              if (_buildingLabels.isNotEmpty)
                BuildingLabelOverlay(
                  key: const Key('home_map_building_labels'),
                  labels: _buildingLabels,
                  zoom: _currentZoom,
                ),
              MarkerLayer(
                markers: [
                  ...declutterHomeStopDots(
                    _nearbyStops.take(60).toList(growable: false),
                    zoom: _currentZoom,
                  ).map(
                        (s) => Marker(
                          point: LatLng(s.lat, s.lon),
                          width: 24,
                          height: 24,
                          child: GestureDetector(
                            key: Key('home_stop_dot_${s.stopUid}'),
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _openStopRoutesSheet(s),
                            child: Center(
                              child: Container(
                                width: 14,
                                height: 14,
                                decoration: BoxDecoration(
                                  color: HopHkTheme.operatorColor(s.operatorCode),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: Colors.white,
                                    width: 2,
                                  ),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Color(0x33000000),
                                      blurRadius: 4,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  if (_hasSearchedCustomArea)
                    Marker(
                      key: const Key('home_search_center_marker'),
                      point: _lastSearchedCenter,
                      width: 28,
                      height: 28,
                      child: Container(
                        decoration: BoxDecoration(
                          color: const Color(0xFFF59E0B),
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 2.5),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x40000000),
                              blurRadius: 6,
                              offset: Offset(0, 2),
                            ),
                          ],
                        ),
                        child: const Icon(
                          Icons.location_searching_rounded,
                          size: 14,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  if (_userLocation != null)
                    Marker(
                      key: const Key('home_user_location_dot'),
                      point: _userLocation!,
                      width: 20,
                      height: 20,
                      child: Container(
                        decoration: BoxDecoration(
                          color: const Color(0xFF2563EB),
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 3),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x4D2563EB),
                              blurRadius: 8,
                              spreadRadius: 2,
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),

        // Centre crosshair positioned at exact true visible-band centre (Batch K Item 3).
        if (_showSearchThisArea)
          Builder(
            builder: (context) {
              final pt = _visibleMapBandCenterPoint(
                MediaQuery.sizeOf(context),
                MediaQuery.paddingOf(context),
              );
              return Positioned(
                top: pt.dy - _kCrosshairSize * 0.5,
                left: pt.dx - _kCrosshairSize * 0.5,
                child: IgnorePointer(
                  child: Container(
                    key: const Key('home_pan_crosshair'),
                    width: _kCrosshairSize,
                    height: _kCrosshairSize,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: colors.cardSurface.withValues(alpha: 0.72),
                      border: Border.all(color: colors.accentTeal, width: 2),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x28000000),
                          blurRadius: 6,
                        ),
                      ],
                    ),
                    child: Icon(
                      Icons.add_rounded,
                      size: 20,
                      color: colors.accentTeal,
                    ),
                  ),
                ),
              );
            },
          ),

        // Floating top bar: Traditional Chinese search pill + Settings button
        // + compact offline-map prompt banner when PMTiles pack is absent.
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Material(
                          key: const Key('home_search_pill'),
                          color: colors.cardSurface.withValues(alpha: 0.94),
                          elevation: 2,
                          shadowColor: HopHkTheme.glassShadow,
                          borderRadius: BorderRadius.circular(28),
                          child: InkWell(
                            onTap: widget.onOpenSearch,
                            borderRadius: BorderRadius.circular(28),
                            child: Container(
                              height: 48,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 16),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(28),
                                border: Border.all(
                                  color: colors.cardBorder,
                                  width: 1,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.search_rounded,
                                    color: colors.textSecondary,
                                    size: 20,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      '搜尋車站、路線或地點',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 15,
                                        color: colors.textSecondary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _FloatingCircleButton(
                        key: const Key('home_settings_button'),
                        icon: Icons.settings_outlined,
                        tooltip: '設定',
                        onTap: widget.onOpenSettings,
                      ),
                    ],
                  ),
                  if (mapAbsent) ...[
                    const SizedBox(height: 8),
                    Material(
                      key: const Key('home_offline_map_prompt_banner'),
                      color: colors.cardSurface.withValues(alpha: 0.94),
                      elevation: 1,
                      borderRadius:
                          BorderRadius.circular(HopHkTheme.radiusChip),
                      child: InkWell(
                        onTap: widget.onOpenOfflineMap,
                        borderRadius:
                            BorderRadius.circular(HopHkTheme.radiusChip),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            borderRadius:
                                BorderRadius.circular(HopHkTheme.radiusChip),
                            border: Border.all(color: colors.cardBorder),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.download_for_offline_outlined,
                                size: 18,
                                color: colors.accentTeal,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '尚未下載香港離線地圖，點此下載以顯示街道及地名',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: colors.textPrimary,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '下載',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: colors.accentTeal,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (_showSearchThisArea) ...[
                    const SizedBox(height: 10),
                    Material(
                      key: const Key('home_search_this_area_button'),
                      color: colors.cardSurface.withValues(alpha: 0.96),
                      elevation: 3,
                      shadowColor: HopHkTheme.glassShadow,
                      borderRadius: BorderRadius.circular(24),
                      child: InkWell(
                        onTap: () => _loadNearby(isCustomAreaSearch: true),
                        borderRadius: BorderRadius.circular(24),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(24),
                            border: Border.all(
                              color: colors.accentTeal,
                              width: 1.2,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.refresh_rounded,
                                size: 16,
                                color: colors.accentTeal,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '搜尋此區域',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: colors.textPrimary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),

        // Floating zoom (+/-) & GPS locate controls above the 55% bottom sheet.
        Positioned(
          right: 16,
          bottom: MediaQuery.sizeOf(context).height * 0.55 + 14,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _FloatingCircleButton(
                key: const Key('home_map_zoom_in_button'),
                icon: Icons.add_rounded,
                tooltip: '放大地圖',
                onTap: () {
                  try {
                    final cam = _mapController.camera;
                    _mapController.move(
                      cam.center,
                      clampOfflineMapZoom(cam.zoom + 1.0),
                    );
                  } catch (_) {}
                },
              ),
              const SizedBox(height: 8),
              _FloatingCircleButton(
                key: const Key('home_map_zoom_out_button'),
                icon: Icons.remove_rounded,
                tooltip: '縮小地圖',
                onTap: () {
                  try {
                    final cam = _mapController.camera;
                    _mapController.move(
                      cam.center,
                      clampOfflineMapZoom(cam.zoom - 1.0),
                    );
                  } catch (_) {}
                },
              ),
              const SizedBox(height: 8),
              _FloatingCircleButton(
                key: const Key('home_map_locate_button'),
                icon: Icons.my_location,
                tooltip: '定位目前位置',
                onTap: _locateUser,
              ),
            ],
          ),
        ),

        // Bottom 55% draggable nearby departures sheet.
        NotificationListener<DraggableScrollableNotification>(
          onNotification: (n) {
            if ((n.extent - _sheetFraction).abs() > 0.005) {
              setState(() => _sheetFraction = n.extent);
            }
            return false;
          },
          child: DraggableScrollableSheet(
          key: const Key('home_nearby_departures_sheet'),
          initialChildSize: _kInitialSheetFraction,
          minChildSize: 0.40,
          maxChildSize: 0.85,
          builder: (context, scrollController) {
            return Container(
              decoration: BoxDecoration(
                color: colors.cardSurface,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(HopHkTheme.radiusSheet),
                ),
                border: Border(top: BorderSide(color: colors.cardBorder)),
                boxShadow: const [
                  BoxShadow(
                    color: HopHkTheme.glassShadow,
                    blurRadius: 20,
                    offset: Offset(0, -4),
                  ),
                ],
              ),
              child: CustomScrollView(
                controller: scrollController,
                slivers: [
                  SliverToBoxAdapter(
                    child: Column(
                      children: [
                        const SizedBox(height: 10),
                        Container(
                          width: 38,
                          height: 4,
                          decoration: BoxDecoration(
                            color: colors.cardBorder,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                          child: Row(
                            children: [
                              Text(
                                '附近班次',
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700,
                                  color: colors.textPrimary,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                key: const Key('home_live_chip'),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: liveChip.background,
                                  borderRadius: BorderRadius.circular(
                                    HopHkTheme.radiusChip,
                                  ),
                                ),
                                child: Text(
                                  '即時',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    color: liveChip.foreground,
                                  ),
                                ),
                              ),
                              const Spacer(),
                              IconButton(
                                tooltip: '重新整理附近班次',
                                onPressed: _loadNearby,
                                icon: Icon(
                                  Icons.refresh_rounded,
                                  size: 20,
                                  color: colors.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Divider(height: 1, color: colors.cardBorder),
                      ],
                    ),
                  ),
                  if (_loading)
                    const SliverFillRemaining(
                      hasScrollBody: false,
                      child: HopHkLoadingView(),
                    )
                  else if (_departures.isEmpty)
                    const SliverFillRemaining(
                      hasScrollBody: false,
                      child: HopHkEmptyView(
                        icon: Icons.directions_bus_outlined,
                        title: '附近暫無班次資料',
                        subtitle: '請點選上方搜尋列查找路線或車站',
                      ),
                    )
                  else
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 96),
                      sliver: SliverList.separated(
                        itemCount: _departures.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, idx) {
                          final item = _departures[idx];
                          return _DepartureRowCard(
                            item: item,
                            onTap: () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) => RouteDetailScreen(
                                  initialRouteUid: item.route.routeUid,
                                  selectedStopUid: item.stop.stopUid,
                                  repository: widget.repository,
                                  etaCoordinator: widget.etaCoordinator,
                                  offlineMapManager: widget.offlineMapManager,
                                  disruptionCoordinator:
                                      widget.disruptionCoordinator,
                                  locationProvider: widget.locationProvider,
                                  onSetPlannerOrigin: widget.onSetPlannerOrigin,
                                  onSetPlannerDestination:
                                      widget.onSetPlannerDestination,
                                ),
                              ),
                            ),
                            onTapBadge: () => Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) => RouteDetailScreen(
                                  initialRouteUid: item.route.routeUid,
                                  repository: widget.repository,
                                  etaCoordinator: widget.etaCoordinator,
                                  offlineMapManager: widget.offlineMapManager,
                                  disruptionCoordinator:
                                      widget.disruptionCoordinator,
                                  locationProvider: widget.locationProvider,
                                  onSetPlannerOrigin: widget.onSetPlannerOrigin,
                                  onSetPlannerDestination:
                                      widget.onSetPlannerDestination,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                ],
              ),
            );
          },
        ),
        ),
      ],
    );
  }
}

class _FloatingCircleButton extends StatelessWidget {
  const _FloatingCircleButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    return Material(
      color: colors.cardSurface.withValues(alpha: 0.94),
      elevation: 2,
      shadowColor: HopHkTheme.glassShadow,
      shape: CircleBorder(
        side: BorderSide(color: colors.cardBorder, width: 0.8),
      ),
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: Tooltip(
          message: tooltip,
          child: SizedBox(
            width: 48,
            height: 48,
            child: Icon(icon, color: colors.textPrimary, size: 22),
          ),
        ),
      ),
    );
  }
}

class _DepartureRowCard extends StatelessWidget {
  const _DepartureRowCard({
    required this.item,
    required this.onTap,
    required this.onTapBadge,
  });

  final NearbyDepartureRow item;
  final VoidCallback onTap;
  final VoidCallback onTapBadge;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    final etaColors = HopHkTheme.etaChipColorsOf(
      context,
      item.isLive ? EtaTrustStyle.live : EtaTrustStyle.offline,
    );
    final dest = stripConcessionParenthetical(
      item.route.destZh.isNotEmpty ? item.route.destZh : item.route.destEn,
    );
    final stopName = stripConcessionParenthetical(
      item.stop.nameZh.isNotEmpty ? item.stop.nameZh : item.stop.nameEn,
    );

    return Material(
      color: colors.surfaceBg,
      borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(HopHkTheme.radiusCard),
            border: Border.all(color: colors.cardBorder),
          ),
          child: Row(
            children: [
              GestureDetector(
                onTap: onTapBadge,
                child: OperatorRouteBadge(
                  operatorCode: item.route.operatorCode,
                  routeCode: item.route.routeCode,
                  compact: true,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '往 $dest',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      stopName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Icon(
                          Icons.directions_walk_rounded,
                          size: 14,
                          color: colors.textMuted,
                        ),
                        const SizedBox(width: 3),
                        Text(
                          '${item.walkMinutes} 分鐘 · ${item.distanceMeters} 米',
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ServiceStatusIndicator(tone: item.statusTone),
                      const SizedBox(width: 5),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: etaColors.background,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          item.etaLabel,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w800,
                            color: etaColors.foreground,
                            fontFeatures: const [
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    item.isLive ? '即時' : '預定班次',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: item.isLive
                          ? etaColors.foreground
                          : colors.textMuted,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Lightweight offline procedural grid drawn behind markers without network calls.
class _OfflineNeutralGridLayer extends StatelessWidget {
  const _OfflineNeutralGridLayer({this.isDark = false});

  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _GridPainter(isDark: isDark),
      child: const SizedBox.expand(),
    );
  }
}

class _GridPainter extends CustomPainter {
  _GridPainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = isDark ? const Color(0xFF1E293B) : const Color(0xFFD6E2EC)
      ..strokeWidth = 1;
    const step = 36.0;
    for (double x = 0; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _GridPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

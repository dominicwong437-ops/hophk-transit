// Offline-first Nearby Stops & Map screen (T15 / P1c).
//
// Features:
// - R-Tree spatial queries (`findStopsInBounds` / `findNearbyStops`) preserving exact poles
// - Deterministic zoom/screen-space clustering (`StopClusterer`; exact poles at zoom >= 16)
// - Swappable `TileLayer` config with OSM attribution, proper UA, bounded cache, NO bulk prefetch,
//   and graceful offline grid fallback so stops/list always work offline
// - Permission-gated foreground-only GPS button (requested only on tap; never leaves device)
// - Non-color-only pole disambiguation (mode icon + label suffix + operator + stop code + group disambiguator)
// - Bottom sheet grouped by mode/operator with serving routes + ETA & Planner origin/dest actions

import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_map_tiles/vector_map_tiles.dart';
import 'package:vector_map_tiles_pmtiles/vector_map_tiles_pmtiles.dart';

import '../config/app_config.dart';
import '../data/app_preferences.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../map/offline_pmtiles_theme.dart';
import '../eta/eta_coordinator.dart';
import '../map/location_provider.dart';
import '../map/offline_map_manager.dart';
import '../map/stop_clusterer.dart';
import '../places/place_models.dart';
import '../places/place_search_service.dart';
import 'route_detail_screen.dart';
import 'theme.dart';
import 'timeline_formatters.dart';
import 'widgets/operator_badge.dart';
import 'widgets/unified_place_stop_picker.dart';

const int _kIsolateClusterThreshold = 2000;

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

class _ModeChipSpec {
  const _ModeChipSpec(this.code, this.label, this.icon);
  final String code;
  final String label;
  final IconData icon;
}

const List<_ModeChipSpec> _modeChips = [
  _ModeChipSpec('ALL', 'All', Icons.layers_outlined),
  _ModeChipSpec('BUS', 'Bus', Icons.directions_bus_outlined),
  _ModeChipSpec('MTR', 'MTR', Icons.subway_outlined),
  _ModeChipSpec('AEL', 'AEL', Icons.flight_takeoff_outlined),
  _ModeChipSpec('LRT', 'LRT', Icons.tram_outlined),
  _ModeChipSpec('MTR_BUS', 'MTR Bus', Icons.airport_shuttle_outlined),
  _ModeChipSpec('GMB', 'GMB', Icons.commute_outlined),
  _ModeChipSpec('TRAM', 'Tram', Icons.directions_railway_outlined),
  _ModeChipSpec('FERRY', 'Ferry', Icons.directions_boat_outlined),
];

IconData _iconForMode(String mode) {
  switch (mode.trim().toUpperCase()) {
    case 'MTR':
      return Icons.subway;
    case 'AEL':
      return Icons.flight_takeoff;
    case 'LRT':
      return Icons.tram;
    case 'TRAM':
      return Icons.directions_railway;
    case 'FERRY':
      return Icons.directions_boat;
    case 'GMB':
      return Icons.commute;
    case 'MTR_BUS':
    case 'LRTFEEDER':
      return Icons.airport_shuttle;
    case 'BUS':
      return Icons.directions_bus;
    default:
      return Icons.location_on;
  }
}

Color _colorForMode(String mode) {
  switch (mode.trim().toUpperCase()) {
    case 'MTR':
      return HopHkTheme.operatorColor('MTR');
    case 'AEL':
      return HopHkTheme.operatorColor('AEL');
    case 'LRT':
      return HopHkTheme.operatorColor('LRT');
    case 'TRAM':
      return HopHkTheme.operatorColor('TRAM');
    case 'FERRY':
      return HopHkTheme.operatorColor('FERRY');
    case 'GMB':
      return HopHkTheme.operatorColor('GMB');
    case 'MTR_BUS':
    case 'LRTFEEDER':
      return HopHkTheme.operatorColor('MTR_BUS');
    case 'BUS':
      return HopHkTheme.operatorColor('KMB');
    default:
      return HopHkTheme.primaryInk;
  }
}

String _shortModeSuffix(String mode) {
  switch (mode.trim().toUpperCase()) {
    case 'MTR':
      return 'MTR';
    case 'AEL':
      return 'AEL';
    case 'LRT':
      return 'LRT';
    case 'TRAM':
      return 'TRAM';
    case 'FERRY':
      return 'FERRY';
    case 'GMB':
      return 'GMB';
    case 'MTR_BUS':
      return 'MBUS';
    case 'BUS':
      return 'BUS';
    default:
      return 'STOP';
  }
}

class NearbyMapScreen extends StatefulWidget {
  const NearbyMapScreen({
    super.key,
    required this.repository,
    required this.etaCoordinator,
    required this.onSetPlannerOrigin,
    required this.onSetPlannerDestination,
    this.onSetPlannerOriginPlace,
    this.onSetPlannerDestinationPlace,
    this.placeSearchService,
    this.locationProvider,
    this.tileProvider,
    this.tileUrlTemplate = AppConfig.mapTileUrlTemplate,
    this.initialCenter = const LatLng(
      AppConfig.mapDefaultCenterLat,
      AppConfig.mapDefaultCenterLon,
    ),
    this.initialZoom = AppConfig.mapDefaultZoom,
    this.nearbyRadiusMeters = 1200.0,
    this.enableTiles = true,
    this.offlineMapManager,
  });

  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;
  final ValueChanged<TransitStop> onSetPlannerOrigin;
  final ValueChanged<TransitStop> onSetPlannerDestination;
  final ValueChanged<PlaceResult>? onSetPlannerOriginPlace;
  final ValueChanged<PlaceResult>? onSetPlannerDestinationPlace;

  /// Optional shared Tier-A HK gov place search service (defaults to owned instance).
  final PlaceSearchService? placeSearchService;

  /// Injectable foreground-only location provider (defaults to [GeolocatorLocationProvider]).
  final LocationProvider? locationProvider;

  /// Injectable tile provider (used by offline tests to avoid live HTTP tile fetches).
  final TileProvider? tileProvider;
  final String tileUrlTemplate;
  final LatLng initialCenter;
  final double initialZoom;
  final double nearbyRadiusMeters;
  final bool enableTiles;

  /// Optional opt-in offline HK Protomaps v4 `.pmtiles` pack manager (T27c).
  final OfflineMapManager? offlineMapManager;

  @override
  State<NearbyMapScreen> createState() => _NearbyMapScreenState();
}

class _NearbyMapScreenState extends State<NearbyMapScreen> {
  final MapController _mapController = MapController();
  late final LocationProvider _locationProvider;
  late final PlaceSearchService _placeSearchService;
  late final OfflineMapManager _offlineMapManager;
  TileProvider? _ownedTileProvider;
  PmTilesVectorTileProvider? _pmTilesProvider;
  String? _loadedPmTilesPath;
  bool _pmTilesOpenFailed = false;

  late LatLng _center;
  late double _zoom;
  String _selectedMode = 'ALL';

  List<TransitStop> _boundsStops = const [];
  List<StopCluster> _clusters = const [];
  List<NearbyStopInfo> _nearbyStops = const [];
  bool _loading = true;
  bool _locating = false;
  bool _tileErrorSeen = false;
  bool _sheetExpanded = false;
  LatLng? _userLocation;
  PlaceResult? _selectedPlace;
  String? _statusNotice;

  Timer? _moveDebounce;
  int _querySeq = 0;

  @override
  void initState() {
    super.initState();
    _locationProvider =
        widget.locationProvider ?? const GeolocatorLocationProvider();
    _placeSearchService = widget.placeSearchService ?? PlaceSearchService();
    _offlineMapManager = widget.offlineMapManager ?? OfflineMapManager();
    _offlineMapManager.addListener(_onOfflineMapChanged);
    _center = widget.initialCenter;
    _zoom = widget.initialZoom;
    if (widget.enableTiles && widget.tileProvider == null) {
      _ownedTileProvider = NetworkTileProvider(
        silenceExceptions: true,
        abortObsoleteRequests: true,
        cachingProvider: BuiltInMapCachingProvider.getOrCreateInstance(
          maxCacheSize: AppConfig.mapTileMaxMemoryCacheBytes,
        ),
      );
    }
    if (widget.offlineMapManager == null) {
      unawaited(_offlineMapManager.initialize());
    } else {
      _syncPmTilesProvider();
    }
    _refreshStops();
  }

  void _onOfflineMapChanged() {
    _syncPmTilesProvider();
    if (mounted) setState(() {});
  }

  void _syncPmTilesProvider() {
    final st = _offlineMapManager.state;
    if (!st.isReady || st.packPath == null) {
      _pmTilesProvider = null;
      _loadedPmTilesPath = null;
      _pmTilesOpenFailed = false;
      return;
    }
    if (_loadedPmTilesPath == st.packPath && _pmTilesProvider != null) return;
    final path = st.packPath!;
    _loadedPmTilesPath = path;
    _pmTilesOpenFailed = false;
    unawaited(
      PmTilesVectorTileProvider.fromSource(path).then((provider) {
        if (!mounted || _loadedPmTilesPath != path) return;
        setState(() {
          _pmTilesProvider = provider;
          _pmTilesOpenFailed = false;
        });
      }).catchError((_) {
        if (!mounted || _loadedPmTilesPath != path) return;
        setState(() {
          _pmTilesProvider = null;
          _pmTilesOpenFailed = true;
        });
      }),
    );
  }

  @override
  void dispose() {
    _moveDebounce?.cancel();
    _offlineMapManager.removeListener(_onOfflineMapChanged);
    if (widget.offlineMapManager == null) _offlineMapManager.dispose();
    if (widget.placeSearchService == null) _placeSearchService.dispose();
    _ownedTileProvider?.dispose();
    _mapController.dispose();
    super.dispose();
  }

  void _onMapEvent(MapEvent event) {
    if (event is MapEventMoveEnd || event is MapEventRotateEnd) {
      _center = event.camera.center;
      _zoom = event.camera.zoom;
      _moveDebounce?.cancel();
      _moveDebounce = Timer(const Duration(milliseconds: 180), () {
        _refreshStops(visibleBounds: event.camera.visibleBounds);
      });
    }
  }

  LatLngBounds _fallbackBounds(LatLng center, double zoom) {
    final spanDeg = 0.25 / math.pow(2.0, (zoom - 11.0).clamp(-4.0, 8.0));
    return LatLngBounds(
      LatLng(
        (center.latitude - spanDeg).clamp(-90.0, 90.0),
        (center.longitude - spanDeg).clamp(-180.0, 180.0),
      ),
      LatLng(
        (center.latitude + spanDeg).clamp(-90.0, 90.0),
        (center.longitude + spanDeg).clamp(-180.0, 180.0),
      ),
    );
  }

  Future<List<StopCluster>> _computeClusters(
    List<TransitStop> stops,
    double zoom,
  ) async {
    if (stops.length > _kIsolateClusterThreshold) {
      return clusterStopsInIsolate((stops, zoom));
    }
    return StopClusterer.cluster(stops, zoom: zoom);
  }

  Future<void> _refreshStops({LatLngBounds? visibleBounds}) async {
    final seq = ++_querySeq;
    final bounds = visibleBounds ?? _fallbackBounds(_center, _zoom);
    final modeArg = _selectedMode == 'ALL' ? null : _selectedMode;

    try {
      final results = await Future.wait([
        widget.repository.findStopsInBounds(
          minLat: bounds.south,
          maxLat: bounds.north,
          minLon: bounds.west,
          maxLon: bounds.east,
          modeFilter: modeArg,
          limit: TransitRepository.kMaxSpatialCandidateLimit,
        ),
        widget.repository.findNearbyStops(
          lat: _center.latitude,
          lon: _center.longitude,
          radiusMeters: widget.nearbyRadiusMeters,
          modeFilter: modeArg,
          limit: 40,
        ),
      ]);

      if (!mounted || seq != _querySeq) return;
      final inBounds = results[0] as List<TransitStop>;
      final nearby = results[1] as List<NearbyStopInfo>;
      final clusters = await _computeClusters(inBounds, _zoom);
      if (!mounted || seq != _querySeq) return;
      setState(() {
        _boundsStops = inBounds;
        _clusters = clusters;
        _nearbyStops = nearby;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || seq != _querySeq) return;
      setState(() => _loading = false);
    }
  }

  void _selectMode(String mode) {
    if (_selectedMode == mode) return;
    setState(() {
      _selectedMode = mode;
      _loading = true;
    });
    _refreshStops();
  }

  void _recenterHongKong() {
    const hk = LatLng(
      AppConfig.mapDefaultCenterLat,
      AppConfig.mapDefaultCenterLon,
    );
    setState(() {
      _center = hk;
      _zoom = AppConfig.mapDefaultZoom;
      _statusNotice = 'Centered on Hong Kong.';
    });
    _moveMapSafely(hk, AppConfig.mapDefaultZoom);
    _refreshStops();
  }

  Future<void> _onGpsPressed() async {
    if (_locating) return;
    setState(() => _locating = true);
    final res = await _locationProvider.requestCurrentPosition();
    if (!mounted) return;

    if (res.hasValidCoordinates) {
      final target = LatLng(res.lat!, res.lon!);
      setState(() {
        _locating = false;
        _userLocation = target;
        _center = target;
        _zoom = 16.0;
        _statusNotice = null;
      });
      _moveMapSafely(target, 16.0);
      _refreshStops();
    } else {
      const fallback = LatLng(
        AppConfig.mapDefaultCenterLat,
        AppConfig.mapDefaultCenterLon,
      );
      setState(() {
        _locating = false;
        _statusNotice =
            res.message ?? 'Location unavailable. Using Hong Kong centre.';
        _center = fallback;
        _zoom = AppConfig.mapDefaultZoom;
      });
      _moveMapSafely(fallback, AppConfig.mapDefaultZoom);
      _refreshStops();
    }
  }

  void _moveMapSafely(LatLng target, double zoom) {
    try {
      _mapController.move(target, zoom);
    } catch (_) {
      // Safe when invoked before FlutterMap attaches controller.
    }
  }

  Future<void> _reclusterTo(LatLng target, double nextZoom) async {
    final seq = ++_querySeq;
    final snapshot = _boundsStops;
    setState(() {
      _center = target;
      _zoom = nextZoom;
    });
    _moveMapSafely(target, nextZoom);
    final clusters = await _computeClusters(snapshot, nextZoom);
    if (!mounted || seq != _querySeq) return;
    setState(() => _clusters = clusters);
  }

  void _onClusterTap(StopCluster cluster) {
    if (cluster.isCluster) {
      if (_zoom >= kExactPoleZoomThreshold - 0.1) {
        _showPolesSheet(cluster.stops);
      } else {
        final nextZoom = math.min(
          18.0,
          math.max(_zoom + 2.0, cluster.count <= 4 ? kExactPoleZoomThreshold : _zoom + 2.0),
        );
        _reclusterTo(LatLng(cluster.lat, cluster.lon), nextZoom);
      }
    } else {
      _showPolesSheet([cluster.representative]);
    }
  }

  Future<void> _showPolesSheet(List<TransitStop> poles) async {
    final details = await Future.wait(
      poles.map(
        (s) => widget.repository.getNearbyStopDetail(
          s,
          refLat: _center.latitude,
          refLon: _center.longitude,
        ),
      ),
    );
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _PoleDetailSheet(
        details: details,
        onOpenEta: (detail, route) {
          Navigator.of(ctx).pop();
          _openStopEta(detail.stop, route);
        },
        onSetOrigin: (stop) {
          Navigator.of(ctx).pop();
          widget.onSetPlannerOrigin(stop);
        },
        onSetDestination: (stop) {
          Navigator.of(ctx).pop();
          widget.onSetPlannerDestination(stop);
        },
      ),
    );
  }

  Future<void> _openStopEta(TransitStop stop, TransitRoute route) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RouteDetailScreen(
          initialRouteUid: route.routeUid,
          selectedStopUid: stop.stopUid,
          repository: widget.repository,
          etaCoordinator: widget.etaCoordinator,
          offlineMapManager: widget.offlineMapManager,
          locationProvider: widget.locationProvider,
          onSetPlannerOrigin: widget.onSetPlannerOrigin,
          onSetPlannerDestination: widget.onSetPlannerDestination,
        ),
      ),
    );
  }

  Future<void> _openPlaceOrStopSearch() async {
    final picked = await showUnifiedPlaceStopPicker(
      context,
      repository: widget.repository,
      placeSearchService: _placeSearchService,
      title: 'Search Stop or HK Place',
    );
    if (picked == null || !mounted) return;
    switch (picked) {
      case StopSelection(:final stop):
        final target = LatLng(stop.lat, stop.lon);
        setState(() {
          _selectedPlace = null;
          _center = target;
          _zoom = math.max(_zoom, kExactPoleZoomThreshold);
        });
        _moveMapSafely(target, _zoom);
        await _refreshStops();
        if (mounted) await _showPolesSheet([stop]);
      case PlaceSelection(:final place):
        final target = LatLng(place.lat, place.lon);
        setState(() {
          _selectedPlace = place;
          _center = target;
          _zoom = 16.0;
          _statusNotice = null;
        });
        _moveMapSafely(target, 16.0);
        await _refreshStops();
        if (mounted) await _showPlaceSheet(place);
    }
  }

  Future<void> _showPlaceSheet(PlaceResult place) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.place, color: HopHkTheme.accentTeal),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    place.displayName,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: HopHkTheme.primaryInk,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(ctx).pop(),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              place.displaySubtitle,
              style: const TextStyle(fontSize: 13, color: Color(0xFF475569)),
            ),
            const SizedBox(height: 4),
            Text(
              'WGS84: ${place.lat.toStringAsFixed(5)}, ${place.lon.toStringAsFixed(5)}',
              style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                FilledButton.icon(
                  key: const Key('nearby_place_set_origin'),
                  icon: const Icon(Icons.trip_origin, size: 16),
                  label: const Text('Set Origin'),
                  onPressed: widget.onSetPlannerOriginPlace == null
                      ? null
                      : () {
                          Navigator.of(ctx).pop();
                          widget.onSetPlannerOriginPlace!(place);
                        },
                ),
                OutlinedButton.icon(
                  key: const Key('nearby_place_set_dest'),
                  icon: const Icon(Icons.place, size: 16),
                  label: const Text('Set Dest'),
                  onPressed: widget.onSetPlannerDestinationPlace == null
                      ? null
                      : () {
                          Navigator.of(ctx).pop();
                          widget.onSetPlannerDestinationPlace!(place);
                        },
                ),
              ],
            ),
            const SizedBox(height: 10),
            const Text(
              PlaceSearchResponse.defaultAttributionText,
              style: TextStyle(fontSize: 10, color: Color(0xFF64748B)),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showOfflineMapSheet() async {
    OfflineMapManifest? latestManifest = _offlineMapManager.state.manifest;
    String? sheetError;
    bool checking = false;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => ListenableBuilder(
          listenable: _offlineMapManager,
          builder: (ctx, _) {
            final st = _offlineMapManager.state;
            final isBusy = checking || st.status == OfflineMapStatus.downloading;
            final sizeLabel = (st.manifest ?? latestManifest)?.sizeLabel ?? '<= 40 MB';

            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.offline_pin, color: HopHkTheme.accentTeal),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Offline Vector Map · 離線地圖',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: HopHkTheme.primaryInk,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.of(ctx).pop(),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    switch (st.status) {
                      OfflineMapStatus.ready =>
                        'Installed ($sizeLabel)${st.manifest != null ? ' · v${st.manifest!.version}' : ''}',
                      OfflineMapStatus.downloading =>
                        'Downloading ${((st.progress ?? 0) * 100).toStringAsFixed(0)}%...',
                      OfflineMapStatus.corrupt =>
                        'Corrupt file — using transit grid fallback.',
                      OfflineMapStatus.error =>
                        'Error — using transit grid fallback.',
                      OfflineMapStatus.absent =>
                        'Default transit grid (0 MB · zero network).',
                    },
                    key: const Key('offline_map_sheet_status'),
                    style: const TextStyle(fontSize: 13, color: Color(0xFF334155)),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Optional HK Protomaps v4 pack ($sizeLabel, z10–z15). Recommend Wi-Fi before downloading.',
                    style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                  ),
                  if (st.status == OfflineMapStatus.downloading) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(value: st.progress),
                  ],
                  if (sheetError != null || st.errorMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      sheetError ?? st.errorMessage!,
                      style: const TextStyle(fontSize: 12, color: Color(0xFFB91C1C)),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      FilledButton.icon(
                        key: const Key('nearby_offline_map_download'),
                        icon: const Icon(Icons.download, size: 16),
                        label: Text(st.isReady ? 'Re-download' : 'Download ($sizeLabel)'),
                        onPressed: isBusy
                            ? null
                            : () async {
                                setSheetState(() {
                                  checking = true;
                                  sheetError = null;
                                });
                                try {
                                  final m = await _offlineMapManager.fetchManifest();
                                  latestManifest = m;
                                  setSheetState(() => checking = false);
                                  await _offlineMapManager.downloadPack(m);
                                } catch (e) {
                                  setSheetState(() {
                                    checking = false;
                                    sheetError = 'Could not fetch map manifest: $e';
                                  });
                                }
                              },
                      ),
                      if (st.isReady || st.status == OfflineMapStatus.corrupt)
                        OutlinedButton.icon(
                          key: const Key('nearby_offline_map_delete'),
                          icon: const Icon(Icons.delete_outline, size: 16),
                          label: const Text('Remove offline map'),
                          onPressed: isBusy
                              ? null
                              : () async {
                                  await _offlineMapManager.deletePack();
                                },
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    AppConfig.offlineMapAttributionLabel,
                    style: TextStyle(fontSize: 10, color: Color(0xFF64748B)),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final activeTileProvider = widget.tileProvider ?? _ownedTileProvider;
    final offlineSt = _offlineMapManager.state;
    final usePmTiles = offlineSt.isReady && _pmTilesProvider != null && !_pmTilesOpenFailed;
    final showOfflineBadge = !usePmTiles &&
        (offlineSt.status == OfflineMapStatus.corrupt ||
            _pmTilesOpenFailed ||
            !widget.enableTiles ||
            _tileErrorSeen);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Nearby Stops & Map'),
        actions: [
          IconButton(
            key: const Key('nearby_offline_map_button'),
            tooltip: 'Offline map',
            icon: Icon(
              usePmTiles ? Icons.offline_pin : Icons.download_for_offline_outlined,
            ),
            onPressed: _showOfflineMapSheet,
          ),
          IconButton(
            key: const Key('nearby_search_button'),
            tooltip: 'Search stop or place',
            icon: const Icon(Icons.search),
            onPressed: _openPlaceOrStopSearch,
          ),
          IconButton(
            key: const Key('nearby_recenter_button'),
            tooltip: 'Center on Hong Kong',
            icon: const Icon(Icons.public),
            onPressed: _recenterHongKong,
          ),
          IconButton(
            key: const Key('nearby_gps_button'),
            tooltip: 'Use my location (foreground only)',
            icon: _locating
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: HopHkColors.of(context).cardSurface,
                    ),
                  )
                : const Icon(Icons.my_location),
            onPressed: _locating ? null : _onGpsPressed,
          ),
        ],
      ),
      body: Column(
        children: [
          _buildModeFilterBar(),
          if (_statusNotice != null)
            Container(
              key: const Key('nearby_status_banner'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              color: const Color(0xFFFFF7ED),
              child: Row(
                children: [
                  const Icon(
                    Icons.info_outline,
                    size: 16,
                    color: Color(0xFF9A3412),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _statusNotice!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF9A3412),
                      ),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    icon: const Icon(
                      Icons.close,
                      size: 16,
                      color: Color(0xFF9A3412),
                    ),
                    onPressed: () => setState(() => _statusNotice = null),
                  ),
                ],
              ),
            ),
          Expanded(
            child: Stack(
              children: [
                // Subtle offline grid painted behind tiles so offline/error states stay readable.
                const Positioned.fill(
                  child: CustomPaint(painter: _OfflineGridPainter()),
                ),
                FlutterMap(
                  mapController: _mapController,
                  options: MapOptions(
                    initialCenter: _center,
                    initialZoom: _zoom,
                    minZoom: 10.0,
                    maxZoom: 15.0,
                    onMapEvent: _onMapEvent,
                  ),
                  children: [
                    if (usePmTiles)
                      VectorTileLayer(
                        theme: buildDeclutteredProtomapsTheme(
                          brightness: Brightness.light,
                        ),
                        tileProviders: TileProviders({
                          'protomaps': _pmTilesProvider!,
                        }),
                        maximumZoom: 15,
                      )
                    else if (widget.enableTiles && activeTileProvider != null)
                      TileLayer(
                        urlTemplate: widget.tileUrlTemplate,
                        userAgentPackageName:
                            AppConfig.mapTileUserAgentPackageName,
                        tileProvider: activeTileProvider,
                        maxNativeZoom: 19,
                        keepBuffer: 1,
                        panBuffer: 0,
                        errorTileCallback: (tile, error, stackTrace) {
                          if (!_tileErrorSeen && mounted) {
                            setState(() => _tileErrorSeen = true);
                          }
                        },
                      ),
                    MarkerLayer(
                      markers: [
                        if (_userLocation != null)
                          Marker(
                            point: _userLocation!,
                            width: 24,
                            height: 24,
                            child: Container(
                              decoration: BoxDecoration(
                                color: const Color(0xFF2563EB),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: Colors.white,
                                  width: 3,
                                ),
                              ),
                            ),
                          ),
                        if (_selectedPlace != null)
                          Marker(
                            key: const Key('nearby_selected_place_marker'),
                            point: LatLng(
                              _selectedPlace!.lat,
                              _selectedPlace!.lon,
                            ),
                            width: 56,
                            height: 46,
                            child: GestureDetector(
                              onTap: () => _showPlaceSheet(_selectedPlace!),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: HopHkTheme.accentTeal,
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(
                                        color: Colors.white,
                                        width: 1.5,
                                      ),
                                    ),
                                    child: const Text(
                                      'PLACE',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 8,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                                  const Icon(
                                    Icons.location_pin,
                                    color: HopHkTheme.accentTeal,
                                    size: 24,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        for (final c in _clusters) _buildMarker(c),
                      ],
                    ),
                  ],
                ),
                Positioned(
                  bottom: 6,
                  right: 6,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: HopHkColors.of(context).cardSurface.withValues(alpha: 0.92),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: HopHkColors.of(context).cardBorder),
                    ),
                    child: Text(
                      usePmTiles
                          ? (offlineSt.manifest?.attribution ??
                              AppConfig.offlineMapAttributionLabel)
                          : AppConfig.mapTileAttributionLabel,
                      key: const Key('nearby_map_attribution'),
                      style: const TextStyle(
                        fontSize: 10,
                        color: Color(0xFF334155),
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
                if (showOfflineBadge)
                  Positioned(
                    bottom: 6,
                    left: 6,
                    child: Container(
                      key: const Key('nearby_offline_map_badge'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFF7ED).withValues(alpha: 0.95),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: const Color(0xFFFDBA74)),
                      ),
                      child: const Text(
                        AppConfig.offlineMapFallbackBadge,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF9A3412),
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  top: 8,
                  left: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: HopHkColors.of(context).cardSurface.withValues(alpha: 0.92),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: HopHkColors.of(context).cardBorder),
                    ),
                    child: Text(
                      'Zoom ${_zoom.toStringAsFixed(1)} · '
                      '${_zoom >= kExactPoleZoomThreshold ? 'Exact poles' : 'Clustered'}'
                      '${usePmTiles ? ' · Offline map' : (showOfflineBadge ? ' · Offline grid' : '')}',
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: HopHkTheme.primaryInk,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  top: 8,
                  right: 8,
                  child: Column(
                    children: [
                      _ZoomButton(
                        key: const Key('nearby_zoom_in'),
                        icon: Icons.add,
                        onPressed: () {
                          final next = math.min(15.0, _zoom + 1.0);
                          _reclusterTo(_center, next);
                        },
                      ),
                      const SizedBox(height: 6),
                      _ZoomButton(
                        key: const Key('nearby_zoom_out'),
                        icon: Icons.remove,
                        onPressed: () {
                          final next = math.max(10.0, _zoom - 1.0);
                          _reclusterTo(_center, next);
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          _buildNearbyListPanel(),
        ],
      ),
    );
  }

  Widget _buildModeFilterBar() {
    return Material(
      color: HopHkColors.of(context).cardSurface,
      child: SizedBox(
        height: 46,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          itemCount: _modeChips.length,
          separatorBuilder: (_, _) => const SizedBox(width: 6),
          itemBuilder: (_, i) {
            final spec = _modeChips[i];
            final selected = _selectedMode == spec.code;
            return FilterChip(
              key: Key('nearby_mode_chip_${spec.code}'),
              avatar: Icon(spec.icon, size: 15),
              label: Text(spec.label, style: const TextStyle(fontSize: 12)),
              selected: selected,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => _selectMode(spec.code),
            );
          },
        ),
      ),
    );
  }

  Marker _buildMarker(StopCluster cluster) {
    if (cluster.isCluster) {
      final modeSummary = cluster.modeCounts.entries
          .take(2)
          .map((e) => _shortModeSuffix(e.key))
          .join('/');
      return Marker(
        key: Key('map_marker_${cluster.id}'),
        point: LatLng(cluster.lat, cluster.lon),
        width: 56,
        height: 46,
        child: GestureDetector(
          onTap: () => _onClusterTap(cluster),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(
              color: HopHkTheme.primaryInk,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: Colors.white, width: 2),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x33000000),
                  blurRadius: 4,
                  offset: Offset(0, 2),
                ),
              ],
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  '${cluster.count}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    height: 1.0,
                  ),
                ),
                Text(
                  modeSummary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFE2E8F0),
                    fontSize: 8,
                    fontWeight: FontWeight.w600,
                    height: 1.1,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final stop = cluster.representative;
    final color = _colorForMode(stop.mode);
    final suffix = _shortModeSuffix(stop.mode);
    return Marker(
      key: Key('map_marker_${cluster.id}'),
      point: LatLng(cluster.lat, cluster.lon),
      width: 44,
      height: 38,
      child: GestureDetector(
        onTap: () => _onClusterTap(cluster),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.white, width: 1.5),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x33000000),
                    blurRadius: 3,
                    offset: Offset(0, 1),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(_iconForMode(stop.mode), size: 12, color: Colors.white),
                  const SizedBox(width: 2),
                  Text(
                    suffix.substring(0, math.min(2, suffix.length)),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 8,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNearbyListPanel() {
    final panelHeight = _sheetExpanded ? 320.0 : 196.0;
    return Material(
      key: const Key('nearby_list_panel'),
      color: HopHkColors.of(context).cardSurface,
      child: Container(
        height: panelHeight,
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: HopHkColors.of(context).cardBorder)),
        ),
        child: Column(
        children: [
          InkWell(
            key: const Key('nearby_list_header'),
            onTap: () => setState(() => _sheetExpanded = !_sheetExpanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                children: [
                  const Icon(
                    Icons.near_me_outlined,
                    size: 16,
                    color: HopHkTheme.primaryInk,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Nearby Stops (${_nearbyStops.length}) · within ${widget.nearbyRadiusMeters.round()}m',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: HopHkTheme.primaryInk,
                      ),
                    ),
                  ),
                  Icon(
                    _sheetExpanded
                        ? Icons.keyboard_arrow_down
                        : Icons.keyboard_arrow_up,
                    size: 20,
                    color: HopHkTheme.primaryInk,
                  ),
                ],
              ),
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _nearbyStops.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(16),
                      child: Text(
                        'No stops found in this area and mode filter. Pan or zoom out to explore.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Color(0xFF64748B), fontSize: 13),
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: _nearbyStops.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final info = _nearbyStops[i];
                      final s = info.stop;
                      final dis = info.disambiguatorLabel;
                      return ListTile(
                        key: Key('nearby_stop_tile_${s.stopUid}'),
                        dense: true,
                        leading: CircleAvatar(
                          radius: 17,
                          backgroundColor: _colorForMode(s.mode),
                          child: Icon(
                            _iconForMode(s.mode),
                            size: 17,
                            color: Colors.white,
                          ),
                        ),
                        title: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '${s.nameEn.isNotEmpty ? s.nameEn : s.stopUid} '
                                '[${_shortModeSuffix(s.mode)}]',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              info.formattedDistance,
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: HopHkTheme.accentTeal,
                              ),
                            ),
                          ],
                        ),
                        subtitle: Text(
                          '${s.nameZh.isNotEmpty ? '${s.nameZh} · ' : ''}${s.operatorCode}'
                          '${dis.isNotEmpty ? ' · $dis' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                        onTap: () => _showPolesSheet([s]),
                      );
                    },
                  ),
          ),
        ],
        ),
      ),
    );
  }
}

class _ZoomButton extends StatelessWidget {
  const _ZoomButton({
    super.key,
    required this.icon,
    required this.onPressed,
  });

  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: HopHkColors.of(context).cardSurface.withValues(alpha: 0.94),
      elevation: 1,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(icon, size: 18, color: HopHkTheme.primaryInk),
        ),
      ),
    );
  }
}

class _OfflineGridPainter extends CustomPainter {
  const _OfflineGridPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final bg = Paint()..color = const Color(0xFFEEF2F6);
    canvas.drawRect(Offset.zero & size, bg);

    final grid = Paint()
      ..color = const Color(0xFFD6DEE8)
      ..strokeWidth = 1.0;
    const step = 36.0;
    for (double x = 0; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
    }
    for (double y = 0; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _PoleDetailSheet extends StatelessWidget {
  const _PoleDetailSheet({
    required this.details,
    required this.onOpenEta,
    required this.onSetOrigin,
    required this.onSetDestination,
  });

  final List<NearbyStopInfo> details;
  final void Function(NearbyStopInfo detail, TransitRoute route) onOpenEta;
  final ValueChanged<TransitStop> onSetOrigin;
  final ValueChanged<TransitStop> onSetDestination;

  @override
  Widget build(BuildContext context) {
    // Group physical poles by mode/operator (preserving each individual pole!).
    final grouped = <String, List<NearbyStopInfo>>{};
    for (final d in details) {
      final key = '${_shortModeSuffix(d.stop.mode)} · ${d.stop.operatorCode}';
      grouped.putIfAbsent(key, () => []).add(d);
    }
    final groupKeys = grouped.keys.toList()..sort();

    return SizedBox(
      height: math.min(540.0, 220.0 + details.length * 165.0),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    details.length == 1
                        ? 'Physical Stop Pole'
                        : 'Stop Poles (${details.length})',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: HopHkTheme.primaryInk,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(12),
              children: [
                for (final key in groupKeys) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
                    child: Text(
                      key,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF475569),
                      ),
                    ),
                  ),
                  for (final detail in grouped[key]!) ...[
                    _buildPoleCard(context, detail),
                    const SizedBox(height: 10),
                  ],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPoleCard(BuildContext context, NearbyStopInfo detail) {
    final s = detail.stop;
    final dis = detail.disambiguatorLabel;
    return Card(
      key: Key('pole_detail_card_${s.stopUid}'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CircleAvatar(
                  radius: 17,
                  backgroundColor: _colorForMode(s.mode),
                  child: Icon(
                    _iconForMode(s.mode),
                    size: 17,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${stripConcessionParenthetical(s.nameEn.isNotEmpty ? s.nameEn : s.stopUid)} '
                        '[${_shortModeSuffix(s.mode)}]',
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (s.nameZh.isNotEmpty && s.nameZh != s.nameEn)
                        Text(
                          stripConcessionParenthetical(s.nameZh),
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF475569),
                          ),
                        ),
                      const SizedBox(height: 2),
                      Text(
                        '${s.operatorCode}'
                        '${dis.isNotEmpty ? ' · $dis' : ''}'
                        '${detail.distanceMeters > 0 ? ' · ${detail.formattedDistance} (~${AppPreferencesController.estimateWalkMinutes(detail.distanceMeters, AppPreferencesScope.maybeOf(context)?.walkSpeedMps ?? AppPreferencesController.defaultWalkSpeedMps)} min walk)' : ''}',
                        style: const TextStyle(
                          fontSize: 11,
                          color: Color(0xFF64748B),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                OutlinedButton.icon(
                  key: Key('pole_set_origin_${s.stopUid}'),
                  icon: const Icon(Icons.trip_origin, size: 15),
                  label: const Text('Set Origin', style: TextStyle(fontSize: 12)),
                  onPressed: () => onSetOrigin(s),
                ),
                OutlinedButton.icon(
                  key: Key('pole_set_dest_${s.stopUid}'),
                  icon: const Icon(Icons.place, size: 15),
                  label: const Text('Set Dest', style: TextStyle(fontSize: 12)),
                  onPressed: () => onSetDestination(s),
                ),
              ],
            ),
            if (detail.servingRoutes.isNotEmpty) ...[
              const SizedBox(height: 8),
              const Text(
                'Serving routes (tap for ETA)',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF475569),
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final r in detail.servingRoutes)
                    InkWell(
                      key: Key('pole_route_eta_${s.stopUid}_${r.routeUid}'),
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => onOpenEta(detail, r),
                      child: OperatorRouteBadge(
                        operatorCode: r.operatorCode,
                        routeCode: r.routeCode,
                        compact: true,
                      ),
                    ),
                ],
              ),
            ] else ...[
              const SizedBox(height: 6),
              const Text(
                'No active serving routes linked to this pole in the local DB.',
                style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

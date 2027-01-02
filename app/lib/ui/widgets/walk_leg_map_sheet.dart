import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../../config/app_config.dart';
import '../../map/offline_map_manager.dart';
import '../../map/offline_ped_graph_manager.dart';
import '../../map/offline_pmtiles_theme.dart';
import '../../map/offline_vector_map_adapter.dart';
import '../../map/ped_route_service.dart';
import '../../map/pedestrian_pathfinder.dart';
import '../../places/smart_search_utils.dart';
import '../../routing/walk_estimator.dart';
import '../theme/hophk_theme.dart';
import '../timeline_formatters.dart';

/// Label displayed when no actual pedestrian footpath path could be resolved.
const String kWalkLegSchematicLabel = '示意步行方向';

/// Label displayed when the route polyline follows actual CSDI footpaths.
const String kWalkLegActualFootpathLabel = '實際行人路路線';

bool _isValidCoord(double? lat, double? lon) {
  if (lat == null || lon == null) return false;
  if (!lat.isFinite || !lon.isFinite) return false;
  if (lat == 0.0 && lon == 0.0) return false;
  return lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180;
}

/// Returns `true` when walk start/end coordinates are close enough that
/// 32 px endpoint pins would visually collide at normal street zoom.
bool shouldDeclutterWalkMarkers(
  LatLng start,
  LatLng end, {
  double thresholdMeters = 60.0,
}) {
  final meters = const Distance().as(LengthUnit.Meter, start, end);
  return meters < thresholdMeters;
}

/// Returns `true` for outdoor walk legs with valid distinct start/end coordinates.
///
/// Returns `false` ONLY for:
/// - `isMtrInterchange` (`站內轉乘`)
/// - true same-stop (`fromStopId == toStopId` or `distanceMeters <= 0`)
/// - missing / invalid coordinates
bool canShowWalkLegMap({
  required bool isMtrInterchange,
  required String fromStopId,
  required String toStopId,
  required double distanceMeters,
  bool isSameStopTransfer = false,
  double? startLat,
  double? startLon,
  double? endLat,
  double? endLon,
}) {
  if (isMtrInterchange || isSameStopTransfer) return false;
  if (distanceMeters <= 0) return false;
  if (fromStopId.trim().isNotEmpty && fromStopId == toStopId) return false;
  if (!_isValidCoord(startLat, startLon) || !_isValidCoord(endLat, endLon)) {
    return false;
  }
  return true;
}

/// Full-screen walk route map with offline PMTiles basemap (zero online `TileLayer`).
///
/// - Renders pre-evaluated [walkResult] directly with zero duplicate pathfinding.
/// - Calls online [PedRouteService] ONLY when [walkResult.source] is `haversine`
///   and no offline pedestrian graph is available.
/// - Displays `示意步行方向` ONLY when `source == WalkSource.haversine`.
class WalkLegMapScreen extends StatefulWidget {
  const WalkLegMapScreen({
    super.key,
    required this.fromLabel,
    required this.toLabel,
    required this.start,
    required this.end,
    required this.durationMinutes,
    required this.distanceMeters,
    this.hint,
    this.offlineMapManager,
    this.offlinePedGraphManager,
    this.pathfinder,
    this.pedRouteService,
    this.walkResult,
    this.walkContext,
    this.onWalkResultResolved,
  });

  final String fromLabel;
  final String toLabel;
  final LatLng start;
  final LatLng end;
  final int durationMinutes;
  final int distanceMeters;
  final String? hint;
  final OfflineMapManager? offlineMapManager;
  final OfflinePedGraphManager? offlinePedGraphManager;
  final PedestrianPathfinder? pathfinder;
  final PedRouteService? pedRouteService;
  final WalkResult? walkResult;
  final WalkContext? walkContext;
  final ValueChanged<WalkResult>? onWalkResultResolved;

  @override
  State<WalkLegMapScreen> createState() => _WalkLegMapScreenState();
}

/// Backward-compatible wrapper alias for callers/tests referencing `WalkLegMapSheet`.
class WalkLegMapSheet extends StatelessWidget {
  const WalkLegMapSheet({
    super.key,
    required this.fromLabel,
    required this.toLabel,
    required this.start,
    required this.end,
    required this.durationMinutes,
    required this.distanceMeters,
    this.hint,
    this.offlineMapManager,
    this.offlinePedGraphManager,
    this.pathfinder,
    this.pedRouteService,
    this.walkResult,
    this.walkContext,
    this.onWalkResultResolved,
  });

  final String fromLabel;
  final String toLabel;
  final LatLng start;
  final LatLng end;
  final int durationMinutes;
  final int distanceMeters;
  final String? hint;
  final OfflineMapManager? offlineMapManager;
  final OfflinePedGraphManager? offlinePedGraphManager;
  final PedestrianPathfinder? pathfinder;
  final PedRouteService? pedRouteService;
  final WalkResult? walkResult;
  final WalkContext? walkContext;
  final ValueChanged<WalkResult>? onWalkResultResolved;

  @override
  Widget build(BuildContext context) {
    return WalkLegMapScreen(
      fromLabel: fromLabel,
      toLabel: toLabel,
      start: start,
      end: end,
      durationMinutes: durationMinutes,
      distanceMeters: distanceMeters,
      hint: hint,
      offlineMapManager: offlineMapManager,
      offlinePedGraphManager: offlinePedGraphManager,
      pathfinder: pathfinder,
      pedRouteService: pedRouteService,
      walkResult: walkResult,
      walkContext: walkContext,
      onWalkResultResolved: onWalkResultResolved,
    );
  }
}

class _WalkLegMapScreenState extends State<WalkLegMapScreen> {
  final MapController _mapController = MapController();
  LocalPmTilesVectorTileProvider? _pmTilesProvider;
  String? _loadedPmTilesPath;
  WalkResult? _activeResult;
  int _resolveSeq = 0;

  @override
  void initState() {
    super.initState();
    _syncPmTiles();
    _resolveFootpath();
  }

  @override
  void dispose() {
    _pmTilesProvider?.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant WalkLegMapScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.offlineMapManager != widget.offlineMapManager) {
      _syncPmTiles();
    }
    if (oldWidget.walkResult != widget.walkResult ||
        oldWidget.pathfinder != widget.pathfinder ||
        oldWidget.offlinePedGraphManager != widget.offlinePedGraphManager ||
        oldWidget.pedRouteService != widget.pedRouteService ||
        oldWidget.start != widget.start ||
        oldWidget.end != widget.end) {
      _resolveFootpath();
    }
  }

  void _syncPmTiles() {
    final mgr = widget.offlineMapManager;
    if (mgr == null) return;
    final st = mgr.state;
    if (!st.isReady || st.packPath == null) {
      _pmTilesProvider?.dispose();
      _pmTilesProvider = null;
      _loadedPmTilesPath = null;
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
        _pmTilesProvider?.dispose();
        setState(() => _pmTilesProvider = null);
      }),
    );
  }

  WalkResult _fromPathResult(WalkPathResult res, WalkSource source) {
    final distM = math.max(1.0, res.distanceMeters);
    final baseCtx = widget.walkContext;
    final mergedCtx = baseCtx != null
        ? WalkContext(
            config: baseCtx.config,
            fromId: baseCtx.fromId,
            toId: baseCtx.toId,
            slopeFactor: baseCtx.slopeFactor,
            fromElevationM: baseCtx.fromElevationM,
            toElevationM: baseCtx.toElevationM,
            cumulativeClimbM:
                res.hasElevationProfile ? res.cumulativeClimbMeters : baseCtx.cumulativeClimbM,
            cumulativeDescentM:
                res.hasElevationProfile ? res.cumulativeDescentMeters : baseCtx.cumulativeDescentM,
            isElderly: baseCtx.isElderly,
            hardSlope: baseCtx.hardSlope,
            walkPenalties: baseCtx.walkPenalties,
            stopElevations: baseCtx.stopElevations,
          )
        : WalkContext(
            cumulativeClimbM: res.hasElevationProfile ? res.cumulativeClimbMeters : null,
            cumulativeDescentM: res.hasElevationProfile ? res.cumulativeDescentMeters : null,
          );
    final computed = computeWalkResultForDistance(
      effectiveMeters: distM,
      runMeters: distM,
      ctx: mergedCtx,
      polyline: res.points,
      source: source,
    );
    return computed;
  }

  void _fitRouteBounds(List<LatLng> pts) {
    if (pts.length < 2) return;
    try {
      final bounds = LatLngBounds.fromPoints(pts);
      _mapController.fitCamera(
        CameraFit.bounds(
          bounds: bounds,
          padding: const EdgeInsets.fromLTRB(56, 72, 56, 180),
        ),
      );
    } catch (_) {
      // Safe when MapController is not yet attached in headless tests.
    }
  }

  void _resolveFootpath() {
    final seq = ++_resolveSeq;
    final supplied = widget.walkResult;
    if (supplied != null && supplied.source != WalkSource.haversine) {
      _activeResult = supplied;
      return;
    }

    _activeResult = supplied ??
        WalkResult(
          distanceM: widget.distanceMeters,
          durationSec: widget.durationMinutes * 60,
          polyline: [widget.start, widget.end],
          source: WalkSource.haversine,
        );

    final directPf = widget.pathfinder;
    final pedSvc = widget.pedRouteService ?? PedRouteService.shared;
    if (directPf != null) {
      final path = directPf.findPath(widget.start, widget.end);
      if (path.isActualFootpath) {
        final resolved = _fromPathResult(path, WalkSource.pedGraph);
        _activeResult = resolved;
        widget.onWalkResultResolved?.call(resolved);
        return;
      }
      unawaited(_fetchPedRouteFallback(pedSvc, seq));
      return;
    }

    final pedMgr = widget.offlinePedGraphManager;
    if (pedMgr != null && pedMgr.state.isReady) {
      unawaited(
        pedMgr.loadPathfinder().then((pf) async {
          if (!mounted || seq != _resolveSeq) return;
          if (pf != null) {
            final result = pf.findPath(widget.start, widget.end);
            if (result.isActualFootpath) {
              final resolved = _fromPathResult(result, WalkSource.pedGraph);
              setState(() {
                _activeResult = resolved;
              });
              widget.onWalkResultResolved?.call(resolved);
              _fitRouteBounds(result.points);
              return;
            }
          }
          await _fetchPedRouteFallback(pedSvc, seq);
        }),
      );
      return;
    }
    unawaited(_fetchPedRouteFallback(pedSvc, seq));
  }

  Future<void> _fetchPedRouteFallback(PedRouteService pedSvc, int seq) async {
    final res = await pedSvc.fetchRoute(
      widget.start,
      widget.end,
      expectedDistanceMeters: widget.distanceMeters.toDouble(),
    );
    if (!mounted || seq != _resolveSeq) return;
    if (res.fromPedRoute && res.path.isActualFootpath) {
      final resolved = _fromPathResult(res.path, WalkSource.pedRouteOnline);
      setState(() {
        _activeResult = resolved;
      });
      widget.onWalkResultResolved?.call(resolved);
      _fitRouteBounds(res.path.points);
    }
  }

  void _resetCompass() {
    try {
      _mapController.rotate(0);
    } catch (_) {
      // Safe when MapController is not yet attached in headless tests.
    }
  }

  void _zoomBy(double delta) {
    try {
      final cam = _mapController.camera;
      final nextZoom = clampOfflineMapZoom(cam.zoom + delta);
      _mapController.move(cam.center, nextZoom);
    } catch (_) {
      // Safe when MapController is not yet attached in headless tests.
    }
  }

  @override
  Widget build(BuildContext context) {
    final active = _activeResult ??
        WalkResult(
          distanceM: widget.distanceMeters,
          durationSec: widget.durationMinutes * 60,
          polyline: [widget.start, widget.end],
          source: WalkSource.haversine,
        );
    final isSchematic = active.source == WalkSource.haversine;
    final isActual = !isSchematic;
    final fromPedRoute = active.source == WalkSource.pedRouteOnline;
    final pts = active.polyline;
    final routePoints = (pts != null && pts.length >= 2)
        ? pts
        : <LatLng>[widget.start, widget.end];
    final bounds = LatLngBounds.fromPoints(routePoints);
    final usePmTiles = _pmTilesProvider != null;
    final displayDistM =
        active.distanceM > 0 ? active.distanceM : widget.distanceMeters;
    final displayDurMin = active.durationSec > 0
        ? (active.durationSec / 60).round().clamp(1, 120)
        : widget.durationMinutes;
    final statusLabel =
        isActual ? kWalkLegActualFootpathLabel : kWalkLegSchematicLabel;

    final colors = HopHkColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: colors.surfaceBg,
      appBar: AppBar(
        title: Text(
          '步行路線',
          key: const Key('walk_leg_map_title'),
          style: TextStyle(color: colors.textPrimary),
        ),
        backgroundColor: colors.cardSurface,
        foregroundColor: colors.textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: FlutterMap(
              key: const Key('walk_leg_flutter_map'),
              mapController: _mapController,
              options: MapOptions(
                initialCameraFit: CameraFit.bounds(
                  bounds: bounds,
                  padding: const EdgeInsets.fromLTRB(56, 72, 56, 180),
                ),
                minZoom: kOfflineMapMinZoom,
                maxZoom: kOfflineMapMaxZoom,
                interactionOptions: const InteractionOptions(
                  flags: InteractiveFlag.all,
                ),
                backgroundColor: colors.etaStaleBg,
              ),
              children: [
                if (usePmTiles)
                  HopHkOfflineVectorLayer(
                    key: const Key('walk_leg_pmtiles_layer'),
                    provider: _pmTilesProvider!,
                  ),
                PolylineLayer(
                  key: const Key('walk_leg_polyline_layer'),
                  polylines: [
                    if (isActual)
                      Polyline(
                        points: routePoints,
                        color: const Color(0xFF0F172A),
                        strokeWidth: 7.0,
                        pattern: const StrokePattern.solid(),
                      ),
                    Polyline(
                      points: routePoints,
                      color: colors.accentTeal,
                      strokeWidth: isActual ? 4.8 : 4.0,
                      pattern: isActual
                          ? const StrokePattern.solid()
                          : StrokePattern.dashed(
                              segments: const [10, 6],
                            ),
                    ),
                  ],
                ),
                MarkerLayer(
                  key: const Key('walk_leg_marker_layer'),
                  markers: [
                    Marker(
                      point: widget.start,
                      width: 32,
                      height: 32,
                      alignment: Alignment.center,
                      child: Transform.translate(
                        offset: shouldDeclutterWalkMarkers(
                          widget.start,
                          widget.end,
                        )
                            ? const Offset(-18, 0)
                            : Offset.zero,
                        child: Container(
                          key: const Key('walk_map_start_marker'),
                          decoration: BoxDecoration(
                            color: HopHkTheme.accentTeal,
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 2.2),
                            boxShadow: const [
                              BoxShadow(
                                color: Color(0x33000000),
                                blurRadius: 4,
                                offset: Offset(0, 1),
                              ),
                            ],
                          ),
                          child: const Icon(
                            Icons.directions_walk_rounded,
                            size: 18,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                    Marker(
                      point: widget.end,
                      width: 32,
                      height: 32,
                      alignment: Alignment.center,
                      child: Transform.translate(
                        offset: shouldDeclutterWalkMarkers(
                          widget.start,
                          widget.end,
                        )
                            ? const Offset(18, 0)
                            : Offset.zero,
                        child: Container(
                          key: const Key('walk_map_end_marker'),
                          decoration: BoxDecoration(
                            color: const Color(0xFF15803D),
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.white, width: 2.2),
                            boxShadow: const [
                              BoxShadow(
                                color: Color(0x33000000),
                                blurRadius: 4,
                                offset: Offset(0, 1),
                              ),
                            ],
                          ),
                          child: const Icon(
                            Icons.place_rounded,
                            size: 18,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          // Top-right North / compass reset button.
          Positioned(
            top: 12,
            right: 12,
            child: _WalkMapControlButton(
              key: const Key('walk_map_compass_btn'),
              tooltip: '重設北向',
              icon: Icons.explore_outlined,
              onPressed: _resetCompass,
            ),
          ),
          // Bottom-right + / - zoom buttons above floating info card.
          Positioned(
            right: 12,
            bottom: 148,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _WalkMapControlButton(
                  key: const Key('walk_map_zoom_in_btn'),
                  tooltip: '放大',
                  icon: Icons.add_rounded,
                  onPressed: () => _zoomBy(1.0),
                ),
                const SizedBox(height: 8),
                _WalkMapControlButton(
                  key: const Key('walk_map_zoom_out_btn'),
                  tooltip: '縮小',
                  icon: Icons.remove_rounded,
                  onPressed: () => _zoomBy(-1.0),
                ),
              ],
            ),
          ),
          // Bottom floating info card.
          Positioned(
            left: 12,
            right: 12,
            bottom: 12,
            child: SafeArea(
              top: false,
              child: Container(
                key: const Key('walk_map_info_card'),
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                decoration: BoxDecoration(
                  color: colors.cardSurface.withValues(alpha: 0.96),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: colors.cardBorder),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x1F000000),
                      blurRadius: 12,
                      offset: Offset(0, 4),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${simplifyTransitDisplayName(stripConcessionParenthetical(widget.fromLabel))} → ${simplifyTransitDisplayName(stripConcessionParenthetical(widget.toLabel))}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      active.elevationGainM >= 10.0
                          ? '約 $displayDurMin 分鐘 · 約 $displayDistM 米 · 上坡 +${active.elevationGainM.round()} 米'
                          : '約 $displayDurMin 分鐘 · 約 $displayDistM 米',
                      key: const Key('walk_leg_map_summary'),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: colors.textSecondary,
                      ),
                    ),
                    if (widget.hint != null &&
                        widget.hint!.trim().isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        widget.hint!,
                        key: const Key('walk_leg_map_hint'),
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.textSecondary,
                        ),
                      ),
                    ],
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Container(
                          key: const Key('walk_leg_schematic_badge'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: isActual
                                ? colors.etaLiveBg
                                : colors.etaStaleBg,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: isActual
                                  ? colors.accentTeal
                                  : colors.cardBorder,
                            ),
                          ),
                          child: Text(
                            statusLabel,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: isActual
                                  ? colors.etaLiveFg
                                  : colors.textSecondary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            fromPedRoute
                                ? kPedRouteAttributionZh
                                : (isActual
                                    ? AppConfig.offlinePedGraphAttributionLabel
                                    : (usePmTiles
                                        ? AppConfig.offlineMapAttributionLabel
                                        : '離線網格底圖')),
                            key: const Key('walk_leg_attribution_text'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              color: colors.textMuted,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _WalkMapControlButton extends StatelessWidget {
  const _WalkMapControlButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = HopHkColors.of(context);
    return Material(
      color: colors.cardSurface.withValues(alpha: 0.92),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: colors.cardBorder),
      ),
      elevation: 2,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onPressed,
        child: Tooltip(
          message: tooltip,
          child: SizedBox(
            width: 40,
            height: 40,
            child: Icon(
              icon,
              size: 20,
              color: colors.textPrimary,
            ),
          ),
        ),
      ),
    );
  }
}

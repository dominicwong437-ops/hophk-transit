import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/models.dart';
import '../../map/location_provider.dart';
import '../../map/offline_map_manager.dart';
import '../../map/offline_pmtiles_theme.dart';
import '../../map/offline_vector_map_adapter.dart';
import '../../map/route_shape.dart';
import '../../map/stop_dot_declutter.dart';
import '../theme/hophk_theme.dart';

/// Compact route-shape preview map card for a single route/leg.
///
/// - `source_type == 'csdi'`: dark casing polyline underneath solid
///   operator-colored polyline, no schematic badge.
/// - `source_type == 'schematic'` (or absent-table stop-to-stop fallback):
///   distinct dashed polyline + concise `示意路線 · Schematic` badge.
/// - 100% offline: uses local PMTiles with decluttered theme (no POI/shop labels)
///   when downloaded; otherwise neutral background grid (ZERO HTTP TileLayer calls).
class RouteShapeMapCard extends StatefulWidget {
  const RouteShapeMapCard({
    super.key,
    required this.shape,
    this.lineColor = const Color(0xFF0369A1),
    this.height = 220,
    this.offlineMapManager,
    this.stops = const [],
    this.selectedStopSeq,
    this.onStopSelected,
    this.locationProvider,
    this.gpsEnabled = true,
    this.boardingStopUid,
    this.alightingStopUid,
    this.fullscreenTitle,
    this.isFullScreen = false,
  });

  final RouteShape shape;
  final Color lineColor;
  final double height;
  final OfflineMapManager? offlineMapManager;
  final List<RouteStopEntry> stops;
  final int? selectedStopSeq;
  final ValueChanged<int>? onStopSelected;
  final LocationProvider? locationProvider;
  final bool gpsEnabled;
  final String? boardingStopUid;
  final String? alightingStopUid;
  final String? fullscreenTitle;
  final bool isFullScreen;

  @override
  State<RouteShapeMapCard> createState() => _RouteShapeMapCardState();
}

class _RouteShapeMapCardState extends State<RouteShapeMapCard> {
  final MapController _mapController = MapController();
  LocalPmTilesVectorTileProvider? _pmTilesProvider;
  String? _loadedPath;
  LatLng? _userLocation;
  double? _currentZoom;

  @override
  void initState() {
    super.initState();
    widget.offlineMapManager?.addListener(_syncPmTiles);
    _syncPmTiles();
  }

  @override
  void didUpdateWidget(covariant RouteShapeMapCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.offlineMapManager != widget.offlineMapManager) {
      oldWidget.offlineMapManager?.removeListener(_syncPmTiles);
      widget.offlineMapManager?.addListener(_syncPmTiles);
      _syncPmTiles();
    }
    if (widget.selectedStopSeq != null &&
        widget.selectedStopSeq != oldWidget.selectedStopSeq) {
      _centerOnStopSeq(widget.selectedStopSeq!);
    }
  }

  @override
  void dispose() {
    widget.offlineMapManager?.removeListener(_syncPmTiles);
    _pmTilesProvider?.dispose();
    super.dispose();
  }

  void _syncPmTiles() {
    final mgr = widget.offlineMapManager;
    if (mgr == null) return;
    final st = mgr.state;
    if (!st.isReady || st.packPath == null) {
      _pmTilesProvider?.dispose();
      if (_pmTilesProvider != null && mounted) {
        setState(() {
          _pmTilesProvider = null;
          _loadedPath = null;
        });
      } else {
        _pmTilesProvider = null;
        _loadedPath = null;
      }
      return;
    }
    if (_loadedPath == st.packPath && _pmTilesProvider != null) return;
    final path = st.packPath!;
    _loadedPath = path;
    unawaited(
      LocalPmTilesVectorTileProvider.fromSource(path).then((provider) {
        if (!mounted || _loadedPath != path) {
          provider.dispose();
          return;
        }
        _pmTilesProvider?.dispose();
        setState(() => _pmTilesProvider = provider);
      }).catchError((_) {
        if (!mounted || _loadedPath != path) return;
        _pmTilesProvider?.dispose();
        setState(() => _pmTilesProvider = null);
      }),
    );
  }

  void _centerOnStopSeq(int seq) {
    final match = widget.stops.where((e) => e.seq == seq);
    if (match.isEmpty) return;
    final stop = match.first.stop;
    final target = LatLng(stop.lat, stop.lon);
    try {
      final zoom = _mapController.camera.zoom;
      _mapController.move(target, zoom < 14.5 ? 15.0 : zoom);
    } catch (_) {
      // Safe when MapController is not yet attached in headless tests.
    }
  }

  void _resetCompass() {
    try {
      _mapController.rotate(0);
    } catch (_) {
      // Safe when MapController is not yet attached.
    }
  }

  void _zoomBy(double delta) {
    try {
      final cam = _mapController.camera;
      final nextZoom = clampOfflineMapZoom(cam.zoom + delta);
      _mapController.move(cam.center, nextZoom);
    } catch (_) {
      // Safe when MapController is not yet attached.
    }
  }

  void _fitBounds(LatLngBounds bounds) {
    try {
      _mapController.fitCamera(
        CameraFit.bounds(
          bounds: bounds,
          padding: const EdgeInsets.all(24),
        ),
      );
    } catch (_) {
      // Safe when MapController is not yet attached.
    }
  }

  Future<void> _locateUser() async {
    if (!widget.gpsEnabled) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('GPS 定位已關閉，請於「設定」開啟')),
      );
      return;
    }
    final provider =
        widget.locationProvider ?? const GeolocatorLocationProvider();
    final res = await provider.requestCurrentPosition();
    if (!mounted) return;
    if (!res.hasValidCoordinates) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(res.message ?? '無法取得目前位置')),
      );
      return;
    }
    final pos = LatLng(res.lat!, res.lon!);
    setState(() => _userLocation = pos);
    try {
      _mapController.move(pos, 15.0);
    } catch (_) {
      // Safe when MapController is not yet attached.
    }
  }

  Color _contrastTextColor(Color bg) {
    return bg.computeLuminance() > 0.5
        ? const Color(0xFF0F172A)
        : Colors.white;
  }

  double _estimateBoundsZoom(
    LatLngBounds bounds, {
    required double viewportWidth,
    required double viewportHeight,
  }) {
    final w = viewportWidth > 64 ? viewportWidth : 300.0;
    final h = viewportHeight > 64 ? viewportHeight : 160.0;
    final ne = mercatorWorldPixel(bounds.north, bounds.east, 0);
    final sw = mercatorWorldPixel(bounds.south, bounds.west, 0);
    final dx = (ne.$1 - sw.$1).abs();
    final dy = (sw.$2 - ne.$2).abs();
    if (dx <= 1e-9 && dy <= 1e-9) return kOfflineMapMaxZoom;
    final zx = dx > 1e-9 ? math.log(w / dx) / math.ln2 : kOfflineMapMaxZoom;
    final zy = dy > 1e-9 ? math.log(h / dy) / math.ln2 : kOfflineMapMaxZoom;
    return clampOfflineMapZoom(math.min(zx, zy));
  }

  void _openFullScreen() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (routeContext) {
          final colors = HopHkColors.of(routeContext);
          return Scaffold(
            backgroundColor: colors.surfaceBg,
            appBar: AppBar(
              backgroundColor: colors.cardSurface,
              foregroundColor: colors.textPrimary,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              title: Text(
                widget.fullscreenTitle ?? '路線地圖',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: colors.textPrimary,
                ),
              ),
            ),
            body: SafeArea(
              top: false,
              child: RouteShapeMapCard(
                shape: widget.shape,
                lineColor: widget.lineColor,
                offlineMapManager: widget.offlineMapManager,
                stops: widget.stops,
                selectedStopSeq: widget.selectedStopSeq,
                onStopSelected: widget.onStopSelected,
                locationProvider: widget.locationProvider,
                gpsEnabled: widget.gpsEnabled,
                boardingStopUid: widget.boardingStopUid,
                alightingStopUid: widget.alightingStopUid,
                fullscreenTitle: widget.fullscreenTitle,
                isFullScreen: true,
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pts = widget.shape.points;
    if (pts.length < 2) {
      return const SizedBox.shrink();
    }

    final colors = HopHkColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isSchematic = widget.shape.isSchematic;
    final hasBoardingOrAlighting =
        widget.boardingStopUid != null || widget.alightingStopUid != null;
    final bounds = LatLngBounds.fromPoints(pts);

    final polylines = <Polyline>[
      if (!isSchematic)
        Polyline(
          points: pts,
          color: const Color(0xFF1E293B),
          strokeWidth: 7.0,
          pattern: const StrokePattern.solid(),
        ),
      Polyline(
        points: pts,
        color: isSchematic ? colors.textMuted : widget.lineColor,
        strokeWidth: isSchematic ? 3.5 : 4.5,
        pattern: isSchematic
            ? StrokePattern.dashed(segments: const [10, 6])
            : const StrokePattern.solid(),
      ),
    ];

    final unselectedFg = _contrastTextColor(widget.lineColor);

    final effectiveZoom = _currentZoom ??
        _estimateBoundsZoom(
          bounds,
          viewportWidth: MediaQuery.sizeOf(context).width - 48,
          viewportHeight: (widget.isFullScreen
                  ? MediaQuery.sizeOf(context).height - 140
                  : widget.height) -
              48,
        );
    final visibleStops = declutterRouteStopMarkers(
      widget.stops,
      zoom: effectiveZoom,
      selectedStopSeq: widget.selectedStopSeq,
      boardingStopUid: widget.boardingStopUid,
      alightingStopUid: widget.alightingStopUid,
    );

    final markers = <Marker>[];
    final regularMarkers = <Marker>[];
    final priorityMarkers = <Marker>[];
    final placedPoints = <LatLng>[];
    if (visibleStops.isNotEmpty) {
      for (final entry in visibleStops) {
        final isBoarding = widget.boardingStopUid != null &&
            entry.stop.stopUid == widget.boardingStopUid;
        final isAlighting = widget.alightingStopUid != null &&
            entry.stop.stopUid == widget.alightingStopUid;
        final isSelected = widget.selectedStopSeq == entry.seq;

        final bool isSpecial = isBoarding || isAlighting;
        final double width = isSpecial
            ? (isSelected ? 48.0 : 42.0)
            : (isSelected ? 30.0 : 22.0);
        final double height = isSpecial
            ? (isSelected ? 28.0 : 24.0)
            : (isSelected ? 30.0 : 22.0);

        final Color bgColor = isBoarding
            ? const Color(0xFF15803D)
            : isAlighting
                ? const Color(0xFF7E22CE)
                : isSelected
                    ? colors.cardSurface
                    : widget.lineColor;
        final Color fgColor = isSpecial
            ? Colors.white
            : isSelected
                ? colors.accentTeal
                : unselectedFg;
        final Color borderColor =
            isSelected ? colors.accentTeal : Colors.white;
        final String label = isBoarding
            ? '上 ${entry.seq}'
            : isAlighting
                ? '落 ${entry.seq}'
                : '${entry.seq}';

        // A10: Prevent overlapping terminus / circular start-end collisions.
        var point = LatLng(entry.stop.lat, entry.stop.lon);
        var overlapCount = 0;
        for (final prev in placedPoints) {
          if ((prev.latitude - point.latitude).abs() < 0.00025 &&
              (prev.longitude - point.longitude).abs() < 0.00025) {
            overlapCount++;
          }
        }
        placedPoints.add(point);
        final dx = overlapCount == 0 ? 0.0 : (overlapCount.isOdd ? 14.0 : -14.0);
        final dy = overlapCount == 0 ? 0.0 : -10.0;

        final marker = Marker(
          point: point,
          width: width,
          height: height,
          child: Transform.translate(
            offset: Offset(dx, dy),
            child: GestureDetector(
              key: Key('route_map_stop_marker_${entry.seq}'),
              onTap: () => widget.onStopSelected?.call(entry.seq),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: bgColor,
                  shape: isSpecial ? BoxShape.rectangle : BoxShape.circle,
                  borderRadius: isSpecial ? BorderRadius.circular(12) : null,
                  border: Border.all(
                    color: borderColor,
                    width: isSelected ? 2.5 : 1.5,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0x33000000),
                      blurRadius: isSelected ? 4 : 2,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: isSpecial
                        ? 10.5
                        : (isSelected ? 11.5 : 9.5),
                    fontWeight: FontWeight.w800,
                    color: fgColor,
                    height: 1.0,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ),
        );
        if (isSelected || isSpecial) {
          priorityMarkers.add(marker);
        } else {
          regularMarkers.add(marker);
        }
      }
      markers
        ..addAll(regularMarkers)
        ..addAll(priorityMarkers);
    } else {
      markers.addAll([
        Marker(
          point: pts.first,
          width: 12,
          height: 12,
          child: const DecoratedBox(
            decoration: BoxDecoration(
              color: Color(0xFF16A34A),
              shape: BoxShape.circle,
            ),
          ),
        ),
        Marker(
          point: pts.last,
          width: 12,
          height: 12,
          child: const DecoratedBox(
            decoration: BoxDecoration(
              color: Color(0xFFDC2626),
              shape: BoxShape.circle,
            ),
          ),
        ),
      ]);
    }

    if (_userLocation != null) {
      markers.add(
        Marker(
          point: _userLocation!,
          width: 14,
          height: 14,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: const Color(0xFF0284C7),
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 2),
            ),
          ),
        ),
      );
    }

    final mapStack = Stack(
      children: [
        FlutterMap(
          key: const Key('route_shape_flutter_map'),
          mapController: _mapController,
          options: MapOptions(
            initialCameraFit: CameraFit.bounds(
              bounds: bounds,
              padding: const EdgeInsets.all(24),
            ),
            minZoom: kOfflineMapMinZoom,
            maxZoom: kOfflineMapMaxZoom,
            onMapEvent: (event) {
              final z = event.camera.zoom;
              if (_currentZoom == null || (z - _currentZoom!).abs() >= 0.05) {
                if (mounted) setState(() => _currentZoom = z);
              }
            },
            interactionOptions: const InteractionOptions(
              flags: InteractiveFlag.all,
            ),
            backgroundColor: colors.etaStaleBg,
          ),
          children: [
            if (_pmTilesProvider != null)
              HopHkOfflineVectorLayer(
                key: const Key('route_shape_pmtiles_layer'),
                provider: _pmTilesProvider!,
              ),
            PolylineLayer(
              key: const Key('route_shape_polyline_layer'),
              polylines: polylines,
            ),
            MarkerLayer(
              key: const Key('route_shape_marker_layer'),
              markers: markers,
            ),
          ],
        ),
        Positioned(
          top: 8,
          left: 8,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (hasBoardingOrAlighting)
                Container(
                  key: const Key('route_map_boarding_legend'),
                  margin: const EdgeInsets.only(bottom: 4),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: colors.cardSurface.withValues(alpha: 0.92),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: colors.cardBorder),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.circle,
                        size: 8,
                        color: Color(0xFF15803D),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '上車站',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: colors.textPrimary,
                        ),
                      ),
                      const SizedBox(width: 8),
                      const Icon(
                        Icons.circle,
                        size: 8,
                        color: Color(0xFF7E22CE),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '落車站',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: colors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
              if (isSchematic)
                Container(
                  key: const Key('route_shape_schematic_badge'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: colors.cardSurface.withValues(alpha: 0.92),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: colors.cardBorder),
                  ),
                  child: Text(
                    '$kRouteShapeSchematicBadgeZh · $kRouteShapeSchematicBadgeEn',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: colors.textSecondary,
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (!widget.isFullScreen)
          Positioned(
            bottom: 8,
            left: 8,
            child: Material(
              key: const Key('route_map_fullscreen_btn'),
              color: colors.cardSurface.withValues(alpha: 0.92),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
                side: BorderSide(color: colors.cardBorder, width: 0.8),
              ),
              elevation: 1,
              child: InkWell(
                onTap: _openFullScreen,
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.open_in_full_rounded,
                        size: 13,
                        color: colors.textPrimary,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '全螢幕',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: colors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        Positioned(
          top: 8,
          right: 8,
          bottom: 8,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _MapControlButton(
                key: const Key('route_map_compass_btn'),
                tooltip: '重設北向',
                icon: Icons.explore_outlined,
                onPressed: _resetCompass,
              ),
              const SizedBox(height: 4),
              _MapControlButton(
                key: const Key('route_map_zoom_in_btn'),
                tooltip: '放大',
                icon: Icons.add_rounded,
                onPressed: () => _zoomBy(1.0),
              ),
              const SizedBox(height: 4),
              _MapControlButton(
                key: const Key('route_map_zoom_out_btn'),
                tooltip: '縮小',
                icon: Icons.remove_rounded,
                onPressed: () => _zoomBy(-1.0),
              ),
              const SizedBox(height: 4),
              _MapControlButton(
                key: const Key('route_map_fit_bounds_btn'),
                tooltip: '檢視全線',
                icon: Icons.fit_screen_rounded,
                onPressed: () => _fitBounds(bounds),
              ),
            ],
          ),
        ),
      ],
    );

    final attributionBar = Container(
      color: colors.cardSurface,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Text(
        kRouteShapeAttribution,
        key: const Key('route_shape_attribution'),
        style: TextStyle(fontSize: 10, color: colors.textMuted),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );

    if (widget.isFullScreen) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: mapStack),
          attributionBar,
        ],
      );
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      decoration: BoxDecoration(
        color: colors.etaStaleBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.cardBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(height: widget.height, child: mapStack),
          attributionBar,
        ],
      ),
    );
  }
}

class _MapControlButton extends StatelessWidget {
  const _MapControlButton({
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
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: colors.cardBorder, width: 0.8),
      ),
      elevation: 1,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(8),
        child: Tooltip(
          message: tooltip,
          child: SizedBox(
            width: 30,
            height: 30,
            child: Icon(
              icon,
              size: 16,
              color: colors.textPrimary,
            ),
          ),
        ),
      ),
    );
  }
}

import 'dart:async';

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_map_tiles/vector_map_tiles.dart';
import 'package:vector_map_tiles_pmtiles/vector_map_tiles_pmtiles.dart';

import '../../data/models.dart';
import '../../map/location_provider.dart';
import '../../map/offline_map_manager.dart';
import '../../map/offline_pmtiles_theme.dart';
import '../../map/route_shape.dart';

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

  @override
  State<RouteShapeMapCard> createState() => _RouteShapeMapCardState();
}

class _RouteShapeMapCardState extends State<RouteShapeMapCard> {
  final MapController _mapController = MapController();
  PmTilesVectorTileProvider? _pmTilesProvider;
  String? _loadedPath;
  LatLng? _userLocation;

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
    super.dispose();
  }

  void _syncPmTiles() {
    final mgr = widget.offlineMapManager;
    if (mgr == null) return;
    final st = mgr.state;
    if (!st.isReady || st.packPath == null) {
      if (_pmTilesProvider != null && mounted) {
        setState(() {
          _pmTilesProvider = null;
          _loadedPath = null;
        });
      }
      return;
    }
    if (_loadedPath == st.packPath && _pmTilesProvider != null) return;
    final path = st.packPath!;
    _loadedPath = path;
    unawaited(
      PmTilesVectorTileProvider.fromSource(path).then((provider) {
        if (!mounted || _loadedPath != path) return;
        setState(() => _pmTilesProvider = provider);
      }).catchError((_) {
        if (!mounted || _loadedPath != path) return;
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
      final nextZoom = (cam.zoom + delta).clamp(10.0, 18.0).toDouble();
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

  @override
  Widget build(BuildContext context) {
    final pts = widget.shape.points;
    if (pts.length < 2) {
      return const SizedBox.shrink();
    }

    final isSchematic = widget.shape.isSchematic;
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
        color: isSchematic ? const Color(0xFF64748B) : widget.lineColor,
        strokeWidth: isSchematic ? 3.5 : 4.5,
        pattern: isSchematic
            ? StrokePattern.dashed(segments: const [10, 6])
            : const StrokePattern.solid(),
      ),
    ];

    final unselectedFg = _contrastTextColor(widget.lineColor);

    final markers = <Marker>[];
    if (widget.stops.isNotEmpty) {
      for (final entry in widget.stops) {
        final isSelected = widget.selectedStopSeq == entry.seq;
        final size = isSelected ? 30.0 : 22.0;
        markers.add(
          Marker(
            point: LatLng(entry.stop.lat, entry.stop.lon),
            width: size,
            height: size,
            child: GestureDetector(
              key: Key('route_map_stop_marker_${entry.seq}'),
              onTap: () => widget.onStopSelected?.call(entry.seq),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: isSelected ? Colors.white : widget.lineColor,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: isSelected
                        ? const Color(0xFF00796B)
                        : Colors.white,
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
                  '${entry.seq}',
                  style: TextStyle(
                    fontSize: isSelected ? 11.5 : 9.5,
                    fontWeight: FontWeight.w800,
                    color: isSelected ? const Color(0xFF00796B) : unselectedFg,
                    height: 1.0,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ),
        );
      }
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

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      decoration: BoxDecoration(
        color: const Color(0xFFF1F5F9),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFCBD5E1)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: widget.height,
            child: Stack(
              children: [
                FlutterMap(
                  key: const Key('route_shape_flutter_map'),
                  mapController: _mapController,
                  options: MapOptions(
                    initialCameraFit: CameraFit.bounds(
                      bounds: bounds,
                      padding: const EdgeInsets.all(24),
                    ),
                    interactionOptions: const InteractionOptions(
                      flags: InteractiveFlag.all,
                    ),
                    backgroundColor: const Color(0xFFF1F5F9),
                  ),
                  children: [
                    if (_pmTilesProvider != null)
                      VectorTileLayer(
                        key: const Key('route_shape_pmtiles_layer'),
                        theme: buildDeclutteredProtomapsTheme(),
                        tileProviders: TileProviders({
                          'protomaps': _pmTilesProvider!,
                        }),
                        maximumZoom: 18,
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
                if (isSchematic)
                  Positioned(
                    top: 8,
                    left: 8,
                    child: Container(
                      key: const Key('route_shape_schematic_badge'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xE6FFFFFF),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFF94A3B8)),
                      ),
                      child: const Text(
                        '$kRouteShapeSchematicBadgeZh · $kRouteShapeSchematicBadgeEn',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF334155),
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
                        key: const Key('route_map_locate_btn'),
                        tooltip: '定位目前位置',
                        icon: Icons.my_location_rounded,
                        onPressed: _locateUser,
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
            ),
          ),
          Container(
            color: const Color(0xFFF8FAFC),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: const Text(
              kRouteShapeAttribution,
              key: Key('route_shape_attribution'),
              style: TextStyle(fontSize: 10, color: Color(0xFF64748B)),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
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
    return Material(
      color: const Color(0xEBFFFFFF),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: Color(0xFFCBD5E1), width: 0.8),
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
              color: const Color(0xFF1E293B),
            ),
          ),
        ),
      ),
    );
  }
}

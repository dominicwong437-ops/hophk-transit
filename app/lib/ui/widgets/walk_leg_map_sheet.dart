import 'dart:async';

import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_map_tiles/vector_map_tiles.dart';
import 'package:vector_map_tiles_pmtiles/vector_map_tiles_pmtiles.dart';

import '../../config/app_config.dart';
import '../../map/offline_map_manager.dart';
import '../../map/offline_pmtiles_theme.dart';
import '../theme/hophk_theme.dart';

/// Label displayed on every schematic walk-leg preview map so users never
/// mistake a straight dashed connecting line for road-snapped turn-by-turn routing.
const String kWalkLegSchematicLabel = '示意步行方向';

bool _isValidCoord(double? lat, double? lon) {
  if (lat == null || lon == null) return false;
  if (!lat.isFinite || !lon.isFinite) return false;
  if (lat == 0.0 && lon == 0.0) return false;
  return lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180;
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
  double? startLat,
  double? startLon,
  double? endLat,
  double? endLon,
}) {
  if (isMtrInterchange) return false;
  if (distanceMeters <= 0) return false;
  if (fromStopId.trim().isNotEmpty && fromStopId == toStopId) return false;
  if (!_isValidCoord(startLat, startLon) || !_isValidCoord(endLat, endLon)) {
    return false;
  }
  return true;
}

/// Honest offline walk-leg preview bottom sheet.
///
/// - Uses the downloaded offline HK Protomaps `.pmtiles` basemap when available;
///   otherwise renders a neutral offline background grid (ZERO network tile calls,
///   ZERO external routing APIs).
/// - Plots origin + destination markers with a dashed line explicitly labelled
///   `示意步行方向`.
class WalkLegMapSheet extends StatefulWidget {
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
  });

  final String fromLabel;
  final String toLabel;
  final LatLng start;
  final LatLng end;
  final int durationMinutes;
  final int distanceMeters;
  final String? hint;
  final OfflineMapManager? offlineMapManager;

  @override
  State<WalkLegMapSheet> createState() => _WalkLegMapSheetState();
}

class _WalkLegMapSheetState extends State<WalkLegMapSheet> {
  PmTilesVectorTileProvider? _pmTilesProvider;
  String? _loadedPath;

  @override
  void initState() {
    super.initState();
    _syncPmTiles();
  }

  void _syncPmTiles() {
    final mgr = widget.offlineMapManager;
    if (mgr == null) return;
    final st = mgr.state;
    if (!st.isReady || st.packPath == null) return;
    if (_loadedPath == st.packPath && _pmTilesProvider != null) return;
    final path = st.packPath!;
    _loadedPath = path;
    unawaited(
      PmTilesVectorTileProvider.fromSource(path).then((provider) {
        if (!mounted || _loadedPath != path) return;
        setState(() {
          _pmTilesProvider = provider;
        });
      }).catchError((_) {
        if (!mounted || _loadedPath != path) return;
        setState(() {
          _pmTilesProvider = null;
        });
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bounds = LatLngBounds.fromPoints([widget.start, widget.end]);
    final usePmTiles = _pmTilesProvider != null;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.directions_walk,
                  size: 18,
                  color: HopHkTheme.primaryInk,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    kWalkLegSchematicLabel,
                    key: Key('walk_leg_map_title'),
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: HopHkTheme.textPrimary,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '關閉',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              height: 240,
              decoration: BoxDecoration(
                color: const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFCBD5E1)),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                children: [
                  FlutterMap(
                    key: const Key('walk_leg_flutter_map'),
                    options: MapOptions(
                      initialCameraFit: CameraFit.bounds(
                        bounds: bounds,
                        padding: const EdgeInsets.all(40),
                      ),
                      backgroundColor: const Color(0xFFF1F5F9),
                    ),
                    children: [
                      if (usePmTiles)
                        VectorTileLayer(
                          theme: buildDeclutteredProtomapsTheme(),
                          tileProviders: TileProviders({
                            'protomaps': _pmTilesProvider!,
                          }),
                          maximumZoom: 18,
                        ),
                      PolylineLayer(
                        key: const Key('walk_leg_polyline_layer'),
                        polylines: [
                          Polyline(
                            points: [widget.start, widget.end],
                            color: const Color(0xFF334155),
                            strokeWidth: 4.0,
                            pattern: StrokePattern.dashed(
                              segments: const [10, 6],
                            ),
                          ),
                        ],
                      ),
                      MarkerLayer(
                        markers: [
                          Marker(
                            point: widget.start,
                            width: 14,
                            height: 14,
                            child: const DecoratedBox(
                              decoration: BoxDecoration(
                                color: Color(0xFF16A34A),
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                          Marker(
                            point: widget.end,
                            width: 14,
                            height: 14,
                            child: const DecoratedBox(
                              decoration: BoxDecoration(
                                color: Color(0xFFDC2626),
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  Positioned(
                    top: 8,
                    left: 8,
                    child: Container(
                      key: const Key('walk_leg_schematic_badge'),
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
                        kWalkLegSchematicLabel,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF334155),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Text(
              '${widget.fromLabel} → ${widget.toLabel}',
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: HopHkTheme.textPrimary,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '步行 ${widget.durationMinutes} 分鐘 · 約 ${widget.distanceMeters} 米',
              key: const Key('walk_leg_map_summary'),
              style: const TextStyle(
                fontSize: 13,
                color: HopHkTheme.textSecondary,
              ),
            ),
            if (widget.hint != null && widget.hint!.trim().isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                widget.hint!,
                key: const Key('walk_leg_map_hint'),
                style: const TextStyle(
                  fontSize: 12,
                  color: HopHkTheme.textSecondary,
                ),
              ),
            ],
            const SizedBox(height: 6),
            Text(
              usePmTiles
                  ? AppConfig.offlineMapAttributionLabel
                  : '離線網格底圖 · 直線示意方向（非逐向步行導航）',
              style: const TextStyle(fontSize: 10, color: Color(0xFF64748B)),
            ),
          ],
        ),
      ),
    );
  }
}

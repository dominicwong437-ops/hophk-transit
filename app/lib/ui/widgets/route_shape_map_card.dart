import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../../map/route_shape.dart';

/// Compact route-shape preview map card for a single route/leg.
///
/// - `source_type == 'csdi'`: solid polyline, no schematic badge.
/// - `source_type == 'schematic'` (or absent-table stop-to-stop fallback):
///   distinct dashed polyline + concise `示意路線 · Schematic` badge.
/// - Zero network tile calls (offline neutral background grid + CSDI attribution).
class RouteShapeMapCard extends StatelessWidget {
  const RouteShapeMapCard({
    super.key,
    required this.shape,
    this.lineColor = const Color(0xFF0369A1),
    this.height = 170,
  });

  final RouteShape shape;
  final Color lineColor;
  final double height;

  @override
  Widget build(BuildContext context) {
    final pts = shape.points;
    if (pts.length < 2) {
      return const SizedBox.shrink();
    }

    final isSchematic = shape.isSchematic;
    final bounds = LatLngBounds.fromPoints(pts);
    final polyline = Polyline(
      points: pts,
      color: isSchematic ? const Color(0xFF64748B) : lineColor,
      strokeWidth: isSchematic ? 3.5 : 4.5,
      pattern: isSchematic
          ? StrokePattern.dashed(segments: const [10, 6])
          : const StrokePattern.solid(),
    );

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
            height: height,
            child: Stack(
              children: [
                FlutterMap(
                  key: const Key('route_shape_flutter_map'),
                  options: MapOptions(
                    initialCameraFit: CameraFit.bounds(
                      bounds: bounds,
                      padding: const EdgeInsets.all(24),
                    ),
                    interactionOptions: const InteractionOptions(
                      flags: InteractiveFlag.none,
                    ),
                    backgroundColor: const Color(0xFFF1F5F9),
                  ),
                  children: [
                    PolylineLayer(
                      key: const Key('route_shape_polyline_layer'),
                      polylines: [polyline],
                    ),
                    MarkerLayer(
                      markers: [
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
                      ],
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

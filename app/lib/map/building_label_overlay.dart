import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../data/models.dart';
import 'stop_dot_declutter.dart';

/// Minimum map zoom at which offline Hong Kong building / estate labels appear.
const double kBuildingLabelMinZoom = 15.5;

/// Pure screen-space decluttering for [BuildingLabelInfo] markers (#13 Option B).
///
/// Sorts higher-priority / landmark / estate labels first and rejects labels
/// whose estimated bounding boxes overlap already-placed labels at [zoom].
List<BuildingLabelInfo> declutterBuildingLabels(
  List<BuildingLabelInfo> labels, {
  required double zoom,
  double minZoom = kBuildingLabelMinZoom,
  double paddingPx = 8.0,
  int maxCount = 36,
}) {
  if (labels.isEmpty || zoom < minZoom) return const [];

  final sorted = List<BuildingLabelInfo>.from(labels)
    ..sort((a, b) {
      final p = b.priority.compareTo(a.priority);
      if (p != 0) return p;
      return a.displayName.length.compareTo(b.displayName.length);
    });

  final placed = <({double minX, double maxX, double minY, double maxY})>[];
  final kept = <BuildingLabelInfo>[];
  final seenNames = <String>{};

  for (final item in sorted) {
    final name = item.displayName.trim();
    if (name.isEmpty) continue;
    if (!seenNames.add(name)) continue;

    final (px, py) = mercatorWorldPixel(item.lat, item.lon, zoom);
    // Estimate CJK / Latin text pill width + vertical footprint in logical px.
    final charCount = name.runes.length.clamp(2, 16);
    final halfW = (charCount * 5.6 + 10.0) + paddingPx * 0.5;
    final halfH = 10.5 + paddingPx * 0.5;
    final box = (
      minX: px - halfW,
      maxX: px + halfW,
      minY: py - halfH,
      maxY: py + halfH,
    );

    var overlaps = false;
    for (final other in placed) {
      if (box.minX <= other.maxX &&
          box.maxX >= other.minX &&
          box.minY <= other.maxY &&
          box.maxY >= other.minY) {
        overlaps = true;
        break;
      }
    }
    if (overlaps) continue;

    placed.add(box);
    kept.add(item);
    if (kept.length >= maxCount) break;
  }

  return kept;
}

/// Offline Tier-A HK building, estate, hospital, and landmark label overlay
/// rendered inside a [FlutterMap] at high zoom (`>= 15.5`).
class BuildingLabelOverlay extends StatelessWidget {
  const BuildingLabelOverlay({
    super.key,
    required this.labels,
    required this.zoom,
    this.minZoom = kBuildingLabelMinZoom,
  });

  final List<BuildingLabelInfo> labels;
  final double zoom;
  final double minZoom;

  @override
  Widget build(BuildContext context) {
    final visible = declutterBuildingLabels(
      labels,
      zoom: zoom,
      minZoom: minZoom,
    );
    if (visible.isEmpty) {
      return const MarkerLayer(markers: <Marker>[]);
    }

    return IgnorePointer(
      child: MarkerLayer(
        markers: [
          for (final label in visible)
            Marker(
              point: LatLng(label.lat, label.lon),
              width: 148,
              height: 22,
              child: Center(
                child: Container(
                  key: Key('building_label_${label.id}'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.86),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: const Color(0xFFCBD5E1).withValues(alpha: 0.9),
                      width: 0.7,
                    ),
                  ),
                  child: Text(
                    label.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 10,
                      height: 1.15,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF334155),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

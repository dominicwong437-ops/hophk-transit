import 'package:vector_map_tiles_pmtiles/vector_map_tiles_pmtiles.dart';
import 'package:vector_tile_renderer/vector_tile_renderer.dart';

/// Returns `true` for Protomaps POI / shop / commercial label layers that
/// should be omitted for an uncluttered transit-first basemap.
bool isExcludedPoiLayerId(String layerId) {
  final lower = layerId.trim().toLowerCase();
  return lower == 'pois' ||
      lower.startsWith('poi_') ||
      lower.startsWith('pois_') ||
      lower.contains('shop');
}

/// Builds a decluttered Protomaps v4 vector style [Theme] with all shop &
/// commercial POI label layers (`pois`) removed, preserving clean land, water,
/// parks, roads, street/district names, and transit overlays.
Theme buildDeclutteredProtomapsTheme({Theme? baseTheme}) {
  final base = baseTheme ?? ProtomapsThemes.lightV4();
  final filtered = base.layers
      .where((layer) => !isExcludedPoiLayerId(layer.id))
      .toList(growable: false);
  return Theme(
    id: '${base.id}_no_pois',
    version: base.version,
    layers: filtered,
  );
}

import 'dart:ui' show Brightness;

import 'package:vector_map_tiles_pmtiles/vector_map_tiles_pmtiles.dart';
import 'package:vector_tile_renderer/vector_tile_renderer.dart';

/// Returns `true` ONLY for Protomaps commercial POI / shop layers that should
/// be omitted for an uncluttered transit-first basemap.
///
/// Explicitly preserves all roads, buildings, parks, water, waterways, and
/// street / district / place labels (`roads_labels_*`, `places_*`,
/// `water_label_*`, `water_waterway_label`).
bool isExcludedPoiLayerId(String layerId) {
  final lower = layerId.trim().toLowerCase();
  if (lower.startsWith('roads_label') ||
      lower.startsWith('places_') ||
      lower.startsWith('water_label') ||
      lower == 'water_waterway_label' ||
      lower == 'buildings' ||
      lower.startsWith('landuse_')) {
    return false;
  }
  return lower == 'pois' ||
      lower.startsWith('poi_') ||
      lower.startsWith('pois_') ||
      lower.contains('shop');
}

/// Core non-POI layer IDs that MUST remain present in the decluttered theme.
const List<String> kRequiredBasemapLayerIds = [
  'earth',
  'water',
  'buildings',
  'landuse_park',
  'roads_minor',
  'roads_major',
  'roads_highway',
  'roads_labels_minor',
  'roads_labels_major',
  'places_subplace',
  'places_locality',
];

/// Builds a decluttered Protomaps v4 vector style [Theme] with ONLY shop &
/// commercial POI layers (`pois`) removed, preserving land, water, parks,
/// buildings, roads, and street/district/place labels clearly in both light
/// and dark mode.
Theme buildDeclutteredProtomapsTheme({
  Theme? baseTheme,
  Brightness brightness = Brightness.light,
}) {
  final base = baseTheme ??
      (brightness == Brightness.dark
          ? ProtomapsThemes.darkV4()
          : ProtomapsThemes.lightV4());
  final filtered = base.layers
      .where((layer) => !isExcludedPoiLayerId(layer.id))
      .toList(growable: false);
  return Theme(
    id: '${base.id}_no_pois',
    version: base.version,
    layers: filtered,
  );
}

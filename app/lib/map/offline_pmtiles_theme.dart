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

/// Layer IDs whose Protomaps v4 `symbol` definitions are replaced with clean
/// `ThemeReader`-parsed layers using `coalesce(name:zh-Hant, name:zh, name)`
/// and system default font fallback (no missing `"Noto Sans Regular"`).
const Set<String> _kReplacedLabelLayerIds = {
  'roads_labels_minor',
  'roads_labels_major',
  'places_subplace',
  'places_locality',
  'places_region',
  'places_country',
  'water_label_ocean',
  'water_label_lakes',
  'water_waterway_label',
};

const List<Object> _kZhPrimaryTextField = <Object>[
  'coalesce',
  <String>['get', 'name:zh-Hant'],
  <String>['get', 'name:zh'],
  <String>['get', 'name'],
];

/// Highest native zoom available in `hk_z10_z15.pmtiles`. All map surfaces
/// cap `maxZoom` here so zooming never drops into an empty grid fallback.
const double kOfflineMapMaxZoom = 15.0;
const int kOfflineMapTileMaxZoom = 15;

Theme _buildCleanLabelLayers({required bool isDark}) {
  final roadText = isDark ? '#E5E7EB' : '#1F2937';
  final roadHalo = isDark ? '#111827' : '#FFFFFF';
  final placeText = isDark ? '#F3F4F6' : '#111827';
  final placeHalo = isDark ? '#0F172A' : '#FFFFFF';
  final subplaceText = isDark ? '#CBD5E1' : '#334155';
  final waterText = isDark ? '#7DD3FC' : '#0369A1';
  final waterHalo = isDark ? '#0F172A' : '#E0F2FE';

  return ThemeReader().read(<String, dynamic>{
    'version': 8,
    'id': isDark ? 'hophk_labels_dark' : 'hophk_labels_light',
    'sources': <String, dynamic>{},
    'layers': <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'roads_labels_minor',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'roads',
        'minzoom': 14.5,
        'filter': <Object>['in', 'kind', 'minor_road', 'other', 'path'],
        'layout': <String, dynamic>{
          'symbol-placement': 'line',
          'symbol-spacing': 320,
          'text-field': _kZhPrimaryTextField,
          'text-size': 10.5,
          'text-padding': 8,
          'text-max-angle': 30,
        },
        'paint': <String, dynamic>{
          'text-color': roadText,
          'text-halo-color': roadHalo,
          'text-halo-width': 0.9,
        },
      },
      <String, dynamic>{
        'id': 'roads_labels_major',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'roads',
        'minzoom': 12,
        'filter': <Object>['in', 'kind', 'highway', 'major_road'],
        'layout': <String, dynamic>{
          'symbol-placement': 'line',
          'symbol-spacing': 300,
          'text-field': _kZhPrimaryTextField,
          'text-size': 11.5,
          'text-padding': 8,
          'text-max-angle': 30,
        },
        'paint': <String, dynamic>{
          'text-color': roadText,
          'text-halo-color': roadHalo,
          'text-halo-width': 1.0,
        },
      },
      <String, dynamic>{
        'id': 'water_label_ocean',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'water',
        'minzoom': 10,
        'filter': <Object>[
          'in',
          'kind',
          'ocean',
          'sea',
          'bay',
          'strait',
          'water',
        ],
        'layout': <String, dynamic>{
          'text-field': _kZhPrimaryTextField,
          'text-size': 11.5,
          'text-padding': 10,
        },
        'paint': <String, dynamic>{
          'text-color': waterText,
          'text-halo-color': waterHalo,
          'text-halo-width': 0.9,
        },
      },
      <String, dynamic>{
        'id': 'places_subplace',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'places',
        'minzoom': 12,
        'filter': <Object>[
          'in',
          'kind',
          'neighbourhood',
          'suburb',
          'quarter',
          'hamlet',
          'village',
        ],
        'layout': <String, dynamic>{
          'text-field': _kZhPrimaryTextField,
          'text-size': 11.5,
          'text-padding': 8,
        },
        'paint': <String, dynamic>{
          'text-color': subplaceText,
          'text-halo-color': placeHalo,
          'text-halo-width': 1.0,
        },
      },
      <String, dynamic>{
        'id': 'places_locality',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'places',
        'minzoom': 10,
        'filter': <Object>['in', 'kind', 'locality', 'town', 'city'],
        'layout': <String, dynamic>{
          'text-field': _kZhPrimaryTextField,
          'text-size': 13.5,
          'text-padding': 10,
        },
        'paint': <String, dynamic>{
          'text-color': placeText,
          'text-halo-color': placeHalo,
          'text-halo-width': 1.2,
        },
      },
    ],
  });
}

/// Builds a decluttered Protomaps v4 vector style [Theme] with ONLY shop &
/// commercial POI layers (`pois`) removed, preserving land, water, parks,
/// buildings, roads, and street/district/place labels clearly in both light
/// and dark mode.
///
/// Road, water, and place symbol layers are rebuilt via [ThemeReader] using
/// `coalesce(name:zh-Hant, name:zh, name)` and system font fallback so
/// `vector_tile_renderer` 6.1.0 renders Traditional Chinese labels on Android
/// Skia instead of dropping Protomaps v4's `pgf:name` / `"Noto Sans Regular"`
/// symbol layers.
Theme buildDeclutteredProtomapsTheme({
  Theme? baseTheme,
  Brightness brightness = Brightness.light,
}) {
  final isDark = brightness == Brightness.dark;
  final base = baseTheme ??
      (isDark ? ProtomapsThemes.darkV4() : ProtomapsThemes.lightV4());
  final filtered = base.layers
      .where((layer) =>
          !isExcludedPoiLayerId(layer.id) &&
          !_kReplacedLabelLayerIds.contains(layer.id))
      .toList(growable: true);
  filtered.addAll(_buildCleanLabelLayers(isDark: isDark).layers);
  return Theme(
    id: '${base.id}_no_pois',
    version: base.version,
    layers: List.unmodifiable(filtered),
  );
}


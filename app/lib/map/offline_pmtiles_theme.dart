import 'dart:ui' show Brightness;

import 'package:flutter_map_vector_tiles/flutter_map_vector_tiles.dart';

/// Minimum supported zoom across all HopHK map surfaces.
const double kOfflineMapMinZoom = 10.0;
const int kOfflineMapTileMinZoom = 10;

/// Highest native zoom stored inside `hk_z10_z15.pmtiles`.
/// Vector tiles are overzoomed smoothly beyond this up to [kOfflineMapMaxZoom].
const int kOfflineMapTileMaxZoom = 15;

/// Deep overzoom display ceiling across all 4 HopHK map surfaces.
const double kOfflineMapMaxZoom = 18.0;

/// Clamps any map zoom target strictly to `[kOfflineMapMinZoom, kOfflineMapMaxZoom]`.
double clampOfflineMapZoom(double zoom) =>
    zoom.clamp(kOfflineMapMinZoom, kOfflineMapMaxZoom).toDouble();

/// Returns `true` ONLY for Protomaps commercial POI / shop layers that should
/// be omitted for an uncluttered transit-first basemap.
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

/// Core non-POI layer IDs present in the decluttered HopHK light style.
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

const List<Object> _kZhHantPrimaryTextField = <Object>[
  'coalesce',
  <String>['get', 'name:zh-HK'],
  <String>['get', 'name:zh-Hant'],
  <String>['get', 'name:zh'],
  <String>['get', 'name'],
];

/// Builds the raw MapLibre v8 **LIGHT-only** style document for Protomaps v4
/// Hong Kong offline `.pmtiles` (`hk_z10_z15.pmtiles`).
///
/// Enforces the BATCH MAP Mandatory Label & CJK Spec:
/// - `zh-HK` / `zh-Hant` primary names (no remote `glyphs` URL -> native
///   Flutter/Android system CJK font rendering with zero tofu boxes and zero
///   HTTP calls).
/// - Minor street labels (`roads_labels_minor`) appear at `minzoom: 17` ONLY.
/// - Major roads (`minzoom: 12`) & places (`minzoom: 10`/`12`) prioritized first.
/// - Thin halo (`text-halo-width: 0.75`) with **zero** shadow blur (`0`).
/// - Wide `symbol-spacing: 450` and generous `text-padding` to prevent repeats.
/// - Place labels strictly horizontal (`text-rotation-alignment: viewport`).
/// - Zero commercial POI / shop layers.
/// - LIGHT basemap palette ALWAYS regardless of app theme.
Map<String, Object?> buildHopHkLightStyleJson() {
  return <String, Object?>{
    'version': 8,
    'id': 'hophk_protomaps_light_v4',
    'sources': <String, Object?>{
      'protomaps': <String, Object?>{
        'type': 'vector',
        'minzoom': kOfflineMapTileMinZoom,
        'maxzoom': kOfflineMapTileMaxZoom,
      },
    },
    'layers': <Map<String, Object?>>[
      <String, Object?>{
        'id': 'background',
        'type': 'background',
        'paint': <String, Object?>{'background-color': '#DCE8F2'},
      },
      <String, Object?>{
        'id': 'earth',
        'type': 'fill',
        'source': 'protomaps',
        'source-layer': 'earth',
        'paint': <String, Object?>{'fill-color': '#F3F4F1'},
      },
      <String, Object?>{
        'id': 'landuse_park',
        'type': 'fill',
        'source': 'protomaps',
        'source-layer': 'landuse',
        'filter': <Object>[
          'in',
          'kind',
          'park',
          'nature_reserve',
          'forest',
          'wood',
          'grass',
          'garden',
          'playground',
          'recreation_ground',
        ],
        'paint': <String, Object?>{'fill-color': '#D9EAD3'},
      },
      <String, Object?>{
        'id': 'water',
        'type': 'fill',
        'source': 'protomaps',
        'source-layer': 'water',
        'paint': <String, Object?>{'fill-color': '#BDDDF2'},
      },
      <String, Object?>{
        'id': 'buildings',
        'type': 'fill',
        'source': 'protomaps',
        'source-layer': 'buildings',
        'minzoom': 13,
        'paint': <String, Object?>{
          'fill-color': '#E3E5E8',
          'fill-outline-color': '#CBD5E1',
        },
      },
      <String, Object?>{
        'id': 'roads_minor',
        'type': 'line',
        'source': 'protomaps',
        'source-layer': 'roads',
        'minzoom': 13,
        'filter': <Object>['in', 'kind', 'minor_road', 'other', 'path'],
        'layout': <String, Object?>{
          'line-cap': 'round',
          'line-join': 'round',
        },
        'paint': <String, Object?>{
          'line-color': '#FFFFFF',
          'line-width': <Object>[
            'interpolate',
            <Object>['linear'],
            <Object>['zoom'],
            13,
            0.8,
            15,
            2.0,
            18,
            5.0,
          ],
        },
      },
      <String, Object?>{
        'id': 'roads_major',
        'type': 'line',
        'source': 'protomaps',
        'source-layer': 'roads',
        'minzoom': 11,
        'filter': <Object>['==', 'kind', 'major_road'],
        'layout': <String, Object?>{
          'line-cap': 'round',
          'line-join': 'round',
        },
        'paint': <String, Object?>{
          'line-color': '#FFFFFF',
          'line-width': <Object>[
            'interpolate',
            <Object>['linear'],
            <Object>['zoom'],
            11,
            1.2,
            15,
            3.5,
            18,
            7.5,
          ],
        },
      },
      <String, Object?>{
        'id': 'roads_highway',
        'type': 'line',
        'source': 'protomaps',
        'source-layer': 'roads',
        'minzoom': 10,
        'filter': <Object>['==', 'kind', 'highway'],
        'layout': <String, Object?>{
          'line-cap': 'round',
          'line-join': 'round',
        },
        'paint': <String, Object?>{
          'line-color': '#FDE68A',
          'line-width': <Object>[
            'interpolate',
            <Object>['linear'],
            <Object>['zoom'],
            10,
            1.4,
            15,
            4.5,
            18,
            9.0,
          ],
        },
      },
      // Labels ordered lowest -> highest priority for screen-space collision.
      // Named housing estate, campus, hospital, and park polygon labels (#13).
      <String, Object?>{
        'id': 'landuse_labels',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'landuse',
        'minzoom': 14,
        'filter': <Object>[
          'in',
          'kind',
          'residential',
          'commercial',
          'retail',
          'industrial',
          'university',
          'college',
          'school',
          'hospital',
          'park',
          'recreation_ground',
          'playground',
          'garden',
          'plaza',
          'pier',
          'harbour',
        ],
        'layout': <String, Object?>{
          'text-field': _kZhHantPrimaryTextField,
          'text-size': 10.5,
          'text-padding': 6,
          'text-rotation-alignment': 'viewport',
          'text-allow-overlap': false,
        },
        'paint': <String, Object?>{
          'text-color': '#475569',
          'text-halo-color': '#FFFFFF',
          'text-halo-width': 0.75,
          'text-halo-blur': 0,
        },
      },
      // Building footprint labels at z15–z18 (#13).
      <String, Object?>{
        'id': 'buildings_labels',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'buildings',
        'minzoom': 15,
        'layout': <String, Object?>{
          'text-field': _kZhHantPrimaryTextField,
          'text-size': 10.0,
          'text-padding': 6,
          'text-rotation-alignment': 'viewport',
          'text-allow-overlap': false,
        },
        'paint': <String, Object?>{
          'text-color': '#475569',
          'text-halo-color': '#FFFFFF',
          'text-halo-width': 0.75,
          'text-halo-blur': 0,
        },
      },
      // Named landmark / mall / estate / civic building labels from Protomaps
      // `pois` layer at z15–z18 (excludes retail shops/restaurants).
      <String, Object?>{
        'id': 'landmarks_pois_labels',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'pois',
        'minzoom': 15,
        'filter': <Object>[
          'in',
          'kind',
          'mall',
          'department_store',
          'shopping_centre',
          'marketplace',
          'commercial',
          'office',
          'building',
          'tower',
          'apartments',
          'residential',
          'housing',
          'estate',
          'attraction',
          'museum',
          'library',
          'university',
          'college',
          'school',
          'hospital',
          'clinic',
          'stadium',
          'sports_centre',
          'swimming_pool',
          'theatre',
          'cinema',
          'hotel',
          'government',
          'civic',
          'townhall',
          'courthouse',
          'police',
          'fire_station',
          'post_office',
          'community_centre',
          'arts_centre',
          'theme_park',
          'zoo',
          'park',
          'plaza',
          'monument',
          'memorial',
          'viewpoint',
          'landmark',
          'station',
          'bus_station',
          'subway_entrance',
          'ferry_terminal',
          'pier',
          'place_of_worship',
        ],
        'layout': <String, Object?>{
          'text-field': _kZhHantPrimaryTextField,
          'text-size': 10.5,
          'text-padding': 6,
          'text-rotation-alignment': 'viewport',
          'text-allow-overlap': false,
        },
        'paint': <String, Object?>{
          'text-color': '#334155',
          'text-halo-color': '#FFFFFF',
          'text-halo-width': 0.75,
          'text-halo-blur': 0,
        },
      },
      // Minor street labels strictly at z17+ overzoom ONLY.
      <String, Object?>{
        'id': 'roads_labels_minor',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'roads',
        'minzoom': 17,
        'filter': <Object>['in', 'kind', 'minor_road', 'other', 'path'],
        'layout': <String, Object?>{
          'symbol-placement': 'line',
          'symbol-spacing': 450,
          'text-field': _kZhHantPrimaryTextField,
          'text-size': 10.5,
          'text-padding': 10,
          'text-max-angle': 25,
          'text-keep-upright': true,
          'text-allow-overlap': false,
        },
        'paint': <String, Object?>{
          'text-color': '#334155',
          'text-halo-color': '#FFFFFF',
          'text-halo-width': 0.75,
          'text-halo-blur': 0,
        },
      },
      <String, Object?>{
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
        'layout': <String, Object?>{
          'text-field': _kZhHantPrimaryTextField,
          'text-size': 11.5,
          'text-padding': 14,
          'text-rotation-alignment': 'viewport',
          'text-allow-overlap': false,
        },
        'paint': <String, Object?>{
          'text-color': '#0369A1',
          'text-halo-color': '#E0F2FE',
          'text-halo-width': 0.75,
          'text-halo-blur': 0,
        },
      },
      <String, Object?>{
        'id': 'roads_labels_major',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'roads',
        'minzoom': 12,
        'filter': <Object>['in', 'kind', 'highway', 'major_road'],
        'layout': <String, Object?>{
          'symbol-placement': 'line',
          'symbol-spacing': 450,
          'text-field': _kZhHantPrimaryTextField,
          'text-size': 11.5,
          'text-padding': 10,
          'text-max-angle': 25,
          'text-keep-upright': true,
          'text-allow-overlap': false,
        },
        'paint': <String, Object?>{
          'text-color': '#1F2937',
          'text-halo-color': '#FFFFFF',
          'text-halo-width': 0.75,
          'text-halo-blur': 0,
        },
      },
      <String, Object?>{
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
        'layout': <String, Object?>{
          'text-field': _kZhHantPrimaryTextField,
          'text-size': 12.0,
          'text-padding': 12,
          'text-rotation-alignment': 'viewport',
          'text-allow-overlap': false,
        },
        'paint': <String, Object?>{
          'text-color': '#334155',
          'text-halo-color': '#FFFFFF',
          'text-halo-width': 0.75,
          'text-halo-blur': 0,
        },
      },
      <String, Object?>{
        'id': 'places_locality',
        'type': 'symbol',
        'source': 'protomaps',
        'source-layer': 'places',
        'minzoom': 10,
        'filter': <Object>['in', 'kind', 'locality', 'town', 'city'],
        'layout': <String, Object?>{
          'text-field': _kZhHantPrimaryTextField,
          'text-size': 14.0,
          'text-padding': 14,
          'text-rotation-alignment': 'viewport',
          'text-allow-overlap': false,
        },
        'paint': <String, Object?>{
          'text-color': '#0F172A',
          'text-halo-color': '#FFFFFF',
          'text-halo-width': 0.75,
          'text-halo-blur': 0,
        },
      },
    ],
  };
}

/// Compiles the decluttered **LIGHT-only** Protomaps v4 vector style [Theme]
/// using `flutter_map_vector_tiles`'s [ThemeReader].
///
/// Always forces LIGHT basemap styling regardless of [brightness] (kept for
/// backward compatibility with existing callers/tests).
Theme buildDeclutteredProtomapsTheme({
  Theme? baseTheme,
  Brightness brightness = Brightness.light,
}) {
  if (baseTheme != null) return baseTheme;
  return const ThemeReader().read(buildHopHkLightStyleJson());
}

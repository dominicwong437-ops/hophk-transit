import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_map_vector_tiles/flutter_map_vector_tiles.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pmtiles/pmtiles.dart';

import 'offline_pmtiles_theme.dart';

/// Shared local-file PMTiles [VectorTileProvider] backed strictly by
/// `package:pmtiles` (`hk_z10_z15.pmtiles`).
///
/// Hard guarantees:
/// - Reads ONLY from a local archive file on device (zero HTTP calls).
/// - Exposes native `minimumZoom = 10`, `maximumZoom = 15` so
///   `flutter_map_vector_tiles` smoothly overzooms to map `maxZoom = 18`
///   without falling back to a grid.
/// - Disables disk caching (`cacheBytesToDisk = false`) so local archives are
///   never duplicated tile-by-tile.
class LocalPmTilesVectorTileProvider extends VectorTileProvider {
  LocalPmTilesVectorTileProvider._({
    required this.archivePath,
    required this._archive,
    this.minimumZoom = kOfflineMapTileMinZoom,
    this.maximumZoom = kOfflineMapTileMaxZoom,
  });

  final String archivePath;
  final PmTilesArchive _archive;

  @override
  final int minimumZoom;

  @override
  final int maximumZoom;

  @override
  String get cacheKey => 'local_pmtiles:$archivePath';

  @override
  bool get cacheBytesToDisk => false;

  /// Opens a local `.pmtiles` file from disk (zero network I/O).
  static Future<LocalPmTilesVectorTileProvider> fromSource(
    String filePath, {
    int minimumZoom = kOfflineMapTileMinZoom,
    int maximumZoom = kOfflineMapTileMaxZoom,
  }) async {
    final archive = await PmTilesArchive.from(filePath);
    return LocalPmTilesVectorTileProvider._(
      archivePath: filePath,
      archive: archive,
      minimumZoom: minimumZoom,
      maximumZoom: maximumZoom,
    );
  }

  @override
  Future<TileResponse> load(
    TileKey tile, {
    CancellationToken? cancellation,
  }) async {
    if (cancellation?.isCancelled ?? false) {
      return const TileResponseCancelled();
    }
    try {
      final tileId = ZXY(tile.z, tile.x, tile.y).toTileId();
      final result = await _archive.tile(tileId);
      if (cancellation?.isCancelled ?? false) {
        return const TileResponseCancelled();
      }
      final bytes = result.bytes();
      if (bytes.isEmpty) {
        return const TileResponseNotFound();
      }
      return TileResponseData(Uint8List.fromList(bytes));
    } on TileNotFoundException {
      return const TileResponseNotFound();
    } catch (e) {
      return TileResponseError(e);
    }
  }

  @override
  void dispose() {
    unawaited(_archive.close());
  }
}

/// Shared HopHK offline vector tile layer used by ALL 4 map surfaces:
/// (a) home map, (b) nearby map, (c) route shape map, (d) walk leg map.
///
/// Enforces:
/// - Always LIGHT basemap theme via [buildDeclutteredProtomapsTheme]
///   (regardless of app dark/light mode).
/// - Screen-space label collision ON ([LabelMode.screen]).
/// - Zero remote glyph fetches (`glyphs: null` -> native Android CJK system
///   font fallback for `zh-Hant` with zero tofu boxes).
/// - Zero duplicate disk caching (`diskCacheMaximumSizeInBytes: 0`).
/// - Smooth overzoom from native `maximumZoom: 15` up to `maxZoom: 18`.
class HopHkOfflineVectorLayer extends StatelessWidget {
  const HopHkOfflineVectorLayer({
    super.key,
    required this.provider,
  });

  final LocalPmTilesVectorTileProvider provider;

  @override
  Widget build(BuildContext context) {
    return VectorTileLayer(
      theme: buildDeclutteredProtomapsTheme(brightness: Brightness.light),
      tileProviders: TileProviders(<String, VectorTileProvider>{
        'protomaps': provider,
      }),
      glyphs: null,
      labelMode: LabelMode.screen,
      diskCacheMaximumSizeInBytes: 0,
      memoryCacheMaxBytes: 24 * 1024 * 1024,
      concurrency: 3,
      tileOffset: TileOffset.maplibre,
    );
  }
}

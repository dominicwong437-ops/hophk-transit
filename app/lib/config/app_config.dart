import 'dart:convert';

/// Central configuration for HopHK Transit (T11 + T12).
///
/// Pinned Ed25519 public keys mirror `pipeline/keys/public_keys.json` verbatim.
/// Only Tier-A data sources are permitted in this application.
class AppConfig {
  AppConfig._();

  static const String appVersion = '0.1.0';
  static const int supportedSchemaVersion = 4;
  static const int minSupportedSchemaVersion = 2;

  static const String githubRepository = 'dominicwong437-ops/hophk-transit';
  static const String defaultLatestUrl =
      'https://dominicwong437-ops.github.io/hophk-transit/v1/latest.json';

  static const String seedAssetPath = 'assets/seed/hophk_seed.db';
  static const String publicKeysAssetPath = 'assets/keys/public_keys.json';
  static const String seedDataVersion = 'seed-fixture-v3';

  static const int maxRawDbBytes = 80 * 1024 * 1024; // 80 MiB
  static const int maxGzDbBytes = 25 * 1024 * 1024; // 25 MiB
  static const int maxHistoryVersions = 3;

  static const Duration updateHttpTimeout = Duration(seconds: 20);
  static const Duration etaHttpTimeout = Duration(seconds: 8);
  static const Duration etaStaleThreshold = Duration(minutes: 5);

  /// Swappable raster tile configuration (T15).
  /// NOTE: Public OSM tiles are development/preview only — NOT production tile hosting.
  /// Offline vector/raster pack decision is deferred to a later phase.
  static const String mapTileUrlTemplate =
      'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
  static const String mapTileUserAgentPackageName = 'app.hophk.hophk_transit';
  static const String mapTileAttributionLabel = '© OpenStreetMap contributors';
  static const String mapTileAttributionUrl =
      'https://www.openstreetmap.org/copyright';
  static const int mapTileMaxMemoryCacheEntries = 96;
  static const int mapTileMaxMemoryCacheBytes = 12 * 1024 * 1024; // 12 MiB
  static const double mapDefaultCenterLat = 22.3027;
  static const double mapDefaultCenterLon = 114.1772;
  static const double mapDefaultZoom = 13.0;

  /// Opt-in offline HK Protomaps v4 `.pmtiles` pack config (T27c).
  /// Default state is Option E procedural grid (`0 MB`, zero network).
  static const String offlineMapManifestUrl =
      'https://github.com/dominicwong437-ops/hophk-transit/releases/download/map-latest/offline_map_manifest.json';
  static const String offlineMapFallbackManifestUrl =
      'https://github.com/dominicwong437-ops/hophk-transit/releases/download/map-v1/offline_map_manifest.json';
  static const String offlineMapAttributionLabel =
      '© OpenStreetMap contributors · Basemap © Protomaps';
  static const String offlineMapFallbackBadge =
      'Offline map · 離線地圖（僅顯示車站）';
  static const int offlineMapDefaultMaxBytes = 40 * 1000 * 1000; // 40 MB

  /// Opt-in offline HK CSDI pedestrian footpath graph (`HPED` v2 with v1 fallback).
  static const String offlinePedGraphManifestUrl =
      'https://github.com/dominicwong437-ops/hophk-transit/releases/download/ped-v2-latest/offline_ped_graph_manifest.json';
  static const String offlinePedGraphFallbackManifestUrl =
      'https://github.com/dominicwong437-ops/hophk-transit/releases/download/ped-latest/offline_ped_graph_manifest.json';
  static const String offlinePedGraphAttributionLabel =
      '© HKSAR Lands Department (CSDI)';
  static const int offlinePedGraphMaxBytes = 15 * 1000 * 1000; // 15 MB

  /// Exact pinned Ed25519 public key registry from `pipeline/keys/public_keys.json`.
  static const Map<String, Object> pinnedPublicKeysJson = {
    'version': 1,
    'keys': {
      'k1': {
        'algorithm': 'ed25519',
        'public_key_b64': '+llfsCFBBo44zYbVLTDkMD5GuKRP4+YZ6coJ77HuOSg=',
        'role': 'active',
        'status': 'active',
      },
      'k2': {
        'algorithm': 'ed25519',
        'public_key_b64': 'CIa//jlxNaXo3F89YoKMuFRboGh4lyF4FPj4cj6GkYs=',
        'role': 'backup',
        'status': 'active',
      },
    },
  };

  static PinnedKeyRegistry defaultPinnedKeyRegistry() {
    return PinnedKeyRegistry.fromJson(
      jsonDecode(jsonEncode(pinnedPublicKeysJson)) as Map<String, dynamic>,
    );
  }
}

class PinnedPublicKeyEntry {
  const PinnedPublicKeyEntry({
    required this.keyId,
    required this.algorithm,
    required this.publicKeyB64,
    required this.role,
    required this.status,
  });

  final String keyId;
  final String algorithm;
  final String publicKeyB64;
  final String role;
  final String status;

  factory PinnedPublicKeyEntry.fromJson(
    String keyId,
    Map<String, dynamic> json,
  ) {
    return PinnedPublicKeyEntry(
      keyId: keyId,
      algorithm: json['algorithm'] is String ? json['algorithm'] as String : '',
      publicKeyB64: json['public_key_b64'] is String
          ? json['public_key_b64'] as String
          : '',
      role: json['role'] is String ? json['role'] as String : '',
      status: json['status'] is String ? json['status'] as String : '',
    );
  }
}

class PinnedKeyRegistry {
  const PinnedKeyRegistry({required this.version, required this.keys});

  final int version;
  final Map<String, PinnedPublicKeyEntry> keys;

  factory PinnedKeyRegistry.fromJson(Map<String, dynamic> json) {
    final rawKeys = json['keys'];
    if (rawKeys is! Map<String, dynamic>) {
      throw const FormatException('Invalid public_keys.json: missing keys map');
    }
    final parsed = <String, PinnedPublicKeyEntry>{};
    for (final entry in rawKeys.entries) {
      if (entry.value is Map<String, dynamic>) {
        parsed[entry.key] = PinnedPublicKeyEntry.fromJson(
          entry.key,
          entry.value as Map<String, dynamic>,
        );
      }
    }
    final versionRaw = json['version'];
    final version = versionRaw is int ? versionRaw : 1;
    return PinnedKeyRegistry(version: version, keys: Map.unmodifiable(parsed));
  }
}

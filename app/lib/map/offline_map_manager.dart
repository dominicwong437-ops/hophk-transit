// Opt-in offline HK Protomaps v4 `.pmtiles` pack manager (T27c).
//
// Guardrails:
// - Default state is `absent` (Option E procedural grid, 0 MB, never auto-downloads).
// - Downloads strictly to `<appSupportDir>/maps/hk.pmtiles.tmp`, streams SHA-256 + byte
//   verification against manifest, validates PMTiles v3 header, then atomically renames
//   to `hk.pmtiles`.
// - On ANY mismatch, error, or corrupt file on disk: cleans `.tmp`, keeps prior valid
//   pack (or falls back to Option E grid), and surfaces clear status for the UI badge.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../config/app_config.dart';
import 'package:hophk_transit/data/manifest_verifier.dart';

enum OfflineMapStatus { absent, downloading, ready, corrupt, error }

/// Restricts offline map pack URLs to HTTPS on this repo's GitHub Pages or Releases,
/// reusing the exact allowlist of [ManifestVerifier].
Uri validateOfflineMapUrl(String rawUrl) {
  final verifier = ManifestVerifier(
    keyRegistry: AppConfig.defaultPinnedKeyRegistry(),
    githubRepository: AppConfig.githubRepository,
  );
  return verifier.validateRemoteUrl(rawUrl, label: 'offline map url');
}

class OfflineMapManifest {
  const OfflineMapManifest({
    required this.schemaVersion,
    required this.packId,
    required this.version,
    required this.url,
    required this.bytes,
    required this.sha256,
    required this.bbox,
    required this.minZoom,
    required this.maxZoom,
    required this.schema,
    required this.attribution,
    this.licence,
  });

  final int schemaVersion;
  final String packId;
  final String version;
  final String url;
  final int bytes;
  final String sha256;
  final List<double> bbox;
  final int minZoom;
  final int maxZoom;
  final String schema;
  final String attribution;
  final String? licence;

  String get sizeLabel => OfflineMapManager.formatBytesMb(bytes);

  static final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

  factory OfflineMapManifest.fromJson(Map<String, dynamic> json) {
    final sv = json['schema_version'];
    if (sv != 1) {
      throw FormatException('Unsupported offline map manifest schema_version: $sv');
    }
    final packId = json['pack_id'];
    final version = json['version'];
    final url = json['url'];
    final bytes = json['bytes'];
    final sha = json['sha256'];
    final bboxRaw = json['bbox'];
    final minZoom = json['min_zoom'];
    final maxZoom = json['max_zoom'];
    final schema = json['schema'];
    final attribution = json['attribution'];

    if (packId is! String || packId.isEmpty) {
      throw const FormatException('Missing pack_id');
    }
    if (version is! String || version.isEmpty) {
      throw const FormatException('Missing version');
    }
    if (url is! String) {
      throw const FormatException('Invalid url');
    }
    try {
      validateOfflineMapUrl(url);
    } on ManifestVerificationException catch (e) {
      throw FormatException(e.message);
    }
    if (bytes is! int || bytes <= 0 || bytes > AppConfig.offlineMapDefaultMaxBytes) {
      throw FormatException(
        'Invalid bytes: $bytes (max ${AppConfig.offlineMapDefaultMaxBytes})',
      );
    }
    if (sha is! String || !_sha256Hex.hasMatch(sha.toLowerCase())) {
      throw const FormatException('Invalid sha256');
    }
    if (bboxRaw is! List || bboxRaw.length != 4) {
      throw const FormatException('Invalid bbox');
    }
    final bbox = bboxRaw.map((e) => (e as num).toDouble()).toList(growable: false);
    if (minZoom is! int || maxZoom is! int || minZoom > maxZoom) {
      throw const FormatException('Invalid zoom range');
    }
    if (schema is! String || schema.isEmpty) {
      throw const FormatException('Missing schema');
    }
    if (attribution is! String || attribution.isEmpty) {
      throw const FormatException('Missing attribution');
    }

    return OfflineMapManifest(
      schemaVersion: sv as int,
      packId: packId,
      version: version,
      url: url,
      bytes: bytes,
      sha256: sha.toLowerCase(),
      bbox: bbox,
      minZoom: minZoom,
      maxZoom: maxZoom,
      schema: schema,
      attribution: attribution,
      licence: json['licence'] is String ? json['licence'] as String : null,
    );
  }

  Map<String, dynamic> toJson() => {
        'schema_version': schemaVersion,
        'pack_id': packId,
        'version': version,
        'url': url,
        'bytes': bytes,
        'sha256': sha256,
        'bbox': bbox,
        'min_zoom': minZoom,
        'max_zoom': maxZoom,
        'schema': schema,
        'attribution': attribution,
        if (licence != null) 'licence': licence,
      };
}

class OfflineMapState {
  const OfflineMapState({
    required this.status,
    this.packPath,
    this.manifest,
    this.progress,
    this.errorMessage,
  });

  final OfflineMapStatus status;
  final String? packPath;
  final OfflineMapManifest? manifest;
  final double? progress;
  final String? errorMessage;

  bool get isReady => status == OfflineMapStatus.ready && packPath != null;

  String get attributionLabel =>
      isReady ? (manifest?.attribution ?? AppConfig.offlineMapAttributionLabel) : AppConfig.mapTileAttributionLabel;
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

class OfflineMapManager extends ChangeNotifier {
  OfflineMapManager({
    Future<Directory> Function()? mapsDirProvider,
    http.Client? client,
    Future<bool> Function(File file)? archiveValidator,
    this.manifestUrl = AppConfig.offlineMapManifestUrl,
    this.fallbackManifestUrl = AppConfig.offlineMapFallbackManifestUrl,
    this.streamTimeout = AppConfig.updateHttpTimeout,
  })  : _mapsDirProvider = mapsDirProvider ?? _defaultMapsDir,
        _client = client,
        _archiveValidator = archiveValidator ?? defaultValidatePmTilesHeader;

  static const String packFileName = 'hk.pmtiles';
  static const String tmpFileName = 'hk.pmtiles.tmp';
  static const String manifestFileName = 'hk_manifest.json';

  final Future<Directory> Function() _mapsDirProvider;
  final http.Client? _client;
  final Future<bool> Function(File file) _archiveValidator;
  final String manifestUrl;
  final String? fallbackManifestUrl;
  final Duration streamTimeout;

  OfflineMapState _state = const OfflineMapState(status: OfflineMapStatus.absent);
  OfflineMapState get state => _state;

  bool _disposed = false;

  static String formatBytesMb(int bytes) {
    final mb = bytes / 1000000.0;
    return '${mb.toStringAsFixed(1)} MB';
  }

  static Future<Directory> _defaultMapsDir() async {
    final support = await getApplicationSupportDirectory();
    return Directory(p.join(support.path, 'maps'));
  }

  /// Fast local validation of PMTiles v3 magic header (7 bytes "PMTiles" + version 3).
  static Future<bool> defaultValidatePmTilesHeader(File file) async {
    try {
      if (!await file.exists()) return false;
      final len = await file.length();
      if (len < 127) return false;
      final raf = await file.open();
      try {
        final hdr = await raf.read(8);
        if (hdr.length < 8) return false;
        final magic = String.fromCharCodes(hdr.sublist(0, 7));
        return magic == 'PMTiles' && hdr[7] == 3;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  void _emit(OfflineMapState next) {
    _state = next;
    if (!_disposed) {
      notifyListeners();
    }
  }

  /// Check local storage only. NEVER auto-downloads.
  Future<void> initialize() async {
    final Directory dir;
    try {
      dir = await _mapsDirProvider();
    } catch (_) {
      _emit(const OfflineMapState(status: OfflineMapStatus.absent));
      return;
    }
    final packFile = File(p.join(dir.path, packFileName));
    final tmpFile = File(p.join(dir.path, tmpFileName));

    // Clean any orphaned temp file from an interrupted download.
    if (await tmpFile.exists()) {
      try {
        await tmpFile.delete();
      } catch (_) {}
    }

    if (!await packFile.exists()) {
      _emit(const OfflineMapState(status: OfflineMapStatus.absent));
      return;
    }

    final valid = await _archiveValidator(packFile);
    if (!valid) {
      _emit(
        OfflineMapState(
          status: OfflineMapStatus.corrupt,
          packPath: packFile.path,
          errorMessage: 'Offline map file is corrupted. Using transit grid fallback.',
        ),
      );
      return;
    }

    OfflineMapManifest? manifest;
    final metaFile = File(p.join(dir.path, manifestFileName));
    if (!await metaFile.exists()) {
      _emit(
        OfflineMapState(
          status: OfflineMapStatus.corrupt,
          packPath: packFile.path,
          errorMessage: 'Offline map manifest missing. Using transit grid fallback.',
        ),
      );
      return;
    }
    try {
      final decoded = jsonDecode(await metaFile.readAsString());
      if (decoded is Map<String, dynamic>) {
        manifest = OfflineMapManifest.fromJson(decoded);
      }
    } catch (_) {
      manifest = null;
    }
    if (manifest == null) {
      _emit(
        OfflineMapState(
          status: OfflineMapStatus.corrupt,
          packPath: packFile.path,
          errorMessage: 'Offline map manifest invalid. Using transit grid fallback.',
        ),
      );
      return;
    }

    final actualLen = await packFile.length();
    if (actualLen != manifest.bytes) {
      _emit(
        OfflineMapState(
          status: OfflineMapStatus.corrupt,
          packPath: packFile.path,
          manifest: manifest,
          errorMessage: 'Offline map file truncated ($actualLen / ${manifest.bytes} B).',
        ),
      );
      return;
    }

    final digest = await sha256.bind(packFile.openRead()).first;
    if (digest.toString().toLowerCase() != manifest.sha256.toLowerCase()) {
      _emit(
        OfflineMapState(
          status: OfflineMapStatus.corrupt,
          packPath: packFile.path,
          manifest: manifest,
          errorMessage: 'Offline map SHA-256 mismatch. Using transit grid fallback.',
        ),
      );
      return;
    }

    _emit(
      OfflineMapState(
        status: OfflineMapStatus.ready,
        packPath: packFile.path,
        manifest: manifest,
      ),
    );
  }

  Future<OfflineMapManifest> fetchManifest() async {
    final client = _client ?? http.Client();
    final ownsClient = _client == null;
    try {
      var resp = await client
          .get(Uri.parse(manifestUrl))
          .timeout(AppConfig.updateHttpTimeout);
      final fb = fallbackManifestUrl;
      if (resp.statusCode == 404 &&
          fb != null &&
          fb.isNotEmpty &&
          fb != manifestUrl) {
        resp = await client
            .get(Uri.parse(fb))
            .timeout(AppConfig.updateHttpTimeout);
      }
      if (resp.statusCode != 200) {
        throw HttpException('Manifest HTTP ${resp.statusCode}');
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid manifest JSON object');
      }
      return OfflineMapManifest.fromJson(decoded);
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// Manual opt-in download -> verify bytes + SHA-256 + header -> atomic rename.
  Future<bool> downloadPack(OfflineMapManifest manifest) async {
    final prevState = _state;
    final dir = await _mapsDirProvider();
    await dir.create(recursive: true);
    final tmpFile = File(p.join(dir.path, tmpFileName));
    final packFile = File(p.join(dir.path, packFileName));
    final metaFile = File(p.join(dir.path, manifestFileName));

    _emit(
      OfflineMapState(
        status: OfflineMapStatus.downloading,
        packPath: prevState.packPath,
        manifest: manifest,
        progress: 0.0,
      ),
    );

    final client = _client ?? http.Client();
    final ownsClient = _client == null;
    IOSink? sink;

    Future<void> cleanupTmp() async {
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
    }

    try {
      validateOfflineMapUrl(manifest.url);
    } on ManifestVerificationException catch (e) {
      _emit(
        OfflineMapState(
          status: prevState.isReady ? OfflineMapStatus.ready : OfflineMapStatus.error,
          packPath: prevState.isReady ? prevState.packPath : null,
          manifest: prevState.manifest,
          errorMessage: e.message,
        ),
      );
      return false;
    }
    if (manifest.bytes <= 0 || manifest.bytes > AppConfig.offlineMapDefaultMaxBytes) {
      _emit(
        OfflineMapState(
          status: prevState.isReady ? OfflineMapStatus.ready : OfflineMapStatus.error,
          packPath: prevState.isReady ? prevState.packPath : null,
          manifest: prevState.manifest,
          errorMessage: 'Pack exceeds 40 MB cap (${manifest.bytes} B).',
        ),
      );
      return false;
    }

    try {
      if (await tmpFile.exists()) await tmpFile.delete();
      final req = http.Request('GET', Uri.parse(manifest.url));
      final streamed = await client.send(req).timeout(AppConfig.updateHttpTimeout);
      if (streamed.statusCode != 200) {
        await cleanupTmp();
        _emit(
          OfflineMapState(
            status: prevState.isReady ? OfflineMapStatus.ready : OfflineMapStatus.error,
            packPath: prevState.isReady ? prevState.packPath : null,
            manifest: prevState.manifest,
            errorMessage: 'Download failed (HTTP ${streamed.statusCode}).',
          ),
        );
        return false;
      }

      final activeSink = tmpFile.openWrite();
      sink = activeSink;
      final digestSink = _DigestSink();
      final hashInput = sha256.startChunkedConversion(digestSink);
      var received = 0;

      final maxAllowed = manifest.bytes < AppConfig.offlineMapDefaultMaxBytes
          ? manifest.bytes
          : AppConfig.offlineMapDefaultMaxBytes;

      await for (final chunk in streamed.stream.timeout(streamTimeout)) {
        received += chunk.length;
        if (received > maxAllowed) {
          await activeSink.flush();
          await activeSink.close();
          sink = null;
          hashInput.close();
          await cleanupTmp();
          _emit(
            OfflineMapState(
              status: prevState.isReady ? OfflineMapStatus.ready : OfflineMapStatus.error,
              packPath: prevState.isReady ? prevState.packPath : null,
              manifest: prevState.manifest,
              errorMessage: 'Download aborted: stream exceeded allowed size ($maxAllowed B).',
            ),
          );
          return false;
        }
        activeSink.add(chunk);
        hashInput.add(chunk);
        if (manifest.bytes > 0) {
          final pct = (received / manifest.bytes).clamp(0.0, 1.0);
          _emit(
            OfflineMapState(
              status: OfflineMapStatus.downloading,
              packPath: prevState.packPath,
              manifest: manifest,
              progress: pct,
            ),
          );
        }
      }
      await activeSink.flush();
      await activeSink.close();
      sink = null;
      hashInput.close();

      final actualSha = digestSink.value?.toString().toLowerCase() ?? '';
      if (received != manifest.bytes) {
        await cleanupTmp();
        _emit(
          OfflineMapState(
            status: prevState.isReady ? OfflineMapStatus.ready : OfflineMapStatus.error,
            packPath: prevState.isReady ? prevState.packPath : null,
            manifest: prevState.manifest,
            errorMessage: 'Size mismatch (expected ${manifest.bytes} B, got $received B).',
          ),
        );
        return false;
      }
      if (actualSha != manifest.sha256.toLowerCase()) {
        await cleanupTmp();
        _emit(
          OfflineMapState(
            status: prevState.isReady ? OfflineMapStatus.ready : OfflineMapStatus.error,
            packPath: prevState.isReady ? prevState.packPath : null,
            manifest: prevState.manifest,
            errorMessage: 'SHA-256 verification failed. Temporary file discarded.',
          ),
        );
        return false;
      }
      if (!await _archiveValidator(tmpFile)) {
        await cleanupTmp();
        _emit(
          OfflineMapState(
            status: prevState.isReady ? OfflineMapStatus.ready : OfflineMapStatus.error,
            packPath: prevState.isReady ? prevState.packPath : null,
            manifest: prevState.manifest,
            errorMessage: 'Downloaded file is not a valid PMTiles v3 archive.',
          ),
        );
        return false;
      }

      // Atomic swap into place.
      await tmpFile.rename(packFile.path);
      await metaFile.writeAsString(jsonEncode(manifest.toJson()));
      _emit(
        OfflineMapState(
          status: OfflineMapStatus.ready,
          packPath: packFile.path,
          manifest: manifest,
        ),
      );
      return true;
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      await cleanupTmp();
      _emit(
        OfflineMapState(
          status: prevState.isReady ? OfflineMapStatus.ready : OfflineMapStatus.error,
          packPath: prevState.isReady ? prevState.packPath : null,
          manifest: prevState.manifest,
          errorMessage: 'Offline map download error: $e',
        ),
      );
      return false;
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// Non-blocking update check for an already-installed offline map pack.
  ///
  /// Fetches `offline_map_manifest.json` and downloads atomically only when
  /// the remote `sha256` differs from the installed manifest. Fails silently
  /// when offline or on any error, preserving the existing LKG pack.
  Future<bool> checkAndUpdateIfNeeded() async {
    final prevState = _state;
    if (!prevState.isReady || prevState.packPath == null) return false;
    try {
      final remote = await fetchManifest();
      if (remote.sha256 == prevState.manifest?.sha256) {
        return false;
      }
      return await downloadPack(remote);
    } catch (_) {
      // Preserve existing ready LKG pack silently when offline or unreachable.
      if (prevState.isReady && !_state.isReady) {
        _emit(prevState);
      }
      return false;
    }
  }

  /// One-tap delete returning immediately to Option E grid.
  Future<void> deletePack() async {
    final dir = await _mapsDirProvider();
    for (final name in [packFileName, tmpFileName, manifestFileName]) {
      final f = File(p.join(dir.path, name));
      if (await f.exists()) {
        await f.delete();
      }
    }
    _emit(const OfflineMapState(status: OfflineMapStatus.absent));
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

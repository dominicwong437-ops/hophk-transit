// Opt-in offline HK CSDI pedestrian footpath graph manager (UI-S4i).
//
// Mirrors `OfflineMapManager` guardrails:
// - Default state is `absent` (0 MB, never auto-downloads).
// - `fetchManifest()` retries once against `fallbackManifestUrl` (`ped-v1`) on HTTP 404.
// - Atomic `downloadPack()` verifies HTTPS repo allowlist, `< 15 MB` cap, exact bytes,
//   SHA-256, and `HPED` v1 header before renaming `.tmp` into place.
// - `checkAndUpdateIfNeeded()` silently preserves the existing LKG pack when offline.
// - Lazy cached `loadPathfinder()` parses the local `.bin.gz` once per pack update.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../config/app_config.dart';
import 'offline_map_manager.dart';
import 'pedestrian_pathfinder.dart';

enum OfflinePedGraphStatus { absent, downloading, ready, corrupt, error }

class OfflinePedGraphManifest {
  const OfflinePedGraphManifest({
    required this.schemaVersion,
    required this.packId,
    required this.version,
    required this.url,
    required this.bytes,
    required this.sha256,
    required this.nodeCount,
    required this.edgeCount,
    required this.attribution,
    required this.licence,
  });

  final int schemaVersion;
  final String packId;
  final String version;
  final String url;
  final int bytes;
  final String sha256;
  final int nodeCount;
  final int edgeCount;
  final String attribution;
  final String licence;

  String get sizeLabel => OfflineMapManager.formatBytesMb(bytes);

  static final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

  factory OfflinePedGraphManifest.fromJson(Map<String, dynamic> json) {
    final sv = json['schema_version'];
    if (sv != 1) {
      throw FormatException(
        'Unsupported pedestrian graph manifest schema_version: $sv',
      );
    }
    final packId = json['pack_id'];
    final version = json['version'];
    final url = json['url'];
    final bytes = json['bytes'];
    final sha = json['sha256'];
    final nodeCount = json['node_count'];
    final edgeCount = json['edge_count'];
    final attribution = json['attribution'];
    final licence = json['licence'];

    if (packId is! String || packId.isEmpty) {
      throw const FormatException('Missing pack_id');
    }
    if (version is! String || version.isEmpty) {
      throw const FormatException('Missing version');
    }
    if (url is! String) {
      throw const FormatException('Invalid url');
    }
    validateOfflineMapUrl(url);
    if (bytes is! int ||
        bytes <= 0 ||
        bytes > AppConfig.offlinePedGraphMaxBytes) {
      throw FormatException(
        'Invalid bytes: $bytes (max ${AppConfig.offlinePedGraphMaxBytes})',
      );
    }
    if (sha is! String || !_sha256Hex.hasMatch(sha.toLowerCase())) {
      throw const FormatException('Invalid sha256');
    }
    if (nodeCount is! int || nodeCount < 2) {
      throw FormatException('Invalid node_count: $nodeCount');
    }
    if (edgeCount is! int || edgeCount < 1) {
      throw FormatException('Invalid edge_count: $edgeCount');
    }
    if (attribution is! String || attribution.isEmpty) {
      throw const FormatException('Missing attribution');
    }
    if (licence is! String || licence.isEmpty) {
      throw const FormatException('Missing licence');
    }

    return OfflinePedGraphManifest(
      schemaVersion: sv as int,
      packId: packId,
      version: version,
      url: url,
      bytes: bytes,
      sha256: sha.toLowerCase(),
      nodeCount: nodeCount,
      edgeCount: edgeCount,
      attribution: attribution,
      licence: licence,
    );
  }

  Map<String, dynamic> toJson() => {
        'schema_version': schemaVersion,
        'pack_id': packId,
        'version': version,
        'url': url,
        'bytes': bytes,
        'sha256': sha256,
        'node_count': nodeCount,
        'edge_count': edgeCount,
        'attribution': attribution,
        'licence': licence,
      };
}

class OfflinePedGraphState {
  const OfflinePedGraphState({
    required this.status,
    this.packPath,
    this.manifest,
    this.progress,
    this.errorMessage,
  });

  final OfflinePedGraphStatus status;
  final String? packPath;
  final OfflinePedGraphManifest? manifest;
  final double? progress;
  final String? errorMessage;

  bool get isReady => status == OfflinePedGraphStatus.ready && packPath != null;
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

class OfflinePedGraphManager extends ChangeNotifier {
  OfflinePedGraphManager({
    Future<Directory> Function()? storageDirProvider,
    http.Client? client,
    this.manifestUrl = AppConfig.offlinePedGraphManifestUrl,
    this.fallbackManifestUrl = AppConfig.offlinePedGraphFallbackManifestUrl,
    this.streamTimeout = AppConfig.updateHttpTimeout,
  })  : _storageDirProvider = storageDirProvider ?? _defaultStorageDir,
        _client = client;

  static const String packFileName = 'hk_pedestrian_graph.bin.gz';
  static const String tmpFileName = 'hk_pedestrian_graph.bin.gz.tmp';
  static const String manifestFileName = 'offline_ped_graph_manifest.json';

  final Future<Directory> Function() _storageDirProvider;
  final http.Client? _client;
  final String manifestUrl;
  final String? fallbackManifestUrl;
  final Duration streamTimeout;

  OfflinePedGraphState _state =
      const OfflinePedGraphState(status: OfflinePedGraphStatus.absent);
  OfflinePedGraphState get state => _state;

  PedestrianPathfinder? _cachedPathfinder;
  String? _cachedSha256;
  bool _disposed = false;

  static Future<Directory> _defaultStorageDir() async {
    final support = await getApplicationSupportDirectory();
    return Directory(p.join(support.path, 'ped_graph'));
  }

  void _emit(OfflinePedGraphState next) {
    _state = next;
    if (!_disposed) {
      notifyListeners();
    }
  }

  void _clearCache() {
    _cachedPathfinder = null;
    _cachedSha256 = null;
  }

  /// Check local storage only. NEVER auto-downloads.
  Future<void> initialize() async {
    final Directory dir;
    try {
      dir = await _storageDirProvider();
    } catch (_) {
      _clearCache();
      _emit(const OfflinePedGraphState(status: OfflinePedGraphStatus.absent));
      return;
    }
    final packFile = File(p.join(dir.path, packFileName));
    final tmpFile = File(p.join(dir.path, tmpFileName));
    if (await tmpFile.exists()) {
      try {
        await tmpFile.delete();
      } catch (_) {}
    }
    if (!await packFile.exists()) {
      _clearCache();
      _emit(const OfflinePedGraphState(status: OfflinePedGraphStatus.absent));
      return;
    }

    final metaFile = File(p.join(dir.path, manifestFileName));
    if (!await metaFile.exists()) {
      _clearCache();
      _emit(
        OfflinePedGraphState(
          status: OfflinePedGraphStatus.corrupt,
          packPath: packFile.path,
          errorMessage: 'Pedestrian graph manifest missing.',
        ),
      );
      return;
    }

    OfflinePedGraphManifest? manifest;
    try {
      final decoded = jsonDecode(await metaFile.readAsString());
      if (decoded is Map<String, dynamic>) {
        manifest = OfflinePedGraphManifest.fromJson(decoded);
      }
    } catch (_) {
      manifest = null;
    }
    if (manifest == null) {
      _clearCache();
      _emit(
        OfflinePedGraphState(
          status: OfflinePedGraphStatus.corrupt,
          packPath: packFile.path,
          errorMessage: 'Pedestrian graph manifest invalid.',
        ),
      );
      return;
    }

    final gzBytes = await packFile.readAsBytes();
    if (gzBytes.length != manifest.bytes) {
      _clearCache();
      _emit(
        OfflinePedGraphState(
          status: OfflinePedGraphStatus.corrupt,
          packPath: packFile.path,
          manifest: manifest,
          errorMessage:
              'Pedestrian graph truncated (${gzBytes.length} / ${manifest.bytes} B).',
        ),
      );
      return;
    }

    final actualSha = sha256.convert(gzBytes).toString().toLowerCase();
    if (actualSha != manifest.sha256) {
      _clearCache();
      _emit(
        OfflinePedGraphState(
          status: OfflinePedGraphStatus.corrupt,
          packPath: packFile.path,
          manifest: manifest,
          errorMessage: 'Pedestrian graph SHA-256 mismatch.',
        ),
      );
      return;
    }

    if (!PedestrianPathfinder.validateGzippedBytes(gzBytes)) {
      _clearCache();
      _emit(
        OfflinePedGraphState(
          status: OfflinePedGraphStatus.corrupt,
          packPath: packFile.path,
          manifest: manifest,
          errorMessage: 'Pedestrian graph has invalid HPED v1 header.',
        ),
      );
      return;
    }

    _emit(
      OfflinePedGraphState(
        status: OfflinePedGraphStatus.ready,
        packPath: packFile.path,
        manifest: manifest,
      ),
    );
  }

  /// Fetches manifest, retrying once against [fallbackManifestUrl] on HTTP 404.
  Future<OfflinePedGraphManifest> fetchManifest() async {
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
        throw HttpException('Pedestrian graph manifest HTTP ${resp.statusCode}');
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid pedestrian graph manifest JSON');
      }
      return OfflinePedGraphManifest.fromJson(decoded);
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// Atomic download -> size/SHA-256/`HPED` v1 verification -> rename.
  Future<bool> downloadPack(OfflinePedGraphManifest manifest) async {
    final prevState = _state;
    final dir = await _storageDirProvider();
    await dir.create(recursive: true);
    final tmpFile = File(p.join(dir.path, tmpFileName));
    final packFile = File(p.join(dir.path, packFileName));
    final metaFile = File(p.join(dir.path, manifestFileName));

    _emit(
      OfflinePedGraphState(
        status: OfflinePedGraphStatus.downloading,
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
    } catch (e) {
      _emit(
        OfflinePedGraphState(
          status: prevState.isReady
              ? OfflinePedGraphStatus.ready
              : OfflinePedGraphStatus.error,
          packPath: prevState.isReady ? prevState.packPath : null,
          manifest: prevState.manifest,
          errorMessage: '$e',
        ),
      );
      return false;
    }

    if (manifest.bytes <= 0 ||
        manifest.bytes > AppConfig.offlinePedGraphMaxBytes) {
      _emit(
        OfflinePedGraphState(
          status: prevState.isReady
              ? OfflinePedGraphStatus.ready
              : OfflinePedGraphStatus.error,
          packPath: prevState.isReady ? prevState.packPath : null,
          manifest: prevState.manifest,
          errorMessage: 'Pedestrian graph exceeds 15 MB cap (${manifest.bytes} B).',
        ),
      );
      return false;
    }

    try {
      if (await tmpFile.exists()) await tmpFile.delete();
      final req = http.Request('GET', Uri.parse(manifest.url));
      final streamed =
          await client.send(req).timeout(AppConfig.updateHttpTimeout);
      if (streamed.statusCode != 200) {
        await cleanupTmp();
        _emit(
          OfflinePedGraphState(
            status: prevState.isReady
                ? OfflinePedGraphStatus.ready
                : OfflinePedGraphStatus.error,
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
      final maxAllowed = manifest.bytes < AppConfig.offlinePedGraphMaxBytes
          ? manifest.bytes
          : AppConfig.offlinePedGraphMaxBytes;

      await for (final chunk in streamed.stream.timeout(streamTimeout)) {
        received += chunk.length;
        if (received > maxAllowed) {
          await activeSink.flush();
          await activeSink.close();
          sink = null;
          hashInput.close();
          await cleanupTmp();
          _emit(
            OfflinePedGraphState(
              status: prevState.isReady
                  ? OfflinePedGraphStatus.ready
                  : OfflinePedGraphStatus.error,
              packPath: prevState.isReady ? prevState.packPath : null,
              manifest: prevState.manifest,
              errorMessage:
                  'Download aborted: stream exceeded allowed size ($maxAllowed B).',
            ),
          );
          return false;
        }
        activeSink.add(chunk);
        hashInput.add(chunk);
        if (manifest.bytes > 0) {
          _emit(
            OfflinePedGraphState(
              status: OfflinePedGraphStatus.downloading,
              packPath: prevState.packPath,
              manifest: manifest,
              progress: (received / manifest.bytes).clamp(0.0, 1.0),
            ),
          );
        }
      }

      await activeSink.flush();
      await activeSink.close();
      sink = null;
      hashInput.close();

      final actualSha = digestSink.value?.toString().toLowerCase() ?? '';
      if (received != manifest.bytes || actualSha != manifest.sha256) {
        await cleanupTmp();
        _emit(
          OfflinePedGraphState(
            status: prevState.isReady
                ? OfflinePedGraphStatus.ready
                : OfflinePedGraphStatus.error,
            packPath: prevState.isReady ? prevState.packPath : null,
            manifest: prevState.manifest,
            errorMessage: 'Pedestrian graph verification failed (bytes/SHA-256).',
          ),
        );
        return false;
      }

      final tmpBytes = await tmpFile.readAsBytes();
      if (!PedestrianPathfinder.validateGzippedBytes(tmpBytes)) {
        await cleanupTmp();
        _emit(
          OfflinePedGraphState(
            status: prevState.isReady
                ? OfflinePedGraphStatus.ready
                : OfflinePedGraphStatus.error,
            packPath: prevState.isReady ? prevState.packPath : null,
            manifest: prevState.manifest,
            errorMessage: 'Downloaded file is not a valid HPED v1 graph.',
          ),
        );
        return false;
      }

      await tmpFile.rename(packFile.path);
      await metaFile.writeAsString(jsonEncode(manifest.toJson()));
      _clearCache();
      _emit(
        OfflinePedGraphState(
          status: OfflinePedGraphStatus.ready,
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
        OfflinePedGraphState(
          status: prevState.isReady
              ? OfflinePedGraphStatus.ready
              : OfflinePedGraphStatus.error,
          packPath: prevState.isReady ? prevState.packPath : null,
          manifest: prevState.manifest,
          errorMessage: 'Pedestrian graph download error: $e',
        ),
      );
      return false;
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// Non-blocking update check for an already-installed graph pack.
  /// Silently preserves the existing LKG pack when offline or on any error.
  Future<bool> checkAndUpdateIfNeeded({bool allowInitialDownload = false}) async {
    final prevState = _state;
    if (!allowInitialDownload && (!prevState.isReady || prevState.packPath == null)) {
      return false;
    }
    try {
      final remote = await fetchManifest();
      if (prevState.isReady && remote.sha256 == prevState.manifest?.sha256) {
        return false;
      }
      return await downloadPack(remote);
    } catch (_) {
      if (prevState.isReady && !_state.isReady) {
        _emit(prevState);
      }
      return false;
    }
  }

  /// Previously loaded [PedestrianPathfinder] instance, if cached in memory.
  PedestrianPathfinder? get cachedPathfinder => _cachedPathfinder;

  /// Lazy cached [PedestrianPathfinder] loader.
  Future<PedestrianPathfinder?> loadPathfinder() async {
    final st = _state;
    if (!st.isReady || st.packPath == null) return null;
    final currentSha = st.manifest?.sha256;
    if (_cachedPathfinder != null && _cachedSha256 == currentSha) {
      return _cachedPathfinder;
    }
    try {
      final bytes = await File(st.packPath!).readAsBytes();
      final pf = PedestrianPathfinder.fromGzippedBytes(bytes);
      _cachedPathfinder = pf;
      _cachedSha256 = currentSha;
      return pf;
    } catch (_) {
      _clearCache();
      return null;
    }
  }

  Future<void> deletePack() async {
    final dir = await _storageDirProvider();
    for (final name in [packFileName, tmpFileName, manifestFileName]) {
      final f = File(p.join(dir.path, name));
      if (await f.exists()) {
        await f.delete();
      }
    }
    _clearCache();
    _emit(const OfflinePedGraphState(status: OfflinePedGraphStatus.absent));
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../config/app_config.dart';
import 'database_manager.dart';
import 'manifest_verifier.dart';
import 'models.dart';

enum UpdateStatus { updated, upToDate, rejected, networkError }

class UpdateResult {
  const UpdateResult({
    required this.status,
    required this.message,
    this.errorCode,
    this.versionInfo,
  });

  final UpdateStatus status;
  final String message;
  final String? errorCode;
  final DatabaseVersionInfo? versionInfo;

  bool get isSuccess =>
      status == UpdateStatus.updated || status == UpdateStatus.upToDate;
}

/// Fail-closed remote SQLite updater for HopHK Transit.
///
/// Protocol:
/// 1. Fetch unsigned `v1/latest.json` from allowed HTTPS Pages/Releases host.
/// 2. Fetch `manifest.json`, verify exact `manifest_sha256`, prod invariants,
///    schema/app version compat, and pinned Ed25519 signature (`k1`/`k2`).
/// 3. Skip download if active DB already matches `data_version`.
/// 4. Download `hophk.db.gz`, verify exact `gz_size_bytes` and `gz_sha256`
///    BEFORE decompressing.
/// 5. Bounded gzip decompression (rejects gzip bombs), verify exact
///    `raw_size_bytes` and `raw_sha256`.
/// 6. Verify SQLite integrity & FTS5, then atomically swap while preserving LKG.
class UpdateManager {
  UpdateManager({
    required this.databaseManager,
    ManifestVerifier? verifier,
    http.Client? httpClient,
    String? latestUrl,
    this.timeout = AppConfig.updateHttpTimeout,
  }) : verifier = verifier ?? ManifestVerifier(),
       _httpClient = httpClient ?? http.Client(),
       _ownsClient = httpClient == null,
       latestUrl = latestUrl ?? AppConfig.defaultLatestUrl;

  final DatabaseManager databaseManager;
  final ManifestVerifier verifier;
  final http.Client _httpClient;
  final bool _ownsClient;
  final String latestUrl;
  final Duration timeout;

  Future<UpdateResult> checkAndApplyUpdate({bool force = false}) async {
    File? stagingGz;
    File? stagingDb;
    try {
      final latestUri = verifier.validateRemoteUrl(
        latestUrl,
        label: 'latest_url',
      );
      final latestBytes = await _fetchBytes(
        latestUri,
        maxBytes: 256 * 1024,
        label: 'latest.json',
      );

      final Object? latestJson;
      try {
        latestJson = jsonDecode(utf8.decode(latestBytes));
      } on FormatException catch (e) {
        return UpdateResult(
          status: UpdateStatus.rejected,
          errorCode: 'invalid_latest_json',
          message: 'latest.json is not valid JSON: ${e.message}',
        );
      }

      final pointer = verifier.validateLatestPointer(latestJson);

      final manifestBytes = await _fetchBytes(
        pointer.manifestUrl,
        maxBytes: 2 * 1024 * 1024,
        label: 'manifest.json',
      );
      final verifiedManifest = await verifier.verifyManifestBytes(
        manifestBytes,
        latestPointer: pointer,
      );

      final current = databaseManager.currentVersionInfo;
      if (!force && current.dataVersion == verifiedManifest.dataVersion) {
        return UpdateResult(
          status: UpdateStatus.upToDate,
          message: 'Already up to date (${current.dataVersion})',
          versionInfo: current,
        );
      }

      // Download compressed SQLite asset with strict byte cap.
      final gzBytes = await _fetchBytes(
        pointer.dbUrl,
        maxBytes: verifier.maxGzDbBytes,
        label: 'hophk.db.gz',
      );
      if (gzBytes.length != verifiedManifest.gzSizeBytes) {
        return UpdateResult(
          status: UpdateStatus.rejected,
          errorCode: 'gz_size_mismatch',
          message:
              'Downloaded gzip size ${gzBytes.length} != manifest ${verifiedManifest.gzSizeBytes}',
        );
      }
      final actualGzSha = ManifestVerifier.sha256Hex(gzBytes);
      if (actualGzSha != verifiedManifest.gzSha256) {
        return UpdateResult(
          status: UpdateStatus.rejected,
          errorCode: 'gz_sha256_mismatch',
          message:
              'Downloaded gzip SHA-256 mismatch ($actualGzSha != ${verifiedManifest.gzSha256})',
        );
      }

      final stamp = DateTime.now().microsecondsSinceEpoch;
      stagingGz = File(
        p.join(databaseManager.stagingDir.path, '.update_$stamp.db.gz.tmp'),
      );
      stagingDb = File(
        p.join(databaseManager.stagingDir.path, '.update_$stamp.db.tmp'),
      );
      stagingGz.writeAsBytesSync(gzBytes, flush: true);

      // Bounded gzip decompression to guard against gzip bombs.
      final maxAllowedRaw = verifiedManifest.rawSizeBytes < verifier.maxRawDbBytes
          ? verifiedManifest.rawSizeBytes
          : verifier.maxRawDbBytes;
      final rawBytes = await _decompressGzipBounded(
        gzBytes,
        maxBytes: maxAllowedRaw,
      );
      if (rawBytes.length != verifiedManifest.rawSizeBytes) {
        return UpdateResult(
          status: UpdateStatus.rejected,
          errorCode: 'raw_size_mismatch',
          message:
              'Decompressed DB size ${rawBytes.length} != manifest ${verifiedManifest.rawSizeBytes}',
        );
      }
      final actualRawSha = ManifestVerifier.sha256Hex(rawBytes);
      if (actualRawSha != verifiedManifest.rawSha256) {
        return UpdateResult(
          status: UpdateStatus.rejected,
          errorCode: 'raw_sha256_mismatch',
          message:
              'Decompressed DB SHA-256 mismatch ($actualRawSha != ${verifiedManifest.rawSha256})',
        );
      }

      stagingDb.writeAsBytesSync(rawBytes, flush: true);

      final nextInfo = await databaseManager.activateVerifiedStagingDb(
        stagingDbFile: stagingDb,
        dataVersion: verifiedManifest.dataVersion,
        expectedSha256: verifiedManifest.rawSha256,
      );

      return UpdateResult(
        status: UpdateStatus.updated,
        message: 'Updated transit DB to ${nextInfo.dataVersion}',
        versionInfo: nextInfo,
      );
    } on ManifestVerificationException catch (e) {
      return UpdateResult(
        status: UpdateStatus.rejected,
        errorCode: e.code,
        message: e.message,
      );
    } on DatabaseIntegrityException catch (e) {
      return UpdateResult(
        status: UpdateStatus.rejected,
        errorCode: e.code,
        message: e.message,
      );
    } on TimeoutException {
      return const UpdateResult(
        status: UpdateStatus.networkError,
        errorCode: 'timeout',
        message: 'Update request timed out',
      );
    } on SocketException catch (e) {
      return UpdateResult(
        status: UpdateStatus.networkError,
        errorCode: 'network_error',
        message: 'Network error: ${e.message}',
      );
    } on http.ClientException catch (e) {
      return UpdateResult(
        status: UpdateStatus.networkError,
        errorCode: 'http_client_error',
        message: 'HTTP error: ${e.message}',
      );
    } on _HttpStatusException catch (e) {
      return UpdateResult(
        status: UpdateStatus.networkError,
        errorCode: 'http_${e.statusCode}',
        message: e.message,
      );
    } on _SizeLimitException catch (e) {
      return UpdateResult(
        status: UpdateStatus.rejected,
        errorCode: e.code,
        message: e.message,
      );
    } catch (e) {
      return UpdateResult(
        status: UpdateStatus.rejected,
        errorCode: 'unexpected_error',
        message: 'Update failed: $e',
      );
    } finally {
      for (final f in [stagingGz, stagingDb]) {
        if (f != null && f.existsSync()) {
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }
    }
  }

  Future<Uint8List> _fetchBytes(
    Uri uri, {
    required int maxBytes,
    required String label,
  }) async {
    final resp = await _httpClient
        .get(
          uri,
          headers: const {
            'Accept': 'application/json, application/octet-stream',
            'User-Agent': 'HopHK-Transit/${AppConfig.appVersion}',
          },
        )
        .timeout(timeout);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw _HttpStatusException(
        resp.statusCode,
        'Failed fetching $label: HTTP ${resp.statusCode}',
      );
    }
    if (resp.bodyBytes.length > maxBytes) {
      throw _SizeLimitException(
        'response_too_large',
        '$label exceeds max size $maxBytes bytes (got ${resp.bodyBytes.length})',
      );
    }
    return resp.bodyBytes;
  }

  Future<Uint8List> _decompressGzipBounded(
    Uint8List gzBytes, {
    required int maxBytes,
  }) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    try {
      await for (final chunk in Stream<List<int>>.value(
        gzBytes,
      ).transform(gzip.decoder)) {
        total += chunk.length;
        if (total > maxBytes) {
          throw _SizeLimitException(
            'decompressed_too_large',
            'Gzip payload exceeds declared raw size limit ($maxBytes bytes)',
          );
        }
        builder.add(chunk);
      }
    } on _SizeLimitException {
      rethrow;
    } catch (e) {
      throw ManifestVerificationException(
        'gzip_decode_failed',
        'Invalid gzip archive: $e',
      );
    }
    return builder.takeBytes();
  }

  void dispose() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }
}

class _HttpStatusException implements Exception {
  const _HttpStatusException(this.statusCode, this.message);
  final int statusCode;
  final String message;
}

class _SizeLimitException implements Exception {
  const _SizeLimitException(this.code, this.message);
  final String code;
  final String message;
}

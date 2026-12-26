import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

import '../config/app_config.dart';
import 'canonical_json.dart';

/// Thrown when any remote pointer or signed manifest fails fail-closed verification.
class ManifestVerificationException implements Exception {
  const ManifestVerificationException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'ManifestVerificationException($code): $message';
}

/// Verified unsigned pointer from Pages `v1/latest.json`.
class LatestPointer {
  const LatestPointer({
    required this.dataVersion,
    required this.releaseTag,
    required this.dbUrl,
    required this.manifestUrl,
    required this.manifestSha256,
    this.rollbackFrom,
    this.rollbackReason,
  });

  final String dataVersion;
  final String releaseTag;
  final Uri dbUrl;
  final Uri manifestUrl;
  final String manifestSha256;
  final String? rollbackFrom;
  final String? rollbackReason;
}

/// Verified production manifest metadata after fail-closed signature and invariant checks.
class VerifiedManifest {
  const VerifiedManifest({
    required this.dataVersion,
    required this.schemaVersion,
    required this.minAppVersion,
    required this.keyId,
    required this.rawSha256,
    required this.rawSizeBytes,
    required this.gzSha256,
    required this.gzSizeBytes,
    required this.tableCounts,
    required this.rawJson,
  });

  final String dataVersion;
  final int schemaVersion;
  final String minAppVersion;
  final String keyId;
  final String rawSha256;
  final int rawSizeBytes;
  final String gzSha256;
  final int gzSizeBytes;
  final Map<String, int> tableCounts;
  final Map<String, dynamic> rawJson;
}

/// Fail-closed verifier for HopHK Transit remote update pointers and signed manifests.
class ManifestVerifier {
  ManifestVerifier({
    PinnedKeyRegistry? keyRegistry,
    this.supportedSchemaVersion = AppConfig.supportedSchemaVersion,
    this.minSupportedSchemaVersion = AppConfig.minSupportedSchemaVersion,
    this.currentAppVersion = AppConfig.appVersion,
    this.githubRepository = AppConfig.githubRepository,
    this.maxRawDbBytes = AppConfig.maxRawDbBytes,
    this.maxGzDbBytes = AppConfig.maxGzDbBytes,
  }) : keyRegistry = keyRegistry ?? AppConfig.defaultPinnedKeyRegistry();

  final PinnedKeyRegistry keyRegistry;
  final int supportedSchemaVersion;
  final int minSupportedSchemaVersion;
  final String currentAppVersion;
  final String githubRepository;
  final int maxRawDbBytes;
  final int maxGzDbBytes;

  static final RegExp _sha256Re = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _dataVersionRe = RegExp(r'^[A-Za-z0-9._-]{1,64}$');
  static final RegExp _semverRe = RegExp(r'^(\d+)\.(\d+)\.(\d+)$');
  static const List<String> _requiredPositiveTables = [
    'route',
    'stop',
    'route_stop',
  ];

  /// Restricts remote update URLs to HTTPS on
  /// `github.com/<owner>/<repo>/releases/...` or `<owner>.github.io/<repo>/...`.
  Uri validateRemoteUrl(Object? rawUrl, {required String label}) {
    if (rawUrl is! String || rawUrl.trim().isEmpty) {
      throw ManifestVerificationException(
        'invalid_url',
        'Missing $label',
      );
    }
    final Uri uri;
    try {
      uri = Uri.parse(rawUrl.trim());
    } on FormatException catch (e) {
      throw ManifestVerificationException(
        'invalid_url',
        'Malformed $label: ${e.message}',
      );
    }
    if (uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw ManifestVerificationException(
        'invalid_url',
        'Rejected $label: must be https:// URL without userinfo',
      );
    }
    if (uri.hasPort && uri.port != 443) {
      throw ManifestVerificationException(
        'invalid_url',
        'Rejected $label: unexpected port ${uri.port}',
      );
    }

    String decodedPath;
    try {
      decodedPath = Uri.decodeComponent(uri.path);
    } on ArgumentError {
      throw ManifestVerificationException(
        'invalid_url',
        'Rejected $label: invalid percent-encoding in path',
      );
    }
    if (decodedPath.contains('\\') || decodedPath.contains('\x00')) {
      throw ManifestVerificationException(
        'invalid_url',
        'Rejected $label: forbidden path characters',
      );
    }
    final rawSegs =
        decodedPath.split('/').where((s) => s.isNotEmpty).toList();
    if (rawSegs.any((s) => s == '.' || s == '..')) {
      throw ManifestVerificationException(
        'invalid_url',
        'Rejected $label: path traversal segment',
      );
    }

    final repoParts = githubRepository.split('/');
    if (repoParts.length != 2 ||
        repoParts[0].trim().isEmpty ||
        repoParts[1].trim().isEmpty) {
      throw ManifestVerificationException(
        'invalid_repo',
        'Invalid githubRepository config: $githubRepository',
      );
    }
    final ownerL = repoParts[0].trim().toLowerCase();
    final nameL = repoParts[1].trim().toLowerCase();
    final hostL = uri.host.toLowerCase();
    final segsL = rawSegs.map((s) => s.toLowerCase()).toList();

    final isGhRelease = hostL == 'github.com' &&
        segsL.length >= 4 &&
        segsL[0] == ownerL &&
        segsL[1] == nameL &&
        segsL[2] == 'releases';
    final isGhPages = hostL == '$ownerL.github.io' &&
        ((segsL.length >= 2 && segsL[0] == nameL) ||
            (nameL == '$ownerL.github.io' && segsL.isNotEmpty));

    if (!isGhRelease && !isGhPages) {
      throw ManifestVerificationException(
        'disallowed_host_or_path',
        'Rejected $label host/path: $uri',
      );
    }
    return uri;
  }

  /// Validates the unsigned `v1/latest.json` pointer fail-closed.
  LatestPointer validateLatestPointer(Object? rawJson) {
    if (rawJson is! Map<String, dynamic>) {
      throw const ManifestVerificationException(
        'invalid_latest',
        'latest.json must be a JSON object',
      );
    }
    final dv = rawJson['data_version'];
    if (dv is! String || !_dataVersionRe.hasMatch(dv)) {
      throw const ManifestVerificationException(
        'invalid_latest',
        'latest.json missing valid data_version',
      );
    }
    final releaseTag = rawJson['release_tag'];
    if (releaseTag is! String || releaseTag.trim().isEmpty) {
      throw const ManifestVerificationException(
        'invalid_latest',
        'latest.json missing release_tag',
      );
    }
    final mfSha = rawJson['manifest_sha256'];
    if (mfSha is! String || !_sha256Re.hasMatch(mfSha)) {
      throw const ManifestVerificationException(
        'invalid_latest',
        'latest.json missing valid lowercase hex manifest_sha256',
      );
    }
    final mfUrl = validateRemoteUrl(
      rawJson['manifest_url'],
      label: 'manifest_url',
    );
    final dbUrl = validateRemoteUrl(rawJson['db_url'], label: 'db_url');

    return LatestPointer(
      dataVersion: dv,
      releaseTag: releaseTag.trim(),
      dbUrl: dbUrl,
      manifestUrl: mfUrl,
      manifestSha256: mfSha,
      rollbackFrom: rawJson['rollback_from'] is String
          ? rawJson['rollback_from'] as String
          : null,
      rollbackReason: rawJson['rollback_reason'] is String
          ? rawJson['rollback_reason'] as String
          : null,
    );
  }

  /// Verifies raw manifest bytes against `latestPointer.manifestSha256`,
  /// parses JSON, checks `data_version`, and verifies Ed25519 signature + invariants.
  Future<VerifiedManifest> verifyManifestBytes(
    Uint8List manifestBytes, {
    required LatestPointer latestPointer,
  }) async {
    final actualSha = sha256Hex(manifestBytes);
    if (actualSha != latestPointer.manifestSha256) {
      throw ManifestVerificationException(
        'manifest_sha256_mismatch',
        'Manifest SHA-256 mismatch: expected ${latestPointer.manifestSha256}, got $actualSha',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(manifestBytes));
    } on FormatException catch (e) {
      throw ManifestVerificationException(
        'invalid_manifest_json',
        'Manifest is not valid UTF-8 JSON: ${e.message}',
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw const ManifestVerificationException(
        'invalid_manifest_json',
        'Manifest must be a JSON object',
      );
    }
    final verified = await verifyManifest(decoded);
    if (verified.dataVersion != latestPointer.dataVersion) {
      throw ManifestVerificationException(
        'data_version_mismatch',
        'Manifest data_version ${verified.dataVersion} != pointer ${latestPointer.dataVersion}',
      );
    }
    return verified;
  }

  /// Fail-closed verification of production invariants, schema/app version compatibility,
  /// hashes/sizes, core table counts, and Ed25519 signature over canonical UTF-8 JSON.
  Future<VerifiedManifest> verifyManifest(Map<String, dynamic> manifest) async {
    // 1. Strict production invariants.
    final dryRun = manifest['dry_run'];
    if (dryRun is! bool || dryRun != false) {
      throw const ManifestVerificationException(
        'dry_run_rejected',
        'Manifest rejected: dry_run must be false',
      );
    }
    final allowQuarantine = manifest['allow_quarantine'];
    final quarantineAllowed = manifest['quarantine_allowed'];
    if (allowQuarantine is! bool ||
        allowQuarantine == true ||
        quarantineAllowed == true) {
      throw const ManifestVerificationException(
        'quarantine_rejected',
        'Manifest rejected: allow_quarantine must be false',
      );
    }
    final unexpQ = manifest['unexpected_quarantine_count'];
    if (unexpQ is! int || unexpQ != 0) {
      throw ManifestVerificationException(
        'unexpected_quarantine_rejected',
        'Manifest rejected: unexpected_quarantine_count must be 0 (got $unexpQ)',
      );
    }
    final failedGates = manifest['failed_gates'];
    if (failedGates is! List || failedGates.isNotEmpty) {
      throw ManifestVerificationException(
        'failed_gates_rejected',
        'Manifest rejected: failed_gates must be empty (got $failedGates)',
      );
    }

    // 2. Schema and app version compatibility (accept v2 LKG compat and v3; fail closed on v1 / v4+).
    final schemaVersion = manifest['schema_version'];
    if (schemaVersion is! int ||
        schemaVersion < minSupportedSchemaVersion ||
        schemaVersion > supportedSchemaVersion) {
      throw ManifestVerificationException(
        'schema_incompatible',
        'Manifest rejected: schema_version $schemaVersion not in supported range [$minSupportedSchemaVersion..$supportedSchemaVersion]',
      );
    }
    final minAppVersion = manifest['min_app_version'];
    if (minAppVersion is! String || !_semverRe.hasMatch(minAppVersion.trim())) {
      throw ManifestVerificationException(
        'invalid_min_app_version',
        'Manifest rejected: invalid min_app_version "$minAppVersion"',
      );
    }
    if (compareSemver(currentAppVersion, minAppVersion.trim()) < 0) {
      throw ManifestVerificationException(
        'app_version_too_old',
        'Manifest rejected: app version $currentAppVersion < min_app_version $minAppVersion',
      );
    }

    final dataVersion = manifest['data_version'];
    if (dataVersion is! String || !_dataVersionRe.hasMatch(dataVersion)) {
      throw ManifestVerificationException(
        'invalid_data_version',
        'Manifest rejected: invalid data_version "$dataVersion"',
      );
    }

    // 3. Hashes, sizes, and core table counts.
    final rawSha256 = manifest['raw_sha256'];
    final gzSha256 = manifest['gz_sha256'];
    if (rawSha256 is! String || !_sha256Re.hasMatch(rawSha256)) {
      throw const ManifestVerificationException(
        'invalid_sha256',
        'Manifest rejected: invalid raw_sha256',
      );
    }
    if (gzSha256 is! String || !_sha256Re.hasMatch(gzSha256)) {
      throw const ManifestVerificationException(
        'invalid_sha256',
        'Manifest rejected: invalid gz_sha256',
      );
    }
    final rawSize = manifest['raw_size_bytes'];
    final gzSize = manifest['gz_size_bytes'];
    if (rawSize is! int || rawSize <= 0 || rawSize > maxRawDbBytes) {
      throw ManifestVerificationException(
        'invalid_size',
        'Manifest rejected: raw_size_bytes $rawSize out of allowed range (1..$maxRawDbBytes)',
      );
    }
    if (gzSize is! int || gzSize <= 0 || gzSize > maxGzDbBytes) {
      throw ManifestVerificationException(
        'invalid_size',
        'Manifest rejected: gz_size_bytes $gzSize out of allowed range (1..$maxGzDbBytes)',
      );
    }

    final rawCounts = manifest['table_counts'];
    if (rawCounts is! Map<String, dynamic>) {
      throw const ManifestVerificationException(
        'invalid_table_counts',
        'Manifest rejected: missing table_counts object',
      );
    }
    final tableCounts = <String, int>{};
    for (final entry in rawCounts.entries) {
      if (entry.value is! int || (entry.value as int) < 0) {
        throw ManifestVerificationException(
          'invalid_table_counts',
          'Manifest rejected: invalid count for ${entry.key}',
        );
      }
      tableCounts[entry.key] = entry.value as int;
    }
    for (final table in _requiredPositiveTables) {
      if ((tableCounts[table] ?? 0) <= 0) {
        throw ManifestVerificationException(
          'empty_core_table',
          'Manifest rejected: table_counts[$table] must be > 0',
        );
      }
    }

    // 4. Pinned key lookup and Ed25519 signature verification.
    final keyId = manifest['key_id'];
    if (keyId is! String || keyId.trim().isEmpty) {
      throw const ManifestVerificationException(
        'missing_key_id',
        'Manifest rejected: missing key_id',
      );
    }
    final keyEntry = keyRegistry.keys[keyId.trim()];
    if (keyEntry == null) {
      throw ManifestVerificationException(
        'unknown_key_id',
        'Manifest rejected: unknown key_id "$keyId"',
      );
    }
    if (keyEntry.algorithm != 'ed25519') {
      throw ManifestVerificationException(
        'unsupported_algorithm',
        'Manifest rejected: unsupported algorithm "${keyEntry.algorithm}" for "$keyId"',
      );
    }
    if (keyEntry.status != 'active') {
      throw ManifestVerificationException(
        'inactive_key_id',
        'Manifest rejected: key_id "$keyId" is not active',
      );
    }

    final pubBytes = _decodeB64Exact(keyEntry.publicKeyB64, 32, 'public_key_b64');
    final sigBytes = _decodeB64Exact(manifest['signature'], 64, 'signature');

    final canonicalBytes = CanonicalJson.encodeManifestPayload(manifest);
    final ed25519 = Ed25519();
    final publicKey = SimplePublicKey(pubBytes, type: KeyPairType.ed25519);
    final signature = Signature(sigBytes, publicKey: publicKey);

    final isValid = await ed25519.verify(canonicalBytes, signature: signature);
    if (!isValid) {
      throw const ManifestVerificationException(
        'invalid_signature',
        'Manifest rejected: invalid Ed25519 signature',
      );
    }

    return VerifiedManifest(
      dataVersion: dataVersion,
      schemaVersion: schemaVersion,
      minAppVersion: minAppVersion.trim(),
      keyId: keyId.trim(),
      rawSha256: rawSha256,
      rawSizeBytes: rawSize,
      gzSha256: gzSha256,
      gzSizeBytes: gzSize,
      tableCounts: Map.unmodifiable(tableCounts),
      rawJson: Map<String, dynamic>.unmodifiable(manifest),
    );
  }

  static String sha256Hex(List<int> bytes) {
    return crypto.sha256.convert(bytes).toString();
  }

  static int compareSemver(String a, String b) {
    final ma = _semverRe.firstMatch(a.trim());
    final mb = _semverRe.firstMatch(b.trim());
    if (ma == null || mb == null) {
      throw ManifestVerificationException(
        'invalid_semver',
        'Invalid semver comparison: "$a" vs "$b"',
      );
    }
    for (var i = 1; i <= 3; i++) {
      final va = int.parse(ma.group(i)!);
      final vb = int.parse(mb.group(i)!);
      if (va != vb) return va.compareTo(vb);
    }
    return 0;
  }

  static Uint8List _decodeB64Exact(
    Object? value,
    int expectedLength,
    String label,
  ) {
    if (value is! String || value.trim().isEmpty) {
      throw ManifestVerificationException(
        'invalid_base64',
        'Missing or invalid $label',
      );
    }
    final trimmed = value.trim();
    if (trimmed.length % 4 != 0) {
      throw ManifestVerificationException(
        'invalid_base64',
        'Invalid base64 padding for $label',
      );
    }
    final Uint8List decoded;
    try {
      decoded = base64Decode(trimmed);
    } on FormatException {
      throw ManifestVerificationException(
        'invalid_base64',
        'Invalid base64 encoding for $label',
      );
    }
    if (decoded.length != expectedLength) {
      throw ManifestVerificationException(
        'invalid_length',
        'Invalid $label length: expected $expectedLength, got ${decoded.length}',
      );
    }
    return decoded;
  }
}

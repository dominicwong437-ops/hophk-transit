import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:hophk_transit/config/app_config.dart';
import 'package:hophk_transit/data/canonical_json.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/manifest_verifier.dart';
import 'package:hophk_transit/data/update_manager.dart';

Future<Map<String, dynamic>> _signTestManifest(
  Map<String, dynamic> unsigned,
  SimpleKeyPair keyPair,
  String keyId,
) async {
  final copy = Map<String, dynamic>.from(unsigned);
  copy['key_id'] = keyId;
  copy.remove('signature');
  final canonical = CanonicalJson.encodeManifestPayload(copy);
  final sig = await Ed25519().sign(canonical, keyPair: keyPair);
  copy['signature'] = base64Encode(sig.bytes);
  return copy;
}

Map<String, dynamic> _baseProdManifest({
  String dataVersion = '20261226T120000Z',
  int schemaVersion = 2,
  String minAppVersion = '0.1.0',
  String? rawSha256,
  int rawSizeBytes = 208896,
  String? gzSha256,
  int gzSizeBytes = 23669,
}) {
  return {
    'schema_version': schemaVersion,
    'min_app_version': minAppVersion,
    'data_version': dataVersion,
    'dry_run': false,
    'allow_quarantine': false,
    'quarantine_allowed': false,
    'unexpected_quarantine_count': 0,
    'expected_excluded_count': 8,
    'failed_gates': <String>[],
    'raw_sha256': rawSha256 ?? ('a' * 64),
    'raw_size_bytes': rawSizeBytes,
    'gz_sha256': gzSha256 ?? ('b' * 64),
    'gz_size_bytes': gzSizeBytes,
    'table_counts': {'route': 26, 'stop': 53, 'route_stop': 60},
  };
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
  });

  group('Pinned Ed25519 keys & Python canonical JSON interop', () {
    test('pinned k1/k2 keys match pipeline/keys/public_keys.json verbatim', () {
      final repoKeysFile = File('../pipeline/keys/public_keys.json');
      final assetKeysFile = File('assets/keys/public_keys.json');
      expect(repoKeysFile.existsSync(), isTrue);
      expect(assetKeysFile.existsSync(), isTrue);

      final repoKeys =
          jsonDecode(repoKeysFile.readAsStringSync()) as Map<String, dynamic>;
      final assetKeys =
          jsonDecode(assetKeysFile.readAsStringSync()) as Map<String, dynamic>;

      final pinned = AppConfig.defaultPinnedKeyRegistry();
      expect(pinned.keys.keys, containsAll(['k1', 'k2']));

      for (final kid in ['k1', 'k2']) {
        final repoEntry =
            (repoKeys['keys'] as Map<String, dynamic>)[kid]
                as Map<String, dynamic>;
        final assetEntry =
            (assetKeys['keys'] as Map<String, dynamic>)[kid]
                as Map<String, dynamic>;
        expect(pinned.keys[kid]!.publicKeyB64, equals(repoEntry['public_key_b64']));
        expect(pinned.keys[kid]!.publicKeyB64, equals(assetEntry['public_key_b64']));
        expect(pinned.keys[kid]!.algorithm, equals('ed25519'));
        expect(pinned.keys[kid]!.status, equals('active'));
      }
    });

    test('verifies real Python pipeline/signing.py Ed25519 signature & canonical JSON', () async {
      final vectorFile = File('test/fixtures/python_signed_vector.json');
      final vector =
          jsonDecode(vectorFile.readAsStringSync()) as Map<String, dynamic>;
      final signedManifest =
          vector['signed_manifest'] as Map<String, dynamic>;
      final expectedCanonical = vector['canonical_json'] as String;
      final testPubB64 = vector['test_public_key_b64'] as String;

      // Exact byte-for-byte match with Python json.dumps(sort_keys=True, separators=(',',':'), ensure_ascii=False).
      final actualCanonical = utf8.decode(
        CanonicalJson.encodeManifestPayload(signedManifest),
      );
      expect(actualCanonical, equals(expectedCanonical));

      final registry = PinnedKeyRegistry(
        version: 1,
        keys: {
          'k1': PinnedPublicKeyEntry(
            keyId: 'k1',
            algorithm: 'ed25519',
            publicKeyB64: testPubB64,
            role: 'active',
            status: 'active',
          ),
        },
      );
      final verifier = ManifestVerifier(keyRegistry: registry);
      final verified = await verifier.verifyManifest(signedManifest);
      expect(verified.keyId, equals('k1'));
      expect(verified.dataVersion, equals('20261226T120000Z'));
    });
  });

  group('ManifestVerifier fail-closed checks', () {
    late SimpleKeyPair k1Pair;
    late SimpleKeyPair k2Pair;
    late PinnedKeyRegistry testRegistry;
    late ManifestVerifier verifier;

    setUp(() async {
      final ed = Ed25519();
      k1Pair = await ed.newKeyPair();
      k2Pair = await ed.newKeyPair();
      final k1Pub = await k1Pair.extractPublicKey();
      final k2Pub = await k2Pair.extractPublicKey();
      testRegistry = PinnedKeyRegistry(
        version: 1,
        keys: {
          'k1': PinnedPublicKeyEntry(
            keyId: 'k1',
            algorithm: 'ed25519',
            publicKeyB64: base64Encode(k1Pub.bytes),
            role: 'active',
            status: 'active',
          ),
          'k2': PinnedPublicKeyEntry(
            keyId: 'k2',
            algorithm: 'ed25519',
            publicKeyB64: base64Encode(k2Pub.bytes),
            role: 'backup',
            status: 'active',
          ),
          'k_revoked': PinnedPublicKeyEntry(
            keyId: 'k_revoked',
            algorithm: 'ed25519',
            publicKeyB64: base64Encode(k1Pub.bytes),
            role: 'backup',
            status: 'revoked',
          ),
        },
      );
      verifier = ManifestVerifier(keyRegistry: testRegistry);
    });

    test('accepts valid prod manifest signed by k1 and k2', () async {
      final m1 = await _signTestManifest(_baseProdManifest(), k1Pair, 'k1');
      final m2 = await _signTestManifest(_baseProdManifest(), k2Pair, 'k2');
      expect((await verifier.verifyManifest(m1)).keyId, equals('k1'));
      expect((await verifier.verifyManifest(m2)).keyId, equals('k2'));
    });

    test('rejects bad signature and tampered field', () async {
      final m = await _signTestManifest(_baseProdManifest(), k1Pair, 'k1');
      final badSig = Map<String, dynamic>.from(m);
      final rawSig = base64Decode(m['signature'] as String);
      rawSig[0] ^= 0xff;
      badSig['signature'] = base64Encode(rawSig);

      await expectLater(
        verifier.verifyManifest(badSig),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'invalid_signature',
          ),
        ),
      );

      final tampered = Map<String, dynamic>.from(m);
      tampered['raw_size_bytes'] = 999999;
      await expectLater(
        verifier.verifyManifest(tampered),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'invalid_signature',
          ),
        ),
      );
    });

    test('rejects unknown or inactive key_id', () async {
      final unknown = await _signTestManifest(
        _baseProdManifest(),
        k1Pair,
        'k99',
      );
      await expectLater(
        verifier.verifyManifest(unknown),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'unknown_key_id',
          ),
        ),
      );

      final inactive = await _signTestManifest(
        _baseProdManifest(),
        k1Pair,
        'k_revoked',
      );
      await expectLater(
        verifier.verifyManifest(inactive),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'inactive_key_id',
          ),
        ),
      );
    });

    test('rejects dry_run, allow_quarantine, unexpected_quarantine_count, failed_gates', () async {
      final dry = _baseProdManifest()..['dry_run'] = true;
      await expectLater(
        verifier.verifyManifest(await _signTestManifest(dry, k1Pair, 'k1')),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'dry_run_rejected',
          ),
        ),
      );

      final aq = _baseProdManifest()..['allow_quarantine'] = true;
      await expectLater(
        verifier.verifyManifest(await _signTestManifest(aq, k1Pair, 'k1')),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'quarantine_rejected',
          ),
        ),
      );

      final uq = _baseProdManifest()..['unexpected_quarantine_count'] = 1;
      await expectLater(
        verifier.verifyManifest(await _signTestManifest(uq, k1Pair, 'k1')),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'unexpected_quarantine_rejected',
          ),
        ),
      );

      final fg = _baseProdManifest()..['failed_gates'] = ['fk_integrity'];
      await expectLater(
        verifier.verifyManifest(await _signTestManifest(fg, k1Pair, 'k1')),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'failed_gates_rejected',
          ),
        ),
      );
    });

    test('accepts schema_version 2/3/4, rejects v1/v5+ and newer min_app_version', () async {
      final v2 = _baseProdManifest(schemaVersion: 2);
      final v3 = _baseProdManifest(schemaVersion: 3);
      final v4 = _baseProdManifest(schemaVersion: 4);
      expect((await verifier.verifyManifest(await _signTestManifest(v2, k1Pair, 'k1'))).schemaVersion, equals(2));
      expect((await verifier.verifyManifest(await _signTestManifest(v3, k1Pair, 'k1'))).schemaVersion, equals(3));
      expect((await verifier.verifyManifest(await _signTestManifest(v4, k1Pair, 'k1'))).schemaVersion, equals(4));

      final badV1 = _baseProdManifest(schemaVersion: 1);
      await expectLater(
        verifier.verifyManifest(
          await _signTestManifest(badV1, k1Pair, 'k1'),
        ),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'schema_incompatible',
          ),
        ),
      );

      final badV5 = _baseProdManifest(schemaVersion: 5);
      await expectLater(
        verifier.verifyManifest(
          await _signTestManifest(badV5, k1Pair, 'k1'),
        ),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'schema_incompatible',
          ),
        ),
      );

      final tooNew = _baseProdManifest(minAppVersion: '0.2.0');
      await expectLater(
        verifier.verifyManifest(await _signTestManifest(tooNew, k1Pair, 'k1')),
        throwsA(
          isA<ManifestVerificationException>().having(
            (e) => e.code,
            'code',
            'app_version_too_old',
          ),
        ),
      );
    });

    test('rejects disallowed hosts, HTTP, path traversal, and T0 spike pointer', () {
      expect(
        () => verifier.validateRemoteUrl(
          'http://dominicwong437-ops.github.io/hophk-transit/v1/latest.json',
          label: 'latest',
        ),
        throwsA(isA<ManifestVerificationException>()),
      );
      expect(
        () => verifier.validateRemoteUrl(
          'https://evil.example.com/dominicwong437-ops/hophk-transit/releases/download/v1/hophk.db.gz',
          label: 'db_url',
        ),
        throwsA(isA<ManifestVerificationException>()),
      );
      expect(
        () => verifier.validateRemoteUrl(
          'https://github.com/dominicwong437-ops/hophk-transit/releases/../../other/repo',
          label: 'db_url',
        ),
        throwsA(isA<ManifestVerificationException>()),
      );
      expect(
        () => verifier.validateLatestPointer({
          'schema_version': 1,
          'build_id': 't0-spike',
          'db_url':
              'https://github.com/dominicwong437-ops/hophk-transit/releases/download/t0-spike/seed.sqlite.gz',
        }),
        throwsA(isA<ManifestVerificationException>()),
      );
    });
  });

  group('UpdateManager atomic swap, SHA-256 checks, and LKG rollback', () {
    late Directory tempRoot;
    late Uint8List seedBytes;
    late SimpleKeyPair k1Pair;
    late ManifestVerifier verifier;
    late DatabaseManager dbManager;

    setUp(() async {
      tempRoot = Directory.systemTemp.createTempSync('hophk_t11_test_');
      seedBytes = File('assets/seed/hophk_seed.db').readAsBytesSync();
      k1Pair = await Ed25519().newKeyPair();
      final pub = await k1Pair.extractPublicKey();
      verifier = ManifestVerifier(
        keyRegistry: PinnedKeyRegistry(
          version: 1,
          keys: {
            'k1': PinnedPublicKeyEntry(
              keyId: 'k1',
              algorithm: 'ed25519',
              publicKeyB64: base64Encode(pub.bytes),
              role: 'active',
              status: 'active',
            ),
          },
        ),
      );
      dbManager = DatabaseManager(
        dbFactory: databaseFactoryFfi,
        rootDirectory: tempRoot,
        seedBytesLoader: () async => seedBytes,
      );
      await dbManager.initialize();
    });

    tearDown(() async {
      await dbManager.close();
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    Future<MockClient> buildMockRemote({
      required String dataVersion,
      required Uint8List rawPayload,
      String? overrideGzSha,
      String? overrideRawSha,
      String? overrideManifestSha,
      bool corruptSignature = false,
    }) async {
      final gzPayload = Uint8List.fromList(gzip.encode(rawPayload));
      final mfUnsigned = _baseProdManifest(
        dataVersion: dataVersion,
        rawSha256: overrideRawSha ?? ManifestVerifier.sha256Hex(rawPayload),
        rawSizeBytes: rawPayload.length,
        gzSha256: overrideGzSha ?? ManifestVerifier.sha256Hex(gzPayload),
        gzSizeBytes: gzPayload.length,
      );
      final signedMf = await _signTestManifest(mfUnsigned, k1Pair, 'k1');
      if (corruptSignature) {
        final sigBytes = base64Decode(signedMf['signature'] as String);
        sigBytes[0] ^= 0x55;
        signedMf['signature'] = base64Encode(sigBytes);
      }
      final mfBytes = Uint8List.fromList(utf8.encode(jsonEncode(signedMf)));
      final mfSha = overrideManifestSha ?? ManifestVerifier.sha256Hex(mfBytes);

      final mfUrl =
          'https://github.com/dominicwong437-ops/hophk-transit/releases/download/data-$dataVersion/manifest.json';
      final dbUrl =
          'https://github.com/dominicwong437-ops/hophk-transit/releases/download/data-$dataVersion/hophk.db.gz';
      final latestPointer = {
        'data_version': dataVersion,
        'release_tag': 'data-$dataVersion',
        'db_url': dbUrl,
        'manifest_url': mfUrl,
        'manifest_sha256': mfSha,
      };

      return MockClient((req) async {
        if (req.url.toString() == AppConfig.defaultLatestUrl) {
          return http.Response(jsonEncode(latestPointer), 200);
        }
        if (req.url.toString() == mfUrl) {
          return http.Response.bytes(mfBytes, 200);
        }
        if (req.url.toString() == dbUrl) {
          return http.Response.bytes(gzPayload, 200);
        }
        return http.Response('Not found', 404);
      });
    }

    test('rejects wrong manifest_sha256, gz_sha256, and raw_sha256 without touching active DB', () async {
      final beforeVer = dbManager.currentVersionInfo.dataVersion;

      final badMfClient = await buildMockRemote(
        dataVersion: '20261226T120000Z',
        rawPayload: seedBytes,
        overrideManifestSha: 'e' * 64,
      );
      final updater0 = UpdateManager(
        databaseManager: dbManager,
        verifier: verifier,
        httpClient: badMfClient,
      );
      final res0 = await updater0.checkAndApplyUpdate();
      expect(res0.status, equals(UpdateStatus.rejected));
      expect(res0.errorCode, equals('manifest_sha256_mismatch'));
      expect(dbManager.currentVersionInfo.dataVersion, equals(beforeVer));
      expect(dbManager.stagingDir.listSync(), isEmpty);

      final badGzClient = await buildMockRemote(
        dataVersion: '20261226T120001Z',
        rawPayload: seedBytes,
        overrideGzSha: '0' * 64,
      );
      final updater1 = UpdateManager(
        databaseManager: dbManager,
        verifier: verifier,
        httpClient: badGzClient,
      );
      final res1 = await updater1.checkAndApplyUpdate();
      expect(res1.status, equals(UpdateStatus.rejected));
      expect(res1.errorCode, equals('gz_sha256_mismatch'));
      expect(dbManager.currentVersionInfo.dataVersion, equals(beforeVer));
      expect(dbManager.stagingDir.listSync(), isEmpty);

      final badRawClient = await buildMockRemote(
        dataVersion: '20261226T120002Z',
        rawPayload: seedBytes,
        overrideRawSha: 'f' * 64,
      );
      final updater2 = UpdateManager(
        databaseManager: dbManager,
        verifier: verifier,
        httpClient: badRawClient,
      );
      final res2 = await updater2.checkAndApplyUpdate();
      expect(res2.status, equals(UpdateStatus.rejected));
      expect(res2.errorCode, equals('raw_sha256_mismatch'));
      expect(dbManager.currentVersionInfo.dataVersion, equals(beforeVer));
      expect(dbManager.stagingDir.listSync(), isEmpty);
    });

    test('rejects corrupt SQLite payload before swap (zero partial swap)', () async {
      final beforeVer = dbManager.currentVersionInfo.dataVersion;
      final garbageBytes = Uint8List.fromList(
        List<int>.generate(2048, (i) => i % 251),
      );
      final corruptClient = await buildMockRemote(
        dataVersion: '20261226T120003Z',
        rawPayload: garbageBytes,
      );
      final updater = UpdateManager(
        databaseManager: dbManager,
        verifier: verifier,
        httpClient: corruptClient,
      );
      final res = await updater.checkAndApplyUpdate();
      expect(res.status, equals(UpdateStatus.rejected));
      expect(res.errorCode, equals('corrupt_sqlite'));
      expect(dbManager.currentVersionInfo.dataVersion, equals(beforeVer));
      expect(dbManager.stagingDir.listSync(), isEmpty);

      // Active seed DB remains fully queryable.
      final rows = await dbManager.database.rawQuery(
        'SELECT COUNT(*) AS c FROM route;',
      );
      expect((rows.first['c'] as int), greaterThan(0));
    });

    test('performs atomic swap, preserves LKG, rolls back cleanly, and auto-recovers on disk corruption', () async {
      final goodClient = await buildMockRemote(
        dataVersion: '20261226T130000Z',
        rawPayload: seedBytes,
      );
      final updater = UpdateManager(
        databaseManager: dbManager,
        verifier: verifier,
        httpClient: goodClient,
      );

      final res = await updater.checkAndApplyUpdate();
      expect(res.status, equals(UpdateStatus.updated));
      expect(dbManager.currentVersionInfo.dataVersion, equals('20261226T130000Z'));
      expect(dbManager.currentVersionInfo.isSeed, isFalse);
      expect(dbManager.currentVersionInfo.hasLastKnownGood, isTrue);
      expect(
        dbManager.currentVersionInfo.previousDataVersion,
        equals(AppConfig.seedDataVersion),
      );

      // Re-running returns upToDate without rewriting.
      final resAgain = await updater.checkAndApplyUpdate();
      expect(resAgain.status, equals(UpdateStatus.upToDate));

      // Explicit LKG rollback restores bundled seed version atomically.
      final rolled = await dbManager.rollbackToLastKnownGood();
      expect(rolled.dataVersion, equals(AppConfig.seedDataVersion));
      expect(rolled.isSeed, isTrue);

      // Roll forward again, then corrupt the active DB file on disk and re-initialize -> auto-rollback to LKG!
      await dbManager.rollbackToLastKnownGood();
      expect(dbManager.currentVersionInfo.dataVersion, equals('20261226T130000Z'));
      final activePath = dbManager.currentVersionInfo.path;
      await dbManager.close();
      File(activePath).writeAsBytesSync(Uint8List.fromList([0, 1, 2, 3, 4]));

      final recoveredManager = DatabaseManager(
        dbFactory: databaseFactoryFfi,
        rootDirectory: tempRoot,
        seedBytesLoader: () async => seedBytes,
      );
      final recovered = await recoveredManager.initialize();
      expect(recovered.dataVersion, equals(AppConfig.seedDataVersion));
      final cnt = await recoveredManager.database.rawQuery(
        'SELECT COUNT(*) AS c FROM route;',
      );
      expect((cnt.first['c'] as int), greaterThan(0));
      await recoveredManager.close();

      // Re-open dbManager cleanly for tearDown.
      expect(File(p.join(tempRoot.path, 'active_pointer.json')).existsSync(), isTrue);
    });
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:synchronized/synchronized.dart';

import '../config/app_config.dart';
import 'manifest_verifier.dart';
import 'models.dart';

class DatabaseIntegrityException implements Exception {
  const DatabaseIntegrityException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'DatabaseIntegrityException($code): $message';
}

class _PointerRecord {
  const _PointerRecord({
    required this.dataVersion,
    required this.fileName,
    required this.sha256,
    required this.isSeed,
    required this.activatedAt,
  });

  final String dataVersion;
  final String fileName;
  final String sha256;
  final bool isSeed;
  final String activatedAt;

  Map<String, dynamic> toJson() => {
    'data_version': dataVersion,
    'file_name': fileName,
    'sha256': sha256,
    'is_seed': isSeed,
    'activated_at': activatedAt,
  };

  static _PointerRecord? fromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final dv = raw['data_version'];
    final fn = raw['file_name'];
    final sha = raw['sha256'];
    final seed = raw['is_seed'];
    final at = raw['activated_at'];
    if (dv is! String ||
        dv.isEmpty ||
        fn is! String ||
        fn.isEmpty ||
        sha is! String ||
        sha.isEmpty) {
      return null;
    }
    return _PointerRecord(
      dataVersion: dv,
      fileName: fn,
      sha256: sha,
      isSeed: seed == true,
      activatedAt: at is String ? at : '',
    );
  }
}

class _ActivePointerState {
  const _ActivePointerState({
    required this.active,
    this.previous,
    this.history = const [],
  });

  final _PointerRecord active;
  final _PointerRecord? previous;
  final List<_PointerRecord> history;

  Map<String, dynamic> toJson() => {
    'active': active.toJson(),
    if (previous != null) 'previous': previous!.toJson(),
    'history': history.map((e) => e.toJson()).toList(),
  };

  static _ActivePointerState? fromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final active = _PointerRecord.fromJson(raw['active']);
    if (active == null) return null;
    final prev = _PointerRecord.fromJson(raw['previous']);
    final histRaw = raw['history'];
    final hist = <_PointerRecord>[];
    if (histRaw is List) {
      for (final item in histRaw) {
        final rec = _PointerRecord.fromJson(item);
        if (rec != null) hist.add(rec);
      }
    }
    return _ActivePointerState(active: active, previous: prev, history: hist);
  }
}

/// Manages bundled seed SQLite extraction, SQLite integrity validation,
/// atomic versioned swaps, and last-known-good (LKG) rollback.
class DatabaseManager {
  DatabaseManager({
    DatabaseFactory? dbFactory,
    Directory? rootDirectory,
    Future<Uint8List> Function()? seedBytesLoader,
    this.expectedSchemaVersion = AppConfig.supportedSchemaVersion,
    this.minExpectedSchemaVersion = AppConfig.minSupportedSchemaVersion,
    this.maxHistoryVersions = AppConfig.maxHistoryVersions,
  }) : _dbFactory = dbFactory ?? databaseFactory,
       _rootDirectoryOverride = rootDirectory,
       _seedBytesLoader = seedBytesLoader ?? _defaultSeedLoader;

  final DatabaseFactory _dbFactory;
  final Directory? _rootDirectoryOverride;
  final Future<Uint8List> Function() _seedBytesLoader;
  final int expectedSchemaVersion;
  final int minExpectedSchemaVersion;
  final int maxHistoryVersions;

  final Lock _lock = Lock();

  Directory? _rootDir;
  Database? _db;
  _ActivePointerState? _pointerState;
  bool fts5Available = true;

  /// Returns true ONLY when the SQLite error specifically indicates the FTS5
  /// virtual-table module is unavailable (not corruption or missing tables).
  static bool isMissingFts5ModuleError(Object error) {
    return error.toString().toLowerCase().contains('no such module: fts5');
  }

  static const List<String> _requiredTables = [
    'route',
    'stop',
    'route_stop',
    'stop_fts',
    'stop_alias',
  ];

  static Future<Uint8List> _defaultSeedLoader() async {
    final data = await rootBundle.load(AppConfig.seedAssetPath);
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  Directory get _versionsDir => Directory(p.join(_rootDir!.path, 'versions'));
  Directory get stagingDir => Directory(p.join(_rootDir!.path, 'staging'));
  File get _pointerFile => File(p.join(_rootDir!.path, 'active_pointer.json'));

  bool get isInitialized => _db != null && _pointerState != null;

  Database get database {
    final db = _db;
    if (db == null) {
      throw StateError('DatabaseManager has not been initialized');
    }
    return db;
  }

  DatabaseVersionInfo get currentVersionInfo {
    final state = _pointerState;
    if (state == null || _rootDir == null) {
      throw StateError('DatabaseManager has not been initialized');
    }
    final prev = state.previous;
    final hasLkg =
        prev != null && File(p.join(_versionsDir.path, prev.fileName)).existsSync();
    return DatabaseVersionInfo(
      dataVersion: state.active.dataVersion,
      path: p.join(_versionsDir.path, state.active.fileName),
      sha256: state.active.sha256,
      isSeed: state.active.isSeed,
      hasLastKnownGood: hasLkg,
      previousDataVersion: hasLkg ? prev.dataVersion : null,
      activatedAt: state.active.activatedAt,
    );
  }

  /// Route count below which an active database is treated as a sample/fixture
  /// seed even if pointer metadata is unavailable.
  static const int kLiveRouteCountFloor = 100;

  /// Returns true when the active DB is the bundled fixture seed (by seed
  /// marker, `dataVersion == AppConfig.seedDataVersion`, or route count below
  /// [kLiveRouteCountFloor]).
  Future<bool> isFixtureSeedActive() async {
    final state = _pointerState;
    if (state != null &&
        (state.active.isSeed ||
            state.active.dataVersion == AppConfig.seedDataVersion)) {
      return true;
    }
    final db = _db;
    if (db == null) return false;
    try {
      final rows = await db.rawQuery('SELECT COUNT(*) AS c FROM route;');
      final count = (rows.first['c'] as int?) ?? 0;
      return count < kLiveRouteCountFloor;
    } catch (_) {
      return false;
    }
  }

  /// Initializes storage directories, opens the active verified DB,
  /// or automatically rolls back to LKG / bundled seed on corruption.
  Future<DatabaseVersionInfo> initialize() async {
    return _lock.synchronized(() async {
      _rootDir =
          _rootDirectoryOverride ??
          Directory(
            p.join((await getApplicationSupportDirectory()).path, 'hophk_db'),
          );
      _rootDir!.createSync(recursive: true);
      _versionsDir.createSync(recursive: true);
      stagingDir.createSync(recursive: true);

      final loaded = _readPointerState();
      if (loaded != null) {
        // 1. Try active DB first.
        final activeFile = File(
          p.join(_versionsDir.path, loaded.active.fileName),
        );
        if (await _tryOpenVerifiedRecord(activeFile, loaded.active)) {
          _pointerState = loaded;
          return currentVersionInfo;
        }
        // 2. Active DB missing or corrupted -> automatic LKG rollback!
        final prev = loaded.previous;
        if (prev != null) {
          final prevFile = File(p.join(_versionsDir.path, prev.fileName));
          if (await _tryOpenVerifiedRecord(prevFile, prev)) {
            final recoveredState = _ActivePointerState(
              active: prev,
              previous: null,
              history: loaded.history
                  .where((h) => h.dataVersion != loaded.active.dataVersion)
                  .toList(),
            );
            _writePointerAtomic(recoveredState);
            _pointerState = recoveredState;
            return currentVersionInfo;
          }
        }
      }

      // 3. First boot or unrecoverable state -> extract bundled seed DB atomically.
      await _installBundledSeedLocked();
      return currentVersionInfo;
    });
  }

  Future<bool> _tryOpenVerifiedRecord(File dbFile, _PointerRecord rec) async {
    if (!dbFile.existsSync()) return false;
    try {
      final actualSha = ManifestVerifier.sha256Hex(dbFile.readAsBytesSync());
      if (actualSha != rec.sha256) return false;
      await verifySqliteFile(dbFile);
      final opened = await _dbFactory.openDatabase(
        dbFile.path,
        options: OpenDatabaseOptions(readOnly: true),
      );
      await _db?.close();
      _db = opened;
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _installBundledSeedLocked() async {
    final seedBytes = await _seedBytesLoader();
    final seedSha = ManifestVerifier.sha256Hex(seedBytes);
    final tmpFile = File(
      p.join(
        stagingDir.path,
        '.seed_${DateTime.now().microsecondsSinceEpoch}.db.tmp',
      ),
    );
    try {
      tmpFile.writeAsBytesSync(seedBytes, flush: true);
      await verifySqliteFile(tmpFile);

      final targetName = '${AppConfig.seedDataVersion}.db';
      final targetFile = File(p.join(_versionsDir.path, targetName));
      tmpFile.renameSync(targetFile.path);

      final seedRecord = _PointerRecord(
        dataVersion: AppConfig.seedDataVersion,
        fileName: targetName,
        sha256: seedSha,
        isSeed: true,
        activatedAt: DateTime.now().toUtc().toIso8601String(),
      );
      final nextState = _ActivePointerState(
        active: seedRecord,
        previous: null,
        history: [seedRecord],
      );
      final opened = await _dbFactory.openDatabase(
        targetFile.path,
        options: OpenDatabaseOptions(readOnly: true),
      );
      _writePointerAtomic(nextState);
      final oldDb = _db;
      _db = opened;
      _pointerState = nextState;
      await oldDb?.close();
    } finally {
      if (tmpFile.existsSync()) {
        try {
          tmpFile.deleteSync();
        } catch (_) {}
      }
    }
  }

  /// Validates SQLite file integrity, schema version, required tables,
  /// positive core table counts, and FTS5 readability before any atomic swap.
  Future<void> verifySqliteFile(File dbFile) async {
    if (!dbFile.existsSync()) {
      throw const DatabaseIntegrityException(
        'missing_db',
        'SQLite file does not exist',
      );
    }
    final stat = dbFile.statSync();
    if (stat.size < 100) {
      throw const DatabaseIntegrityException(
        'corrupt_sqlite',
        'SQLite file is too small to be valid',
      );
    }
    // Check SQLite magic header ("SQLite format 3\0").
    final raf = dbFile.openSync(mode: FileMode.read);
    try {
      final header = raf.readSync(16);
      const magic = 'SQLite format 3\x00';
      if (header.length < 16 || utf8.decode(header, allowMalformed: true) != magic) {
        throw const DatabaseIntegrityException(
          'corrupt_sqlite',
          'File is not a valid SQLite 3 database',
        );
      }
    } finally {
      raf.closeSync();
    }

    Database? conn;
    try {
      conn = await _dbFactory.openDatabase(
        dbFile.path,
        options: OpenDatabaseOptions(readOnly: true),
      );

      final uvRows = await conn.rawQuery('PRAGMA user_version;');
      final uv = uvRows.isNotEmpty
          ? (uvRows.first.values.first as int? ?? 0)
          : 0;
      if (uv < minExpectedSchemaVersion || uv > expectedSchemaVersion) {
        throw DatabaseIntegrityException(
          'schema_version_mismatch',
          'SQLite user_version $uv not in supported range [$minExpectedSchemaVersion..$expectedSchemaVersion]',
        );
      }

      final integrityRows = await conn.rawQuery('PRAGMA integrity_check;');
      final checkVal = integrityRows.isNotEmpty
          ? integrityRows.first.values.first?.toString().toLowerCase()
          : null;
      if (integrityRows.length != 1 || checkVal != 'ok') {
        throw DatabaseIntegrityException(
          'integrity_check_failed',
          'PRAGMA integrity_check failed: $integrityRows',
        );
      }

      final tableRows = await conn.rawQuery(
        "SELECT name FROM sqlite_master WHERE type IN ('table', 'view');",
      );
      final existingTables = tableRows
          .map((r) => (r['name'] as String?) ?? '')
          .toSet();
      for (final req in _requiredTables) {
        if (!existingTables.contains(req)) {
          throw DatabaseIntegrityException(
            'missing_table',
            'Required table "$req" missing from SQLite DB',
          );
        }
      }

      for (final core in const ['route', 'stop', 'route_stop']) {
        final cntRows = await conn.rawQuery(
          'SELECT COUNT(*) AS c FROM $core;',
        );
        final cnt = (cntRows.first['c'] as int?) ?? 0;
        if (cnt <= 0) {
          throw DatabaseIntegrityException(
            'empty_core_table',
            'Core table "$core" has 0 rows',
          );
        }
      }

      // Probe FTS5 virtual table readability. Tolerate ONLY missing fts5 module
      // (defence-in-depth fallback); genuine corruption/missing tables still fail.
      try {
        await conn.rawQuery('SELECT COUNT(*) AS c FROM stop_fts;');
        fts5Available = true;
      } catch (e) {
        if (isMissingFts5ModuleError(e)) {
          fts5Available = false;
          // ignore: avoid_print
          print('[DatabaseManager] WARNING: FTS5 module unavailable; search will fall back to LIKE ($e)');
        } else {
          rethrow;
        }
      }
    } on DatabaseIntegrityException {
      rethrow;
    } catch (e) {
      throw DatabaseIntegrityException(
        'sqlite_open_or_verify_failed',
        'SQLite validation failed: $e',
      );
    } finally {
      await conn?.close();
    }
  }

  /// Atomically activates a verified staging SQLite DB while preserving the
  /// previous active DB as last-known-good (LKG) for rollback.
  ///
  /// Guarantees zero partial swap: if validation or opening fails, the active DB
  /// and `active_pointer.json` remain completely untouched.
  Future<DatabaseVersionInfo> activateVerifiedStagingDb({
    required File stagingDbFile,
    required String dataVersion,
    required String expectedSha256,
  }) async {
    return _lock.synchronized(() async {
      if (_rootDir == null || _pointerState == null) {
        throw StateError('DatabaseManager must be initialized before activation');
      }
      if (!RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(dataVersion)) {
        throw DatabaseIntegrityException(
          'invalid_data_version',
          'Unsafe data_version: $dataVersion',
        );
      }

      // 1. Verify raw SHA-256 and SQLite integrity on staging file BEFORE touching versions/.
      final actualSha = ManifestVerifier.sha256Hex(
        stagingDbFile.readAsBytesSync(),
      );
      if (actualSha != expectedSha256) {
        throw DatabaseIntegrityException(
          'raw_sha256_mismatch',
          'Staging DB SHA-256 mismatch: expected $expectedSha256, got $actualSha',
        );
      }
      await verifySqliteFile(stagingDbFile);

      // 2. Move verified staging file into immutable versions/<dataVersion>.db atomically.
      final targetName = '$dataVersion.db';
      final targetFile = File(p.join(_versionsDir.path, targetName));
      if (targetFile.existsSync()) {
        // Avoid colliding with an already active file of the same name.
        final altName =
            '${dataVersion}_${DateTime.now().microsecondsSinceEpoch}.db';
        final altFile = File(p.join(_versionsDir.path, altName));
        stagingDbFile.renameSync(altFile.path);
        return _commitAtomicSwapLocked(
          targetFile: altFile,
          fileName: altName,
          dataVersion: dataVersion,
          sha256: actualSha,
        );
      }
      stagingDbFile.renameSync(targetFile.path);
      return _commitAtomicSwapLocked(
        targetFile: targetFile,
        fileName: targetName,
        dataVersion: dataVersion,
        sha256: actualSha,
      );
    });
  }

  Future<DatabaseVersionInfo> _commitAtomicSwapLocked({
    required File targetFile,
    required String fileName,
    required String dataVersion,
    required String sha256,
  }) async {
    final prevState = _pointerState!;
    final newRecord = _PointerRecord(
      dataVersion: dataVersion,
      fileName: fileName,
      sha256: sha256,
      isSeed: false,
      activatedAt: DateTime.now().toUtc().toIso8601String(),
    );

    // Open the new DB read-only BEFORE flipping active_pointer.json.
    final Database newDb;
    try {
      newDb = await _dbFactory.openDatabase(
        targetFile.path,
        options: OpenDatabaseOptions(readOnly: true),
      );
    } catch (e) {
      if (targetFile.existsSync()) {
        try {
          targetFile.deleteSync();
        } catch (_) {}
      }
      throw DatabaseIntegrityException(
        'open_new_db_failed',
        'Failed to open new verified DB before swap: $e',
      );
    }

    final mergedHistory = <_PointerRecord>[
      newRecord,
      ...prevState.history.where((h) => h.dataVersion != dataVersion),
    ];
    final nextState = _ActivePointerState(
      active: newRecord,
      previous: prevState.active,
      history: mergedHistory.take(maxHistoryVersions).toList(),
    );

    // Atomic pointer flip via write-temp + renameSync.
    try {
      _writePointerAtomic(nextState);
    } catch (e) {
      await newDb.close();
      rethrow;
    }

    final oldDb = _db;
    _db = newDb;
    _pointerState = nextState;
    await oldDb?.close();

    _pruneOldVersionsLocked(nextState);
    return currentVersionInfo;
  }

  /// Atomically rolls back to the last-known-good (previous) verified DB.
  Future<DatabaseVersionInfo> rollbackToLastKnownGood() async {
    return _lock.synchronized(() async {
      final state = _pointerState;
      if (state == null || state.previous == null) {
        throw const DatabaseIntegrityException(
          'no_lkg_available',
          'No last-known-good database version is available for rollback',
        );
      }
      final prev = state.previous!;
      final prevFile = File(p.join(_versionsDir.path, prev.fileName));
      if (!prevFile.existsSync()) {
        throw DatabaseIntegrityException(
          'lkg_file_missing',
          'Last-known-good DB file missing: ${prev.fileName}',
        );
      }
      final actualSha = ManifestVerifier.sha256Hex(prevFile.readAsBytesSync());
      if (actualSha != prev.sha256) {
        throw const DatabaseIntegrityException(
          'lkg_sha256_mismatch',
          'Last-known-good DB file failed SHA-256 check',
        );
      }
      await verifySqliteFile(prevFile);

      final rolledBackDb = await _dbFactory.openDatabase(
        prevFile.path,
        options: OpenDatabaseOptions(readOnly: true),
      );
      final nextState = _ActivePointerState(
        active: prev,
        previous: state.active,
        history: state.history,
      );
      _writePointerAtomic(nextState);

      final oldDb = _db;
      _db = rolledBackDb;
      _pointerState = nextState;
      await oldDb?.close();
      return currentVersionInfo;
    });
  }

  Future<void> close() async {
    await _lock.synchronized(() async {
      await _db?.close();
      _db = null;
    });
  }

  _ActivePointerState? _readPointerState() {
    if (!_pointerFile.existsSync()) return null;
    try {
      final decoded = jsonDecode(_pointerFile.readAsStringSync());
      return _ActivePointerState.fromJson(decoded);
    } catch (_) {
      return null;
    }
  }

  void _writePointerAtomic(_ActivePointerState state) {
    final tmp = File(
      p.join(
        _rootDir!.path,
        '.active_pointer_${DateTime.now().microsecondsSinceEpoch}.json.tmp',
      ),
    );
    try {
      final encoded = const JsonEncoder.withIndent('  ').convert(state.toJson());
      tmp.writeAsStringSync('$encoded\n', flush: true);
      tmp.renameSync(_pointerFile.path);
    } finally {
      if (tmp.existsSync()) {
        try {
          tmp.deleteSync();
        } catch (_) {}
      }
    }
  }

  void _pruneOldVersionsLocked(_ActivePointerState state) {
    final keepFiles = <String>{
      state.active.fileName,
      if (state.previous != null) state.previous!.fileName,
      '${AppConfig.seedDataVersion}.db',
      ...state.history.map((h) => h.fileName),
    };
    if (!_versionsDir.existsSync()) return;
    for (final entity in _versionsDir.listSync()) {
      if (entity is File) {
        final base = p.basename(entity.path);
        if (!keepFiles.contains(base)) {
          try {
            entity.deleteSync();
          } catch (_) {}
        }
      }
    }
  }
}

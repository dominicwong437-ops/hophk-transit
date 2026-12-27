import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/config/app_config.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _ThrowOnQueryDatabase implements Database {
  _ThrowOnQueryDatabase(this._inner, this._intercept);

  final Database _inner;
  final Object? Function(String sql) _intercept;

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) async {
    final err = _intercept(sql);
    if (err != null) throw err;
    return _inner.rawQuery(sql, arguments);
  }

  @override
  Future<void> close() => _inner.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InterceptingDatabaseFactory implements DatabaseFactory {
  _InterceptingDatabaseFactory(this._inner, this._intercept);

  final DatabaseFactory _inner;
  final Object? Function(String sql) _intercept;

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    final db = await _inner.openDatabase(path, options: options);
    return _ThrowOnQueryDatabase(db, _intercept);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<File> _createMinimalValidDb(Directory dir, String name) async {
  final dbPath = p.join(dir.path, name);
  final db = await databaseFactoryFfi.openDatabase(dbPath);
  await db.execute('PRAGMA user_version = ${AppConfig.supportedSchemaVersion};');
  await db.execute('''
    CREATE TABLE route (
      route_uid TEXT PRIMARY KEY,
      operator TEXT,
      mode TEXT,
      route_code TEXT,
      bound TEXT,
      service_type TEXT,
      orig_zh TEXT,
      orig_en TEXT,
      dest_zh TEXT,
      dest_en TEXT,
      active INTEGER DEFAULT 1
    );
  ''');
  await db.execute('''
    CREATE TABLE stop (
      stop_uid TEXT PRIMARY KEY,
      operator TEXT,
      mode TEXT,
      stop_code TEXT,
      name_zh TEXT,
      name_en TEXT,
      lat REAL,
      lon REAL,
      coord_source TEXT,
      active INTEGER DEFAULT 1
    );
  ''');
  await db.execute('''
    CREATE TABLE route_stop (
      route_uid TEXT,
      stop_uid TEXT,
      seq INTEGER,
      PRIMARY KEY (route_uid, seq)
    );
  ''');
  await db.execute('''
    CREATE TABLE stop_alias (
      stop_uid TEXT,
      alias_norm TEXT
    );
  ''');
  await db.execute('''
    CREATE TABLE stop_rowid_map (
      rowid INTEGER PRIMARY KEY,
      stop_uid TEXT UNIQUE
    );
  ''');
  await db.execute('''
    CREATE TABLE stop_group (
      group_id TEXT PRIMARY KEY,
      group_type TEXT,
      name_zh TEXT,
      name_en TEXT,
      disambiguator_zh TEXT,
      disambiguator_en TEXT,
      method TEXT
    );
  ''');
  await db.execute('''
    CREATE TABLE physical_stop_group (
      stop_uid TEXT,
      group_id TEXT,
      PRIMARY KEY (stop_uid, group_id)
    );
  ''');
  await db.execute('''
    CREATE VIRTUAL TABLE stop_fts USING fts5(stop_uid, name_zh, name_en);
  ''');
  await db.execute('''
    CREATE VIRTUAL TABLE stop_rtree USING rtree(
      id, min_lat, max_lat, min_lon, max_lon
    );
  ''');

  await db.execute('''
    INSERT INTO route (route_uid, operator, mode, route_code, bound, service_type, orig_zh, orig_en, dest_zh, dest_en, active)
    VALUES ('KMB:1:O:1', 'KMB', 'BUS', '1', 'O', '1', '尖沙咀', 'TST', '竹園邨', 'Chuk Yuen', 1);
  ''');

  final stops = <Map<String, Object?>>[
    {
      'uid': 'KMB:S1',
      'lat': 22.2819,
      'lon': 114.1583,
      'zh': '中環',
      'en': 'Central',
      'mode': 'BUS',
    },
    {
      'uid': 'KMB:S2',
      'lat': 22.2821,
      'lon': 114.1585,
      'zh': '交易廣場',
      'en': 'Exchange Square',
      'mode': 'BUS',
    },
    {
      'uid': 'MTR:CEN',
      'lat': 22.2820,
      'lon': 114.1584,
      'zh': '中環站',
      'en': 'Central Station',
      'mode': 'MTR',
    },
    {
      'uid': 'KMB:S3',
      'lat': 22.2830,
      'lon': 114.1590,
      'zh': '皇后像廣場',
      'en': 'Statue Square',
      'mode': 'BUS',
    },
    {
      'uid': 'KMB:FAR',
      'lat': 22.3500,
      'lon': 114.2000,
      'zh': '遠處',
      'en': 'Far Stop',
      'mode': 'BUS',
    },
  ];
  for (var i = 0; i < stops.length; i++) {
    final s = stops[i];
    final rowId = i + 1;
    await db.insert('stop', {
      'stop_uid': s['uid'],
      'operator': (s['uid'] as String).startsWith('MTR:') ? 'MTR' : 'KMB',
      'mode': s['mode'],
      'stop_code': s['uid'],
      'name_zh': s['zh'],
      'name_en': s['en'],
      'lat': s['lat'],
      'lon': s['lon'],
      'coord_source': 'test',
      'active': 1,
    });
    await db.insert('stop_rowid_map', {'rowid': rowId, 'stop_uid': s['uid']});
    await db.execute(
      'INSERT INTO stop_rtree (id, min_lat, max_lat, min_lon, max_lon) VALUES (?, ?, ?, ?, ?);',
      [rowId, s['lat'], s['lat'], s['lon'], s['lon']],
    );
    await db.execute(
      'INSERT INTO stop_fts (stop_uid, name_zh, name_en) VALUES (?, ?, ?);',
      [s['uid'], s['zh'], s['en']],
    );
  }
  await db.insert('route_stop', {
    'route_uid': 'KMB:1:O:1',
    'stop_uid': 'KMB:S1',
    'seq': 1,
  });

  await db.close();
  return File(dbPath);
}

void main() {
  sqfliteFfiInit();

  group('S24 SQLite module fallbacks', () {
    late Directory tmpDir;
    late File dbFile;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('hophk_s24_test_');
      dbFile = await _createMinimalValidDb(tmpDir, 'test.db');
    });

    tearDown(() async {
      if (tmpDir.existsSync()) {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('isMissingFts5ModuleError matches only missing fts5 module', () {
      expect(
        DatabaseManager.isMissingFts5ModuleError(
          Exception('SqliteException(1): no such module: fts5'),
        ),
        isTrue,
      );
      expect(
        DatabaseManager.isMissingFts5ModuleError('NO SUCH MODULE: FTS5'),
        isTrue,
      );
      expect(
        DatabaseManager.isMissingFts5ModuleError(
          Exception('database disk image is malformed'),
        ),
        isFalse,
      );
      expect(
        DatabaseManager.isMissingFts5ModuleError(
          Exception('no such table: stop_fts'),
        ),
        isFalse,
      );
    });

    test(
      'verifySqliteFile passes on missing fts5 module and sets fts5Available = false',
      () async {
        final factory = _InterceptingDatabaseFactory(
          databaseFactoryFfi,
          (sql) => sql.contains('FROM stop_fts')
              ? Exception('SqliteException(1): no such module: fts5')
              : null,
        );
        final mgr = DatabaseManager(dbFactory: factory, rootDirectory: tmpDir);
        expect(mgr.fts5Available, isTrue);

        await mgr.verifySqliteFile(dbFile);
        expect(mgr.fts5Available, isFalse);
      },
    );

    test(
      'verifySqliteFile still fails on real corruption error in fts5 probe',
      () async {
        final factory = _InterceptingDatabaseFactory(
          databaseFactoryFfi,
          (sql) => sql.contains('FROM stop_fts')
              ? Exception('SqliteException(11): database disk image is malformed')
              : null,
        );
        final mgr = DatabaseManager(dbFactory: factory, rootDirectory: tmpDir);

        await expectLater(
          mgr.verifySqliteFile(dbFile),
          throwsA(isA<DatabaseIntegrityException>()),
        );
      },
    );

    test('verifySqliteFile still fails on missing core table', () async {
      final brokenPath = p.join(tmpDir.path, 'broken.db');
      final db = await databaseFactoryFfi.openDatabase(brokenPath);
      await db.execute(
        'PRAGMA user_version = ${AppConfig.supportedSchemaVersion};',
      );
      await db.execute('CREATE TABLE route (route_uid TEXT PRIMARY KEY);');
      await db.close();

      final mgr = DatabaseManager(
        dbFactory: databaseFactoryFfi,
        rootDirectory: tmpDir,
      );
      await expectLater(
        mgr.verifySqliteFile(File(brokenPath)),
        throwsA(
          isA<DatabaseIntegrityException>().having(
            (e) => e.code,
            'code',
            'missing_table',
          ),
        ),
      );
    });

    test('isMissingRtreeModuleError matches only missing rtree module', () {
      expect(
        TransitRepository.isMissingRtreeModuleError(
          Exception('SqliteException(1): no such module: rtree'),
        ),
        isTrue,
      );
      expect(
        TransitRepository.isMissingRtreeModuleError('NO SUCH MODULE: RTREE'),
        isTrue,
      );
      expect(
        TransitRepository.isMissingRtreeModuleError(
          Exception('database disk image is malformed'),
        ),
        isFalse,
      );
    });

    test(
      'findStopsInBounds rtree-missing fallback matches ordering and limit',
      () async {
        final rtreeDb = await databaseFactoryFfi.openDatabase(
          dbFile.path,
          options: OpenDatabaseOptions(readOnly: true),
        );
        final fallbackDb = _ThrowOnQueryDatabase(
          rtreeDb,
          (sql) => sql.contains('FROM stop_rtree')
              ? Exception('SqliteException(1): no such module: rtree')
              : null,
        );

        final rtreeMgr = _FixedDbManager(rtreeDb, tmpDir);
        final fallbackMgr = _FixedDbManager(fallbackDb, tmpDir);
        final rtreeRepo = TransitRepository(rtreeMgr);
        final fallbackRepo = TransitRepository(fallbackMgr);

        try {
          final rtreeRes = await rtreeRepo.findStopsInBounds(
            minLat: 22.280,
            maxLat: 22.285,
            minLon: 114.156,
            maxLon: 114.161,
            limit: 3,
          );
          final fallbackRes = await fallbackRepo.findStopsInBounds(
            minLat: 22.280,
            maxLat: 22.285,
            minLon: 114.156,
            maxLon: 114.161,
            limit: 3,
          );

          expect(rtreeRes.length, 3);
          expect(
            fallbackRes.map((s) => s.stopUid).toList(),
            rtreeRes.map((s) => s.stopUid).toList(),
          );
          expect(fallbackRes.map((s) => s.stopUid), isNot(contains('KMB:FAR')));
        } finally {
          await rtreeDb.close();
        }
      },
    );

    test(
      'findNearbyStops rtree-missing fallback matches ordering and limit',
      () async {
        final rtreeDb = await databaseFactoryFfi.openDatabase(
          dbFile.path,
          options: OpenDatabaseOptions(readOnly: true),
        );
        final fallbackDb = _ThrowOnQueryDatabase(
          rtreeDb,
          (sql) => sql.contains('FROM stop_rtree')
              ? Exception('SqliteException(1): no such module: rtree')
              : null,
        );

        final rtreeRepo = TransitRepository(_FixedDbManager(rtreeDb, tmpDir));
        final fallbackRepo = TransitRepository(
          _FixedDbManager(fallbackDb, tmpDir),
        );

        try {
          final rtreeNearby = await rtreeRepo.findNearbyStops(
            lat: 22.2819,
            lon: 114.1583,
            radiusMeters: 500,
            limit: 2,
            includeRoutes: false,
          );
          final fallbackNearby = await fallbackRepo.findNearbyStops(
            lat: 22.2819,
            lon: 114.1583,
            radiusMeters: 500,
            limit: 2,
            includeRoutes: false,
          );

          expect(rtreeNearby.length, 2);
          expect(
            fallbackNearby.map((e) => e.stop.stopUid).toList(),
            rtreeNearby.map((e) => e.stop.stopUid).toList(),
          );
        } finally {
          await rtreeDb.close();
        }
      },
    );
  });
}

class _FixedDbManager extends DatabaseManager {
  _FixedDbManager(this._fixedDb, Directory rootDir)
      : super(dbFactory: databaseFactoryFfi, rootDirectory: rootDir);

  final Database _fixedDb;

  @override
  Database get database => _fixedDb;
}

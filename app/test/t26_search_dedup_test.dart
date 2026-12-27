import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/data/database_manager.dart';
import 'package:hophk_transit/data/transit_repository.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<DatabaseManager> _openSearchDbManager(Directory tempDir) async {
  final dbPath = '${tempDir.path}/t26_test.db';
  final db = await databaseFactoryFfi.openDatabase(dbPath);
  await db.execute('PRAGMA user_version = 3');
  await db.execute('''
    CREATE TABLE stop (
      stop_uid TEXT PRIMARY KEY,
      operator TEXT, mode TEXT, stop_code TEXT,
      name_zh TEXT, name_en TEXT,
      lat REAL, lon REAL, active INTEGER, source_id TEXT, coord_source TEXT
    )
  ''');
  await db.execute('''
    CREATE TABLE route (
      route_uid TEXT PRIMARY KEY, operator TEXT, mode TEXT, route_code TEXT,
      bound TEXT, svc_type TEXT, is_joint_op INTEGER, orig_zh TEXT, orig_en TEXT,
      dest_zh TEXT, dest_en TEXT, gtfs_id TEXT, active INTEGER, source_id TEXT
    )
  ''');
  await db.execute('''
    CREATE TABLE route_stop (
      route_uid TEXT, seq INTEGER, stop_uid TEXT, has_eta INTEGER,
      PRIMARY KEY (route_uid, seq)
    )
  ''');
  await db.execute('''
    CREATE TABLE stop_alias (
      stop_uid TEXT, alias TEXT, alias_norm TEXT,
      lang TEXT, kind TEXT, source_id TEXT,
      PRIMARY KEY (stop_uid, alias)
    )
  ''');
  await db.execute('''
    CREATE TABLE physical_stop_group (
      group_id TEXT, stop_uid TEXT, source_id TEXT,
      PRIMARY KEY (group_id, stop_uid)
    )
  ''');
  await db.execute('''
    CREATE TABLE stop_group (
      group_id TEXT PRIMARY KEY, group_type TEXT,
      name_zh TEXT, name_en TEXT,
      centroid_lat REAL, centroid_lon REAL,
      method TEXT, confidence REAL,
      disambiguator_zh TEXT, disambiguator_en TEXT
    )
  ''');
  await db.execute('CREATE TABLE stop_rowid_map (rowid INTEGER PRIMARY KEY, stop_uid TEXT UNIQUE)');
  await db.execute("CREATE VIRTUAL TABLE stop_fts USING fts5(stop_uid, name_zh, name_en)");
  await db.execute('CREATE VIRTUAL TABLE stop_rtree USING rtree(id, min_lat, max_lat, min_lon, max_lon)');

  // 1. 大美督 4 spellings -> same group_id -> 1 search result
  const tmt = [
    ('KMB:TMT1', 'KMB', 'bus', 'TMT1', '大美督', 'Tai Mei Tuk'),
    ('GMB:TMT2', 'GMB', 'gmb', 'TMT2', '大尾篤', 'Tai Mei Tuk'),
    ('CTB:TMT3', 'CTB', 'bus', 'TMT3', '大尾督', 'Tai Mei Tuk'),
    ('NLB:TMT4', 'NLB', 'bus', 'TMT4', '大美篤', 'Tai Mei Tuk'),
  ];
  for (final (uid, op, mode, code, zh, en) in tmt) {
    await db.insert('stop', {
      'stop_uid': uid, 'operator': op, 'mode': mode, 'stop_code': code,
      'name_zh': zh, 'name_en': en, 'lat': 22.4715, 'lon': 114.2360,
      'active': 1, 'source_id': 'test', 'coord_source': 'api',
    });
    await db.insert('physical_stop_group', {
      'group_id': 'curated:tai_mei_tuk', 'stop_uid': uid, 'source_id': 'curated_override',
    });
    for (final sp in ['大美督', '大尾篤', '大尾督', '大美篤']) {
      await db.insert('stop_alias', {
        'stop_uid': uid, 'alias': sp, 'alias_norm': sp,
        'lang': 'zh', 'kind': 'curated', 'source_id': 'curated_override',
      });
    }
  }

  // 2. [operator]-prefix poles -> same group_id -> 1 search result
  await db.insert('stop', {
    'stop_uid': 'KMB:ST1', 'operator': 'KMB', 'mode': 'bus', 'stop_code': 'ST1',
    'name_zh': '[KMB] 沙田站', 'name_en': '[KMB] Sha Tin Station',
    'lat': 22.3820, 'lon': 114.1880, 'active': 1, 'source_id': 'test', 'coord_source': 'api',
  });
  await db.insert('stop', {
    'stop_uid': 'CTB:ST2', 'operator': 'CTB', 'mode': 'bus', 'stop_code': 'ST2',
    'name_zh': '[CTB] 沙田站', 'name_en': '[CTB] Sha Tin Station',
    'lat': 22.3821, 'lon': 114.1881, 'active': 1, 'source_id': 'test', 'coord_source': 'api',
  });
  await db.insert('physical_stop_group', {'group_id': 'auto:shatin', 'stop_uid': 'KMB:ST1', 'source_id': 'auto'});
  await db.insert('physical_stop_group', {'group_id': 'auto:shatin', 'stop_uid': 'CTB:ST2', 'source_id': 'auto'});

  // 3. Queen Street vs Queen Victoria Street -> distinct groups -> 2 results
  await db.insert('stop', {
    'stop_uid': 'CTB:QS', 'operator': 'CTB', 'mode': 'bus', 'stop_code': 'QS',
    'name_zh': '皇后街', 'name_en': 'Queen Street',
    'lat': 22.2869, 'lon': 114.1469, 'active': 1, 'source_id': 'test', 'coord_source': 'api',
  });
  await db.insert('stop', {
    'stop_uid': 'CTB:QVS', 'operator': 'CTB', 'mode': 'bus', 'stop_code': 'QVS',
    'name_zh': '域多利皇后街', 'name_en': 'Queen Victoria Street',
    'lat': 22.2852, 'lon': 114.1558, 'active': 1, 'source_id': 'test', 'coord_source': 'api',
  });
  await db.insert('physical_stop_group', {'group_id': 'auto:qs', 'stop_uid': 'CTB:QS', 'source_id': 'auto'});
  await db.insert('physical_stop_group', {'group_id': 'auto:qvs', 'stop_uid': 'CTB:QVS', 'source_id': 'auto'});
  await db.insert('route', {
    'route_uid': 'KMB:75K:O:1', 'operator': 'KMB', 'mode': 'bus', 'route_code': '75K',
    'bound': 'O', 'svc_type': '1', 'is_joint_op': 0, 'orig_zh': '大埔', 'orig_en': 'Tai Po',
    'dest_zh': '大美督', 'dest_en': 'Tai Mei Tuk', 'gtfs_id': '75K', 'active': 1, 'source_id': 'test',
  });
  await db.insert('route_stop', {
    'route_uid': 'KMB:75K:O:1', 'seq': 1, 'stop_uid': 'KMB:TMT1', 'has_eta': 1,
  });
  await db.close();

  final seedBytes = await File(dbPath).readAsBytes();
  final mgr = DatabaseManager(
    dbFactory: databaseFactoryFfi,
    rootDirectory: tempDir,
    seedBytesLoader: () async => seedBytes,
  );
  await mgr.initialize();
  return mgr;
}

void main() {
  sqfliteFfiInit();

  test('T26 search dedup: 大美督 4 spellings -> 1, [op]-prefix -> 1, Queen St vs Queen Victoria St -> 2', () async {
    final tempDir = Directory.systemTemp.createTempSync('hophk_t26_');
    final mgr = await _openSearchDbManager(tempDir);
    final repo = TransitRepository(mgr);

    for (final q in ['大美督', '大尾篤', '大尾督', '大美篤']) {
      final res = await repo.searchStops(query: q);
      expect(res, hasLength(1), reason: 'query=$q should collapse to 1 stop_group');
    }

    final shatin = await repo.searchStops(query: '沙田站');
    expect(shatin, hasLength(1));

    final queen = await repo.searchStops(query: 'Queen');
    expect(queen, hasLength(2));

    await mgr.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });
}

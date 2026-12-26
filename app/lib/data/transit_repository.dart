import 'package:sqflite/sqflite.dart';

import 'database_manager.dart';
import 'models.dart';

/// Read-only query repository over the active HopHK SQLite DB (DDL v2).
///
/// Search combines:
/// - Route code & origin/destination matching
/// - FTS5 full-text search on `stop_fts`
/// - Normalized HK CJK/EN substring lookup on `stop_alias(alias_norm)`
///   (supporting 2-char CJK queries like 中環/尖沙/荃灣 and 邨→村 / Rd→Road).
class TransitRepository {
  TransitRepository(this._databaseManager);

  final DatabaseManager _databaseManager;

  Database get _db => _databaseManager.database;

  static const Map<String, String> _enAbbrevMap = {
    'rd': 'road',
    'st': 'street',
    'ave': 'avenue',
    'blvd': 'boulevard',
    'est': 'estate',
    'stn': 'station',
    'ctr': 'centre',
  };

  /// Mirrors `pipeline/build_db.py:normalize_search` (search-only variants:
  /// 巿→市, 臺→台, 邨→村; never folds 美/尾 or 督/篤; expands EN abbrevs).
  static String normalizeSearchQuery(String raw) {
    final buf = StringBuffer();
    for (final rune in raw.runes) {
      var ch = String.fromCharCode(rune);
      // Fold fullwidth ASCII (U+FF01..U+FF5E) to ASCII.
      if (rune >= 0xFF01 && rune <= 0xFF5E) {
        ch = String.fromCharCode(rune - 0xFEE0);
      } else if (rune == 0x3000) {
        ch = ' ';
      } else if (ch == '巿') {
        ch = '市';
      } else if (ch == '臺') {
        ch = '台';
      } else if (ch == '邨') {
        ch = '村';
      }
      buf.write(ch.toLowerCase());
    }
    final folded = buf.toString();
    final parts = RegExp(r'[a-z0-9]+|[^a-z0-9]+').allMatches(folded);
    final expanded = StringBuffer();
    for (final m in parts) {
      final token = m.group(0)!;
      if (RegExp(r'^[a-z0-9]+$').hasMatch(token)) {
        expanded.write(_enAbbrevMap[token] ?? token);
      } else {
        expanded.write(token);
      }
    }
    return expanded
        .toString()
        .replaceAll(RegExp(r'''[\s\-_/.,;:()\[\]{}'"`~!@#$%^&*+=<>?\\|]+'''), '');
  }

  /// Safely builds an FTS5 MATCH expression from arbitrary user input.
  static String? buildSafeFts5Match(String raw) {
    final tokens = raw
        .trim()
        .split(RegExp(r'[\s\-_/.,;:()\[\]{}]+'))
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .toList();
    if (tokens.isEmpty) return null;
    final escaped = tokens.map((t) {
      final safe = t.replaceAll('"', '""');
      return '"$safe"*';
    });
    return escaped.join(' AND ');
  }

  Future<List<String>> listOperators() async {
    final rows = await _db.rawQuery(
      'SELECT DISTINCT operator FROM route WHERE active = 1 ORDER BY operator;',
    );
    return rows.map((r) => r['operator'] as String).toList();
  }

  /// Searches routes by query string (empty query lists routes cleanly),
  /// optionally filtered by [operatorFilter].
  Future<List<TransitRoute>> searchRoutes({
    String query = '',
    String? operatorFilter,
    int limit = 60,
  }) async {
    final trimmed = query.trim();
    final opFilter = (operatorFilter == null ||
            operatorFilter.isEmpty ||
            operatorFilter == 'ALL')
        ? null
        : operatorFilter;

    if (trimmed.isEmpty) {
      final rows = await _db.rawQuery(
        '''
        SELECT route_uid, operator, mode, route_code, bound, svc_type,
               is_joint_op, orig_zh, orig_en, dest_zh, dest_en, gtfs_id,
               active, source_id
        FROM route
        WHERE active = 1
          ${opFilter != null ? 'AND operator = ?' : ''}
        ORDER BY operator, route_code, bound, svc_type
        LIMIT ?;
        ''',
        [?opFilter, limit],
      );
      return rows.map(TransitRoute.fromRow).toList();
    }

    final upper = trimmed.toUpperCase();
    final likeContains = '%${trimmed.toLowerCase()}%';
    final normQuery = normalizeSearchQuery(trimmed);

    final byUid = <String, _ScoredRoute>{};

    void addCandidate(TransitRoute route, int score) {
      final existing = byUid[route.routeUid];
      if (existing == null || score < existing.score) {
        byUid[route.routeUid] = _ScoredRoute(route, score);
      }
    }

    // 1. Direct route code, origin, and destination match.
    final directRows = await _db.rawQuery(
      '''
      SELECT route_uid, operator, mode, route_code, bound, svc_type,
             is_joint_op, orig_zh, orig_en, dest_zh, dest_en, gtfs_id,
             active, source_id
      FROM route
      WHERE active = 1
        ${opFilter != null ? 'AND operator = ?' : ''}
        AND (
          UPPER(route_code) = ?
          OR UPPER(route_code) LIKE ?
          OR LOWER(orig_en) LIKE ?
          OR LOWER(dest_en) LIKE ?
          OR orig_zh LIKE ?
          OR dest_zh LIKE ?
        )
      ORDER BY
        CASE
          WHEN UPPER(route_code) = ? THEN 0
          WHEN UPPER(route_code) LIKE ? THEN 1
          ELSE 2
        END,
        route_code, bound
      LIMIT ?;
      ''',
      [
        ?opFilter,
        upper,
        '$upper%',
        likeContains,
        likeContains,
        '%$trimmed%',
        '%$trimmed%',
        upper,
        '$upper%',
        limit,
      ],
    );
    for (final row in directRows) {
      final route = TransitRoute.fromRow(row);
      final codeUp = route.routeCode.toUpperCase();
      final score = codeUp == upper
          ? 0
          : (codeUp.startsWith(upper) ? 10 : 20);
      addCandidate(route, score);
    }

    // 2. FTS5 search via `stop_fts` -> `route_stop` -> `route`.
    final ftsExpr = buildSafeFts5Match(trimmed);
    if (ftsExpr != null) {
      try {
        final ftsRows = await _db.rawQuery(
          '''
          SELECT r.route_uid, r.operator, r.mode, r.route_code, r.bound,
                 r.svc_type, r.is_joint_op, r.orig_zh, r.orig_en,
                 r.dest_zh, r.dest_en, r.gtfs_id, r.active, r.source_id,
                 MIN(s.name_en || CASE WHEN s.name_zh != '' THEN ' · ' || s.name_zh ELSE '' END)
                   AS matched_stop_name
          FROM stop_fts
          JOIN stop_rowid_map m ON m.rowid = stop_fts.rowid
          JOIN stop s ON s.stop_uid = m.stop_uid
          JOIN route_stop rs ON rs.stop_uid = s.stop_uid
          JOIN route r ON r.route_uid = rs.route_uid
          WHERE stop_fts MATCH ?
            AND r.active = 1
            ${opFilter != null ? 'AND r.operator = ?' : ''}
          GROUP BY r.route_uid
          ORDER BY r.operator, r.route_code, r.bound
          LIMIT ?;
          ''',
          [ftsExpr, ?opFilter, limit],
        );
        for (final row in ftsRows) {
          addCandidate(TransitRoute.fromRow(row), 30);
        }
      } catch (_) {
        // Fallback smoothly to stop_alias if FTS5 rejects an exotic query token.
      }
    }

    // 3. Normalized `stop_alias(alias_norm)` substring search (critical for 2-char CJK
    //    and HK variant folds like 邨→村 / Rd→Road).
    if (normQuery.isNotEmpty) {
      final aliasRows = await _db.rawQuery(
        '''
        SELECT r.route_uid, r.operator, r.mode, r.route_code, r.bound,
               r.svc_type, r.is_joint_op, r.orig_zh, r.orig_en,
               r.dest_zh, r.dest_en, r.gtfs_id, r.active, r.source_id,
               MIN(s.name_en || CASE WHEN s.name_zh != '' THEN ' · ' || s.name_zh ELSE '' END)
                 AS matched_stop_name
        FROM stop_alias a
        JOIN stop s ON s.stop_uid = a.stop_uid
        JOIN route_stop rs ON rs.stop_uid = s.stop_uid
        JOIN route r ON r.route_uid = rs.route_uid
        WHERE a.alias_norm LIKE ?
          AND r.active = 1
          ${opFilter != null ? 'AND r.operator = ?' : ''}
        GROUP BY r.route_uid
        ORDER BY r.operator, r.route_code, r.bound
        LIMIT ?;
        ''',
        ['%$normQuery%', ?opFilter, limit],
      );
      for (final row in aliasRows) {
        addCandidate(TransitRoute.fromRow(row), 35);
      }
    }

    final sorted = byUid.values.toList()
      ..sort((a, b) {
        final cmp = a.score.compareTo(b.score);
        if (cmp != 0) return cmp;
        final c2 = a.route.routeCode.compareTo(b.route.routeCode);
        if (c2 != 0) return c2;
        final c3 = a.route.operatorCode.compareTo(b.route.operatorCode);
        if (c3 != 0) return c3;
        return a.route.bound.compareTo(b.route.bound);
      });

    return sorted.take(limit).map((e) => e.route).toList();
  }

  /// Searches physical stops (exact poles) combining:
  /// 1. FTS5 search on `stop_fts`
  /// 2. Portable normalized `stop_alias(alias_norm) LIKE` fallback (2-char CJK + 邨→村 / Rd→Road)
  /// 3. Direct `stop.name_en` / `stop.name_zh` LIKE fallback
  Future<List<TransitStop>> searchStops({
    String query = '',
    int limit = 40,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      final rows = await _db.rawQuery(
        '''
        SELECT stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, coord_source
        FROM stop
        WHERE active = 1
        ORDER BY operator, name_en, stop_uid
        LIMIT ?;
        ''',
        [limit],
      );
      return rows.map(TransitStop.fromRow).toList();
    }

    final byUid = <String, _ScoredStop>{};
    void addStop(TransitStop stop, int score) {
      final existing = byUid[stop.stopUid];
      if (existing == null || score < existing.score) {
        byUid[stop.stopUid] = _ScoredStop(stop, score);
      }
    }

    // 1. FTS5 match on stop_fts.
    final ftsExpr = buildSafeFts5Match(trimmed);
    if (ftsExpr != null) {
      try {
        final ftsRows = await _db.rawQuery(
          '''
          SELECT s.stop_uid, s.operator, s.mode, s.stop_code,
                 s.name_zh, s.name_en, s.lat, s.lon, s.coord_source
          FROM stop_fts
          JOIN stop_rowid_map m ON m.rowid = stop_fts.rowid
          JOIN stop s ON s.stop_uid = m.stop_uid
          WHERE stop_fts MATCH ?
            AND s.active = 1
          ORDER BY s.name_en, s.operator, s.stop_uid
          LIMIT ?;
          ''',
          [ftsExpr, limit],
        );
        for (final row in ftsRows) {
          addStop(TransitStop.fromRow(row), 10);
        }
      } catch (_) {
        // Fall through cleanly to stop_alias / direct LIKE.
      }
    }

    // 2. Portable 2-char CJK & HK-normalized stop_alias(alias_norm) LIKE fallback.
    final normQuery = normalizeSearchQuery(trimmed);
    if (normQuery.isNotEmpty) {
      final aliasRows = await _db.rawQuery(
        '''
        SELECT DISTINCT s.stop_uid, s.operator, s.mode, s.stop_code,
                        s.name_zh, s.name_en, s.lat, s.lon, s.coord_source
        FROM stop_alias a
        JOIN stop s ON s.stop_uid = a.stop_uid
        WHERE a.alias_norm LIKE ?
          AND s.active = 1
        ORDER BY s.name_en, s.operator, s.stop_uid
        LIMIT ?;
        ''',
        ['%$normQuery%', limit],
      );
      for (final row in aliasRows) {
        addStop(TransitStop.fromRow(row), 20);
      }
    }

    // 3. Direct stop name LIKE fallback (handles 2-char CJK even if alias missing).
    final directRows = await _db.rawQuery(
      '''
      SELECT stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, coord_source
      FROM stop
      WHERE active = 1
        AND (LOWER(name_en) LIKE ? OR name_zh LIKE ? OR UPPER(stop_code) = ?)
      ORDER BY name_en, operator, stop_uid
      LIMIT ?;
      ''',
      ['%${trimmed.toLowerCase()}%', '%$trimmed%', trimmed.toUpperCase(), limit],
    );
    for (final row in directRows) {
      final stop = TransitStop.fromRow(row);
      final exact = stop.nameZh == trimmed ||
          stop.nameEn.toLowerCase() == trimmed.toLowerCase() ||
          stop.stopCode.toUpperCase() == trimmed.toUpperCase();
      addStop(stop, exact ? 0 : 30);
    }

    final sorted = byUid.values.toList()
      ..sort((a, b) {
        final c = a.score.compareTo(b.score);
        if (c != 0) return c;
        final c2 = a.stop.nameEn.compareTo(b.stop.nameEn);
        if (c2 != 0) return c2;
        return a.stop.stopUid.compareTo(b.stop.stopUid);
      });

    return sorted.take(limit).map((e) => e.stop).toList();
  }

  /// Loads full route details, ordered stops, sibling directions (O/I), fares, and first/last times.
  Future<RouteDetail?> getRouteDetail(String routeUid) async {
    final routeRows = await _db.rawQuery(
      '''
      SELECT route_uid, operator, mode, route_code, bound, svc_type,
             is_joint_op, orig_zh, orig_en, dest_zh, dest_en, gtfs_id,
             active, source_id
      FROM route
      WHERE route_uid = ?
      LIMIT 1;
      ''',
      [routeUid],
    );
    if (routeRows.isEmpty) return null;
    final route = TransitRoute.fromRow(routeRows.first);

    final stopRows = await _db.rawQuery(
      '''
      SELECT rs.route_uid, rs.seq, rs.has_eta,
             s.stop_uid, s.operator AS stop_operator, s.mode AS stop_mode,
             s.stop_code, s.name_zh, s.name_en, s.lat, s.lon, s.coord_source
      FROM route_stop rs
      JOIN stop s ON s.stop_uid = rs.stop_uid
      WHERE rs.route_uid = ?
      ORDER BY rs.seq ASC;
      ''',
      [routeUid],
    );
    final stops = stopRows
        .map(
          (row) => RouteStopEntry(
            routeUid: routeUid,
            seq: (row['seq'] as int?) ?? 0,
            hasEta: (row['has_eta'] as int? ?? 0) == 1,
            stop: TransitStop.fromRow(row),
          ),
        )
        .toList();

    final siblingRows = await _db.rawQuery(
      '''
      SELECT route_uid, operator, mode, route_code, bound, svc_type,
             is_joint_op, orig_zh, orig_en, dest_zh, dest_en, gtfs_id,
             active, source_id
      FROM route
      WHERE operator = ? AND route_code = ? AND active = 1
      ORDER BY CASE WHEN bound = 'O' THEN 0 ELSE 1 END, svc_type;
      ''',
      [route.operatorCode, route.routeCode],
    );
    final siblings = siblingRows.map(TransitRoute.fromRow).toList();

    int? minFare;
    int? maxFare;
    final fareRows = await _db.rawQuery(
      '''
      SELECT MIN(fare_full_cents) AS min_c, MAX(fare_full_cents) AS max_c
      FROM fare_stage
      WHERE route_uid = ? AND fare_full_cents IS NOT NULL;
      ''',
      [routeUid],
    );
    if (fareRows.isNotEmpty) {
      minFare = fareRows.first['min_c'] as int?;
      maxFare = fareRows.first['max_c'] as int?;
    }

    final flRows = await _db.rawQuery(
      '''
      SELECT day_type, first_time, last_time
      FROM first_last
      WHERE route_uid = ?
      ORDER BY day_type;
      ''',
      [routeUid],
    );
    final firstLast = flRows
        .map(
          (r) => FirstLastInfo(
            dayType: (r['day_type'] as String?) ?? '',
            firstTime: (r['first_time'] as String?) ?? '',
            lastTime: (r['last_time'] as String?) ?? '',
          ),
        )
        .toList();

    return RouteDetail(
      route: route,
      stops: stops,
      siblingDirections: siblings,
      minFareCents: minFare,
      maxFareCents: maxFare,
      firstLast: firstLast,
    );
  }

  /// Returns basic DB statistics for display in settings/status UI.
  Future<Map<String, int>> getCoreCounts() async {
    final counts = <String, int>{};
    for (final table in const ['route', 'stop', 'route_stop']) {
      final rows = await _db.rawQuery('SELECT COUNT(*) AS c FROM $table;');
      counts[table] = (rows.first['c'] as int?) ?? 0;
    }
    return counts;
  }
}

class _ScoredRoute {
  const _ScoredRoute(this.route, this.score);
  final TransitRoute route;
  final int score;
}

class _ScoredStop {
  const _ScoredStop(this.stop, this.score);
  final TransitStop stop;
  final int score;
}

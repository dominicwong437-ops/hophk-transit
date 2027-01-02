import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

import '../map/route_shape.dart' as route_shape;
import '../places/smart_search_utils.dart';
import '../routing/bbi_query.dart';
import '../routing/walk_model.dart';
import '../service/service_calendar.dart';
import 'database_manager.dart';
import 'models.dart';
import 'route_search_utils.dart';

/// Filter mode for offline stop/station search queries.
enum StopSearchMode {
  /// All local transit stops and stations (route search & map default).
  all,

  /// Rail stations only (`MTR`, `AEL`, `LRT`) — excludes bus, GMB, tram,
  /// ferry, `MTR_BUS`, `LRTFeeder`, and generic `TD_GTFS` (`MULTI`) stops.
  placesOnly,
}

/// Allowed offline `stop.mode` values when [StopSearchMode.placesOnly] is active.
const Set<String> kPlacesOnlyAllowedStopModes = {'MTR', 'AEL', 'LRT'};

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

  /// Queries live DDL v3 `bbi_rule` rows joined with `bbi_source_meta` and
  /// `bbi_text` in both outbound (`轉出`) and inbound (`轉入`) directions.
  Future<BbiQueryResult> queryBbiForRoute({
    required String operatorCode,
    required String routeCode,
    String? bound,
  }) =>
      loadBbiQueryForRoute(
        _db,
        operatorCode: operatorCode,
        routeCode: routeCode,
        bound: bound,
      );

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

  /// Resolves a Route Search filter code (mode group like `BUS`/`MTR` or an
  /// exact operator code like `KMB`/`AEL`) into the matching DB `operator` codes.
  ///
  /// Ensures `MTR` includes Airport Express (`AEL` / `機場快綫`) and `BUS`
  /// includes `KMB`, `LWB`, `CTB`, `NLB`, `MTR_BUS`, and `LRTFEEDER`.
  static List<String> operatorsForSearchFilter(String? filter) {
    final norm = filter?.trim().toUpperCase() ?? '';
    if (norm.isEmpty || norm == 'ALL') return const [];
    switch (norm) {
      case 'BUS':
        return const [
          'KMB',
          'LWB',
          'CTB',
          'NLB',
          'KMB+CTB',
          'LWB+CTB',
          'MTR_BUS',
          'LRTFeeder',
        ];
      case 'MTR':
        return const ['MTR', 'AEL'];
      case 'GMB':
        return const ['GMB'];
      case 'LRT':
        return const ['LRT'];
      case 'TRAM':
        return const ['TRAM'];
      case 'FERRY':
        return const ['FERRY'];
      default:
        return [norm];
    }
  }

  /// Searches routes by query string (empty query lists routes cleanly),
  /// optionally filtered by [operatorFilter].
  Future<List<TransitRoute>> searchRoutes({
    String query = '',
    String? operatorFilter,
    int limit = 200,
  }) async {
    final trimmed = query.trim();
    final opCodes = operatorsForSearchFilter(operatorFilter);
    final opClause = opCodes.isEmpty
        ? ''
        : 'AND operator IN (${List.filled(opCodes.length, '?').join(',')})';
    final opClauseR = opCodes.isEmpty
        ? ''
        : 'AND r.operator IN (${List.filled(opCodes.length, '?').join(',')})';

    if (trimmed.isEmpty) {
      final rows = await _db.rawQuery(
        '''
        SELECT route_uid, operator, mode, route_code, bound, svc_type,
               is_joint_op, orig_zh, orig_en, dest_zh, dest_en, gtfs_id,
               active, source_id
        FROM route
        WHERE active = 1
          $opClause
        ORDER BY operator, route_code, bound, svc_type
        LIMIT ?;
        ''',
        [...opCodes, limit],
      );
      final routes = rows.map(TransitRoute.fromRow).toList()
        ..sort((a, b) {
          final codeCmp = compareRouteCodesNatural(a.routeCode, b.routeCode);
          if (codeCmp != 0) return codeCmp;
          final sa = a.svcType == '1' ? 0 : 1;
          final sb = b.svcType == '1' ? 0 : 1;
          if (sa != sb) return sa.compareTo(sb);
          final opCmp = a.operatorCode.compareTo(b.operatorCode);
          if (opCmp != 0) return opCmp;
          return a.bound.compareTo(b.bound);
        });
      return routes;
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

    // 1. Direct route code (including GMB codes stripped of HKI-/KLN-/NT- prefix),
    //    origin, and destination match.
    final directRows = await _db.rawQuery(
      '''
      SELECT route_uid, operator, mode, route_code, bound, svc_type,
             is_joint_op, orig_zh, orig_en, dest_zh, dest_en, gtfs_id,
             active, source_id
      FROM route
      WHERE active = 1
        $opClause
        AND (
          UPPER(route_code) = ?
          OR UPPER(route_code) LIKE ?
          OR (UPPER(operator) = 'GMB' AND (
            UPPER(route_code) = 'HKI-' || ?
            OR UPPER(route_code) = 'KLN-' || ?
            OR UPPER(route_code) = 'NT-' || ?
            OR UPPER(route_code) LIKE 'HKI-' || ?
            OR UPPER(route_code) LIKE 'KLN-' || ?
            OR UPPER(route_code) LIKE 'NT-' || ?
          ))
          OR LOWER(orig_en) LIKE ?
          OR LOWER(dest_en) LIKE ?
          OR orig_zh LIKE ?
          OR dest_zh LIKE ?
        )
      ORDER BY
        CASE
          WHEN UPPER(route_code) = ?
            OR (UPPER(operator) = 'GMB' AND UPPER(route_code) IN ('HKI-' || ?, 'KLN-' || ?, 'NT-' || ?)) THEN 0
          WHEN UPPER(route_code) LIKE ?
            OR (UPPER(operator) = 'GMB' AND (
              UPPER(route_code) LIKE 'HKI-' || ?
              OR UPPER(route_code) LIKE 'KLN-' || ?
              OR UPPER(route_code) LIKE 'NT-' || ?
            )) THEN 1
          ELSE 2
        END,
        route_code, bound
      LIMIT ?;
      ''',
      [
        ...opCodes,
        upper,
        '$upper%',
        upper,
        upper,
        upper,
        '$upper%',
        '$upper%',
        '$upper%',
        likeContains,
        likeContains,
        '%$trimmed%',
        '%$trimmed%',
        upper,
        upper,
        upper,
        upper,
        '$upper%',
        '$upper%',
        '$upper%',
        '$upper%',
        limit,
      ],
    );
    for (final row in directRows) {
      final route = TransitRoute.fromRow(row);
      final codeUp =
          stripGmbRegionPrefixCode(route.operatorCode, route.routeCode).toUpperCase();
      final score = codeUp == upper
          ? 0
          : (codeUp.startsWith(upper) ? 10 : 20);
      addCandidate(route, score);
    }

    // 2. FTS5 search via `stop_fts` -> single-pass `route_stop.stop_uid IN (...)`
    //    (live DBs have no index on `route_stop(stop_uid)`, so joining `stop_fts`
    //    directly into `route_stop` caused 1.0–4.9s nested-loop scans).
    final ftsExpr = buildSafeFts5Match(trimmed);
    if (byUid.length < limit && ftsExpr != null) {
      try {
        final stopIdRows = await _db.rawQuery(
          '''
          SELECT m.stop_uid
          FROM stop_fts
          JOIN stop_rowid_map m ON m.rowid = stop_fts.rowid
          WHERE stop_fts MATCH ?
          LIMIT 200;
          ''',
          [ftsExpr],
        );
        if (stopIdRows.isNotEmpty) {
          final stopUids = stopIdRows
              .map((r) => r['stop_uid'] as String)
              .toList(growable: false);
          final ph = List.filled(stopUids.length, '?').join(',');
          final ftsRows = await _db.rawQuery(
            '''
            SELECT r.route_uid, r.operator, r.mode, r.route_code, r.bound,
                   r.svc_type, r.is_joint_op, r.orig_zh, r.orig_en,
                   r.dest_zh, r.dest_en, r.gtfs_id, r.active, r.source_id
            FROM route_stop rs
            JOIN route r ON r.route_uid = rs.route_uid
            WHERE rs.stop_uid IN ($ph)
              AND r.active = 1
              $opClauseR
            GROUP BY r.route_uid
            ORDER BY r.operator, r.route_code, r.bound
            LIMIT ?;
            ''',
            [...stopUids, ...opCodes, limit],
          );
          for (final row in ftsRows) {
            addCandidate(TransitRoute.fromRow(row), 30);
          }
        }
      } catch (_) {
        // Fallback smoothly to stop_alias if FTS5 rejects an exotic query token.
      }
    }

    // 3. Normalized `stop_alias(alias_norm)` substring search (critical for 2-char CJK
    //    and HK variant folds like 邨→村 / Rd→Road). Fetch stop_uids first then
    //    single-pass `route_stop.stop_uid IN (...)`.
    if (byUid.length < limit && normQuery.isNotEmpty) {
      final aliasStopRows = await _db.rawQuery(
        '''
        SELECT DISTINCT a.stop_uid
        FROM stop_alias a
        WHERE a.alias_norm LIKE ?
        LIMIT 200;
        ''',
        ['%$normQuery%'],
      );
      if (aliasStopRows.isNotEmpty) {
        final stopUids = aliasStopRows
            .map((r) => r['stop_uid'] as String)
            .toList(growable: false);
        final ph = List.filled(stopUids.length, '?').join(',');
        final aliasRows = await _db.rawQuery(
          '''
          SELECT r.route_uid, r.operator, r.mode, r.route_code, r.bound,
                 r.svc_type, r.is_joint_op, r.orig_zh, r.orig_en,
                 r.dest_zh, r.dest_en, r.gtfs_id, r.active, r.source_id
          FROM route_stop rs
          JOIN route r ON r.route_uid = rs.route_uid
          WHERE rs.stop_uid IN ($ph)
            AND r.active = 1
            $opClauseR
          GROUP BY r.route_uid
          ORDER BY r.operator, r.route_code, r.bound
          LIMIT ?;
          ''',
          [...stopUids, ...opCodes, limit],
        );
        for (final row in aliasRows) {
          addCandidate(TransitRoute.fromRow(row), 35);
        }
      }
    }

    final sorted = byUid.values.toList()
      ..sort((a, b) {
        final cmp = a.score.compareTo(b.score);
        if (cmp != 0) return cmp;
        final c2 = compareRouteCodesNatural(a.route.routeCode, b.route.routeCode);
        if (c2 != 0) return c2;
        final sa = a.route.svcType == '1' ? 0 : 1;
        final sb = b.route.svcType == '1' ? 0 : 1;
        if (sa != sb) return sa.compareTo(sb);
        final c3 = a.route.operatorCode.compareTo(b.route.operatorCode);
        if (c3 != 0) return c3;
        return a.route.bound.compareTo(b.route.bound);
      });

    return sorted.take(limit).map((e) => e.route).toList();
  }

  /// Batch-efficient lookup returning the minimum Haversine distance (meters)
  /// from (`userLat`, `userLon`) to any stop on each route in [routeUids].
  /// Executes a single SQL query (no N+1 storm).
  Future<Map<String, double>> findNearestStopDistancesForRoutes(
    List<String> routeUids,
    double userLat,
    double userLon,
  ) async {
    if (routeUids.isEmpty) return const {};
    final unique = routeUids.toSet().toList(growable: false);
    final result = <String, double>{};

    // Chunk at 400 to stay comfortably under SQLite bind-parameter limits.
    const chunkSize = 400;
    for (var start = 0; start < unique.length; start += chunkSize) {
      final end = math.min(start + chunkSize, unique.length);
      final chunk = unique.sublist(start, end);
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await _db.rawQuery(
        '''
        SELECT rs.route_uid, s.lat, s.lon
        FROM route_stop rs
        JOIN stop s ON s.stop_uid = rs.stop_uid
        WHERE rs.route_uid IN ($placeholders);
        ''',
        chunk,
      );
      for (final row in rows) {
        final uid = row['route_uid'] as String?;
        final lat = (row['lat'] as num?)?.toDouble();
        final lon = (row['lon'] as num?)?.toDouble();
        if (uid == null || lat == null || lon == null) continue;
        final d = haversineDistanceMeters(userLat, userLon, lat, lon);
        final prev = result[uid];
        if (prev == null || d < prev) {
          result[uid] = d;
        }
      }
    }
    return result;
  }

  /// Searches physical stops (exact poles) combining:
  /// 1. FTS5 search on `stop_fts`
  /// 2. Portable normalized `stop_alias(alias_norm) LIKE` fallback (2-char CJK + 邨→村 / Rd→Road)
  /// 3. Direct `stop.name_en` / `stop.name_zh` LIKE fallback
  ///
  /// When [searchMode] is [StopSearchMode.placesOnly], strictly restricts local
  /// stop matches to rail stations (`MTR`, `AEL`, `LRT`) and excludes bus, GMB,
  /// tram, ferry, `MTR_BUS`, `LRTFeeder`, and generic `TD_GTFS` (`MULTI`) stops.
  Future<List<TransitStop>> searchStops({
    String query = '',
    int limit = 40,
    bool dedupeByGroup = true,
    StopSearchMode searchMode = StopSearchMode.all,
    bool placesOnly = false,
  }) async {
    final effectivePlacesOnly =
        placesOnly || searchMode == StopSearchMode.placesOnly;
    final modeClause = effectivePlacesOnly
        ? "AND UPPER(mode) IN ('MTR', 'AEL', 'LRT')"
        : '';
    final modeClauseS = effectivePlacesOnly
        ? "AND UPPER(s.mode) IN ('MTR', 'AEL', 'LRT')"
        : '';
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      final rows = await _db.rawQuery(
        '''
        SELECT stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, coord_source
        FROM stop
        WHERE active = 1
          $modeClause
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
            $modeClauseS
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

    // 2. Direct stop name LIKE fallback (handles 2-char CJK even if alias missing).
    //    Short-circuit when FTS5 already satisfied the requested limit.
    if (byUid.length < limit) {
      final directRows = await _db.rawQuery(
        '''
        SELECT stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, coord_source
        FROM stop
        WHERE active = 1
          $modeClause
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
    }

    // 3. Portable 2-char CJK & HK-normalized stop_alias(alias_norm) LIKE fallback.
    //    Uses CROSS JOIN so SQLite scans stop_alias with a Bloom filter on stop
    //    instead of a slow nested-loop scan over all stops.
    final normQuery = normalizeSearchQuery(trimmed);
    if (byUid.length < limit && normQuery.isNotEmpty) {
      final aliasRows = await _db.rawQuery(
        '''
        SELECT DISTINCT s.stop_uid, s.operator, s.mode, s.stop_code,
                        s.name_zh, s.name_en, s.lat, s.lon, s.coord_source
        FROM stop_alias a
        CROSS JOIN stop s ON s.stop_uid = a.stop_uid
        WHERE a.alias_norm LIKE ?
          AND s.active = 1
          $modeClauseS
        ORDER BY s.name_en, s.operator, s.stop_uid
        LIMIT ?;
        ''',
        ['%$normQuery%', limit],
      );
      for (final row in aliasRows) {
        addStop(TransitStop.fromRow(row), 20);
      }
    }

    int modePriority(TransitStop s) {
      switch (s.operatorCode.toUpperCase()) {
        case 'MTR':
        case 'AEL':
          return 0;
        case 'LRT':
          return 1;
        case 'FERRY':
          return 2;
        case 'TRAM':
          return 3;
        default:
          return 4;
      }
    }

    final sorted = byUid.values.toList()
      ..sort((a, b) {
        final c = a.score.compareTo(b.score);
        if (c != 0) return c;
        final cm = modePriority(a.stop).compareTo(modePriority(b.stop));
        if (cm != 0) return cm;
        final c2 = a.stop.nameEn.compareTo(b.stop.nameEn);
        if (c2 != 0) return c2;
        return a.stop.stopUid.compareTo(b.stop.stopUid);
      });

    if (!dedupeByGroup || sorted.isEmpty) {
      return sorted.take(limit).map((e) => e.stop).toList();
    }

    // Deduplicate results by stop_group/place identity (T26 Doll requirement):
    // collapse poles sharing the same group_id into one representative result.
    final uids = sorted.map((e) => e.stop.stopUid).toList();
    final placeholders = List.filled(uids.length, '?').join(',');
    final groupIdByUid = <String, String>{};
    try {
      final gRows = await _db.rawQuery(
        '''
        SELECT stop_uid, group_id
        FROM physical_stop_group
        WHERE stop_uid IN ($placeholders)
        ''',
        uids,
      );
      for (final r in gRows) {
        final uid = r['stop_uid'] as String?;
        final gid = r['group_id'] as String?;
        if (uid != null && gid != null && gid.isNotEmpty) {
          groupIdByUid[uid] = gid;
        }
      }
    } catch (_) {
      // If physical_stop_group is absent, return undeduped list safely.
      return sorted.take(limit).map((e) => e.stop).toList();
    }

    final seenGroups = <String>{};
    final out = <TransitStop>[];
    for (final entry in sorted) {
      final gid = groupIdByUid[entry.stop.stopUid];
      final dedupKey = (gid != null && gid.isNotEmpty) ? 'g:$gid' : 'u:${entry.stop.stopUid}';
      if (seenGroups.add(dedupKey)) {
        out.add(entry.stop);
        if (out.length >= limit) break;
      }
    }
    return out;
  }

  /// Grouped place/station search (T26-fix1): returns ONE [StopSearchGroup] per
  /// `stop_group` with all distinct member modes, expandable poles, and
  /// district/road disambiguator for genuinely different same-name stops.
  Future<List<StopSearchGroup>> searchStopsGrouped({
    String query = '',
    int limit = 40,
    StopSearchMode searchMode = StopSearchMode.all,
    bool placesOnly = false,
  }) async {
    final allPoles = await searchStops(
      query: query,
      limit: limit * 3,
      dedupeByGroup: false,
      searchMode: searchMode,
      placesOnly: placesOnly,
    );
    if (allPoles.isEmpty) return const [];

    final uids = allPoles.map((s) => s.stopUid).toList();
    final placeholders = List.filled(uids.length, '?').join(',');
    final groupMetaByUid = <String, ({String groupId, String disambig})>{};
    try {
      final rows = await _db.rawQuery(
        '''
        SELECT p.stop_uid, p.group_id, g.disambiguator_en, g.disambiguator_zh
        FROM physical_stop_group p
        LEFT JOIN stop_group g ON g.group_id = p.group_id
        WHERE p.stop_uid IN ($placeholders)
        ''',
        uids,
      );
      for (final r in rows) {
        final uid = r['stop_uid'] as String?;
        final gid = r['group_id'] as String?;
        final dEn = (r['disambiguator_en'] as String?)?.trim() ?? '';
        final dZh = (r['disambiguator_zh'] as String?)?.trim() ?? '';
        if (uid != null && gid != null && gid.isNotEmpty) {
          groupMetaByUid[uid] = (
            groupId: gid,
            disambig: dEn.isNotEmpty ? dEn : dZh,
          );
        }
      }
    } catch (_) {
      // Fall back to singleton groups safely if tables missing.
    }

    final grouped = <String, List<TransitStop>>{};
    final disambigByKey = <String, String>{};
    final order = <String>[];
    for (final s in allPoles) {
      final meta = groupMetaByUid[s.stopUid];
      final key = meta != null ? meta.groupId : 'u:${s.stopUid}';
      if (!grouped.containsKey(key)) {
        if (order.length >= limit) continue;
        order.add(key);
        grouped[key] = [];
        disambigByKey[key] = meta?.disambig ?? '';
      }
      grouped[key]!.add(s);
    }

    return [
      for (final key in order)
        StopSearchGroup(
          groupId: key,
          representative: grouped[key]!.first,
          poles: grouped[key]!,
          modes: {for (final p in grouped[key]!) p.mode.toUpperCase()}.toList()..sort(),
          disambiguator: disambigByKey[key] ?? '',
        ),
    ];
  }

  /// Loads full route details, ordered stops, sibling directions (O/I), fares, and first/last times.
  /// v3-LKG safe loader for a route's optional `route_shape` polyline.
  Future<route_shape.RouteShape?> loadRouteShape(String routeUid) =>
      route_shape.loadRouteShape(_db, routeUid);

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
    final activeDayType = resolveDayTypeForDate(DateTime.now());
    final dayPriority = switch (activeDayType) {
      'SUN_PH' => const ['SUN_PH', 'HOLIDAY', 'SUN', 'SAT_SUN', 'SAT_SUN_PH', 'ALL', 'DAILY', 'WEEKDAY'],
      'SAT' => const ['SAT', 'SATURDAY', 'SAT_SUN', 'SAT_SUN_PH', 'ALL', 'DAILY', 'WEEKDAY'],
      _ => const ['WEEKDAY', 'WK', 'MF', 'MON_FRI', 'ALL', 'DAILY', 'SAT', 'SUN_PH', 'HOLIDAY'],
    };
    int dayRank(String? dt) {
      final up = (dt ?? '').trim().toUpperCase();
      if (up.isEmpty) return dayPriority.indexOf('ALL');
      final idx = dayPriority.indexOf(up);
      return idx >= 0 ? idx : 99;
    }

    List<Map<String, Object?>> pickBestDayRows(List<Map<String, Object?>> rows) {
      if (rows.isEmpty) return const [];
      var best = 999;
      for (final r in rows) {
        final rank = dayRank(r['day_type'] as String?);
        if (rank < best) best = rank;
      }
      return rows.where((r) => dayRank(r['day_type'] as String?) == best).toList(growable: false);
    }

    var rawFareRows = await _db.rawQuery(
      '''
      SELECT from_seq, to_seq, day_type, fare_full_cents
      FROM fare_stage
      WHERE route_uid = ? AND fare_full_cents IS NOT NULL AND fare_full_cents > 0
      ORDER BY from_seq ASC, fare_full_cents DESC;
      ''',
      [routeUid],
    );
    var fareFromOppositeBound = false;
    if (rawFareRows.isEmpty) {
      // Same-bound joint-op/sibling fallback first (keeps from_seq aligned!).
      rawFareRows = await _db.rawQuery(
        '''
        SELECT fs.from_seq, fs.to_seq, fs.day_type, fs.fare_full_cents
        FROM fare_stage fs
        INNER JOIN route r ON r.route_uid = fs.route_uid
        WHERE r.route_code = ?
          AND UPPER(r.bound) = ?
          AND fs.fare_full_cents IS NOT NULL
          AND fs.fare_full_cents > 0
          AND (
            r.operator = ?
            OR ? LIKE '%' || r.operator || '%'
            OR r.operator LIKE '%' || ? || '%'
          )
        ORDER BY fs.from_seq ASC, fs.fare_full_cents DESC;
        ''',
        [
          route.routeCode,
          route.bound.toUpperCase(),
          route.operatorCode,
          route.operatorCode,
          route.operatorCode,
        ],
      );
    }
    if (rawFareRows.isEmpty) {
      // Header min/max range only (NEVER copy opposite-bound from_seq into sectionFares!).
      final oppFareRows = await _db.rawQuery(
        '''
        SELECT fs.from_seq, fs.to_seq, fs.day_type, fs.fare_full_cents
        FROM fare_stage fs
        INNER JOIN route r ON r.route_uid = fs.route_uid
        WHERE r.route_code = ?
          AND fs.fare_full_cents IS NOT NULL
          AND fs.fare_full_cents > 0
          AND (
            r.operator = ?
            OR ? LIKE '%' || r.operator || '%'
            OR r.operator LIKE '%' || ? || '%'
          )
        ORDER BY fs.from_seq ASC, fs.fare_full_cents DESC;
        ''',
        [route.routeCode, route.operatorCode, route.operatorCode, route.operatorCode],
      );
      if (oppFareRows.isNotEmpty) {
        rawFareRows = oppFareRows;
        fareFromOppositeBound = true;
      }
    }

    final activeFareRows = pickBestDayRows(rawFareRows);
    for (final r in activeFareRows) {
      final c = (r['fare_full_cents'] as num?)?.toInt();
      if (c == null || c <= 0) continue;
      if (minFare == null || c < minFare) minFare = c;
      if (maxFare == null || c > maxFare) maxFare = c;
    }

    // Rail (MTR / AEL / LRT): derive min-max fare range from fare_matrix when fare_stage is absent (#7).
    final opUp = route.operatorCode.toUpperCase();
    if (minFare == null &&
        (opUp == 'MTR' || opUp == 'AEL' || opUp == 'LRT') &&
        stops.length >= 2) {
      try {
        final stopUids = stops.map((s) => s.stop.stopUid).toList(growable: false);
        final ph = List.filled(stopUids.length, '?').join(',');
        final fmRows = await _db.rawQuery(
          '''
          SELECT MIN(fare_full_cents) AS min_c, MAX(fare_full_cents) AS max_c
          FROM fare_matrix
          WHERE operator = ?
            AND from_stop_uid IN ($ph)
            AND to_stop_uid IN ($ph)
            AND fare_full_cents IS NOT NULL
            AND fare_full_cents > 0;
          ''',
          [route.operatorCode, ...stopUids, ...stopUids],
        );
        if (fmRows.isNotEmpty) {
          minFare = (fmRows.first['min_c'] as num?)?.toInt();
          maxFare = (fmRows.first['max_c'] as num?)?.toInt();
        }
      } catch (_) {
        // Optional fare_matrix table — degrade cleanly.
      }
    }

    var flRows = await _db.rawQuery(
      '''
      SELECT day_type, first_time, last_time
      FROM first_last
      WHERE route_uid = ?
      ORDER BY day_type;
      ''',
      [routeUid],
    );
    if (flRows.isEmpty) {
      // Item 6: retain first/last service time after direction toggle when a
      // sibling bound shares the route's operating-day metadata.
      flRows = await _db.rawQuery(
        '''
        SELECT fl.day_type, fl.first_time, fl.last_time
        FROM first_last fl
        INNER JOIN route r ON r.route_uid = fl.route_uid
        WHERE r.operator = ? AND r.route_code = ?
        ORDER BY fl.day_type;
        ''',
        [route.operatorCode, route.routeCode],
      );
    }
    final firstLast = flRows
        .map(
          (r) => FirstLastInfo(
            dayType: (r['day_type'] as String?) ?? '',
            firstTime: (r['first_time'] as String?) ?? '',
            lastTime: (r['last_time'] as String?) ?? '',
          ),
        )
        .toList();

    Future<List<Map<String, Object?>>> queryFrequencyForUid(String uid) async {
      try {
        return await _db.rawQuery(
          '''
          SELECT f.service_id, f.start_time, f.end_time, f.headway_sec,
                 sc.mon, sc.tue, sc.wed, sc.thu, sc.fri, sc.sat, sc.sun, sc.ph
          FROM frequency f
          LEFT JOIN service_calendar sc
            ON sc.route_uid = f.route_uid AND sc.service_id = f.service_id
          WHERE f.route_uid = ? AND f.headway_sec IS NOT NULL AND f.headway_sec > 0
          ORDER BY f.start_time ASC;
          ''',
          [uid],
        );
      } catch (_) {
        return await _db.rawQuery(
          '''
          SELECT service_id, start_time, end_time, headway_sec
          FROM frequency
          WHERE route_uid = ? AND headway_sec IS NOT NULL AND headway_sec > 0
          ORDER BY start_time ASC;
          ''',
          [uid],
        );
      }
    }

    var freqRows = await queryFrequencyForUid(routeUid);
    if (freqRows.isEmpty) {
      // Root-cause fix (Item 3): variant/short-working routes (e.g.
      // KMB+CTB:101:O:2 -> KMB+CTB:101:O:1) often have 0 direct frequency rows
      // while their canonical active sibling shares the route's headway bands.
      // Prefer same-bound canonical sibling (svc_type = '1' first), then any bound.
      final sibSameBound = await _db.rawQuery(
        '''
        SELECT DISTINCT r.route_uid
        FROM route r
        INNER JOIN frequency f ON f.route_uid = r.route_uid
        WHERE r.operator = ? AND r.route_code = ? AND UPPER(r.bound) = ?
          AND r.active = 1 AND f.headway_sec IS NOT NULL AND f.headway_sec > 0
        ORDER BY CASE WHEN r.svc_type = '1' THEN 0 ELSE 1 END, r.svc_type
        LIMIT 1;
        ''',
        [route.operatorCode, route.routeCode, route.bound.toUpperCase()],
      );
      String? fallbackUid =
          sibSameBound.isNotEmpty ? sibSameBound.first['route_uid'] as String? : null;
      if (fallbackUid == null) {
        final sibAnyBound = await _db.rawQuery(
          '''
          SELECT DISTINCT r.route_uid
          FROM route r
          INNER JOIN frequency f ON f.route_uid = r.route_uid
          WHERE r.operator = ? AND r.route_code = ?
            AND r.active = 1 AND f.headway_sec IS NOT NULL AND f.headway_sec > 0
          ORDER BY CASE WHEN r.svc_type = '1' THEN 0 ELSE 1 END, r.svc_type
          LIMIT 1;
          ''',
          [route.operatorCode, route.routeCode],
        );
        fallbackUid =
            sibAnyBound.isNotEmpty ? sibAnyBound.first['route_uid'] as String? : null;
      }
      if (fallbackUid != null && fallbackUid.isNotEmpty) {
        freqRows = await queryFrequencyForUid(fallbackUid);
      }
    }

    final frequencies = <FrequencyInfo>[];
    final seenFreqKeys = <String>{};
    for (final r in freqRows) {
      final serviceId = (r['service_id'] as String?) ?? '';
      final startTime = (r['start_time'] as String?) ?? '';
      final endTime = (r['end_time'] as String?) ?? '';
      final headwaySec = (r['headway_sec'] as num?)?.toInt() ?? 0;
      if (headwaySec <= 0 || startTime.isEmpty || endTime.isEmpty) continue;

      final mon = (r['mon'] as num?)?.toInt();
      final tue = (r['tue'] as num?)?.toInt();
      final wed = (r['wed'] as num?)?.toInt();
      final thu = (r['thu'] as num?)?.toInt();
      final fri = (r['fri'] as num?)?.toInt();
      final sat = (r['sat'] as num?)?.toInt();
      final sun = (r['sun'] as num?)?.toInt();
      final ph = (r['ph'] as num?)?.toInt();

      final dayTypes = <String>[];
      if (mon != null ||
          tue != null ||
          wed != null ||
          thu != null ||
          fri != null ||
          sat != null ||
          sun != null ||
          ph != null) {
        if ((mon ?? 0) == 1 ||
            (tue ?? 0) == 1 ||
            (wed ?? 0) == 1 ||
            (thu ?? 0) == 1 ||
            (fri ?? 0) == 1) {
          dayTypes.add('WEEKDAY');
        }
        if ((sat ?? 0) == 1) dayTypes.add('SAT');
        if ((sun ?? 0) == 1 || (ph ?? 0) == 1) dayTypes.add('SUN_PH');
      }
      if (dayTypes.isEmpty) {
        final sid = serviceId.toUpperCase();
        if (sid.contains('SUN') || sid.contains('HOL') || sid == '448') {
          dayTypes.add('SUN_PH');
        } else if (sid.contains('SAT') || sid == '288') {
          dayTypes.add('SAT');
        } else if (sid.contains('WK') || sid.contains('MF') || sid == '31') {
          dayTypes.add('WEEKDAY');
        } else {
          dayTypes.add('');
        }
      }
      for (final dt in dayTypes) {
        final key = '$dt|$startTime|$endTime|$headwaySec';
        if (!seenFreqKeys.add(key)) continue;
        frequencies.add(
          FrequencyInfo(
            serviceId: serviceId,
            startTime: startTime,
            endTime: endTime,
            headwaySec: headwaySec,
            dayType: dt,
          ),
        );
      }
    }

    // Build sectionFares strictly from active-day same-bound fare_stage rows (#2).
    // One-way stages (`to_seq >= maxSeq`) populate `sectionFares`; explicit short-span
    // two-way stages (`to_seq < maxSeq`) populate `twoWaySectionFares` so two-way
    // Octopus rebates never corrupt per-stop one-way boarding fares or dividers.
    final routeMaxSeq = stops.isEmpty ? 0 : stops.map((s) => s.seq).reduce(math.max);
    final seenFromOneWay = <int>{};
    final sectionFares = <SectionFareInfo>[];
    final twoWaySectionFares = <SectionFareInfo>[];
    if (!fareFromOppositeBound) {
      for (final r in activeFareRows) {
        final fromSeq = (r['from_seq'] as num?)?.toInt() ?? 0;
        if (fromSeq <= 0) continue;
        final toSeq = (r['to_seq'] as num?)?.toInt() ?? fromSeq;
        final info = SectionFareInfo(
          fromSeq: fromSeq,
          toSeq: toSeq,
          dayType: (r['day_type'] as String?) ?? activeDayType,
          fareFullCents: (r['fare_full_cents'] as num?)?.toInt() ?? 0,
        );
        final isOneWay = routeMaxSeq <= 0 || toSeq >= routeMaxSeq;
        if (isOneWay) {
          if (seenFromOneWay.add(fromSeq)) {
            sectionFares.add(info);
          }
        } else {
          twoWaySectionFares.add(info);
        }
      }
      // Fallback: if a route has ONLY non-terminus stages (e.g. partial fixture), keep them.
      if (sectionFares.isEmpty && twoWaySectionFares.isNotEmpty) {
        for (final info in twoWaySectionFares) {
          if (seenFromOneWay.add(info.fromSeq)) {
            sectionFares.add(info);
          }
        }
      }
    }

    final ferryVariants = <FerryVariantInfo>[];
    if (opUp == 'FERRY') {
      try {
        final tbl = await _db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='ferry_variant' LIMIT 1",
        );
        if (tbl.isNotEmpty) {
          final fvRows = await _db.rawQuery(
            '''
            SELECT variant_code, fare_class, day_type, fare_full_cents,
                   headway_min_sec, first_time, last_time
            FROM ferry_variant
            WHERE route_code = ? AND UPPER(bound) = ?
            ORDER BY variant_code, fare_class, day_type;
            ''',
            [route.routeCode, route.bound.toUpperCase()],
          );
          for (final r in fvRows) {
            ferryVariants.add(
              FerryVariantInfo(
                variantCode: (r['variant_code'] as String?) ?? '',
                fareClass: (r['fare_class'] as String?) ?? '',
                dayType: (r['day_type'] as String?) ?? '',
                fareFullCents: (r['fare_full_cents'] as num?)?.toInt(),
                headwayMinSec: (r['headway_min_sec'] as num?)?.toInt(),
                firstTime: r['first_time'] as String?,
                lastTime: r['last_time'] as String?,
              ),
            );
          }
          if (minFare == null && ferryVariants.isNotEmpty) {
            for (final fv in ferryVariants) {
              final c = fv.fareFullCents;
              if (c == null || c <= 0) continue;
              if (minFare == null || c < minFare) minFare = c;
              if (maxFare == null || c > maxFare) maxFare = c;
            }
          }
        }
      } catch (_) {
        // Optional table — degrade cleanly on older DBs.
      }
    }

    // Load optional fixed-clock departures from additive route_departure table (#4).
    final departures = <RouteDepartureInfo>[];
    try {
      final depTbl = await _db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='route_departure' LIMIT 1",
      );
      if (depTbl.isNotEmpty) {
        final depRows = await _db.rawQuery(
          '''
          SELECT day_type, dep_time, notes
          FROM route_departure
          WHERE route_uid = ?
          ORDER BY day_type, dep_time;
          ''',
          [routeUid],
        );
        for (final r in depRows) {
          final t = (r['dep_time'] as String?)?.trim() ?? '';
          if (t.isEmpty) continue;
          departures.add(
            RouteDepartureInfo(
              dayType: (r['day_type'] as String?) ?? 'ALL',
              depTime: t,
              notes: r['notes'] as String?,
            ),
          );
        }
      }
    } catch (_) {
      // Optional table — degrade cleanly on older DBs.
    }

    return RouteDetail(
      route: route,
      stops: stops,
      siblingDirections: siblings,
      minFareCents: minFare,
      maxFareCents: maxFare,
      firstLast: firstLast,
      frequencies: frequencies,
      sectionFares: sectionFares,
      twoWaySectionFares: twoWaySectionFares,
      ferryVariants: ferryVariants,
      departures: departures,
    );
  }

  /// Batch-loads displayable full fare / fare ranges (`minCents`, `maxCents`) for
  /// route search cards using active day-type `fare_stage` rows + `fare_matrix`
  /// fallback for rail + `ferry_variant` fallback for ferries (Issue #6).
  Future<Map<String, ({int minCents, int maxCents})>> getFareRangesForRoutes(
    Iterable<TransitRoute> routes,
  ) async {
    final routeList = routes.toList(growable: false);
    if (routeList.isEmpty) return const {};

    final activeDayType = resolveDayTypeForDate(DateTime.now());
    final dayPriority = switch (activeDayType) {
      'SUN_PH' => const ['SUN_PH', 'HOLIDAY', 'SUN', 'SAT_SUN', 'SAT_SUN_PH', 'ALL', 'DAILY', 'WEEKDAY'],
      'SAT' => const ['SAT', 'SATURDAY', 'SAT_SUN', 'SAT_SUN_PH', 'ALL', 'DAILY', 'WEEKDAY'],
      _ => const ['WEEKDAY', 'WK', 'MF', 'MON_FRI', 'ALL', 'DAILY', 'SAT', 'SUN_PH', 'HOLIDAY'],
    };
    int dayRank(String? dt) {
      final up = (dt ?? '').trim().toUpperCase();
      if (up.isEmpty) return dayPriority.indexOf('ALL');
      final idx = dayPriority.indexOf(up);
      return idx >= 0 ? idx : 99;
    }

    final uids = routeList.map((r) => r.routeUid).toSet().toList(growable: false);
    final byUid = <String, List<(int rank, int cents)>>{};
    const chunkSize = 200;
    for (var i = 0; i < uids.length; i += chunkSize) {
      final chunk = uids.sublist(i, math.min(i + chunkSize, uids.length));
      final ph = List.filled(chunk.length, '?').join(',');
      final rows = await _db.rawQuery(
        '''
        SELECT route_uid, day_type, fare_full_cents
        FROM fare_stage
        WHERE route_uid IN ($ph)
          AND fare_full_cents IS NOT NULL
          AND fare_full_cents > 0;
        ''',
        chunk,
      );
      for (final r in rows) {
        final uid = r['route_uid'] as String?;
        final cents = (r['fare_full_cents'] as num?)?.toInt();
        if (uid == null || cents == null || cents <= 0) continue;
        byUid.putIfAbsent(uid, () => []).add((dayRank(r['day_type'] as String?), cents));
      }
    }

    final result = <String, ({int minCents, int maxCents})>{};
    for (final entry in byUid.entries) {
      var bestRank = 999;
      for (final pair in entry.value) {
        if (pair.$1 < bestRank) bestRank = pair.$1;
      }
      int? minC;
      int? maxC;
      for (final pair in entry.value) {
        if (pair.$1 != bestRank) continue;
        if (minC == null || pair.$2 < minC) minC = pair.$2;
        if (maxC == null || pair.$2 > maxC) maxC = pair.$2;
      }
      if (minC != null && maxC != null) {
        result[entry.key] = (minCents: minC, maxCents: maxC);
      }
    }

    // Fallback for missing routes: ferry_variant for FERRY, fare_matrix for MTR/AEL/LRT.
    final missingFerry = routeList
        .where((r) => !result.containsKey(r.routeUid) && r.operatorCode.toUpperCase() == 'FERRY')
        .toList(growable: false);
    if (missingFerry.isNotEmpty) {
      try {
        final tbl = await _db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='ferry_variant' LIMIT 1",
        );
        if (tbl.isNotEmpty) {
          final codes = missingFerry.map((r) => r.routeCode).toSet().toList(growable: false);
          final ph = List.filled(codes.length, '?').join(',');
          final fvRows = await _db.rawQuery(
            '''
            SELECT route_code, MIN(fare_full_cents) AS min_c, MAX(fare_full_cents) AS max_c
            FROM ferry_variant
            WHERE route_code IN ($ph)
              AND fare_full_cents IS NOT NULL
              AND fare_full_cents > 0
            GROUP BY route_code;
            ''',
            codes,
          );
          final byCode = <String, ({int minCents, int maxCents})>{};
          for (final r in fvRows) {
            final c = r['route_code'] as String?;
            final mn = (r['min_c'] as num?)?.toInt();
            final mx = (r['max_c'] as num?)?.toInt();
            if (c != null && mn != null && mx != null && mn > 0) {
              byCode[c] = (minCents: mn, maxCents: mx);
            }
          }
          for (final route in missingFerry) {
            final hit = byCode[route.routeCode];
            if (hit != null) result[route.routeUid] = hit;
          }
        }
      } catch (_) {}
    }

    final missingRail = routeList
        .where((r) {
          final op = r.operatorCode.toUpperCase();
          return !result.containsKey(r.routeUid) &&
              (op == 'MTR' || op == 'AEL' || op == 'LRT');
        })
        .toList(growable: false);
    if (missingRail.isNotEmpty) {
      try {
        final ops = missingRail.map((r) => r.operatorCode).toSet().toList(growable: false);
        final ph = List.filled(ops.length, '?').join(',');
        final fmRows = await _db.rawQuery(
          '''
          SELECT operator, MIN(fare_full_cents) AS min_c, MAX(fare_full_cents) AS max_c
          FROM fare_matrix
          WHERE operator IN ($ph)
            AND fare_full_cents IS NOT NULL
            AND fare_full_cents > 0
          GROUP BY operator;
          ''',
          ops,
        );
        final byOp = <String, ({int minCents, int maxCents})>{};
        for (final r in fmRows) {
          final op = r['operator'] as String?;
          final mn = (r['min_c'] as num?)?.toInt();
          final mx = (r['max_c'] as num?)?.toInt();
          if (op != null && mn != null && mx != null && mn > 0) {
            byOp[op] = (minCents: mn, maxCents: mx);
          }
        }
        for (final route in missingRail) {
          final hit = byOp[route.operatorCode];
          if (hit != null) result[route.routeUid] = hit;
        }
      } catch (_) {}
    }

    return result;
  }

  static bool _isValidLatLon(double lat, double lon) {
    return lat.isFinite &&
        lon.isFinite &&
        lat >= -90.0 &&
        lat <= 90.0 &&
        lon >= -180.0 &&
        lon <= 180.0;
  }

  static String? _normalizeModeFilter(String? modeFilter) {
    if (modeFilter == null) return null;
    final norm = modeFilter.trim().toUpperCase();
    if (norm.isEmpty || norm == 'ALL') return null;
    return norm;
  }

  static double _wrapLon(double lon) {
    var v = lon;
    while (v < -180.0) {
      v += 360.0;
    }
    while (v > 180.0) {
      v -= 360.0;
    }
    return v;
  }

  /// Safety cap covering the full live HK dataset (~25k active poles) so dense
  /// urban queries never truncate alphabetically before clustering or sorting.
  static const int kMaxSpatialCandidateLimit = 30000;

  /// Returns true ONLY when the SQLite error specifically indicates the R-Tree
  /// virtual-table module is unavailable.
  static bool isMissingRtreeModuleError(Object error) {
    return error.toString().toLowerCase().contains('no such module: rtree');
  }

  /// Queries active physical stops (exact poles never merged) intersecting the
  /// geographic bounding box via `stop_rtree` + `stop_rowid_map` + `stop`.
  ///
  /// Antimeridian-safe: if [minLon] > [maxLon], splits across ±180°.
  /// Invalid coordinates (`NaN`/`Infinity`/out of range) return an empty list safely.
  /// Defaults to [kMaxSpatialCandidateLimit] (30,000) so clustering covers all
  /// modes/areas in view without alphabetical `stop_uid` truncation.
  Future<List<TransitStop>> findStopsInBounds({
    required double minLat,
    required double maxLat,
    required double minLon,
    required double maxLon,
    String? modeFilter,
    int limit = kMaxSpatialCandidateLimit,
  }) async {
    if (limit <= 0) return const [];
    if (!minLat.isFinite ||
        !maxLat.isFinite ||
        !minLon.isFinite ||
        !maxLon.isFinite) {
      return const [];
    }
    final latLo = math.max(-90.0, minLat);
    final latHi = math.min(90.0, maxLat);
    if (latLo > latHi) return const [];

    final normMode = _normalizeModeFilter(modeFilter);
    final modeClause = normMode != null
        ? '''
          AND (
            UPPER(s.mode) = ?
            OR (
              UPPER(s.mode) = 'MULTI'
              AND EXISTS (
                SELECT 1
                FROM route_stop rs
                JOIN route rt ON rt.route_uid = rs.route_uid
                WHERE rs.stop_uid = s.stop_uid
                  AND rt.active = 1
                  AND UPPER(rt.mode) = ?
              )
            )
          )
        '''
        : '';

    Future<List<Map<String, Object?>>> queryLonSpan(
      double loLon,
      double hiLon,
      int rowLimit,
    ) async {
      final centerLat = (latLo + latHi) * 0.5;
      final centerLon = (loLon + hiLon) * 0.5;
      final cosLat = math.cos(centerLat * math.pi / 180.0);
      final cosLatSq = cosLat * cosLat;
      final args = [
        latLo,
        latHi,
        loLon,
        hiLon,
        if (normMode != null) ...[normMode, normMode],
        centerLat,
        centerLat,
        centerLon,
        centerLon,
        cosLatSq,
        rowLimit,
      ];
      try {
        return await _db.rawQuery(
          '''
          SELECT s.stop_uid, s.operator, s.mode, s.stop_code,
                 s.name_zh, s.name_en, s.lat, s.lon, s.coord_source
          FROM stop_rtree r
          JOIN stop_rowid_map m ON m.rowid = r.id
          JOIN stop s ON s.stop_uid = m.stop_uid
          WHERE s.active = 1
            AND r.max_lat >= ?
            AND r.min_lat <= ?
            AND r.max_lon >= ?
            AND r.min_lon <= ?
            $modeClause
          ORDER BY ((s.lat - ?) * (s.lat - ?) + (s.lon - ?) * (s.lon - ?) * ?) ASC,
                   s.stop_uid ASC
          LIMIT ?;
          ''',
          args,
        );
      } catch (e) {
        if (!isMissingRtreeModuleError(e)) rethrow;
        return _db.rawQuery(
          '''
          SELECT s.stop_uid, s.operator, s.mode, s.stop_code,
                 s.name_zh, s.name_en, s.lat, s.lon, s.coord_source
          FROM stop s
          WHERE s.active = 1
            AND s.lat BETWEEN ? AND ?
            AND s.lon BETWEEN ? AND ?
            $modeClause
          ORDER BY ((s.lat - ?) * (s.lat - ?) + (s.lon - ?) * (s.lon - ?) * ?) ASC,
                   s.stop_uid ASC
          LIMIT ?;
          ''',
          args,
        );
      }
    }

    final List<Map<String, Object?>> rows;
    if (minLon <= maxLon) {
      rows = await queryLonSpan(
        math.max(-180.0, minLon),
        math.min(180.0, maxLon),
        limit,
      );
    } else {
      // Wraps across the antimeridian (±180°).
      final wrappedLo = _wrapLon(minLon);
      final wrappedHi = _wrapLon(maxLon);
      final eastRows = await queryLonSpan(wrappedLo, 180.0, limit);
      final westRows = await queryLonSpan(-180.0, wrappedHi, limit);
      rows = [...eastRows, ...westRows];
    }

    final byUid = <String, TransitStop>{};
    for (final row in rows) {
      final stop = TransitStop.fromRow(row);
      if (stop.stopUid.isEmpty || !_isValidLatLon(stop.lat, stop.lon)) continue;
      byUid[stop.stopUid] = stop;
    }
    final sorted = byUid.values.toList()
      ..sort((a, b) => a.stopUid.compareTo(b.stopUid));
    return sorted.take(limit).toList(growable: false);
  }

  /// Queries nearby active physical stops around ([lat], [lon]) within [radiusMeters]
  /// using `stop_rtree` + full-candidate exact Haversine filtering and deterministic
  /// distance sorting before applying [limit].
  ///
  /// Enriches returned poles with `stop_group`/`physical_stop_group` metadata and
  /// active serving routes when [includeRoutes] is true.
  Future<List<NearbyStopInfo>> findNearbyStops({
    required double lat,
    required double lon,
    double radiusMeters = 800.0,
    String? modeFilter,
    int limit = 80,
    bool includeRoutes = true,
    bool excludeTerminating = false,
  }) async {
    if (limit <= 0 || !radiusMeters.isFinite || radiusMeters <= 0) {
      return const [];
    }
    if (!_isValidLatLon(lat, lon)) return const [];

    final dLat = radiusMeters / 111320.0;
    final cosLat = math.cos(lat * math.pi / 180.0).abs().clamp(1e-6, 1.0);
    final dLon = radiusMeters / (111320.0 * cosLat);

    final minLat = math.max(-90.0, lat - dLat);
    final maxLat = math.min(90.0, lat + dLat);
    final double minLon;
    final double maxLon;
    if (dLon >= 180.0) {
      minLon = -180.0;
      maxLon = 180.0;
    } else {
      minLon = _wrapLon(lon - dLon);
      maxLon = _wrapLon(lon + dLon);
    }

    // Fetch all candidates in the radius box up to the full-dataset safety cap
    // so nearest late-sorting stop_uids (e.g. TRAM:/MTR:/Z_) are never truncated.
    final candidates = await findStopsInBounds(
      minLat: minLat,
      maxLat: maxLat,
      minLon: minLon,
      maxLon: maxLon,
      modeFilter: modeFilter,
      limit: kMaxSpatialCandidateLimit,
    );
    if (candidates.isEmpty) return const [];

    final within = <(TransitStop, double)>[];
    for (final s in candidates) {
      final d = haversineMeters(lat, lon, s.lat, s.lon);
      if (d <= radiusMeters) {
        within.add((s, d));
      }
    }
    if (within.isEmpty) return const [];
    within.sort((a, b) {
      final cmp = a.$2.compareTo(b.$2);
      if (cmp != 0) return cmp;
      return a.$1.stopUid.compareTo(b.$1.stopUid);
    });

    // Look up stop_group metadata before limiting so we deduplicate physical
    // poles into stop groups before applying [limit].
    final allUids = within.map((e) => e.$1.stopUid).toList(growable: false);
    final groups = await getStopGroupsForStops(allUids);

    String modeClassOf(TransitStop s) {
      final m = s.mode.trim().toUpperCase();
      final op = s.operatorCode.trim().toUpperCase();
      if (m == 'MTR' || m == 'AEL' || op == 'MTR' || op == 'AEL') return 'MTR';
      if (m == 'LRT' || op == 'LRT') return 'LRT';
      return m;
    }

    bool isMtrOrAel(TransitStop s) => modeClassOf(s) == 'MTR';
    bool isLrt(TransitStop s) => modeClassOf(s) == 'LRT';

    String groupKeyFor(TransitStop s) {
      final modeClass = modeClassOf(s);
      final gid = groups[s.stopUid]?.groupId.trim() ?? '';
      if (gid.isNotEmpty) {
        // Keep rail modes distinct from road poles even if linked in one group.
        return 'gid:$gid|$modeClass';
      }
      final rawName = s.nameZh.trim().isNotEmpty ? s.nameZh : s.nameEn;
      final normName = rawName.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');
      // ~50m spatial grid at HK latitude (~22.3°N):
      // 0.00045° lat ≈ 50.1m, 0.00050° lon ≈ 51.5m.
      final latBucket = (s.lat / 0.00045).floor();
      final lonBucket = (s.lon / 0.00050).floor();
      return 'grid:$modeClass|$normName|$latBucket:$lonBucket';
    }

    final groupedMap = <String, List<(TransitStop, double)>>{};
    for (final entry in within) {
      final key = groupKeyFor(entry.$1);
      groupedMap.putIfAbsent(key, () => []).add(entry);
    }

    final groupedList = groupedMap.values.toList(growable: false)
      ..sort((a, b) {
        final cmp = a.first.$2.compareTo(b.first.$2);
        if (cmp != 0) return cmp;
        return a.first.$1.stopUid.compareTo(b.first.$1.stopUid);
      });

    final selectedGroups = groupedList.take(limit).toList();
    final selectedKeys = <String>{
      for (final g in selectedGroups) g.first.$1.stopUid,
    };

    // Mode-diversity guarantee: always include nearest MTR/AEL and nearest LRT
    // station within radius even when outside the top-N groups.
    final noModeFilter = modeFilter == null || modeFilter.trim().isEmpty;
    if (noModeFilter) {
      for (final predicate in [isMtrOrAel, isLrt]) {
        for (final g in groupedList) {
          if (predicate(g.first.$1)) {
            if (selectedKeys.add(g.first.$1.stopUid)) {
              selectedGroups.add(g);
            }
            break;
          }
        }
      }
      selectedGroups.sort((a, b) {
        final cmp = a.first.$2.compareTo(b.first.$2);
        if (cmp != 0) return cmp;
        return a.first.$1.stopUid.compareTo(b.first.$1.stopUid);
      });
    }

    final allGroupStopUids = <String>{
      for (final g in selectedGroups)
        for (final entry in g) entry.$1.stopUid,
    }.toList(growable: false);
    final routesByStop = includeRoutes
        ? await getServingRoutesForStops(
            allGroupStopUids,
            excludeTerminating: excludeTerminating,
          )
        : const <String, List<TransitRoute>>{};

    final results = selectedGroups.map((g) {
      final aggregatedRoutes = <TransitRoute>[];
      final servingStopByRouteUid = <String, TransitStop>{};
      final seenRouteUids = <String>{};
      for (final (memberStop, _) in g) {
        final memberRoutes = routesByStop[memberStop.stopUid] ?? const [];
        for (final r in memberRoutes) {
          if (seenRouteUids.add(r.routeUid)) {
            aggregatedRoutes.add(r);
            servingStopByRouteUid[r.routeUid] = memberStop;
          }
        }
      }
      return NearbyStopInfo(
        stop: g.first.$1,
        distanceMeters: g.first.$2,
        group: groups[g.first.$1.stopUid],
        servingRoutes: aggregatedRoutes,
        groupStopUids: g.map((e) => e.$1.stopUid).toList(growable: false),
        servingStopByRouteUid: servingStopByRouteUid,
      );
    });
    final resultsList = results.toList(growable: false);
    if (includeRoutes && resultsList.any((info) => info.servingRoutes.isNotEmpty)) {
      return resultsList
          .where((info) {
            if (info.servingRoutes.isNotEmpty) return true;
            final m = info.stop.mode.trim().toUpperCase();
            return m == 'MTR' || m == 'AEL' || m == 'LRT';
          })
          .toList(growable: false);
    }
    return resultsList;
  }

  /// Resolves the nearest physical stop along each route in [routeUids] to
  /// `([refLat], [refLon])` (falling back to `seq == 1` when reference coords are null).
  /// Used by Route Search to fetch real live ETAs instead of hardcoded `'即時'` (#10).
  Future<Map<String, TransitStop>> findNearestStopForRoutes(
    List<String> routeUids, {
    double? refLat,
    double? refLon,
  }) async {
    final result = <String, TransitStop>{};
    if (routeUids.isEmpty) return result;
    final hasRef = refLat != null &&
        refLon != null &&
        _isValidLatLon(refLat, refLon);
    final unique = routeUids.toSet().toList(growable: false);
    const chunkSize = 80;
    for (var i = 0; i < unique.length; i += chunkSize) {
      final chunk = unique.sublist(i, math.min(i + chunkSize, unique.length));
      final ph = List.filled(chunk.length, '?').join(',');
      final rows = await _db.rawQuery(
        '''
        SELECT rs.route_uid, rs.seq,
               s.stop_uid, s.operator, s.mode, s.stop_code,
               s.name_zh, s.name_en, s.lat, s.lon, s.coord_source
        FROM route_stop rs
        JOIN stop s ON s.stop_uid = rs.stop_uid
        WHERE rs.route_uid IN ($ph)
          AND s.active = 1
        ORDER BY rs.route_uid, rs.seq ASC;
        ''',
        chunk,
      );
      final bestDist = <String, double>{};
      for (final r in rows) {
        final ruid = r['route_uid'] as String?;
        if (ruid == null) continue;
        final stop = TransitStop.fromRow(r);
        if (!hasRef) {
          result.putIfAbsent(ruid, () => stop);
          continue;
        }
        if (!_isValidLatLon(stop.lat, stop.lon)) {
          result.putIfAbsent(ruid, () => stop);
          continue;
        }
        final d = haversineMeters(refLat, refLon, stop.lat, stop.lon);
        final prev = bestDist[ruid];
        if (prev == null || d < prev) {
          bestDist[ruid] = d;
          result[ruid] = stop;
        }
      }
    }
    return result;
  }

  /// Queries offline Tier-A HK building/estate/landmark labels within viewport bounds
  /// (`building_label` + `building_label_rtree`, DDL v4) for high-zoom map overlays (#13 Option B).
  /// Returns `const []` safely on older DBs where the table is absent.
  Future<List<BuildingLabelInfo>> findBuildingLabelsInBounds({
    required double minLat,
    required double maxLat,
    required double minLon,
    required double maxLon,
    int minPriority = 1,
    int limit = 80,
  }) async {
    if (limit <= 0) return const [];
    if (!minLat.isFinite ||
        !maxLat.isFinite ||
        !minLon.isFinite ||
        !maxLon.isFinite) {
      return const [];
    }
    try {
      final tbl = await _db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'building_label' LIMIT 1",
      );
      if (tbl.isEmpty) return const [];
      List<Map<String, Object?>> rows;
      try {
        rows = await _db.rawQuery(
          '''
          SELECT b.id, b.name_zh, b.name_en, b.category, b.lat, b.lon, b.priority
          FROM building_label_rtree r
          JOIN building_label b ON b.id = r.id
          WHERE r.max_lat >= ? AND r.min_lat <= ?
            AND r.max_lon >= ? AND r.min_lon <= ?
            AND b.priority >= ?
          ORDER BY b.priority DESC, b.id ASC
          LIMIT ?;
          ''',
          [minLat, maxLat, minLon, maxLon, minPriority, limit],
        );
      } catch (e) {
        if (!isMissingRtreeModuleError(e)) rethrow;
        rows = await _db.rawQuery(
          '''
          SELECT id, name_zh, name_en, category, lat, lon, priority
          FROM building_label
          WHERE lat BETWEEN ? AND ?
            AND lon BETWEEN ? AND ?
            AND priority >= ?
          ORDER BY priority DESC, id ASC
          LIMIT ?;
          ''',
          [minLat, maxLat, minLon, maxLon, minPriority, limit],
        );
      }
      return [
        for (final r in rows)
          BuildingLabelInfo(
            id: (r['id'] as num?)?.toInt() ?? 0,
            nameZh: (r['name_zh'] as String?) ?? '',
            nameEn: (r['name_en'] as String?) ?? '',
            category: (r['category'] as String?) ?? 'building',
            lat: (r['lat'] as num?)?.toDouble() ?? 0.0,
            lon: (r['lon'] as num?)?.toDouble() ?? 0.0,
            priority: (r['priority'] as num?)?.toInt() ?? 1,
          ),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Looks up `stop_group` metadata for each `stop_uid` via `physical_stop_group`.
  Future<Map<String, StopGroupInfo>> getStopGroupsForStops(
    List<String> stopUids,
  ) async {
    final result = <String, StopGroupInfo>{};
    if (stopUids.isEmpty) return result;
    const chunkSize = 200;
    for (var i = 0; i < stopUids.length; i += chunkSize) {
      final chunk = stopUids.sublist(
        i,
        math.min(i + chunkSize, stopUids.length),
      );
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await _db.rawQuery(
        '''
        SELECT p.stop_uid, g.group_id, g.group_type, g.name_zh, g.name_en,
               g.disambiguator_zh, g.disambiguator_en, g.method
        FROM physical_stop_group p
        JOIN stop_group g ON g.group_id = p.group_id
        WHERE p.stop_uid IN ($placeholders)
        ORDER BY p.stop_uid, g.group_id;
        ''',
        chunk,
      );
      for (final row in rows) {
        final uid = row['stop_uid'] as String?;
        if (uid != null && !result.containsKey(uid)) {
          result[uid] = StopGroupInfo.fromRow(row);
        }
      }
    }
    return result;
  }

  /// Looks up active serving routes for each exact physical `stop_uid`.
  Future<Map<String, List<TransitRoute>>> getServingRoutesForStops(
    List<String> stopUids, {
    bool excludeTerminating = false,
  }) async {
    final result = <String, List<TransitRoute>>{};
    if (stopUids.isEmpty) return result;
    const chunkSize = 200;
    final terminatingClause = excludeTerminating
        ? '''
          AND (
            EXISTS (
              SELECT 1 FROM route_stop rs2
              WHERE rs2.route_uid = rs.route_uid AND rs2.seq > rs.seq
            )
            OR (r.orig_zh = r.dest_zh AND r.orig_zh != '')
            OR r.dest_zh LIKE '%循環%'
            OR UPPER(r.dest_en) LIKE '%CIRCULAR%'
          )
        '''
        : '';
    for (var i = 0; i < stopUids.length; i += chunkSize) {
      final chunk = stopUids.sublist(
        i,
        math.min(i + chunkSize, stopUids.length),
      );
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await _db.rawQuery(
        '''
        SELECT rs.stop_uid,
               r.route_uid, r.operator, r.mode, r.route_code, r.bound,
               r.svc_type, r.is_joint_op, r.orig_zh, r.orig_en,
               r.dest_zh, r.dest_en, r.gtfs_id, r.active, r.source_id
        FROM route_stop rs
        JOIN route r ON r.route_uid = rs.route_uid
        WHERE rs.stop_uid IN ($placeholders)
          AND r.active = 1
          $terminatingClause
        ORDER BY rs.stop_uid, r.mode, r.operator, r.route_code, r.bound, r.svc_type;
        ''',
        chunk,
      );
      final seenByStop = <String, Set<String>>{};
      for (final row in rows) {
        final uid = row['stop_uid'] as String?;
        if (uid == null) continue;
        final route = TransitRoute.fromRow(row);
        final seen = seenByStop.putIfAbsent(uid, () => <String>{});
        if (seen.add(route.routeUid)) {
          result.putIfAbsent(uid, () => []).add(route);
        }
      }
    }
    return result;
  }

  /// Loads `stop_group` + serving routes for a single physical pole.
  Future<NearbyStopInfo> getNearbyStopDetail(
    TransitStop stop, {
    double? refLat,
    double? refLon,
  }) async {
    final groups = await getStopGroupsForStops([stop.stopUid]);
    final routes = await getServingRoutesForStops([stop.stopUid]);
    final dist = (refLat != null &&
            refLon != null &&
            _isValidLatLon(refLat, refLon) &&
            _isValidLatLon(stop.lat, stop.lon))
        ? haversineMeters(refLat, refLon, stop.lat, stop.lon)
        : 0.0;
    return NearbyStopInfo(
      stop: stop,
      distanceMeters: dist,
      group: groups[stop.stopUid],
      servingRoutes: routes[stop.stopUid] ?? const [],
    );
  }

  /// Loads the [RouteStopEntry] and optional [FirstLastInfo] rows for opening
  /// Unified `RouteDetailScreen` context from a nearby pole's serving-route list.
  Future<(RouteStopEntry, List<FirstLastInfo>)?> getRouteStopEtaContext(
    String routeUid,
    String stopUid,
  ) async {
    final rows = await _db.rawQuery(
      '''
      SELECT rs.route_uid, rs.seq, rs.has_eta,
             s.stop_uid, s.operator AS stop_operator, s.mode AS stop_mode,
             s.stop_code, s.name_zh, s.name_en, s.lat, s.lon, s.coord_source
      FROM route_stop rs
      JOIN stop s ON s.stop_uid = rs.stop_uid
      WHERE rs.route_uid = ? AND rs.stop_uid = ?
      ORDER BY rs.seq ASC
      LIMIT 1;
      ''',
      [routeUid, stopUid],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final entry = RouteStopEntry(
      routeUid: routeUid,
      seq: (row['seq'] as int?) ?? 0,
      hasEta: (row['has_eta'] as int? ?? 0) == 1,
      stop: TransitStop.fromRow(row),
    );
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
        .toList(growable: false);
    return (entry, firstLast);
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

  /// Batch-loads `first_last` and `frequency` rows for [routeUids] using at most
  /// two chunked SQL queries (500 UIDs per chunk) so list screens can compute
  /// real service status without N+1 round trips.
  Future<
      Map<String,
          ({List<FirstLastInfo> firstLast, List<FrequencyInfo> frequencies})>>
      getScheduleSummariesForRoutes(Iterable<String> routeUids) async {
    final unique = <String>{
      for (final raw in routeUids)
        if (raw.trim().isNotEmpty) raw.trim(),
    }.toList(growable: false);
    if (unique.isEmpty) return const {};

    final flByUid = <String, List<FirstLastInfo>>{};
    final freqByUid = <String, List<FrequencyInfo>>{};
    final seenFreqByUid = <String, Set<String>>{};

    for (var offset = 0; offset < unique.length; offset += 500) {
      final end = (offset + 500 < unique.length) ? offset + 500 : unique.length;
      final chunk = unique.sublist(offset, end);
      final placeholders = List.filled(chunk.length, '?').join(',');

      final flRows = await _db.rawQuery(
        '''
        SELECT route_uid, day_type, first_time, last_time
        FROM first_last
        WHERE route_uid IN ($placeholders)
        ORDER BY route_uid, day_type;
        ''',
        chunk,
      );
      for (final r in flRows) {
        final uid = (r['route_uid'] as String?) ?? '';
        if (uid.isEmpty) continue;
        flByUid.putIfAbsent(uid, () => []).add(
              FirstLastInfo(
                dayType: (r['day_type'] as String?) ?? '',
                firstTime: (r['first_time'] as String?) ?? '',
                lastTime: (r['last_time'] as String?) ?? '',
              ),
            );
      }

      List<Map<String, Object?>> freqRows;
      try {
        freqRows = await _db.rawQuery(
          '''
          SELECT f.route_uid, f.service_id, f.start_time, f.end_time, f.headway_sec,
                 sc.mon, sc.tue, sc.wed, sc.thu, sc.fri, sc.sat, sc.sun, sc.ph
          FROM frequency f
          LEFT JOIN service_calendar sc
            ON sc.route_uid = f.route_uid AND sc.service_id = f.service_id
          WHERE f.route_uid IN ($placeholders)
            AND f.headway_sec IS NOT NULL AND f.headway_sec > 0
          ORDER BY f.route_uid, f.start_time ASC;
          ''',
          chunk,
        );
      } catch (_) {
        freqRows = await _db.rawQuery(
          '''
          SELECT route_uid, service_id, start_time, end_time, headway_sec
          FROM frequency
          WHERE route_uid IN ($placeholders)
            AND headway_sec IS NOT NULL AND headway_sec > 0
          ORDER BY route_uid, start_time ASC;
          ''',
          chunk,
        );
      }

      for (final r in freqRows) {
        final uid = (r['route_uid'] as String?) ?? '';
        final serviceId = (r['service_id'] as String?) ?? '';
        final startTime = (r['start_time'] as String?) ?? '';
        final endTime = (r['end_time'] as String?) ?? '';
        final headwaySec = (r['headway_sec'] as num?)?.toInt() ?? 0;
        if (uid.isEmpty ||
            headwaySec <= 0 ||
            startTime.isEmpty ||
            endTime.isEmpty) {
          continue;
        }
        final mon = (r['mon'] as num?)?.toInt();
        final tue = (r['tue'] as num?)?.toInt();
        final wed = (r['wed'] as num?)?.toInt();
        final thu = (r['thu'] as num?)?.toInt();
        final fri = (r['fri'] as num?)?.toInt();
        final sat = (r['sat'] as num?)?.toInt();
        final sun = (r['sun'] as num?)?.toInt();
        final ph = (r['ph'] as num?)?.toInt();

        final dayTypes = <String>[];
        if (mon != null ||
            tue != null ||
            wed != null ||
            thu != null ||
            fri != null ||
            sat != null ||
            sun != null ||
            ph != null) {
          if ((mon ?? 0) == 1 ||
              (tue ?? 0) == 1 ||
              (wed ?? 0) == 1 ||
              (thu ?? 0) == 1 ||
              (fri ?? 0) == 1) {
            dayTypes.add('WEEKDAY');
          }
          if ((sat ?? 0) == 1) dayTypes.add('SAT');
          if ((sun ?? 0) == 1 || (ph ?? 0) == 1) dayTypes.add('SUN_PH');
        }
        if (dayTypes.isEmpty) {
          final sid = serviceId.toUpperCase();
          if (sid.contains('SUN') || sid.contains('HOL') || sid == '448') {
            dayTypes.add('SUN_PH');
          } else if (sid.contains('SAT') || sid == '288') {
            dayTypes.add('SAT');
          } else if (sid.contains('WK') || sid.contains('MF') || sid == '31') {
            dayTypes.add('WEEKDAY');
          } else {
            dayTypes.add('');
          }
        }
        final seen = seenFreqByUid.putIfAbsent(uid, () => <String>{});
        final list = freqByUid.putIfAbsent(uid, () => []);
        for (final dt in dayTypes) {
          final key = '$dt|$startTime|$endTime|$headwaySec';
          if (!seen.add(key)) continue;
          list.add(
            FrequencyInfo(
              serviceId: serviceId,
              startTime: startTime,
              endTime: endTime,
              headwaySec: headwaySec,
              dayType: dt,
            ),
          );
        }
      }
    }

    return {
      for (final uid in unique)
        uid: (
          firstLast: flByUid[uid] ?? const <FirstLastInfo>[],
          frequencies: freqByUid[uid] ?? const <FrequencyInfo>[],
        ),
    };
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

/// Grouped search result representing one physical place/`stop_group` (T26-fix1).
class StopSearchGroup {
  const StopSearchGroup({
    required this.groupId,
    required this.representative,
    required this.poles,
    required this.modes,
    this.disambiguator = '',
  });

  final String groupId;
  final TransitStop representative;
  final List<TransitStop> poles;
  final List<String> modes;
  final String disambiguator;
}

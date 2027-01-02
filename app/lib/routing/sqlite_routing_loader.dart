// SQLite loader populating RoutingGraph from DDL v2/v3 HopHK Transit databases.
// Fail-closed BBI loader: missing (v2 LKG DB), stale, or malformed `bbi_rule` rows
// produce zero BBI rules and never crash routing.

import 'package:sqflite/sqflite.dart';

import 'bbi_engine.dart';
import 'routing_graph.dart';
import 'routing_models.dart';

Future<RoutingGraph> loadRoutingGraphFromDb(
  DatabaseExecutor db, {
  DateTime? nowUtc,
}) async {
  final evalNow = (nowUtc ?? DateTime.now()).toUtc();
  final stopRows = await db.rawQuery('''
    SELECT stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, coord_source
    FROM stop
  ''');
  final routeCols = await db.rawQuery('PRAGMA table_info(route)');
  final hasJourneyTime = routeCols.any((c) => c['name'] == 'journey_time_min');
  final routeRows = await db.rawQuery(
    hasJourneyTime
        ? '''
          SELECT route_uid, operator, mode, route_code, bound, svc_type, is_joint_op,
                 orig_zh, orig_en, dest_zh, dest_en, active, bbi_scheme_id, journey_time_min
          FROM route
        '''
        : '''
          SELECT route_uid, operator, mode, route_code, bound, svc_type, is_joint_op,
                 orig_zh, orig_en, dest_zh, dest_en, active, bbi_scheme_id
          FROM route
        ''',
  );
  final rsCols = await db.rawQuery('PRAGMA table_info(route_stop)');
  final hasSchedOffset = rsCols.any((c) => c['name'] == 'sched_offset_sec');
  final routeStopRows = await db.rawQuery(
    hasSchedOffset
        ? '''
          SELECT route_uid, seq, stop_uid, has_eta, sched_offset_sec
          FROM route_stop
          ORDER BY route_uid, seq
        '''
        : '''
          SELECT route_uid, seq, stop_uid, has_eta
          FROM route_stop
          ORDER BY route_uid, seq
        ''',
  );
  final groupRows = await db.rawQuery('''
    SELECT group_id, stop_uid
    FROM physical_stop_group
  ''');
  final fareStageRows = await db.rawQuery('''
    SELECT route_uid, from_seq, to_seq, day_type, fare_full_cents, fare_half_cents,
           concession_eligible, bbi_group
    FROM fare_stage
  ''');
  final fareMatrixRows = await db.rawQuery('''
    SELECT from_stop_uid, to_stop_uid, fare_type, cents, operator, route_uid
    FROM fare_matrix
  ''');
  final calRows = await db.rawQuery('''
    SELECT route_uid, service_id, mon, tue, wed, thu, fri, sat, sun, ph,
           start_date, end_date, special_tag
    FROM service_calendar
  ''');
  final calDateRows = await db.rawQuery('''
    SELECT service_id, date, exception_type
    FROM calendar_date
  ''');
  final freqRows = await db.rawQuery('''
    SELECT route_uid, service_id, start_time, end_time, headway_sec
    FROM frequency
  ''');
  final flRows = await db.rawQuery('''
    SELECT route_uid, day_type, first_time, last_time
    FROM first_last
  ''');

  // Optional DDL v3 BBI rules (absent on v2 LKG DBs; malformed/stale fail closed).
  final activeBbiRules = <BbiRule>[];
  try {
    final tblCheck = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'bbi_rule' LIMIT 1",
    );
    if (tblCheck.isNotEmpty) {
      final metaCheck = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'bbi_source_meta' LIMIT 1",
      );
      final List<Map<String, Object?>> bbiRows;
      if (metaCheck.isNotEmpty) {
        bbiRows = await db.rawQuery('''
          SELECT ('bbi:' || r.id) AS rule_id,
                 st.text AS scheme_id,
                 r.from_op, r.from_route, r.from_bound,
                 r.to_op, r.to_route, r.to_bound,
                 r.interchange_stop_uid, r.interchange_group_id, r.interchange_name, r.match_method,
                 r.window_min, r.discount_type, r.amount_cents, r.discount_order,
                 r.adult_octopus_only, r.max_successive,
                 m.source_id, m.confidence, m.source_url, m.rev_id,
                 rt.text AS raw_discount_text,
                 m.fetched_at, r.effective_from, r.effective_to, m.recheck_after
          FROM bbi_rule r
          JOIN bbi_source_meta m ON m.meta_id = r.meta_id
          JOIN bbi_text rt ON rt.text_id = r.raw_text_id
          LEFT JOIN bbi_text st ON st.text_id = r.scheme_text_id
        ''');
      } else {
        bbiRows = await db.rawQuery('''
          SELECT rule_id, scheme_id, from_op, from_route, from_bound,
                 to_op, to_route, to_bound,
                 interchange_stop_uid, interchange_group_id, interchange_name, match_method,
                 window_min, discount_type, amount_cents, discount_order,
                 adult_octopus_only, max_successive,
                 source_id, confidence, source_url, rev_id, raw_discount_text,
                 fetched_at, effective_from, effective_to, recheck_after
          FROM bbi_rule
        ''');
      }
      for (final row in bbiRows) {
        final parsed = BbiRule.tryFromDbRow(row);
        if (parsed != null && isBbiRuleActive(parsed, nowUtc: evalNow)) {
          activeBbiRules.add(parsed);
        }
      }
    }
  } catch (_) {
    // Fail-closed: corrupt/unexpected bbi_rule table disables BBI only, never routing.
    activeBbiRules.clear();
  }

  // Optional DDL v3 ferry_variant supplement (absent on v2 LKG DBs; fails closed).
  final ferryVariants = <RoutingFerryVariant>[];
  try {
    final fvTblCheck = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'ferry_variant' LIMIT 1",
    );
    if (fvTblCheck.isNotEmpty) {
      final fvRows = await db.rawQuery('''
        SELECT route_code, bound, from_stop_code, to_stop_code,
               variant_code, fare_class, day_type,
               fare_full_cents, fare_half_cents, concession_eligible,
               duration_min_sec, duration_max_sec, headway_min_sec,
               first_time, last_time, notes
        FROM ferry_variant
      ''');
      for (final r in fvRows) {
        final rc = (r['route_code'] as String?)?.trim() ?? '';
        final b = (r['bound'] as String?)?.trim() ?? '';
        final fsc = (r['from_stop_code'] as String?)?.trim() ?? '';
        final tsc = (r['to_stop_code'] as String?)?.trim() ?? '';
        final vc = (r['variant_code'] as String?)?.trim() ?? '';
        final fc = (r['fare_class'] as String?)?.trim() ?? '';
        final dt = (r['day_type'] as String?)?.trim() ?? '';
        final full = (r['fare_full_cents'] as num?)?.toInt();
        if (rc.isEmpty || b.isEmpty || fsc.isEmpty || tsc.isEmpty || full == null) {
          continue;
        }
        ferryVariants.add(RoutingFerryVariant(
          routeCode: rc,
          bound: b,
          fromStopCode: fsc,
          toStopCode: tsc,
          variantCode: vc,
          fareClass: fc,
          dayType: dt,
          fareFullCents: full,
          fareHalfCents: (r['fare_half_cents'] as num?)?.toInt(),
          concessionEligible: r['concession_eligible'] == null
              ? null
              : (r['concession_eligible'] as num).toInt() == 1,
          durationMinSec: (r['duration_min_sec'] as num?)?.toInt(),
          durationMaxSec: (r['duration_max_sec'] as num?)?.toInt(),
          headwayMinSec: (r['headway_min_sec'] as num?)?.toInt(),
          firstTime: r['first_time'] as String?,
          lastTime: r['last_time'] as String?,
          notes: r['notes'] as String?,
        ));
      }
    }
  } catch (_) {
    ferryVariants.clear();
  }

  final maxSeqByRoute = <String, int>{};
  for (final r in routeStopRows) {
    final uid = (r['route_uid'] as String?) ?? '';
    final seq = (r['seq'] as int?) ?? 0;
    final prev = maxSeqByRoute[uid];
    if (prev == null || seq > prev) {
      maxSeqByRoute[uid] = seq;
    }
  }

  return RoutingGraph(
    stops: stopRows
        .map((r) => RoutingStop(
              stopUid: (r['stop_uid'] as String?) ?? '',
              operatorCode: (r['operator'] as String?) ?? '',
              mode: (r['mode'] as String?) ?? '',
              stopCode: (r['stop_code'] as String?) ?? '',
              nameZh: (r['name_zh'] as String?) ?? '',
              nameEn: (r['name_en'] as String?) ?? '',
              lat: (r['lat'] as num?)?.toDouble() ?? double.nan,
              lon: (r['lon'] as num?)?.toDouble() ?? double.nan,
              active: (r['active'] as int? ?? 1) == 1,
              coordSource: r['coord_source'] as String?,
            ))
        .toList(growable: false),
    routes: routeRows
        .map((r) => RoutingRoute(
              routeUid: (r['route_uid'] as String?) ?? '',
              operatorCode: (r['operator'] as String?) ?? '',
              mode: (r['mode'] as String?) ?? '',
              routeCode: (r['route_code'] as String?) ?? '',
              bound: (r['bound'] as String?) ?? 'O',
              svcType: (r['svc_type'] as String?) ?? '1',
              isJointOp: (r['is_joint_op'] as int? ?? 0) == 1,
              origZh: (r['orig_zh'] as String?) ?? '',
              origEn: (r['orig_en'] as String?) ?? '',
              destZh: (r['dest_zh'] as String?) ?? '',
              destEn: (r['dest_en'] as String?) ?? '',
              active: (r['active'] as int? ?? 1) == 1,
              bbiSchemeId: r['bbi_scheme_id'] as String?,
              journeyTimeMin: hasJourneyTime
                  ? (r['journey_time_min'] as num?)?.toInt()
                  : null,
            ))
        .toList(growable: false),
    routeStops: routeStopRows
        .map((r) => RoutingRouteStop(
              routeUid: (r['route_uid'] as String?) ?? '',
              seq: (r['seq'] as int?) ?? 0,
              stopUid: (r['stop_uid'] as String?) ?? '',
              hasEta: (r['has_eta'] as int? ?? 0) == 1,
              schedOffsetSec: hasSchedOffset
                  ? (r['sched_offset_sec'] as num?)?.toInt()
                  : null,
            ))
        .toList(growable: false),
    stopGroupMembers: groupRows
        .map((r) => RoutingStopGroupMember(
              groupId: (r['group_id'] as String?) ?? '',
              stopUid: (r['stop_uid'] as String?) ?? '',
            ))
        .toList(growable: false),
    fareStages: fareStageRows
        .map((r) {
          final uid = (r['route_uid'] as String?) ?? '';
          final toSeq = (r['to_seq'] as int?) ?? 0;
          final routeMax = maxSeqByRoute[uid];
          final isTwoWay = routeMax != null && toSeq > 0 && toSeq < routeMax;
          return RoutingFareStage(
            routeUid: uid,
            fromSeq: (r['from_seq'] as int?) ?? 0,
            toSeq: toSeq,
            dayType: (r['day_type'] as String?) ?? 'ALL',
            fareFullCents: r['fare_full_cents'] as int?,
            fareHalfCents: r['fare_half_cents'] as int?,
            concessionEligible: r['concession_eligible'] == null
                ? null
                : (r['concession_eligible'] as int) == 1,
            bbiGroup: r['bbi_group'] as String?,
            isTwoWaySection: isTwoWay,
          );
        })
        .toList(growable: false),
    fareMatrix: fareMatrixRows
        .map((r) => RoutingFareMatrixEntry(
              fromStopUid: (r['from_stop_uid'] as String?) ?? '',
              toStopUid: (r['to_stop_uid'] as String?) ?? '',
              fareType: (r['fare_type'] as String?) ?? '',
              cents: (r['cents'] as int?) ?? 0,
              operatorCode: r['operator'] as String?,
              routeUid: r['route_uid'] as String?,
            ))
        .toList(growable: false),
    calendars: calRows
        .map((r) => RoutingServiceCalendar(
              routeUid: (r['route_uid'] as String?) ?? '',
              serviceId: (r['service_id'] as String?) ?? '',
              mon: (r['mon'] as int? ?? 0) == 1,
              tue: (r['tue'] as int? ?? 0) == 1,
              wed: (r['wed'] as int? ?? 0) == 1,
              thu: (r['thu'] as int? ?? 0) == 1,
              fri: (r['fri'] as int? ?? 0) == 1,
              sat: (r['sat'] as int? ?? 0) == 1,
              sun: (r['sun'] as int? ?? 0) == 1,
              ph: (r['ph'] as int? ?? 0) == 1,
              startDate: (r['start_date'] as String?) ?? '',
              endDate: (r['end_date'] as String?) ?? '',
              specialTag: r['special_tag'] as String?,
            ))
        .toList(growable: false),
    calendarDates: calDateRows
        .map((r) => RoutingCalendarDate(
              serviceId: (r['service_id'] as String?) ?? '',
              date: (r['date'] as String?) ?? '',
              exceptionType: (r['exception_type'] as int?) ?? 0,
            ))
        .toList(growable: false),
    frequencies: freqRows
        .map((r) => RoutingFrequency(
              routeUid: (r['route_uid'] as String?) ?? '',
              serviceId: (r['service_id'] as String?) ?? '',
              startTime: (r['start_time'] as String?) ?? '',
              endTime: (r['end_time'] as String?) ?? '',
              headwaySec: (r['headway_sec'] as int?) ?? 0,
            ))
        .toList(growable: false),
    firstLast: flRows
        .map((r) => RoutingFirstLast(
              routeUid: (r['route_uid'] as String?) ?? '',
              dayType: (r['day_type'] as String?) ?? 'ALL',
              firstTime: (r['first_time'] as String?) ?? '',
              lastTime: (r['last_time'] as String?) ?? '',
            ))
        .toList(growable: false),
    bbiRules: activeBbiRules,
    ferryVariants: ferryVariants,
  );
}

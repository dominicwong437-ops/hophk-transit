// SQLite loader populating RoutingGraph from DDL v2 seed or live HopHK Transit databases.

import 'package:sqflite/sqflite.dart';

import 'routing_graph.dart';
import 'routing_models.dart';

Future<RoutingGraph> loadRoutingGraphFromDb(DatabaseExecutor db) async {
  final stopRows = await db.rawQuery('''
    SELECT stop_uid, operator, mode, stop_code, name_zh, name_en, lat, lon, active, coord_source
    FROM stop
  ''');
  final routeRows = await db.rawQuery('''
    SELECT route_uid, operator, mode, route_code, bound, svc_type, is_joint_op,
           orig_zh, orig_en, dest_zh, dest_en, active, bbi_scheme_id
    FROM route
  ''');
  final routeStopRows = await db.rawQuery('''
    SELECT route_uid, seq, stop_uid, has_eta
    FROM route_stop
    ORDER BY route_uid, seq
  ''');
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
            ))
        .toList(growable: false),
    routeStops: routeStopRows
        .map((r) => RoutingRouteStop(
              routeUid: (r['route_uid'] as String?) ?? '',
              seq: (r['seq'] as int?) ?? 0,
              stopUid: (r['stop_uid'] as String?) ?? '',
              hasEta: (r['has_eta'] as int? ?? 0) == 1,
            ))
        .toList(growable: false),
    stopGroupMembers: groupRows
        .map((r) => RoutingStopGroupMember(
              groupId: (r['group_id'] as String?) ?? '',
              stopUid: (r['stop_uid'] as String?) ?? '',
            ))
        .toList(growable: false),
    fareStages: fareStageRows
        .map((r) => RoutingFareStage(
              routeUid: (r['route_uid'] as String?) ?? '',
              fromSeq: (r['from_seq'] as int?) ?? 0,
              toSeq: (r['to_seq'] as int?) ?? 0,
              dayType: (r['day_type'] as String?) ?? 'ALL',
              fareFullCents: r['fare_full_cents'] as int?,
              fareHalfCents: r['fare_half_cents'] as int?,
              concessionEligible: r['concession_eligible'] == null
                  ? null
                  : (r['concession_eligible'] as int) == 1,
              bbiGroup: r['bbi_group'] as String?,
            ))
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
  );
}

// BATCH-0: opt-in live-DB probe harness for JourneyRouter (measurement only).
//
//   flutter test test/tools/live_db_probe_test.dart \
//     --dart-define=LIVE_DB=/tmp/hophk_live.db [--dart-define=ENFORCE_GATE=true]
//
// Without LIVE_DB the test prints `LIVE_DB_PROBE: SKIPPED` and passes.
// Coordinates are ALWAYS resolved from the live DB `stop` table (never hardcoded).

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hophk_transit/routing/routing.dart';
import 'package:hophk_transit/routing/sqlite_routing_loader.dart';
import 'package:hophk_transit/routing/walk_penalty.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const dbPath = String.fromEnvironment('LIVE_DB');
const enforceGate = bool.fromEnvironment('ENFORCE_GATE');

class ProbeOd {
  const ProbeOd(this.id, this.bucket, this.originName, this.destName, {this.lateNight = false});
  final String id;
  final String bucket;
  final String originName;
  final String destName;
  final bool lateNight;
}

// Weekday 2027-01-06 08:30 HKT; late_night = 2027-01-07 01:30 HKT.
final DateTime _dayDeparture = DateTime(2027, 1, 6, 8, 30);
final DateTime _nightDeparture = DateTime(2027, 1, 7, 1, 30);

const List<ProbeOd> probeOds = [
  // CSV-named cases. (#24 OD derived from 48X/48P termini in the DB; #27 destination not
  // given by the CSV and 廣昌閣 has no stop row -> expected `unresolved`.)
  ProbeOd('csv01_tuenmun_nkc', 'csv', '屯門站', '北葵涌街市'),
  ProbeOd('csv10_sheungheng_cuhk', 'csv', '尚珩', '香港中文大學'),
  ProbeOd('csv24_48x_48p_termini', 'csv', '禾輋', '火炭駿洋邨'),
  ProbeOd('csv26_taihing_tsuenkingGarden', 'csv', '大興商場', '荃景花園'),
  ProbeOd('csv27_kwongcheong', 'csv', '廣昌閣', '荃灣'),
  ProbeOd('csv31_discoverypark_tsuenkingGarden', 'csv', '愉景新城', '荃景花園'),
  ProbeOd('csv32_short_walk', 'csv', '荃景花園', '愉景新城'),
  // short_walk
  ProbeOd('sw1', 'short_walk', '中環', '上環'),
  ProbeOd('sw2', 'short_walk', '佐敦', '油麻地'),
  ProbeOd('sw3', 'short_walk', '旺角', '旺角東'),
  ProbeOd('sw4', 'short_walk', '銅鑼灣', '天后'),
  // cross_harbour
  ProbeOd('ch1', 'cross_harbour', '尖沙咀', '中環'),
  ProbeOd('ch2', 'cross_harbour', '旺角', '銅鑼灣'),
  ProbeOd('ch3', 'cross_harbour', '沙田', '灣仔'),
  ProbeOd('ch4', 'cross_harbour', '觀塘', '北角'),
  // nt_kowloon
  ProbeOd('nk1', 'nt_kowloon', '屯門', '荃灣'),
  ProbeOd('nk2', 'nt_kowloon', '元朗', '沙田'),
  ProbeOd('nk3', 'nt_kowloon', '大埔墟', '上水'),
  ProbeOd('nk4', 'nt_kowloon', '將軍澳', '旺角'),
  // hk_island
  ProbeOd('hi1', 'hk_island', '堅尼地城', '柴灣'),
  ProbeOd('hi2', 'hk_island', '香港大學', '銅鑼灣'),
  ProbeOd('hi3', 'hk_island', '筲箕灣', '中環'),
  ProbeOd('hi4', 'hk_island', '黃竹坑', '北角'),
  // mtr_only
  ProbeOd('mo1', 'mtr_only', '荃灣', '中環'),
  ProbeOd('mo2', 'mtr_only', '沙田', '九龍塘'),
  ProbeOd('mo3', 'mtr_only', '將軍澳', '觀塘'),
  ProbeOd('mo4', 'mtr_only', '東涌', '香港'),
  // ferry
  ProbeOd('fe1', 'ferry', '坪洲渡輪碼頭', '中環四號碼頭'),
  ProbeOd('fe2', 'ferry', '梅窩渡輪碼頭', '中環六號碼頭'),
  ProbeOd('fe3', 'ferry', '長洲渡輪碼頭', '中環五號碼頭'),
  ProbeOd('fe4', 'ferry', '梳士巴利道天星渡輪碼頭', '灣仔渡輪碼頭'),
  // late_night (01:30)
  ProbeOd('ln1', 'late_night', '旺角', '尖沙咀', lateNight: true),
  ProbeOd('ln2', 'late_night', '銅鑼灣', '中環', lateNight: true),
  ProbeOd('ln3', 'late_night', '沙田', '九龍塘', lateNight: true),
  ProbeOd('ln4', 'late_night', '荃灣', '深水埗', lateNight: true),
  // airport
  ProbeOd('ap1', 'airport', '機場', '中環'),
  ProbeOd('ap2', 'airport', '機場', '尖沙咀'),
  ProbeOd('ap3', 'airport', '屯門', '機場'),
  ProbeOd('ap4', 'airport', '博覽館', '九龍'),
  // circular (LRT loops / circular corridors)
  ProbeOd('ci1', 'circular', '屯門', '天水圍'),
  ProbeOd('ci2', 'circular', '元朗', '朗屏'),
  ProbeOd('ci3', 'circular', '調景嶺', '寶琳'),
  ProbeOd('ci4', 'circular', '大埔墟', '太和'),
];

class _Resolved {
  _Resolved(this.name, this.lat, this.lon);
  final String name;
  final double lat;
  final double lon;
}

/// Resolve a place name to a centroid using ONLY the live DB `stop` table.
/// Exact `name_zh` match (non-TD_GTFS first) beats substring match; matches within
/// 800 m of the first hit are averaged.
Future<_Resolved?> _resolve(Database db, String name) async {
  for (final sql in [
    "SELECT lat, lon FROM stop WHERE active=1 AND name_zh = ? ORDER BY (operator='TD_GTFS'), stop_uid LIMIT 40",
    "SELECT lat, lon FROM stop WHERE active=1 AND name_zh LIKE ? ORDER BY (operator='TD_GTFS'), stop_uid LIMIT 40",
  ]) {
    final rows = await db.rawQuery(sql, [sql.contains('LIKE') ? '%$name%' : name]);
    if (rows.isEmpty) continue;
    final f = rows.first;
    final lat0 = (f['lat'] as num).toDouble();
    final lon0 = (f['lon'] as num).toDouble();
    var sLat = 0.0, sLon = 0.0, n = 0;
    for (final r in rows) {
      final la = (r['lat'] as num).toDouble();
      final lo = (r['lon'] as num).toDouble();
      if (haversineMeters(lat0, lon0, la, lo) <= 800) {
        sLat += la;
        sLon += lo;
        n++;
      }
    }
    return _Resolved(name, sLat / n, sLon / n);
  }
  return null;
}

double _pct(List<double> sorted, double p) =>
    sorted[((sorted.length * p).ceil() - 1).clamp(0, sorted.length - 1)];

List<Map<String, Object?>> _violations(
  JourneyItinerary it,
  int idx, {
  bool Function(String routeUid)? isCircular,
}) {
  final out = <Map<String, Object?>>[];
  void add(String rule, String detail) => out.add({'rule': rule, 'itinIdx': idx, 'detail': detail});

  // V1 total duration == sum of leg durations (walk + wait + ride)
  var sum = 0;
  for (final l in it.legs) {
    if (l is TransitLeg) {
      sum += l.waitSec + l.inVehicleSec;
    } else {
      sum += l.durationSec;
    }
  }
  if ((sum - it.totalTimeSec).abs() > 60) add('V1', 'total=${it.totalTimeSec} legsSum=$sum');

  // V2 sum leg fare == total fare (only when all transit fares known)
  final tl = it.transitLegs;
  if (it.totalFareCents != null && tl.every((l) => l.fareKnown && l.fareCents != null)) {
    final s = tl.fold<int>(0, (a, l) => a + l.fareCents!);
    if (s != it.totalFareCents) add('V2', 'total=${it.totalFareCents} legSum=$s');
  }

  // V3 BBI saving == undiscounted - final (only when adult fares are known on all legs)
  if (it.totalFareCents != null && tl.isNotEmpty && tl.every((l) => l.adultFareCents != null && l.fareCents != null)) {
    final und = tl.fold<int>(0, (a, l) => a + l.adultFareCents!);
    final fin = tl.fold<int>(0, (a, l) => a + l.fareCents!);
    if (it.totalBbiSavedCents != 0 && und - fin != it.totalBbiSavedCents && !tl.any((l) => l.concessionApplied)) {
      add('V3', 'undiscounted-final=${und - fin} bbiSaved=${it.totalBbiSavedCents}');
    }
  }

  // V4 board seq < alight seq (circular routes are allowed to wrap)
  for (final l in tl) {
    if (l.fromSeq >= l.toSeq && !(isCircular?.call(l.routeUid) ?? false)) {
      add('V4', '${l.routeCode} ${l.fromSeq}>=${l.toSeq}');
    }
  }

  // V5 continuity: next leg starts where previous ended (same stop id, or via a walk leg)
  String? prevEnd;
  for (final l in it.legs) {
    String? start, end;
    if (l is TransitLeg) {
      start = l.fromStopUid;
      end = l.toStopUid;
    } else if (l is WalkLeg) {
      start = l.fromId;
      end = l.toId;
    }
    if (prevEnd != null && start != null && start != prevEnd) {
      add('V5', 'gap $prevEnd -> $start');
    }
    prevEnd = end;
  }
  return out;
}

Map<String, Object?> _legJson(JourneyLeg l) {
  if (l is TransitLeg) {
    return {
      'mode': l.mode,
      'operator': l.operatorCode,
      'routeCode': l.routeCode,
      'bound': l.bound,
      'board': l.fromStopName,
      'alight': l.toStopName,
      'durationSec': l.durationSec,
    };
  }
  final w = l as WalkLeg;
  return {'mode': 'WALK', 'board': w.fromLabel, 'alight': w.toLabel, 'durationSec': w.durationSec};
}

void main() {
  test('live DB probe', () async {
    if (dbPath.isEmpty) {
      // ignore: avoid_print
      print('LIVE_DB_PROBE: SKIPPED (no LIVE_DB)');
      return;
    }
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(dbPath, options: OpenDatabaseOptions(readOnly: true));
    final lines = <String>[];
    try {
      final dataVersionRows = await db.rawQuery("SELECT MAX(build_id) AS v FROM build_meta");
      final dataVersion = dataVersionRows.first['v']?.toString() ?? 'unknown';
      final graph = await loadRoutingGraphFromDb(db);
      final router = JourneyRouter(
        graph,
        walkPenalties: await loadWalkPenaltiesSafely(db),
        stopElevations: await loadStopElevationsSafely(db),
      );
      const cfg = RoutingConfig();

      final allMedians = <double>[];
      var unresolved = 0, totalViol = 0, dupSeq = 0, shortWalkTransfer = 0;

      for (final od in probeOds) {
        final o = await _resolve(db, od.originName);
        final d = await _resolve(db, od.destName);
        if (o == null || d == null) {
          unresolved++;
          lines.add(jsonEncode({
            'id': od.id,
            'bucket': od.bucket,
            'error': 'unresolved',
            'missing': [if (o == null) od.originName, if (d == null) od.destName],
          }));
          continue;
        }
        final q = RoutingQuery(
          origin: VenueAnchor.centroid(id: 'probe:o:${od.id}', nameEn: od.originName, nameZh: od.originName, lat: o.lat, lon: o.lon),
          destination: VenueAnchor.centroid(id: 'probe:d:${od.id}', nameEn: od.destName, nameZh: od.destName, lat: d.lat, lon: d.lon),
          departureTime: od.lateNight ? _nightDeparture : _dayDeparture,
        );
        RoutingResult res = router.plan(q);
        for (var i = 0; i < 2; i++) {
          res = router.plan(q); // 3 discarded warm-ups in total
        }
        final ms = <double>[];
        for (var i = 0; i < 15; i++) {
          final sw = Stopwatch()..start();
          res = router.plan(q);
          sw.stop();
          ms.add(sw.elapsedMicroseconds / 1000.0);
        }
        ms.sort();
        final median = ms[7];
        allMedians.add(median);

        final viol = <Map<String, Object?>>[];
        for (var i = 0; i < res.itineraries.length; i++) {
          viol.addAll(
            _violations(
              res.itineraries[i],
              i,
              isCircular: (uid) => graph.circularRoutes.contains(uid),
            ),
          );
        }
        totalViol += viol.length;

        final seen = <String>{};
        for (final it in res.itineraries) {
          final key = it.transitLegs
              .map((l) =>
                  '${l.operatorCode}|${l.routeCode}|${l.bound}${l.ferryVariantCode != null && l.ferryVariantCode!.isNotEmpty ? '#${l.ferryVariantCode!.toUpperCase()}' : ''}')
              .join('>');
          if (!seen.add(key)) dupSeq++;
        }

        final straight = haversineMeters(o.lat, o.lon, d.lat, d.lon);
        final directWalkSec = straight * cfg.urbanDetourFactor / cfg.walkSpeedMps;
        if (directWalkSec <= 600 && res.itineraries.any((it) => it.transitLegs.length >= 2)) {
          shortWalkTransfer++;
        }

        lines.add(jsonEncode({
          'id': od.id,
          'bucket': od.bucket,
          'medianMs': double.parse(median.toStringAsFixed(2)),
          'p95Ms': double.parse(_pct(ms, 0.95).toStringAsFixed(2)),
          'resultCount': res.itineraries.length,
          'isTruncated': res.isTruncated,
          'directWalkSec': directWalkSec.round(),
          'invariantViolations': viol,
          'topN': [
            for (final it in res.itineraries.take(5))
              {
                'totalTimeSec': it.totalTimeSec,
                'waitSec': it.transitLegs.fold<int>(0, (a, l) => a + l.waitSec),
                'rideSec': it.transitLegs.fold<int>(0, (a, l) => a + l.inVehicleSec),
                'walkSec': it.totalWalkSec,
                'fareCents': it.totalFareCents,
                'bbiSavingCents': it.totalBbiSavedCents,
                'legs': [for (final l in it.legs) _legJson(l)],
              },
          ],
        }));
      }

      allMedians.sort();
      final overall = allMedians.isEmpty ? 0.0 : allMedians[allMedians.length ~/ 2];
      final worst = allMedians.isEmpty ? 0.0 : allMedians.last;
      lines.add(jsonEncode({
        'summary': true,
        'dataVersion': dataVersion,
        'odCount': probeOds.length,
        'unresolved': unresolved,
        'overallMedianMs': double.parse(overall.toStringAsFixed(2)),
        'worstMedianMs': double.parse(worst.toStringAsFixed(2)),
        'totalInvariantViolations': totalViol,
        'duplicateRouteSeqCount': dupSeq,
        'shortWalkTransferCount': shortWalkTransfer,
      }));
      File('/tmp/live_db_probe.jsonl').writeAsStringSync('${lines.join('\n')}\n');
      // ignore: avoid_print
      lines.forEach(print);

      if (enforceGate) {
        expect(overall, lessThan(500));
        expect(worst, lessThan(500));
        expect(totalViol, 0);
        expect(dupSeq, 0);
        expect(shortWalkTransfer, 0);
        // csv27_kwongcheong (廣昌閣) has no stop row in static DB (building name, see line 36).
        expect(unresolved, lessThanOrEqualTo(1));
      }
    } finally {
      await db.close();
    }
  }, timeout: const Timeout(Duration(minutes: 30)));
}

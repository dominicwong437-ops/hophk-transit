// Pure-Dart indexed in-memory routing graph built from DDL v2 records.
// Filters out excluded agencies (DB, XB, PI, PTRAM) strictly on load.

import 'dart:math' as math;

import 'bbi_engine.dart';
import 'routing_models.dart';
import 'schedule_and_fare.dart';
import 'walk_model.dart';

const double _cellSizeDeg = 0.005; // ~550m in HK

class RouteServingEntry {
  const RouteServingEntry({required this.routeUid, required this.seq, this.index = -1});
  final String routeUid;
  final int seq;
  final int index;
}

class RoutingGraph {
  RoutingGraph({
    required List<RoutingStop> stops,
    required List<RoutingRoute> routes,
    required List<RoutingRouteStop> routeStops,
    List<RoutingStopGroupMember> stopGroupMembers = const [],
    List<RoutingFareStage> fareStages = const [],
    List<RoutingFareMatrixEntry> fareMatrix = const [],
    List<RoutingServiceCalendar> calendars = const [],
    List<RoutingCalendarDate> calendarDates = const [],
    List<RoutingFrequency> frequencies = const [],
    List<RoutingFirstLast> firstLast = const [],
    this.explicitBbiDiscounts = const [],
    List<BbiRule> bbiRules = const [],
    List<RoutingFerryVariant> ferryVariants = const [],
  }) {
    // 1. Filter Tier-A stops only.
    for (final s in stops) {
      if (!s.active) continue;
      final op = s.operatorCode.trim().toUpperCase();
      if (excludedAgencies.contains(op)) {
        excludedStopCount++;
        continue;
      }
      if (!s.lat.isFinite || !s.lon.isFinite) continue;
      this.stops[s.stopUid] = s;
      if (WalkModel.isRailSystemStop(s)) {
        final code = WalkModel.normalizeRailStationCode(s);
        railStopsByCode.putIfAbsent(code, () => []).add(s);
        final nameKey = s.nameEn.trim().toUpperCase();
        if (nameKey.isNotEmpty) {
          railStopsByName.putIfAbsent(nameKey, () => []).add(s);
        }
      }
    }

    // 2. Filter Tier-A routes only.
    for (final r in routes) {
      if (!r.active) continue;
      final op = r.operatorCode.trim().toUpperCase();
      if (excludedAgencies.contains(op)) {
        excludedRouteCount++;
        continue;
      }
      this.routes[r.routeUid] = r;
      routeClasses[r.routeUid] = classifyRoute(r);
    }

    // 3. Index route_stops (only for accepted routes & stops).
    final rawRs = <String, List<RoutingRouteStop>>{};
    for (final rs in routeStops) {
      if (!this.routes.containsKey(rs.routeUid) || !this.stops.containsKey(rs.stopUid)) {
        continue;
      }
      rawRs.putIfAbsent(rs.routeUid, () => []).add(rs);
    }
    for (final entry in rawRs.entries) {
      final rsList = entry.value;
      rsList.sort((a, b) => a.seq.compareTo(b.seq));
      routeStopsByRoute[entry.key] = rsList;
      if (rsList.isNotEmpty) {
        routeMaxSeq[entry.key] = rsList.last.seq;
      }
      // Precompute cumulative along-route meters once so JourneyRouter's inner loop is O(1).
      final cumMeters = List<double>.filled(rsList.length, 0.0, growable: false);
      var totalM = 0.0;
      RoutingStop? prevRsStop;
      for (var i = 0; i < rsList.length; i++) {
        final s = this.stops[rsList[i].stopUid];
        if (s != null) {
          if (prevRsStop != null) {
            totalM += haversineMeters(prevRsStop.lat, prevRsStop.lon, s.lat, s.lon);
          }
          prevRsStop = s;
        }
        cumMeters[i] = totalM;
      }
      routeCumMetersByRoute[entry.key] = cumMeters;
      routeTotalMetersByRoute[entry.key] = totalM;
      final route = this.routes[entry.key]!;
      final firstLastSame = rsList.length >= 3 &&
          rsList.first.stopUid == rsList.last.stopUid;
      final namedCircular = route.destEn.toUpperCase().contains('CIRCULAR') ||
          route.origEn.toUpperCase().contains('CIRCULAR') ||
          route.destZh.contains('循環') ||
          route.origZh.contains('循環');
      if (route.isCircular || firstLastSame || namedCircular) {
        circularRoutes.add(entry.key);
      }
      for (var i = 0; i < rsList.length; i++) {
        final rs = rsList[i];
        routesByStop
            .putIfAbsent(rs.stopUid, () => [])
            .add(RouteServingEntry(routeUid: rs.routeUid, seq: rs.seq, index: i));
      }
    }
    // Sort serving lists deterministically and index ONLY stops with >= 1 active route into _grid.
    for (final entry in routesByStop.entries) {
      entry.value.sort((a, b) {
        final c = a.routeUid.compareTo(b.routeUid);
        return c != 0 ? c : a.seq.compareTo(b.seq);
      });
      final s = this.stops[entry.key];
      if (s != null) _insertGrid(s);
    }

    // 4. Stop groups (exact poles remain separate!).
    for (final m in stopGroupMembers) {
      if (!this.stops.containsKey(m.stopUid)) continue;
      groupMembersByGroup.putIfAbsent(m.groupId, () => []).add(m.stopUid);
      groupsByStop.putIfAbsent(m.stopUid, () => []).add(m.groupId);
    }
    for (final list in groupMembersByGroup.values) {
      list.sort();
    }

    // 5. Fares & schedules.
    for (final fs in fareStages) {
      if (!this.routes.containsKey(fs.routeUid)) continue;
      fareStagesByRoute.putIfAbsent(fs.routeUid, () => []).add(fs);
    }
    for (final fm in fareMatrix) {
      if (excludedAgencies.contains((fm.operatorCode ?? '').trim().toUpperCase())) continue;
      fareMatrixByPair.putIfAbsent('${fm.fromStopUid}|${fm.toStopUid}', () => []).add(fm);
    }
    for (final cal in calendars) {
      if (!this.routes.containsKey(cal.routeUid)) continue;
      calendarsByRoute.putIfAbsent(cal.routeUid, () => []).add(cal);
    }
    for (final cd in calendarDates) {
      final key = '${cd.serviceId}|${cd.date.replaceAll('-', '').trim()}';
      calendarDatesByServiceDate.putIfAbsent(key, () => []).add(cd);
    }
    for (final f in frequencies) {
      if (!this.routes.containsKey(f.routeUid)) continue;
      frequenciesByRoute.putIfAbsent(f.routeUid, () => []).add(f);
    }
    for (final fl in firstLast) {
      if (!this.routes.containsKey(fl.routeUid)) continue;
      firstLastByRoute.putIfAbsent(fl.routeUid, () => []).add(fl);
    }
    for (final fv in ferryVariants) {
      ferryVariantsBySegment.putIfAbsent(fv.segmentKey, () => []).add(fv);
    }

    // 6. Isolated DDL v3 BBI rules indexed by "FROM_OP|FROM_ROUTE".
    for (final rule in bbiRules) {
      if (excludedAgencies.contains(rule.fromOp.toUpperCase()) ||
          excludedAgencies.contains(rule.toOp.toUpperCase())) {
        continue;
      }
      bbiRulesByFromKey.putIfAbsent(rule.fromKey, () => []).add(rule);
    }
    for (final list in bbiRulesByFromKey.values) {
      list.sort((a, b) => a.ruleId.compareTo(b.ruleId));
    }
  }

  final Map<String, RoutingStop> stops = {};
  final Map<String, RoutingRoute> routes = {};
  final Map<String, RouteClass> routeClasses = {};
  final Set<String> circularRoutes = {};
  final Map<String, int> routeMaxSeq = {};
  final Map<String, List<double>> routeCumMetersByRoute = {};
  final Map<String, double> routeTotalMetersByRoute = {};
  final Map<String, List<RoutingRouteStop>> routeStopsByRoute = {};
  final Map<String, List<RouteServingEntry>> routesByStop = {};

  final Map<String, List<String>> groupMembersByGroup = {};
  final Map<String, List<String>> groupsByStop = {};
  final Map<String, List<RoutingStop>> railStopsByCode = {};
  final Map<String, List<RoutingStop>> railStopsByName = {};

  final Map<String, List<RoutingFareStage>> fareStagesByRoute = {};
  final Map<String, List<RoutingFareMatrixEntry>> fareMatrixByPair = {};
  final Map<String, List<RoutingServiceCalendar>> calendarsByRoute = {};
  final Map<String, List<RoutingCalendarDate>> calendarDatesByServiceDate = {};
  final Map<String, List<RoutingFrequency>> frequenciesByRoute = {};
  final Map<String, List<RoutingFirstLast>> firstLastByRoute = {};
  final Map<String, List<RoutingFerryVariant>> ferryVariantsBySegment = {};
  final List<ExplicitBbiDiscount> explicitBbiDiscounts;
  final Map<String, List<BbiRule>> bbiRulesByFromKey = {};

  final Map<int, List<RoutingStop>> _grid = {};
  final Map<String, List<RoutingStop>> _transferCandidatesCache = {};
  int excludedRouteCount = 0;
  int excludedStopCount = 0;

  static int _cellKey(int gx, int gy) => (gx + 100000) * 1000000 + (gy + 100000);

  void _insertGrid(RoutingStop stop) {
    final gx = (stop.lat / _cellSizeDeg).floor();
    final gy = (stop.lon / _cellSizeDeg).floor();
    _grid.putIfAbsent(_cellKey(gx, gy), () => []).add(stop);
  }

  /// Return nearest geometry-only transfer candidate stops (excluding [fromStop]),
  /// cached on the graph across queries so spatial lookup & sorting run once per stop.
  List<RoutingStop> nearbyTransferCandidates(
    RoutingStop fromStop,
    double radiusMeters, {
    int limit = 12,
  }) {
    final key = '${fromStop.stopUid}|${radiusMeters.round()}|$limit';
    final cached = _transferCandidatesCache[key];
    if (cached != null) return cached;

    final latPad = radiusMeters / 111000.0;
    final cosLat = math.max(0.2, math.cos(fromStop.lat * math.pi / 180.0));
    final cosLatSq = cosLat * cosLat;
    final lonPad = radiusMeters / (111000.0 * cosLat);
    final minX = ((fromStop.lat - latPad) / _cellSizeDeg).floor();
    final maxX = ((fromStop.lat + latPad) / _cellSizeDeg).floor();
    final minY = ((fromStop.lon - lonPad) / _cellSizeDeg).floor();
    final maxY = ((fromStop.lon + lonPad) / _cellSizeDeg).floor();

    final raw = <(double, RoutingStop)>[];
    for (var gx = minX; gx <= maxX; gx++) {
      for (var gy = minY; gy <= maxY; gy++) {
        final bucket = _grid[_cellKey(gx, gy)];
        if (bucket == null) continue;
        for (final s in bucket) {
          if (s.stopUid == fromStop.stopUid) continue;
          final dLat = s.lat - fromStop.lat;
          final dLon = s.lon - fromStop.lon;
          final dSq = dLat * dLat + dLon * dLon * cosLatSq;
          raw.add((dSq, s));
        }
      }
    }
    raw.sort((a, b) {
      final c = a.$1.compareTo(b.$1);
      return c != 0 ? c : a.$2.stopUid.compareTo(b.$2.stopUid);
    });
    final outLen = math.min(raw.length, limit);
    final result = List<RoutingStop>.generate(outLen, (i) => raw[i].$2, growable: false);
    _transferCandidatesCache[key] = result;
    return result;
  }

  /// Return stops within roughly [radiusMeters] straight-line distance (exact filter applied by caller).
  List<RoutingStop> stopsNear(double lat, double lon, double radiusMeters) {
    final latPad = (radiusMeters / 111000.0);
    final cosLat = math.max(0.2, math.cos(lat * math.pi / 180.0));
    final lonPad = (radiusMeters / (111000.0 * cosLat));
    final minX = ((lat - latPad) / _cellSizeDeg).floor();
    final maxX = ((lat + latPad) / _cellSizeDeg).floor();
    final minY = ((lon - lonPad) / _cellSizeDeg).floor();
    final maxY = ((lon + lonPad) / _cellSizeDeg).floor();

    final result = <RoutingStop>[];
    for (var gx = minX; gx <= maxX; gx++) {
      for (var gy = minY; gy <= maxY; gy++) {
        final bucket = _grid[_cellKey(gx, gy)];
        if (bucket != null) {
          result.addAll(bucket);
        }
      }
    }
    result.sort((a, b) => a.stopUid.compareTo(b.stopUid));
    return result;
  }

  /// Return matching explicit BBI discount rule between two scheme/group IDs (null if none).
  ExplicitBbiDiscount? lookupExplicitBbiRule(String? fromScheme, String? toScheme) {
    if (fromScheme == null || toScheme == null || fromScheme.isEmpty || toScheme.isEmpty) {
      return null;
    }
    for (final rule in explicitBbiDiscounts) {
      if (rule.fromSchemeId == fromScheme && rule.toSchemeId == toScheme) {
        return rule;
      }
    }
    return null;
  }

  /// Return candidate explicit BBI discount cents between two scheme/group IDs (0 if none).
  int lookupExplicitBbiDiscount(String? fromScheme, String? toScheme) {
    return lookupExplicitBbiRule(fromScheme, toScheme)?.discountCents ?? 0;
  }
}

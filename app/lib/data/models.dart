// Domain models for HopHK Transit static SQLite records (DDL v2/v3).

import '../eta/tram_ferry_mappings.dart';

class TransitRoute {
  const TransitRoute({
    required this.routeUid,
    required this.operatorCode,
    required this.mode,
    required this.routeCode,
    required this.bound,
    required this.svcType,
    required this.isJointOp,
    required this.origZh,
    required this.origEn,
    required this.destZh,
    required this.destEn,
    this.gtfsId,
    this.active = true,
    this.sourceId,
    this.matchedStopName,
  });

  final String routeUid;
  final String operatorCode;
  final String mode;
  final String routeCode;
  final String bound;
  final String svcType;
  final bool isJointOp;
  final String origZh;
  final String origEn;
  final String destZh;
  final String destEn;
  final String? gtfsId;
  final bool active;
  final String? sourceId;

  /// Optional stop name that matched during FTS5/alias search.
  final String? matchedStopName;

  bool get supportsLiveEta {
    if (operatorCode == 'LRTFeeder') return false;
    if (operatorCode == 'FERRY') {
      return isFerryEtaSupported(routeCode, bound);
    }
    return true;
  }

  String get boundLabel => bound == 'I' ? 'Inbound' : 'Outbound';

  factory TransitRoute.fromRow(Map<String, Object?> row) {
    return TransitRoute(
      routeUid: (row['route_uid'] as String?) ?? '',
      operatorCode: (row['operator'] as String?) ?? '',
      mode: (row['mode'] as String?) ?? '',
      routeCode: (row['route_code'] as String?) ?? '',
      bound: (row['bound'] as String?) ?? 'O',
      svcType: (row['svc_type'] as String?) ?? '1',
      isJointOp: (row['is_joint_op'] as int? ?? 0) == 1,
      origZh: (row['orig_zh'] as String?) ?? '',
      origEn: (row['orig_en'] as String?) ?? '',
      destZh: (row['dest_zh'] as String?) ?? '',
      destEn: (row['dest_en'] as String?) ?? '',
      gtfsId: row['gtfs_id'] as String?,
      active: (row['active'] as int? ?? 1) == 1,
      sourceId: row['source_id'] as String?,
      matchedStopName: row['matched_stop_name'] as String?,
    );
  }
}

class TransitStop {
  const TransitStop({
    required this.stopUid,
    required this.operatorCode,
    required this.mode,
    required this.stopCode,
    required this.nameZh,
    required this.nameEn,
    required this.lat,
    required this.lon,
    this.coordSource,
  });

  final String stopUid;
  final String operatorCode;
  final String mode;
  final String stopCode;
  final String nameZh;
  final String nameEn;
  final double lat;
  final double lon;
  final String? coordSource;

  factory TransitStop.fromRow(Map<String, Object?> row) {
    return TransitStop(
      stopUid: (row['stop_uid'] as String?) ?? '',
      operatorCode: (row['stop_operator'] as String?) ??
          (row['operator'] as String?) ??
          '',
      mode: (row['stop_mode'] as String?) ?? (row['mode'] as String?) ?? '',
      stopCode: (row['stop_code'] as String?) ?? '',
      nameZh: (row['name_zh'] as String?) ?? '',
      nameEn: (row['name_en'] as String?) ?? '',
      lat: (row['lat'] as num?)?.toDouble() ?? 0.0,
      lon: (row['lon'] as num?)?.toDouble() ?? 0.0,
      coordSource: row['coord_source'] as String?,
    );
  }
}

class RouteStopEntry {
  const RouteStopEntry({
    required this.routeUid,
    required this.seq,
    required this.hasEta,
    required this.stop,
  });

  final String routeUid;
  final int seq;
  final bool hasEta;
  final TransitStop stop;
}

class FirstLastInfo {
  const FirstLastInfo({
    required this.dayType,
    required this.firstTime,
    required this.lastTime,
  });

  final String dayType;
  final String firstTime;
  final String lastTime;
}

class FrequencyInfo {
  const FrequencyInfo({
    required this.serviceId,
    required this.startTime,
    required this.endTime,
    required this.headwaySec,
    this.dayType = '',
  });

  final String serviceId;
  final String startTime;
  final String endTime;
  final int headwaySec;

  /// Canonical day type derived from `service_calendar` when available:
  /// `'WEEKDAY'`, `'SAT'`, `'SUN_PH'`, or `''` if unspecified.
  final String dayType;
}

class SectionFareInfo {
  const SectionFareInfo({
    required this.fromSeq,
    required this.toSeq,
    required this.fareFullCents,
    this.dayType = 'WEEKDAY',
  });

  final int fromSeq;
  final int toSeq;
  final int fareFullCents;
  final String dayType;
}

class FerryVariantInfo {
  const FerryVariantInfo({
    required this.variantCode,
    required this.fareClass,
    required this.dayType,
    this.fareFullCents,
    this.headwayMinSec,
    this.firstTime,
    this.lastTime,
  });

  final String variantCode;
  final String fareClass;
  final String dayType;
  final int? fareFullCents;
  final int? headwayMinSec;
  final String? firstTime;
  final String? lastTime;

  String get displayLabelZh {
    final parts = <String>[];
    switch (variantCode.trim().toUpperCase()) {
      case 'FAST':
        parts.add('快船');
      case 'ORD':
        parts.add('普通船');
      default:
        if (variantCode.trim().isNotEmpty) parts.add(variantCode.trim());
    }
    switch (fareClass.trim().toUpperCase()) {
      case 'DELUXE':
        parts.add('豪華位');
      case 'UPPER':
        parts.add('上層');
      case 'LOWER':
        parts.add('下層');
      default:
        break;
    }
    return parts.join('・');
  }
}

class RouteDepartureInfo {
  const RouteDepartureInfo({
    required this.dayType,
    required this.depTime,
    this.notes,
  });

  final String dayType;
  final String depTime;
  final String? notes;
}

class RouteDetail {
  const RouteDetail({
    required this.route,
    required this.stops,
    required this.siblingDirections,
    this.minFareCents,
    this.maxFareCents,
    this.firstLast = const [],
    this.frequencies = const [],
    this.sectionFares = const [],
    this.twoWaySectionFares = const [],
    this.ferryVariants = const [],
    this.departures = const [],
  });

  final TransitRoute route;
  final List<RouteStopEntry> stops;
  final List<TransitRoute> siblingDirections;
  final int? minFareCents;
  final int? maxFareCents;
  final List<FirstLastInfo> firstLast;
  final List<FrequencyInfo> frequencies;

  /// One-way section fares (`to_seq >= max_seq`) used for per-stop boarding prices & dividers.
  final List<SectionFareInfo> sectionFares;

  /// Explicit two-way short-span section fares (`to_seq < max_seq`, e.g. Octopus rebate).
  final List<SectionFareInfo> twoWaySectionFares;
  final List<FerryVariantInfo> ferryVariants;
  final List<RouteDepartureInfo> departures;

  String? get formattedFareRange {
    if (minFareCents == null) return null;
    String fmt(int c) => '\$${(c / 100).toStringAsFixed(1)}';
    if (maxFareCents == null || maxFareCents == minFareCents) {
      return fmt(minFareCents!);
    }
    return '${fmt(minFareCents!)} – ${fmt(maxFareCents!)}';
  }
}

/// Offline Tier-A HK estate/building/landmark label for high-zoom map overlays (#13 Option B).
class BuildingLabelInfo {
  const BuildingLabelInfo({
    required this.id,
    required this.nameZh,
    required this.nameEn,
    required this.category,
    required this.lat,
    required this.lon,
    required this.priority,
  });

  final int id;
  final String nameZh;
  final String nameEn;
  final String category;
  final double lat;
  final double lon;
  final int priority;

  String get displayName => nameZh.isNotEmpty ? nameZh : nameEn;
}

class DatabaseVersionInfo {
  const DatabaseVersionInfo({
    required this.dataVersion,
    required this.path,
    required this.sha256,
    required this.isSeed,
    required this.hasLastKnownGood,
    this.previousDataVersion,
    this.activatedAt,
  });

  final String dataVersion;
  final String path;
  final String sha256;
  final bool isSeed;
  final bool hasLastKnownGood;
  final String? previousDataVersion;
  final String? activatedAt;
}

class StopGroupInfo {
  const StopGroupInfo({
    required this.groupId,
    required this.groupType,
    required this.nameZh,
    required this.nameEn,
    this.disambiguatorZh,
    this.disambiguatorEn,
    this.method,
  });

  final String groupId;
  final String groupType;
  final String nameZh;
  final String nameEn;
  final String? disambiguatorZh;
  final String? disambiguatorEn;
  final String? method;

  factory StopGroupInfo.fromRow(Map<String, Object?> row) {
    return StopGroupInfo(
      groupId: (row['group_id'] as String?) ?? '',
      groupType: (row['group_type'] as String?) ?? '',
      nameZh: (row['name_zh'] as String?) ?? '',
      nameEn: (row['name_en'] as String?) ?? '',
      disambiguatorZh: row['disambiguator_zh'] as String?,
      disambiguatorEn: row['disambiguator_en'] as String?,
      method: row['method'] as String?,
    );
  }
}

class NearbyStopInfo {
  const NearbyStopInfo({
    required this.stop,
    required this.distanceMeters,
    this.group,
    this.servingRoutes = const [],
    this.groupStopUids = const [],
    this.servingStopByRouteUid = const {},
  });

  final TransitStop stop;
  final double distanceMeters;
  final StopGroupInfo? group;
  final List<TransitRoute> servingRoutes;

  /// Exact physical pole `stop_uid`s belonging to this nearby stop group
  /// (ordered by distance ascending) for downstream ETA binding.
  final List<String> groupStopUids;

  /// Exact physical serving pole for each `routeUid` aggregated across [groupStopUids].
  final Map<String, TransitStop> servingStopByRouteUid;

  /// Non-color-only disambiguator suffix to distinguish same-name physical poles.
  String get disambiguatorLabel {
    final parts = <String>[];
    final groupDis = (group?.disambiguatorEn ?? '').trim();
    if (groupDis.isNotEmpty) {
      parts.add(groupDis);
    } else if ((group?.disambiguatorZh ?? '').trim().isNotEmpty) {
      parts.add(group!.disambiguatorZh!.trim());
    }
    if (stop.stopCode.isNotEmpty) {
      parts.add('#${stop.stopCode}');
    }
    if (servingRoutes.isNotEmpty) {
      final first = servingRoutes.first;
      final dest = first.destEn.isNotEmpty ? first.destEn : first.destZh;
      if (dest.isNotEmpty) {
        parts.add('to $dest');
      }
    }
    return parts.join(' · ');
  }

  String get formattedDistance {
    if (distanceMeters < 1000) {
      return '${distanceMeters.round()} m';
    }
    return '${(distanceMeters / 1000).toStringAsFixed(2)} km';
  }
}

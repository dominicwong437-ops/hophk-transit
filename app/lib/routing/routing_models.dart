// Pure-Dart domain models and configuration for the HopHK Transit offline journey router (T13/T14).
// See docs/ROUTING_RULES.md for the locked specification.

import 'disruption_overlay.dart';
import 'walk_estimator.dart';

const Set<String> excludedAgencies = {'DB', 'XB', 'PI', 'PTRAM'};

/// Why an itinerary is shown de-prioritised or with a caution. Replaces the four boolean
/// fallback pools (`isHigherFareFallback`, ...) which are kept only until Batch 1B.
enum ItineraryTag { higherFare, walkRadius, disrupted, shortWalkDominated, detour, tight, waitUnknown, marginalTransfer }

/// Canonical user-facing transport mode buckets matching RouteSearchScreen and Planner pills (#12).
const List<String> kAllPlannerModes = <String>['BUS', 'MTR', 'GMB', 'LRT', 'TRAM', 'FERRY'];

/// Maps a route's `(operatorCode, mode)` to one of the 6 canonical planner mode buckets:
/// `BUS`, `MTR` (incl. `AEL`), `GMB`, `LRT`, `TRAM`, `FERRY`.
String canonicalModeGroup(String operatorCode, String mode) {
  final op = operatorCode.trim().toUpperCase();
  final m = mode.trim().toLowerCase();
  if (op == 'MTR' || op == 'AEL' || m == 'mtr' || m == 'ael' || m == 'rail') return 'MTR';
  if (op == 'LRT' || m == 'lrt') return 'LRT';
  if (op == 'GMB' || m == 'gmb' || m == 'minibus') return 'GMB';
  if (op == 'TRAM' || m == 'tram') return 'TRAM';
  if (op == 'FERRY' || m == 'ferry') return 'FERRY';
  return 'BUS';
}

/// Returns `true` when [allowedModes] is null/empty (all modes enabled) or contains the
/// route's canonical mode group.
bool isRouteModeAllowed(String operatorCode, String mode, Set<String>? allowedModes) {
  if (allowedModes == null || allowedModes.isEmpty) return true;
  return allowedModes.contains(canonicalModeGroup(operatorCode, mode));
}

/// Search was cut short; the UI must say so instead of pretending no service exists.
class TruncationInfo {
  const TruncationInfo({required this.reason, required this.reachedRound});
  final String reason;
  final int reachedRound;
}

const Set<String> tierAOperators = {
  'KMB',
  'LWB',
  'CTB',
  'NLB',
  'GMB',
  'MTR',
  'AEL',
  'LRT',
  'MTR_BUS',
  'TRAM',
  'FERRY',
  'LRTFeeder',
  'KMB+CTB',
  'LWB+CTB',
};

enum WalkDistanceSource { verified, estimated }

enum FareStatus { known, partial, unknown }

enum TimeLabel { estimated }

enum RouteClass { regular, crossHarbour, airport, border }

/// Active fare calculation profile for routing and display (default: adult).
/// `joyYou` applies the 2026-04-03 HK Elderly / JoyYou ("$2 / 20% off", 兩蚊兩折) formula.
enum FareProfile { adult, joyYou }

/// Ordering between an explicit BBI/interchange discount and the JoyYou $2/20% concession
/// (TD/1823 FAQ Q5):
/// - `beforeConcession`: franchised bus / general BBI (deduct BBI from adult fare, then apply $2/20%).
/// - `afterConcession`: MTR-offered interchange discounts (apply $2/20% first, then deduct discount).
enum BbiDiscountOrder { beforeConcession, afterConcession }

/// Explicit MTR/AEL interchange penalty entry (in seconds), optionally scoped to a `(fromLine, toLine)` pair.
class InterchangePenalty {
  const InterchangePenalty({
    required this.stationA,
    required this.stationB,
    required this.penaltySec,
    this.lineA,
    this.lineB,
    this.rideOnly = false,
  });

  /// Normalized uppercase station code token (e.g. "HOK", "CEN", "ADM", "MEF").
  final String stationA;
  final String stationB;
  final int penaltySec;
  final String? lineA;
  final String? lineB;

  /// True for paid-area tunnels (e.g. CEN<->HOK, TST<->ETS) usable only inside an MTR ride.
  final bool rideOnly;
}

const List<InterchangePenalty> defaultMtrInterchangeTable = [
  InterchangePenalty(stationA: 'HOK', stationB: 'CEN', penaltySec: 480, rideOnly: true),
  InterchangePenalty(stationA: 'TST', stationB: 'ETS', penaltySec: 600, rideOnly: true),
  InterchangePenalty(stationA: 'ADM', stationB: 'ADM', lineA: 'EAL', lineB: 'ISL', penaltySec: 300),
  InterchangePenalty(stationA: 'MEF', stationB: 'MEF', penaltySec: 300),
  InterchangePenalty(stationA: 'DIH', stationB: 'DIH', penaltySec: 240),
  InterchangePenalty(stationA: 'ADM', stationB: 'ADM', penaltySec: 240),
];

/// Platform-to-exit extra seconds for deep MTR stations (old-app MtrGuideData lesson).
const Map<String, int> defaultMtrDeepExitPenaltySec = {
  'ADM': 150, // 2.5 min
  'HKU': 180, // 3.0 min
  'SYP': 180, // 3.0 min
  'HOM': 150, // 2.5 min
};

/// Explicit maximum wait ceiling (180 min) for explicit timetable/headway validation.
const int kExplicitBusMaxWaitSec = 10800;

/// Extra rough spatial pre-filter buffer (m) so sprawling stations (HKU, SYP) aren't missed.
const double kSprawlingStationPrefilterBufferMeters = 550.0;

/// A known HK peak-hour road congestion bottleneck (applied ONLY to road modes on weekday
/// non-holiday AM 07:30-09:30 / PM 17:30-19:30).
class CongestionCorridor {
  const CongestionCorridor({
    required this.id,
    required this.label,
    required this.centerLat,
    required this.centerLon,
    required this.radiusMeters,
    required this.penaltySec,
  });

  final String id;
  final String label;
  final double centerLat;
  final double centerLon;
  final double radiusMeters;
  final int penaltySec;
}

const List<CongestionCorridor> defaultHkCongestionCorridors = [
  CongestionCorridor(id: 'CHT', label: 'CHT', centerLat: 22.3010, centerLon: 114.1810, radiusMeters: 1800, penaltySec: 300),
  CongestionCorridor(id: 'EHT', label: 'EHT', centerLat: 22.2990, centerLon: 114.2340, radiusMeters: 1800, penaltySec: 240),
  CongestionCorridor(id: 'LRT_TUN', label: 'Lion Rock', centerLat: 22.3570, centerLon: 114.1790, radiusMeters: 2000, penaltySec: 300),
  CongestionCorridor(id: 'TCT', label: "Tate's Cairn", centerLat: 22.3580, centerLon: 114.2120, radiusMeters: 2000, penaltySec: 240),
  CongestionCorridor(id: 'TMR', label: 'Tuen Mun Rd', centerLat: 22.3740, centerLon: 114.0410, radiusMeters: 3000, penaltySec: 300),
  CongestionCorridor(id: 'ABT', label: 'Aberdeen Tunnel', centerLat: 22.2630, centerLon: 114.1740, radiusMeters: 1500, penaltySec: 240),
  CongestionCorridor(id: 'KTB', label: 'Kwun Tong Bypass', centerLat: 22.3130, centerLon: 114.2180, radiusMeters: 1800, penaltySec: 240),
];

/// Configurable routing parameters matching docs/ROUTING_RULES.md.
class RoutingConfig {
  const RoutingConfig({
    this.maxLegs = 4,
    this.minResults = 5,
    this.maxResults = 10,
    this.urbanDetourFactor = 1.30,
    this.flatDetourFactor = 1.15,
    this.walkSpeedMps = 1.2,
    this.slopeFactor = 1.0,
    this.badWeather = false,
    this.badWeatherWalkFactor = 1.8,
    this.maxAccessWalkMeters = 1100.0,
    this.maxEgressWalkMeters = 1100.0,
    this.maxTransferWalkMeters = 550.0,
    this.maxTotalWalkMeters = 1800.0,
    this.sameGroupMinTransferSec = 60,
    this.defaultMtrInterchangeSec = 180,
    this.interchangeTable = defaultMtrInterchangeTable,
    this.deepExitPenaltySec = defaultMtrDeepExitPenaltySec,
    this.sprawlingStationBufferMeters = kSprawlingStationPrefilterBufferMeters,
    this.maxWaitSec = 900,
    this.defaultWaitSec = 600,
    this.maxBacktrackMeters = 1200.0,
    this.maxBacktrackRatio = 1.35,
    this.maxCorridorCurveMeters = 3500.0,
    this.backtrackCosineThreshold = -0.25,
    this.requireScheduleWhenMissing = false,
    this.enforceDominance = true,
    this.isolateAelToAirportTrips = false,
    this.dominantTimeRatio = 1.35,
    this.urbanDefault = true,
    this.inVehicleSpeedMpsByMode = defaultInVehicleSpeedMps,
    this.dwellSecPerStop = 20,
    this.boardingPenaltySec = 15,
    this.boardingInconvenienceSec = 150,
    this.waitTimeWeight = 1.5,
    this.mtrTransferPenaltySec = 210,
    this.sameSystemTransferPenaltySec = 330,
    this.crossModeTransferPenaltySec = 480,
    this.crossStreetTransferBufferSec = 90,
    this.maxBoardingPlusTransferPenaltySec = 660,
    this.shortRideDistanceMeters = 650.0,
    this.shortRideMaxWalkMinutes = 9.0,
    this.shortRidePenaltySec = 420,
    this.shortRideHighFarePenaltySec = 480,
    this.shortRideHighFareCents = 1200,
    this.fareWeightSecPerDollar = 75,
    this.walkScoreWeight = 1.5,
    this.shortWalkDominanceMeters = 800.0,
    this.shortWalkMinSavingsSec = 240,
    this.lowFrequencyHeadwayThresholdSec = 1200,
    this.lowFreqTransferRiskPenaltySec = 240,
    this.lastServiceSafetyMarginSec = 300,
    this.nearLastServicePenaltySec = 300,
    this.gmbFullRiskPeakPenaltySec = 240,
    this.gmbFullRiskOffPeakPenaltySec = 120,
    this.busPeakMidRoutePenaltySec = 60,
    this.congestionCorridors = defaultHkCongestionCorridors,
  });

  final int maxLegs;
  final int minResults;
  final int maxResults;
  final double urbanDetourFactor;
  final double flatDetourFactor;
  final double walkSpeedMps;

  /// Hook for uphill/gradient walk penalty (1.0 until DEM/elevation data lands).
  final double slopeFactor;
  final bool badWeather;
  final double badWeatherWalkFactor;

  final double maxAccessWalkMeters;
  final double maxEgressWalkMeters;
  final double maxTransferWalkMeters;
  final double maxTotalWalkMeters;

  final int sameGroupMinTransferSec;
  final int defaultMtrInterchangeSec;
  final List<InterchangePenalty> interchangeTable;
  final Map<String, int> deepExitPenaltySec;
  final double sprawlingStationBufferMeters;

  final int maxWaitSec;
  final int defaultWaitSec;

  final double maxBacktrackMeters;
  final double maxBacktrackRatio;

  /// Extra mid-leg tolerance for legitimate curved corridors (Tsing Ma, CHT, TKO bridges/tunnels).
  final double maxCorridorCurveMeters;

  /// Cosine threshold below which a leg/transfer step is heading materially backwards (< 0).
  final double backtrackCosineThreshold;

  /// If true, routes lacking service_calendar rows are treated as inactive.
  final bool requireScheduleWhenMissing;

  /// Demote overpriced/dominated premium routes (incl. AEL/cross-harbour/border) to
  /// `isHigherFareFallback` via Pareto dominance rather than blanket hard bans.
  final bool enforceDominance;

  /// Optional strict domestic AEL hard-ban override (default false — use Pareto/fallback demotion).
  final bool isolateAelToAirportTrips;
  final double dominantTimeRatio;

  final bool urbanDefault;
  final Map<String, double> inVehicleSpeedMpsByMode;
  final int dwellSecPerStop;
  final int boardingPenaltySec;

  /// Generalized ranking score penalties (NEVER distort displayed wall-clock `totalTimeSec`).
  final int boardingInconvenienceSec;
  final double waitTimeWeight;
  final int mtrTransferPenaltySec;
  final int sameSystemTransferPenaltySec;
  final int crossModeTransferPenaltySec;
  final int crossStreetTransferBufferSec;
  final int maxBoardingPlusTransferPenaltySec;
  final double shortRideDistanceMeters;
  final double shortRideMaxWalkMinutes;
  final int shortRidePenaltySec;
  final int shortRideHighFarePenaltySec;
  final int shortRideHighFareCents;
  final int fareWeightSecPerDollar;
  final double walkScoreWeight;
  final double shortWalkDominanceMeters;
  final int shortWalkMinSavingsSec;
  final int lowFrequencyHeadwayThresholdSec;
  final int lowFreqTransferRiskPenaltySec;
  final int lastServiceSafetyMarginSec;
  final int nearLastServicePenaltySec;
  final int gmbFullRiskPeakPenaltySec;
  final int gmbFullRiskOffPeakPenaltySec;
  final int busPeakMidRoutePenaltySec;
  final List<CongestionCorridor> congestionCorridors;

  static const Map<String, double> defaultInVehicleSpeedMps = {
    'mtr': 11.5,
    'rail': 11.5,
    'ael': 18.0,
    'lrt': 6.5,
    'tram': 3.5,
    'ferry': 5.8,
    'bus': 5.8,
    'gmb': 6.2,
    'minibus': 6.2,
  };
}

/// Multi-entrance point for malls, MTR stations, universities, and piers.
class EntrancePoint {
  const EntrancePoint({
    required this.id,
    required this.lat,
    required this.lon,
    this.labelEn,
    this.labelZh,
    this.slopeFactor,
    this.hardSlope = false,
  });

  final String id;
  final double lat;
  final double lon;
  final String? labelEn;
  final String? labelZh;
  final double? slopeFactor;
  final bool hardSlope;
}

/// Origin or destination abstraction supporting multiple entrances with explicit centroid fallback.
class VenueAnchor {
  const VenueAnchor({
    required this.id,
    required this.nameEn,
    this.nameZh,
    required this.entrances,
    this.isCentroidFallback = false,
  });

  factory VenueAnchor.centroid({
    required String id,
    required String nameEn,
    String? nameZh,
    required double lat,
    required double lon,
  }) {
    return VenueAnchor(
      id: id,
      nameEn: nameEn,
      nameZh: nameZh,
      entrances: [
        EntrancePoint(id: '$id:centroid', lat: lat, lon: lon, labelEn: nameEn, labelZh: nameZh),
      ],
      isCentroidFallback: true,
    );
  }

  final String id;
  final String nameEn;
  final String? nameZh;
  final List<EntrancePoint> entrances;

  /// True when no entrance coordinates exist and a single centroid is used as fallback.
  final bool isCentroidFallback;
}

class RoutingStop {
  const RoutingStop({
    required this.stopUid,
    required this.operatorCode,
    required this.mode,
    required this.stopCode,
    required this.nameZh,
    required this.nameEn,
    required this.lat,
    required this.lon,
    this.active = true,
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
  final bool active;
  final String? coordSource;
}

class RoutingRoute {
  const RoutingRoute({
    required this.routeUid,
    required this.operatorCode,
    required this.mode,
    required this.routeCode,
    required this.bound,
    required this.svcType,
    this.isJointOp = false,
    this.isCircular = false,
    this.origZh = '',
    this.origEn = '',
    this.destZh = '',
    this.destEn = '',
    this.active = true,
    this.bbiSchemeId,
    this.routeClassOverride,
    this.avgSpeedMpsOverride,
    this.journeyTimeMin,
  });

  final String routeUid;
  final String operatorCode;
  final String mode;
  final String routeCode;
  final String bound;
  final String svcType;
  final bool isJointOp;
  final bool isCircular;
  final String origZh;
  final String origEn;
  final String destZh;
  final String destEn;
  final bool active;
  final String? bbiSchemeId;
  final RouteClass? routeClassOverride;
  final double? avgSpeedMpsOverride;

  /// Official TD Routes & Fares XML full-route `JOURNEY_TIME` in minutes (nullable).
  final int? journeyTimeMin;
}

class RoutingRouteStop {
  const RoutingRouteStop({
    required this.routeUid,
    required this.seq,
    required this.stopUid,
    this.hasEta = false,
    this.schedOffsetSec,
  });

  final String routeUid;
  final int seq;
  final String stopUid;
  final bool hasEta;
  final int? schedOffsetSec;
}

class RoutingFareStage {
  const RoutingFareStage({
    required this.routeUid,
    required this.fromSeq,
    required this.toSeq,
    required this.dayType,
    this.fareFullCents,
    this.fareHalfCents,
    this.concessionEligible,
    this.bbiGroup,
    this.isTwoWaySection = false,
  });

  final String routeUid;
  final int fromSeq;
  final int toSeq;
  final String dayType;
  final int? fareFullCents;
  final int? fareHalfCents;
  final bool? concessionEligible;
  final String? bbiGroup;

  /// True ONLY for explicit two-way section fares (alighting early lowers fare).
  /// Default false = standard HK one-way section fare (boarding mid-route lowers fare;
  /// alighting early still charges full fare from the boarding point).
  final bool isTwoWaySection;
}

class RoutingFareMatrixEntry {
  const RoutingFareMatrixEntry({
    required this.fromStopUid,
    required this.toStopUid,
    required this.fareType,
    required this.cents,
    this.operatorCode,
    this.routeUid,
  });

  final String fromStopUid;
  final String toStopUid;
  final String fareType;
  final int cents;
  final String? operatorCode;
  final String? routeUid;
}

class RoutingServiceCalendar {
  const RoutingServiceCalendar({
    required this.routeUid,
    required this.serviceId,
    required this.mon,
    required this.tue,
    required this.wed,
    required this.thu,
    required this.fri,
    required this.sat,
    required this.sun,
    required this.ph,
    required this.startDate,
    required this.endDate,
    this.specialTag,
  });

  final String routeUid;
  final String serviceId;
  final bool mon;
  final bool tue;
  final bool wed;
  final bool thu;
  final bool fri;
  final bool sat;
  final bool sun;
  final bool ph;
  final String startDate; // YYYYMMDD or YYYY-MM-DD
  final String endDate;
  final String? specialTag;
}

class RoutingCalendarDate {
  const RoutingCalendarDate({
    required this.serviceId,
    required this.date,
    required this.exceptionType,
  });

  final String serviceId;
  final String date; // YYYYMMDD or YYYY-MM-DD
  final int exceptionType; // 1 = added, 2 = removed
}

class RoutingFrequency {
  const RoutingFrequency({
    required this.routeUid,
    required this.serviceId,
    required this.startTime,
    required this.endTime,
    required this.headwaySec,
  });

  final String routeUid;
  final String serviceId;
  final String startTime;
  final String endTime;
  final int headwaySec;
}

class RoutingFirstLast {
  const RoutingFirstLast({
    required this.routeUid,
    required this.dayType,
    required this.firstTime,
    required this.lastTime,
  });

  final String routeUid;
  final String dayType;
  final String firstTime;
  final String lastTime;
}

class RoutingStopGroupMember {
  const RoutingStopGroupMember({
    required this.groupId,
    required this.stopUid,
  });

  final String groupId;
  final String stopUid;
}

/// Optional explicit BBI discount rule (applied ONLY when explicit data matches).
class ExplicitBbiDiscount {
  const ExplicitBbiDiscount({
    required this.fromSchemeId,
    required this.toSchemeId,
    required this.discountCents,
    this.discountOrder = BbiDiscountOrder.beforeConcession,
  });

  final String fromSchemeId;
  final String toSchemeId;
  final int discountCents;
  final BbiDiscountOrder discountOrder;
}

class WalkEstimate {
  const WalkEstimate({
    required this.fromId,
    required this.toId,
    required this.straightMeters,
    required this.effectiveMeters,
    required this.durationSec,
    required this.distanceSource,
    required this.isUrban,
    required this.badWeatherApplied,
    required this.slopeFactor,
    this.crossingPenaltySec = 0,
    this.verticalPenaltySec = 0,
  });

  final String fromId;
  final String toId;
  final double straightMeters;
  final double effectiveMeters;
  final int durationSec;
  final WalkDistanceSource distanceSource;
  final bool isUrban;
  final bool badWeatherApplied;
  final double slopeFactor;
  final int crossingPenaltySec;
  final int verticalPenaltySec;
}

sealed class JourneyLeg {
  const JourneyLeg();
  int get durationSec;
}

class WalkLeg extends JourneyLeg {
  const WalkLeg({
    required this.fromId,
    required this.toId,
    required this.fromLabel,
    required this.toLabel,
    required this.distanceMeters,
    required this.durationSec,
    required this.distanceSource,
    this.isTransfer = false,
    this.isMtrInterchange = false,
    this.isSameStopGroup = false,
    this.isCentroidFallback = false,
    this.badWeatherApplied = false,
    this.slopeFactor = 1.0,
    this.hardSlope = false,
    this.walkResult,
  });

  final String fromId;
  final String toId;
  final String fromLabel;
  final String toLabel;
  final double distanceMeters;
  @override
  final int durationSec;
  final WalkDistanceSource distanceSource;
  final bool isTransfer;
  final bool isMtrInterchange;
  final bool isSameStopGroup;
  final bool isCentroidFallback;
  final bool badWeatherApplied;
  final double slopeFactor;
  final bool hardSlope;
  final WalkResult? walkResult;

  WalkLeg copyWith({
    double? distanceMeters,
    int? durationSec,
    WalkDistanceSource? distanceSource,
    bool? badWeatherApplied,
    double? slopeFactor,
    bool? hardSlope,
    WalkResult? walkResult,
  }) {
    return WalkLeg(
      fromId: fromId,
      toId: toId,
      fromLabel: fromLabel,
      toLabel: toLabel,
      distanceMeters: distanceMeters ?? this.distanceMeters,
      durationSec: durationSec ?? this.durationSec,
      distanceSource: distanceSource ?? this.distanceSource,
      isTransfer: isTransfer,
      isMtrInterchange: isMtrInterchange,
      isSameStopGroup: isSameStopGroup,
      isCentroidFallback: isCentroidFallback,
      badWeatherApplied: badWeatherApplied ?? this.badWeatherApplied,
      slopeFactor: slopeFactor ?? this.slopeFactor,
      hardSlope: hardSlope ?? this.hardSlope,
      walkResult: walkResult ?? this.walkResult,
    );
  }
}

class TransitLeg extends JourneyLeg {
  const TransitLeg({
    required this.routeUid,
    required this.operatorCode,
    required this.mode,
    required this.routeCode,
    required this.bound,
    required this.routeClass,
    required this.fromStopUid,
    required this.fromStopName,
    required this.fromSeq,
    required this.toStopUid,
    required this.toStopName,
    required this.toSeq,
    required this.waitSec,
    required this.inVehicleSec,
    required this.fareCents,
    required this.fareKnown,
    this.adultFareCents,
    this.routeFullFareCents,
    this.fareSource = 'unknown',
    this.bbiAppliedCents = 0,
    this.bbiRuleId,
    this.bbiSourceId,
    this.bbiConfidence,
    this.bbiSourceUrl,
    this.concessionApplied = false,
    this.concessionExcluded = false,
    this.headwayEstimated = true,
    this.headwaySec,
    this.peakCongestionSec = 0,
    this.cautionBadges = const [],
    this.disruptionWarnings = const [],
    this.disruptionDelaySec = 0,
    this.isSuspended = false,
    this.ferryVariantCode,
    this.ferryFareClass,
    this.deluxeFareCents,
    this.deluxeConcessionExcluded = false,
    this.upperDeckFareCents,
    this.rideDistanceMeters,
    this.boardClock,
    this.alightClock,
    this.timeLabel = TimeLabel.estimated,
  });

  final String routeUid;
  final String operatorCode;
  final String mode;
  final String routeCode;
  final String bound;
  final RouteClass routeClass;
  final String fromStopUid;
  final String fromStopName;
  final int fromSeq;
  final String toStopUid;
  final String toStopName;
  final int toSeq;
  final int waitSec;
  final int inVehicleSec;

  /// Effective leg fare in HK cents under active [FareProfile]; null when unknown (NEVER 0).
  final int? fareCents;
  final bool fareKnown;

  /// Underlying adult fare in HK cents before concession/BBI (null when unknown).
  final int? adultFareCents;

  /// Full-route adult fare from origin (seq=1 to terminus) in HK cents (null when unknown).
  final int? routeFullFareCents;
  final String fareSource;
  final int bbiAppliedCents;
  final String? bbiRuleId;
  final String? bbiSourceId;
  final String? bbiConfidence;
  final String? bbiSourceUrl;

  /// True when the JoyYou $2/20% concession was applied to this leg.
  final bool concessionApplied;

  /// True when JoyYou mode is active but this leg is excluded (charged full adult fare).
  final bool concessionExcluded;
  final bool headwayEstimated;
  final int? headwaySec;
  final int peakCongestionSec;
  final List<String> cautionBadges;
  final List<String> disruptionWarnings;
  final int disruptionDelaySec;
  final bool isSuspended;
  final String? ferryVariantCode;
  final String? ferryFareClass;
  final int? deluxeFareCents;
  final bool deluxeConcessionExcluded;
  final int? upperDeckFareCents;

  /// Along-route cumulative hop distance in meters (sum of consecutive stop segments).
  final double? rideDistanceMeters;

  /// Evaluated wall-clock board / alight times (set by `ItineraryEvaluator`; null on legacy legs).
  final DateTime? boardClock;
  final DateTime? alightClock;
  final TimeLabel timeLabel;

  @override
  int get durationSec => waitSec + inVehicleSec;

  TransitLeg copyWith({
    int? waitSec,
    int? inVehicleSec,
    int? fareCents,
    bool clearFare = false,
    bool? fareKnown,
    int? adultFareCents,
    int? routeFullFareCents,
    String? fareSource,
    int? bbiAppliedCents,
    String? bbiRuleId,
    String? bbiSourceId,
    String? bbiConfidence,
    String? bbiSourceUrl,
    bool? concessionApplied,
    bool? concessionExcluded,
    bool? headwayEstimated,
    int? headwaySec,
    int? peakCongestionSec,
    String? ferryVariantCode,
    String? ferryFareClass,
    bool? deluxeConcessionExcluded,
    DateTime? boardClock,
    DateTime? alightClock,
  }) {
    return TransitLeg(
      routeUid: routeUid,
      operatorCode: operatorCode,
      mode: mode,
      routeCode: routeCode,
      bound: bound,
      routeClass: routeClass,
      fromStopUid: fromStopUid,
      fromStopName: fromStopName,
      fromSeq: fromSeq,
      toStopUid: toStopUid,
      toStopName: toStopName,
      toSeq: toSeq,
      waitSec: waitSec ?? this.waitSec,
      inVehicleSec: inVehicleSec ?? this.inVehicleSec,
      fareCents: clearFare ? null : (fareCents ?? this.fareCents),
      fareKnown: clearFare ? false : (fareKnown ?? this.fareKnown),
      adultFareCents: adultFareCents ?? this.adultFareCents,
      routeFullFareCents: routeFullFareCents ?? this.routeFullFareCents,
      fareSource: fareSource ?? this.fareSource,
      bbiAppliedCents: bbiAppliedCents ?? this.bbiAppliedCents,
      bbiRuleId: bbiRuleId ?? this.bbiRuleId,
      bbiSourceId: bbiSourceId ?? this.bbiSourceId,
      bbiConfidence: bbiConfidence ?? this.bbiConfidence,
      bbiSourceUrl: bbiSourceUrl ?? this.bbiSourceUrl,
      concessionApplied: concessionApplied ?? this.concessionApplied,
      concessionExcluded: concessionExcluded ?? this.concessionExcluded,
      headwayEstimated: headwayEstimated ?? this.headwayEstimated,
      headwaySec: headwaySec ?? this.headwaySec,
      peakCongestionSec: peakCongestionSec ?? this.peakCongestionSec,
      cautionBadges: cautionBadges,
      disruptionWarnings: disruptionWarnings,
      disruptionDelaySec: disruptionDelaySec,
      isSuspended: isSuspended,
      ferryVariantCode: ferryVariantCode ?? this.ferryVariantCode,
      ferryFareClass: ferryFareClass ?? this.ferryFareClass,
      deluxeFareCents: deluxeFareCents,
      deluxeConcessionExcluded: deluxeConcessionExcluded ?? this.deluxeConcessionExcluded,
      upperDeckFareCents: upperDeckFareCents,
      rideDistanceMeters: rideDistanceMeters,
      boardClock: boardClock ?? this.boardClock,
      alightClock: alightClock ?? this.alightClock,
      timeLabel: timeLabel,
    );
  }
}

class JourneyItinerary {
  const JourneyItinerary({
    required this.legs,
    required this.totalTimeSec,
    required this.totalWalkMeters,
    required this.totalWalkSec,
    required this.transfers,
    this.fareStatus = FareStatus.known,
    this.fareProfile = FareProfile.adult,
    this.generalizedCostSec,
    this.totalFareCents,
    this.knownFareSubtotalCents = 0,
    this.hasPremiumRoute = false,
    this.backtrackPenaltySec = 0,
    this.cautionBadges = const [],
    this.disruptionWarnings = const [],
    this.timeLabel = TimeLabel.estimated,
    required this.signature,
    this.tags = const {},
  });

  final List<JourneyLeg> legs;

  /// Honest wall-clock duration estimate (NEVER inflated with inconvenience score penalties).
  final int totalTimeSec;

  /// Generalized ranking score combining wall-clock time with boarding/transfer inconvenience,
  /// peak road congestion, GMB/bus full risk, low-frequency transfer risk, near-last-service
  /// buffer, and active disruption delay penalties.
  final int? generalizedCostSec;

  int get rankingScoreSec => generalizedCostSec ?? totalTimeSec;

  final double totalWalkMeters;
  final int totalWalkSec;
  final int transfers;

  /// Non-null only when ALL transit legs have known fares (NEVER 0 for unknown).
  final int? totalFareCents;
  final int knownFareSubtotalCents;
  final FareStatus fareStatus;
  final FareProfile fareProfile;
  final bool hasPremiumRoute;

  final int backtrackPenaltySec;
  final List<String> cautionBadges;
  final List<String> disruptionWarnings;
  final TimeLabel timeLabel;
  final String signature;

  /// Explicit reasons for de-prioritisation / caution (replaces the four boolean fallback pools).
  final Set<ItineraryTag> tags;

  Set<ItineraryTag> get effectiveTags => tags;

  /// Compatibility getters backed by [tags].
  bool get isHigherFareFallback => tags.contains(ItineraryTag.higherFare);
  bool get isWalkRadiusFallback => tags.contains(ItineraryTag.walkRadius);
  bool get isDisruptionDemoted => tags.contains(ItineraryTag.disrupted);
  bool get isShortWalkDominated => tags.contains(ItineraryTag.shortWalkDominated);

  int get transitLegCount => legs.whereType<TransitLeg>().length;

  List<TransitLeg> get transitLegs => legs.whereType<TransitLeg>().toList(growable: false);
  List<WalkLeg> get walkLegs => legs.whereType<WalkLeg>().toList(growable: false);
  int get totalBbiSavedCents => transitLegs.fold(0, (s, l) => s + l.bbiAppliedCents);
  bool get usesCommunityBbi => transitLegs.any(
        (l) => l.bbiConfidence == 'community_wiki' && l.bbiRuleId != null,
      );

  String get formattedFareLabel {
    if (fareStatus == FareStatus.unknown || totalFareCents == null) {
      return 'unknown';
    }
    return 'HK\$${(totalFareCents! / 100).toStringAsFixed(1)}';
  }

  JourneyItinerary copyWith({
    List<JourneyLeg>? legs,
    int? generalizedCostSec,
    int? backtrackPenaltySec,
    List<String>? cautionBadges,
    List<String>? disruptionWarnings,
    Set<ItineraryTag>? tags,
  }) {
    return JourneyItinerary(
      legs: legs ?? this.legs,
      totalTimeSec: totalTimeSec,
      generalizedCostSec: generalizedCostSec ?? this.generalizedCostSec,
      totalWalkMeters: totalWalkMeters,
      totalWalkSec: totalWalkSec,
      transfers: transfers,
      fareStatus: fareStatus,
      fareProfile: fareProfile,
      totalFareCents: totalFareCents,
      knownFareSubtotalCents: knownFareSubtotalCents,
      hasPremiumRoute: hasPremiumRoute,
      backtrackPenaltySec: backtrackPenaltySec ?? this.backtrackPenaltySec,
      cautionBadges: cautionBadges ?? this.cautionBadges,
      disruptionWarnings: disruptionWarnings ?? this.disruptionWarnings,
      timeLabel: timeLabel,
      signature: signature,
      tags: tags ?? this.tags,
    );
  }
}

class RoutingQuery {
  const RoutingQuery({
    required this.origin,
    required this.destination,
    required this.departureTime,
    this.isPublicHoliday = false,
    this.fareProfile = FareProfile.adult,
    this.config,
    this.disruptionOverlay = const DisruptionOverlay.empty(),
    this.disruptionNow,
    this.bbiNowUtc,
    this.allowedModes,
  });

  final VenueAnchor origin;
  final VenueAnchor destination;
  final DateTime departureTime;
  final bool isPublicHoliday;
  final FareProfile fareProfile;
  final RoutingConfig? config;

  /// Optional direction-aware DisruptionOverlay hook (empty by default in P1b; P2 plugs in live feeds).
  final DisruptionOverlay disruptionOverlay;

  /// Optional reference UTC timestamp for disruption TTL expiry evaluation (defaults to departureTime).
  final DateTime? disruptionNow;

  /// Optional reference UTC timestamp for fail-closed BBI `recheck_after`/effective window checks.
  final DateTime? bbiNowUtc;

  /// Optional set of allowed canonical mode buckets (`BUS`, `MTR`, `GMB`, `LRT`, `TRAM`, `FERRY`).
  /// Null or empty means all modes are allowed (#12).
  final Set<String>? allowedModes;
}

class RoutingFerryVariant {
  const RoutingFerryVariant({
    required this.routeCode,
    required this.bound,
    required this.fromStopCode,
    required this.toStopCode,
    required this.variantCode,
    required this.fareClass,
    required this.dayType,
    required this.fareFullCents,
    this.fareHalfCents,
    this.concessionEligible,
    this.durationMinSec,
    this.durationMaxSec,
    this.headwayMinSec,
    this.firstTime,
    this.lastTime,
    this.notes,
  });

  final String routeCode;
  final String bound;
  final String fromStopCode;
  final String toStopCode;
  final String variantCode; // 'ORD' | 'FAST'
  final String fareClass; // 'STD' | 'DELUXE'
  final String dayType; // 'WEEKDAY' | 'SAT' | 'SUN_PH'
  final int fareFullCents;
  final int? fareHalfCents;
  final bool? concessionEligible;
  final int? durationMinSec;
  final int? durationMaxSec;
  final int? headwayMinSec;
  final String? firstTime;
  final String? lastTime;
  final String? notes;

  String get segmentKey => '$routeCode|$bound|$fromStopCode|$toStopCode';
}

class RoutingStats {
  const RoutingStats({
    required this.elapsedMicros,
    required this.expandedStates,
    required this.prunedSchedule,
    required this.prunedBacktrack,
    required this.prunedDominance,
    required this.walkCacheHits,
    required this.walkCacheMisses,
    required this.candidatesBeforePareto,
  });

  final int elapsedMicros;
  final int expandedStates;
  final int prunedSchedule;
  final int prunedBacktrack;
  final int prunedDominance;
  final int walkCacheHits;
  final int walkCacheMisses;
  final int candidatesBeforePareto;
}

class RoutingResult {
  const RoutingResult({
    required this.itineraries,
    required this.stats,
    this.fallbackItineraries = const [],
    this.isTruncated = false,
    this.truncation,
  });

  final List<JourneyItinerary> itineraries;
  final RoutingStats stats;

  /// Isolated fallback itineraries (e.g. dominated higher-fare AEL/cross-harbour options).
  final List<JourneyItinerary> fallbackItineraries;

  /// True when the per-round search expansion budget truncated the frontier.
  final bool isTruncated;

  /// Structured truncation reason for the UI notice (null = search ran to completion).
  final TruncationInfo? truncation;
}

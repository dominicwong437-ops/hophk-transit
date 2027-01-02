// Pure-Dart Route Detail service-day status indicator & copy rules (Stage 2 / RC7).
//
// Re-exports [service_calendar.dart] so all existing callers share the single
// service-day clock and +24h wrap helper, and delegates status resolution to
// [ServiceStatusResolver].

import '../data/models.dart';
import '../service/service_status_resolver.dart';
import 'theme/hophk_theme.dart';

export '../service/service_calendar.dart';
export '../service/service_status_resolver.dart';

/// How the user navigated into Route Detail.
enum RouteDetailEntrySource {
  /// Entered from Search / Home / Favourites — ref time is current system time.
  searchRoute,

  /// Entered from Journey Planner — ref time is estimated arrival at boarding stop.
  planRoute,
}

/// Result of evaluating a route's status dot and second-line header copy.
class RouteServiceStatusResult {
  const RouteServiceStatusResult({
    required this.tone,
    required this.copy,
    this.isLastBus = false,
  });

  final ServiceStatusTone tone;
  final String copy;
  final bool isLastBus;
}

/// Computes the Route Detail second-line status indicator and dynamic copy via
/// [ServiceStatusResolver] (single source of truth across all screens).
RouteServiceStatusResult computeRouteServiceStatus({
  required String routeUid,
  required RouteDetailEntrySource entrySource,
  required DateTime referenceTime,
  required List<FirstLastInfo> firstLastRows,
  required List<FrequencyInfo> frequencies,
  List<FerryVariantInfo> ferryVariants = const [],
  String? ferryVariantCode,
  String mode = 'bus',
  int? stopOffsetSec,
  ServiceStatusTone? disruptionTone,
  String? specialArrangementLabel,
  String? etaRouteUid,
  String? etaDirection,
  String? routeDirection,
  int? boardingStopEtaCount,
  int? precedingStopsMaxEtaCount,
  bool isTerminusBoarding = false,
  bool hasActiveLiveEta = false,
}) {
  final etaMatchesRoute = (etaRouteUid == null || etaRouteUid == routeUid) &&
      (etaDirection == null ||
          routeDirection == null ||
          etaDirection.toUpperCase() == routeDirection.toUpperCase());

  final status = ServiceStatusResolver.resolve(
    routeUid: routeUid,
    mode: mode,
    referenceTime: referenceTime,
    firstLastRows: firstLastRows,
    frequencies: frequencies,
    ferryVariants: ferryVariants,
    ferryVariantCode: ferryVariantCode,
    stopOffsetSec: stopOffsetSec,
    boardingStopEtaCount: boardingStopEtaCount,
    precedingStopsMaxEtaCount: precedingStopsMaxEtaCount,
    isTerminusBoarding: isTerminusBoarding,
    isPlanEntry: entrySource == RouteDetailEntrySource.planRoute,
    etaMatchesRoute: etaMatchesRoute,
    hasActiveLiveEta: hasActiveLiveEta,
    explicitDisruptionTone: disruptionTone,
    specialArrangementLabel: specialArrangementLabel,
  );
  return RouteServiceStatusResult(
    tone: status.tone,
    copy: status.copy,
    isLastBus: status.isLastBus,
  );
}

/// Computes inline section-fare divider points keyed by the first stop `seq`
/// of each lower-fare segment (`seq > 1`).
Map<int, int> computeSectionFareDividers(List<SectionFareInfo> stages) {
  if (stages.isEmpty) return const {};
  final sorted = [...stages]..sort((a, b) => a.fromSeq.compareTo(b.fromSeq));
  final result = <int, int>{};
  int? prevFare;
  for (final s in sorted) {
    if (s.fareFullCents <= 0) continue;
    if (prevFare == null) {
      prevFare = s.fareFullCents;
      continue;
    }
    if (s.fareFullCents < prevFare && s.fromSeq > 1) {
      result[s.fromSeq] = s.fareFullCents;
      prevFare = s.fareFullCents;
    }
  }
  return result;
}

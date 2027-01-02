import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/database_manager.dart';
import '../data/models.dart';
import '../data/planner_state.dart';
import '../data/transit_repository.dart';
import '../disruptions/disruption_coordinator.dart';
import '../disruptions/disruption_models.dart';
import '../disruptions/typhoon_warning_service.dart';
import '../eta/eta_coordinator.dart';
import '../map/location_provider.dart';
import '../map/offline_map_manager.dart';
import '../map/offline_ped_graph_manager.dart';
import '../map/pedestrian_pathfinder.dart';
import '../eta/eta_models.dart';
import '../eta/eta_trust.dart';
import '../eta/tram_ferry_mappings.dart';
import '../map/route_shape.dart';
import '../places/place_models.dart';
import '../places/place_search_service.dart';
import '../reminders/journey_reminder_service.dart';
import '../routing/ferry_variant_logic.dart';
import '../routing/hk_public_holidays.dart';
import '../routing/mtr_exit_recommender.dart';
import '../routing/routing.dart';
import '../routing/sqlite_routing_loader.dart';
import '../routing/venue_entrance_loader.dart';
import '../routing/walk_penalty.dart';
import 'itinerary_presenter.dart';
import 'route_detail_screen.dart';
import 'route_service_status.dart';
import 'settings_screen.dart';
import 'theme/hophk_theme.dart';
import '../places/smart_search_utils.dart';
import 'timeline_formatters.dart';
import 'widgets/itinerary_card.dart';
import 'widgets/operator_badge.dart';
import 'widgets/ui_state_views.dart';
import 'widgets/unified_place_stop_picker.dart';
import 'widgets/walk_leg_map_sheet.dart';

export '../routing/ferry_variant_logic.dart' show PlannerRankMode;

/// Top-level isolate entry point so planning never blocks the UI thread on live DBs.
RoutingResult _runPlanInIsolate(
  (RoutingGraph, RoutingQuery, Map<String, WalkPenaltyProfile>, Map<String, double>) args,
) {
  final (graph, query, walkPenalties, stopElevations) = args;
  return JourneyRouter(
    graph,
    walkPenalties: walkPenalties,
    stopElevations: stopElevations,
  ).plan(query);
}

/// Top-level isolate dispatcher so the closure passed to [Isolate.run] captures
/// ONLY the sendable [args] record and NEVER `State`/`BuildContext`/completers.
Future<RoutingResult> planInIsolate(
  (RoutingGraph, RoutingQuery, Map<String, WalkPenaltyProfile>, Map<String, double>) args,
) =>
    Isolate.run(() => _runPlanInIsolate(args));

RoutingResult _runPlanInIsolateWithPedGraph(
  (
    RoutingGraph,
    RoutingQuery,
    Map<String, WalkPenaltyProfile>,
    Map<String, double>,
    PedestrianPathfinder?,
  ) args,
) {
  final (graph, query, walkPenalties, stopElevations, pathfinder) = args;
  return JourneyRouter(
    graph,
    walkPenalties: walkPenalties,
    stopElevations: stopElevations,
    walkEstimator:
        pathfinder != null ? PedGraphWalkEstimator(pathfinder: pathfinder) : null,
  ).plan(query);
}

Future<RoutingResult> planInIsolateWithPedGraph(
  (
    RoutingGraph,
    RoutingQuery,
    Map<String, WalkPenaltyProfile>,
    Map<String, double>,
    PedestrianPathfinder?,
  ) args,
) =>
    Isolate.run(() => _runPlanInIsolateWithPedGraph(args));

String _fmtDuration(int sec) {
  final mins = (sec / 60).ceil();
  if (mins < 60) return '$mins min';
  final h = mins ~/ 60;
  final m = mins % 60;
  return '${h}h ${m}m';
}

/// Offline-first Journey Planner screen (T14 / P1b exit).
///
/// Uses the pure-Dart [JourneyRouter] on DDL v2 static data (with graph caching keyed
/// by DB `dataVersion` and isolate execution for large live graphs), then optionally
/// enriches top-K transit legs with fault-isolated direct Tier-A ETAs via [EtaCoordinator].
class JourneyPlannerScreen extends StatefulWidget {
  const JourneyPlannerScreen({
    super.key,
    required this.databaseManager,
    required this.repository,
    required this.etaCoordinator,
    this.initialGraph,
    this.initialOrigin,
    this.initialDestination,
    this.initialDepartureTime,
    this.initialResult,
    this.disruptionOverlay = const DisruptionOverlay.empty(),
    this.enableEtaEnrichment = true,
    this.placeSearchService,
    this.disruptionCoordinator,
    this.typhoonWarningService,
    this.initialTyphoonWarning,
    this.externalOrigin,
    this.externalDestination,
    this.externalOriginPlace,
    this.externalDestinationPlace,
    this.externalEndpointSeq = 0,
    this.autoRefreshInterval = kEtaAutoRefreshInterval,
    this.nowFn,
    this.reminderController,
    this.locationProvider = const GeolocatorLocationProvider(),
    this.initialFerryVariants,
    this.offlineMapManager,
    this.offlinePedGraphManager,
    this.walkEstimator,
    this.isPublicHoliday,
    this.onOpenSettings,
    this.dbRevision = 0,
  });

  final DatabaseManager databaseManager;
  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;
  final OfflineMapManager? offlineMapManager;
  final OfflinePedGraphManager? offlinePedGraphManager;
  final WalkEstimator? walkEstimator;
  final VoidCallback? onOpenSettings;
  final int dbRevision;

  /// Optional override for HK public holiday timetable mode.
  /// When null, automatically computed from departure date via
  /// [isHkPublicHolidayOrSunday].
  final bool? isPublicHoliday;

  /// Optional preloaded graph (used in tests / pre-warmed sessions).
  final RoutingGraph? initialGraph;
  final TransitStop? initialOrigin;
  final TransitStop? initialDestination;
  final DateTime? initialDepartureTime;
  final RoutingResult? initialResult;
  final DisruptionOverlay disruptionOverlay;
  final bool enableEtaEnrichment;

  /// Optional shared Tier-A HK gov place search service (defaults to an owned instance).
  final PlaceSearchService? placeSearchService;

  /// Optional shared live Tier-A disruption coordinator (injected from HopHkApp or tests).
  final DisruptionCoordinator? disruptionCoordinator;

  /// Optional Tier-A HKO warnsum service for T22 typhoon island-return advisories.
  final TyphoonWarningService? typhoonWarningService;

  /// Optional initial typhoon warning state (used in tests / goldens).
  final TyphoonWarningState? initialTyphoonWarning;

  /// Optional external stop/place override from the Nearby/Map tab.
  /// Increment [externalEndpointSeq] whenever a new endpoint is pushed.
  final TransitStop? externalOrigin;
  final TransitStop? externalDestination;
  final PlaceResult? externalOriginPlace;
  final PlaceResult? externalDestinationPlace;
  final int externalEndpointSeq;

  /// Foreground-only ETA auto-refresh interval (T28: 60s).
  final Duration autoRefreshInterval;

  /// Injectable clock for deterministic trust/staleness tests.
  final DateTime Function()? nowFn;

  /// Optional opt-in alighting & leave-by reminder controller (T29).
  final JourneyReminderController? reminderController;

  /// Injectable foreground-only GPS provider for Origin locate button (UI-S4b).
  final LocationProvider locationProvider;

  /// Optional preloaded ferry vessel/class variants keyed by itinerary signature (UI-S4c).
  final Map<String, List<FerryVariantOption>>? initialFerryVariants;

  @override
  State<JourneyPlannerScreen> createState() => _JourneyPlannerScreenState();
}

class _JourneyPlannerScreenState extends State<JourneyPlannerScreen>
    with WidgetsBindingObserver {
  late final PlaceSearchService _placeSearchService;
  late final JourneyReminderController _reminderController;
  int _leaveByBufferMin = 3;

  TransitStop? _origin;
  TransitStop? _destination;
  PlaceResult? _originPlace;
  PlaceResult? _destinationPlace;
  late DateTime _departureTime;
  bool _useCustomDeparture = false;
  double _walkSpeedMps = AppPreferencesController.defaultWalkSpeedMps;
  bool? _badWeatherOverride;
  bool _restoredPlannerState = false;
  PlannerRankMode _rankMode = PlannerRankMode.recommended;
  Set<String> _allowedModes = Set<String>.from(kAllPlannerModes);
  final Map<String, WalkResult> _refinedWalkOverrides = <String, WalkResult>{};
  final Set<String> _expandedSignatures = <String>{};
  final Map<String, String> _selectedFerryVariantBySig = <String, String>{};
  String? _autoExpandedFirstSig;
  FareProfile _fareProfile = FareProfile.adult;
  bool _userOverrodeFareProfile = false;
  bool _lastLargeTextMode = false;
  int _lastPlannerResetSeq = -1;

  RoutingGraph? _cachedGraph;
  String? _cachedVersion;
  Map<String, List<MtrExitPoint>> _mtrExitsByStation = const {};
  List<VenueRecord> _venueEntrances = const [];
  Map<String, WalkPenaltyProfile> _walkPenalties = const {};
  Map<String, double> _stopElevations = const {};
  VenueAnchor? _plannedOriginAnchor;
  VenueAnchor? _plannedDestAnchor;
  String? _plannedOriginLabel;
  String? _plannedDestLabel;
  bool _planning = false;
  String? _error;
  RoutingResult? _result;
  DisruptionSnapshot? _disruptionSnapshot;
  late TyphoonWarningState _typhoonWarning;

  final Map<String, EtaResult> _legEtas = {};
  bool _enrichingEta = false;
  bool _appInForeground = true;
  Timer? _etaRefreshTimer;
  int _planGen = 0;

  DateTime _now() => (widget.nowFn ?? DateTime.now)();

  void _onReminderChanged() {
    if (mounted) setState(() {});
  }

  void _onPedGraphChanged() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _typhoonWarning = widget.initialTyphoonWarning ?? TyphoonWarningState.clear;
    _placeSearchService = widget.placeSearchService ?? PlaceSearchService();
    _reminderController = widget.reminderController ??
        JourneyReminderController(
          locationSource: const GeolocatorReminderLocationSource(),
          notifier: const PlatformReminderNotifier(),
          nowFn: widget.nowFn,
        );
    _reminderController.addListener(_onReminderChanged);
    widget.offlinePedGraphManager?.addListener(_onPedGraphChanged);
    _origin = widget.externalOrigin ?? widget.initialOrigin;
    _originPlace = widget.externalOrigin == null ? widget.externalOriginPlace : null;
    if (widget.typhoonWarningService != null) {
      _refreshTyphoonWarning();
    }
    _destination = widget.externalDestination ?? widget.initialDestination;
    _destinationPlace =
        widget.externalDestination == null ? widget.externalDestinationPlace : null;
    _departureTime = widget.initialDepartureTime ?? DateTime.now();
    _useCustomDeparture = widget.initialDepartureTime != null &&
        widget.initialDepartureTime!.difference(_now()).inMinutes.abs() >= 5;
    _cachedGraph = widget.initialGraph;
    _result = widget.initialResult;
    if (widget.disruptionCoordinator != null) {
      _disruptionSnapshot = widget.disruptionCoordinator!.currentSnapshot;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refreshDisruptions();
      });
    }
    if (_result != null && widget.enableEtaEnrichment) {
      final gen = _planGen;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && gen == _planGen) {
          _enrichTopItineraries(_result!.itineraries, gen);
        }
      });
      _startEtaRefreshTimer();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (active == _appInForeground) return;
    _appInForeground = active;
    if (active) {
      _startEtaRefreshTimer();
      if (_result != null && widget.enableEtaEnrichment && _isRouteVisible()) {
        unawaited(_enrichTopItineraries(_result!.itineraries, _planGen));
      }
    } else {
      _stopEtaRefreshTimer();
    }
  }

  bool _isRouteVisible() {
    if (!mounted) return false;
    final route = ModalRoute.of(context);
    return route == null || route.isCurrent;
  }

  void _startEtaRefreshTimer() {
    _stopEtaRefreshTimer();
    if (!_appInForeground || !widget.enableEtaEnrichment) return;
    if (widget.autoRefreshInterval <= Duration.zero) return;
    _etaRefreshTimer = Timer.periodic(widget.autoRefreshInterval, (_) {
      if (!mounted || !_appInForeground || !_isRouteVisible()) return;
      if (_result == null || _enrichingEta) return;
      unawaited(_enrichTopItineraries(_result!.itineraries, _planGen));
    });
  }

  void _stopEtaRefreshTimer() {
    _etaRefreshTimer?.cancel();
    _etaRefreshTimer = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final prefs = AppPreferencesScope.maybeOf(context);
    if (prefs != null && _walkSpeedMps != prefs.walkSpeedMps) {
      _walkSpeedMps = prefs.walkSpeedMps;
    }
    if (prefs != null && _lastPlannerResetSeq != prefs.plannerResetSeq) {
      final isFirstInit = _lastPlannerResetSeq == -1;
      _lastPlannerResetSeq = prefs.plannerResetSeq;
      if (!isFirstInit) {
        _origin = null;
        _destination = null;
        _originPlace = null;
        _destinationPlace = null;
        _plannedOriginAnchor = null;
        _plannedDestAnchor = null;
        _plannedOriginLabel = null;
        _plannedDestLabel = null;
        _result = null;
        _legEtas.clear();
        _expandedSignatures.clear();
        _autoExpandedFirstSig = null;
        _error = null;
      }
    }
    if (!_restoredPlannerState && prefs != null) {
      _restoredPlannerState = true;
      final store = prefs.plannerState;
      if (widget.externalOrigin == null &&
          widget.initialOrigin == null &&
          _origin == null &&
          _originPlace == null &&
          store.lastOrigin != null) {
        _applyPlannerEndpoint(store.lastOrigin!, isOrigin: true);
      }
      if (widget.externalDestination == null &&
          widget.initialDestination == null &&
          _destination == null &&
          _destinationPlace == null &&
          store.lastDest != null) {
        _applyPlannerEndpoint(store.lastDest!, isOrigin: false);
      }
      if (!_userOverrodeFareProfile) {
        if (store.settings.fareProfile == 'joyYou') {
          _fareProfile = FareProfile.joyYou;
        } else if (store.settings.fareProfile == 'adult') {
          _fareProfile = FareProfile.adult;
        }
      }
      _rankMode = switch (store.settings.rankingMode) {
        'fastest' => PlannerRankMode.fastest,
        'cheapest' => PlannerRankMode.cheapest,
        'fewestTransfers' => PlannerRankMode.fewestTransfers,
        'leastWalking' => PlannerRankMode.leastWalking,
        _ => PlannerRankMode.recommended,
      };
      final savedModes = store.settings.allowedModes;
      if (savedModes != null && savedModes.isNotEmpty) {
        final valid = savedModes.where((m) => kAllPlannerModes.contains(m)).toSet();
        if (valid.isNotEmpty) _allowedModes = valid;
      }
    }
    final largeOn = prefs?.largeTextMode ?? false;
    if (largeOn && !_lastLargeTextMode && !_userOverrodeFareProfile) {
      _fareProfile = FareProfile.joyYou;
    }
    _lastLargeTextMode = largeOn;
  }

  bool get _effectiveBadWeather =>
      _badWeatherOverride ?? _typhoonWarning.hasAnyAdvisory;

  bool get _isDepartNow => !_useCustomDeparture;

  bool get _effectiveIsPublicHoliday =>
      widget.isPublicHoliday ?? isHkPublicHolidayOrSunday(_departureTime);

  Future<void> _showInfoDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('planner_info_dialog'),
        title: const Text('Fare, BBI & ETA Notes'),
        content: const SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Community BBI Attribution',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                'Community BBI data © Hong Kong Bus/Rail Wiki contributors (CC BY-SA). Primary operator BBI rules override wiki rules.',
              ),
              SizedBox(height: 12),
              Text(
                'Known BBI Gaps (Excluded)',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                'Includes known operator BBI rules plus wiki cross-op rules (KMB↔TRAM, KMB↔AMS GMB [JoyYou excluded], select MTR↔GMB). Unverified, expired, or gap schemes are excluded (NLB internal, non-AMS GMB, MTR↔bus/AEL, kaito, Ferry).',
              ),
              SizedBox(height: 12),
              Text(
                'Alighting & ETA Semantics',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                'Estimated arrival (est. HH:MM) = catchable boarding ETA or departure + modelled in-vehicle time. Alighting-stop next-bus lists are never shown as your bus arrival. Stale ETAs are never used to filter departures.',
              ),
              SizedBox(height: 12),
              Text(
                'MTR Exit Coordinates',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                kMtrExitAttribution,
                key: Key('planner_mtr_exit_attribution'),
              ),
              SizedBox(height: 12),
              Text(
                'Route Geometry',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                kRouteShapeAttribution,
                key: Key('planner_route_shape_attribution'),
              ),
              SizedBox(height: 6),
              Text(
                kWaypointsAttributionZh,
                key: Key('planner_waypoints_attribution'),
              ),
              SizedBox(height: 6),
              Text(
                kOsmRouteShapeAttributionZh,
                key: Key('planner_osm_attribution'),
              ),
              SizedBox(height: 12),
              Text(
                '步行路線',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                '地政總署三維行人路網',
                key: Key('planner_ped_route_attribution'),
              ),
            ],
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<DisruptionSnapshot?> _refreshDisruptions() async {
    final coord = widget.disruptionCoordinator;
    if (coord == null) return null;
    final snap = await coord.refresh();
    if (mounted) {
      setState(() => _disruptionSnapshot = snap);
    }
    return snap;
  }

  DisruptionOverlay _effectiveOverlay(DisruptionSnapshot? snap) {
    final liveNotices = snap?.overlay.notices ?? const <DisruptionNotice>[];
    final extraNotices = widget.disruptionOverlay.notices;
    if (liveNotices.isEmpty) return widget.disruptionOverlay;
    if (extraNotices.isEmpty) return snap!.overlay;
    return DisruptionOverlay(notices: [...liveNotices, ...extraNotices]);
  }

  @override
  void dispose() {
    _stopEtaRefreshTimer();
    _reminderController.removeListener(_onReminderChanged);
    widget.offlinePedGraphManager?.removeListener(_onPedGraphChanged);
    if (widget.reminderController == null) {
      _reminderController.dispose();
    }
    WidgetsBinding.instance.removeObserver(this);
    if (widget.placeSearchService == null) {
      _placeSearchService.dispose();
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant JourneyPlannerScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dbRevision != widget.dbRevision) {
      _cachedGraph = null;
      _cachedVersion = null;
    }
    if (oldWidget.offlinePedGraphManager != widget.offlinePedGraphManager) {
      oldWidget.offlinePedGraphManager?.removeListener(_onPedGraphChanged);
      widget.offlinePedGraphManager?.addListener(_onPedGraphChanged);
    }
    if (widget.externalEndpointSeq != oldWidget.externalEndpointSeq) {
      setState(() {
        if (widget.externalOrigin != null) {
          _origin = widget.externalOrigin;
          _originPlace = null;
        } else if (widget.externalOriginPlace != null) {
          _origin = null;
          _originPlace = widget.externalOriginPlace;
        }
        if (widget.externalDestination != null) {
          _destination = widget.externalDestination;
          _destinationPlace = null;
        } else if (widget.externalDestinationPlace != null) {
          _destination = null;
          _destinationPlace = widget.externalDestinationPlace;
        }
        _result = null;
        _legEtas.clear();
        _expandedSignatures.clear();
        _autoExpandedFirstSig = null;
        _error = null;
      });
    }
  }

  Future<RoutingGraph> _getGraph() async {
    final version = widget.databaseManager.currentVersionInfo.dataVersion;
    if (_cachedGraph != null && (_cachedVersion == version || widget.initialGraph != null)) {
      return _cachedGraph!;
    }
    final db = widget.databaseManager.database;
    final loaded = await loadRoutingGraphFromDb(db);
    final exits = await loadMtrExitsSafely(db);
    final venues = await loadVenueEntrancesSafely(db);
    final penalties = await loadWalkPenaltiesSafely(db);
    final elevations = await loadStopElevationsSafely(db);
    _cachedGraph = loaded;
    _mtrExitsByStation = exits;
    _venueEntrances = venues;
    _walkPenalties = penalties;
    _stopElevations = elevations;
    _cachedVersion = version;
    return loaded;
  }

  VenueAnchor _stopToAnchor(TransitStop stop, String role) {
    final op = stop.operatorCode.trim().toUpperCase();
    if ((op == 'MTR' || op == 'AEL') && _mtrExitsByStation.isNotEmpty) {
      final stCode = stop.stopCode.trim().toUpperCase();
      final exits = _mtrExitsByStation[stCode];
      if (exits != null && exits.isNotEmpty) {
        return VenueAnchor(
          id: '$role:${stop.stopUid}',
          nameEn: stop.nameEn.isNotEmpty ? stop.nameEn : stop.stopUid,
          nameZh: stop.nameZh.isNotEmpty ? stop.nameZh : null,
          entrances: [
            for (final e in exits)
              EntrancePoint(
                id: '$role:${stop.stopUid}:exit:${e.exitCode}',
                lat: e.lat,
                lon: e.lon,
                labelEn: '${stop.nameEn} Exit ${e.exitCode}',
                labelZh: '${stop.nameZh.isNotEmpty ? stop.nameZh : stop.nameEn} ${e.exitCode}出口',
              ),
          ],
          isCentroidFallback: false,
        );
      }
    }
    return VenueAnchor.centroid(
      id: '$role:${stop.stopUid}',
      nameEn: stop.nameEn.isNotEmpty ? stop.nameEn : stop.stopUid,
      nameZh: stop.nameZh.isNotEmpty ? stop.nameZh : null,
      lat: stop.lat,
      lon: stop.lon,
    );
  }

  void _applyPlannerEndpoint(PlannerEndpoint ep, {required bool isOrigin}) {
    if (ep.stopId != null && ep.stopId!.isNotEmpty && !ep.isGps) {
      final stop = TransitStop(
        stopUid: ep.stopId!,
        operatorCode: ep.stopId!.split(':').first,
        mode: '',
        stopCode: ep.stopId!.split(':').last,
        nameZh: ep.displayLabel,
        nameEn: ep.displayLabel,
        lat: ep.lat,
        lon: ep.lng,
      );
      if (isOrigin) {
        _origin = stop;
        _originPlace = null;
      } else {
        _destination = stop;
        _destinationPlace = null;
      }
      return;
    }
    final place = PlaceResult(
      id: ep.isGps ? 'gps' : 'hist_${ep.lat}_${ep.lng}',
      nameEn: ep.displayLabel,
      nameZh: ep.displayLabel,
      addressEn: '',
      addressZh: '',
      districtEn: '',
      districtZh: '',
      lat: ep.lat,
      lon: ep.lng,
      sourceId: ep.isGps ? 'gps' : 'history',
      sourceLabel: ep.isGps ? 'GPS' : '最近規劃',
    );
    if (isOrigin) {
      _origin = null;
      _originPlace = place;
    } else {
      _destination = null;
      _destinationPlace = place;
    }
  }

  PlannerEndpoint? _toPlannerEndpoint({required bool isOrigin}) {
    final stop = isOrigin ? _origin : _destination;
    final place = isOrigin ? _originPlace : _destinationPlace;
    if (stop != null) {
      final label = stop.nameZh.isNotEmpty ? stop.nameZh : stop.nameEn;
      return PlannerEndpoint(
        label: label,
        lat: stop.lat,
        lng: stop.lon,
        isGps: false,
        stopId: stop.stopUid,
      );
    }
    if (place != null) {
      final isGps = place.sourceId == 'gps' || place.id == 'gps';
      return PlannerEndpoint(
        label: isGps ? '目前位置' : place.displayName,
        lat: place.lat,
        lng: place.lon,
        isGps: isGps,
      );
    }
    return null;
  }

  void _persistPlannerSettings() {
    final prefs = AppPreferencesScope.maybeOf(context);
    if (prefs == null) return;
    final rankingName = switch (_rankMode) {
      PlannerRankMode.recommended => 'recommended',
      PlannerRankMode.fastest => 'fastest',
      PlannerRankMode.cheapest => 'cheapest',
      PlannerRankMode.fewestTransfers => 'fewestTransfers',
      PlannerRankMode.leastWalking => 'leastWalking',
    };
    final persistedModes = _allowedModes.length == kAllPlannerModes.length
        ? null
        : _allowedModes.toList(growable: false);
    unawaited(
      prefs.savePlannerSettings(
        PlannerSettings(
          fareProfile: _fareProfile == FareProfile.joyYou ? 'joyYou' : 'adult',
          departMode: _useCustomDeparture ? 'custom' : 'now',
          rankingMode: rankingName,
          allowedModes: persistedModes,
        ),
      ),
    );
  }

  void _applyHistoryEntry(PlannerHistoryEntry entry) {
    setState(() {
      _applyPlannerEndpoint(entry.origin, isOrigin: true);
      _applyPlannerEndpoint(entry.dest, isOrigin: false);
      _result = null;
      _legEtas.clear();
      _error = null;
    });
    unawaited(_planJourney());
  }

  VenueAnchor? _resolveEndpointAnchor({required bool isOrigin}) {
    final stop = isOrigin ? _origin : _destination;
    final place = isOrigin ? _originPlace : _destinationPlace;
    final role = isOrigin ? 'orig' : 'dest';
    if (stop != null) return _stopToAnchor(stop, role);
    if (place != null) {
      final matched = matchVenueAnchor(
        role: role,
        placeId: place.id,
        nameZh: place.nameZh,
        nameEn: place.nameEn,
        lat: place.lat,
        lon: place.lon,
        venues: _venueEntrances,
      );
      if (matched != null) return matched;
      return place.toVenueAnchor(role);
    }
    return null;
  }

  void _clearPlannedResults() {
    _result = null;
    _legEtas.clear();
    _refinedWalkOverrides.clear();
    _expandedSignatures.clear();
    _autoExpandedFirstSig = null;
    _plannedOriginAnchor = null;
    _plannedDestAnchor = null;
    _plannedOriginLabel = null;
    _plannedDestLabel = null;
  }

  void _swapEndpoints() {
    setState(() {
      final tmpStop = _origin;
      final tmpPlace = _originPlace;
      _origin = _destination;
      _originPlace = _destinationPlace;
      _destination = tmpStop;
      _destinationPlace = tmpPlace;
      _clearPlannedResults();
      _error = null;
    });
  }

  Future<void> _pickStop({required bool isOrigin}) async {
    final picked = await showUnifiedPlaceStopPicker(
      context,
      repository: widget.repository,
      placeSearchService: _placeSearchService,
      title: isOrigin ? '選擇起點或地點' : '選擇目的地或地點',
      placesOnly: true,
    );
    if (picked == null || !mounted) return;
    setState(() {
      switch (picked) {
        case StopSelection(:final stop):
          if (isOrigin) {
            _origin = stop;
            _originPlace = null;
          } else {
            _destination = stop;
            _destinationPlace = null;
          }
        case PlaceSelection(:final place):
          if (isOrigin) {
            _origin = null;
            _originPlace = place;
          } else {
            _destination = null;
            _destinationPlace = place;
          }
      }
      _clearPlannedResults();
      _error = null;
    });
  }

  Future<void> _pickDateTime() async {
    final pickedDate = await showDatePicker(
      context: context,
      initialDate: _departureTime,
      firstDate: DateTime(2025, 1, 1),
      lastDate: DateTime(2030, 12, 31),
    );
    if (pickedDate == null || !mounted) return;
    final pickedTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_departureTime),
    );
    if (!mounted) return;
    setState(() {
      _useCustomDeparture = true;
      _departureTime = DateTime(
        pickedDate.year,
        pickedDate.month,
        pickedDate.day,
        pickedTime?.hour ?? _departureTime.hour,
        pickedTime?.minute ?? _departureTime.minute,
      );
    });
    _persistPlannerSettings();
    if (_resolveEndpointAnchor(isOrigin: true) != null &&
        _resolveEndpointAnchor(isOrigin: false) != null) {
      unawaited(_planJourney());
    }
  }

  void _selectDepartNow() {
    setState(() {
      _useCustomDeparture = false;
      _departureTime = _now();
    });
    _persistPlannerSettings();
    if (_resolveEndpointAnchor(isOrigin: true) != null &&
        _resolveEndpointAnchor(isOrigin: false) != null) {
      unawaited(_planJourney());
    }
  }

  Future<void> _planJourney() async {
    final hasOrigin = _origin != null || _originPlace != null;
    final hasDest = _destination != null || _destinationPlace != null;
    if (!hasOrigin || !hasDest) {
      setState(() => _error = '請先選擇起點及目的地。');
      return;
    }

    final gen = ++_planGen;
    final effectiveDepart = _useCustomDeparture ? _departureTime : _now();
    setState(() {
      if (!_useCustomDeparture) {
        _departureTime = effectiveDepart;
      }
      _planning = true;
      _error = null;
      _result = null;
      _legEtas.clear();
      _refinedWalkOverrides.clear();
      _expandedSignatures.clear();
      _autoExpandedFirstSig = null;
      _enrichingEta = false;
    });

    try {
      final results = await Future.wait([
        _getGraph(),
        _refreshDisruptions(),
        _refreshTyphoonWarning(),
        if (widget.walkEstimator == null &&
            widget.offlinePedGraphManager != null &&
            widget.offlinePedGraphManager!.state.isReady)
          widget.offlinePedGraphManager!.loadPathfinder()
        else
          Future<PedestrianPathfinder?>.value(null),
      ]);
      if (!mounted || gen != _planGen) return;
      final graph = results[0] as RoutingGraph;
      final snap = results[1] as DisruptionSnapshot?;
      final pf = results[3] as PedestrianPathfinder?;
      final origAnchor = _resolveEndpointAnchor(isOrigin: true);
      final destAnchor = _resolveEndpointAnchor(isOrigin: false);
      if (origAnchor == null || destAnchor == null) {
        setState(() {
          _planning = false;
          _error = '請先選擇起點及目的地。';
        });
        return;
      }
      final snapOrigLabel = _origin?.nameZh.isNotEmpty == true
          ? _origin!.nameZh
          : (_origin?.nameEn ?? _originPlace?.displayName);
      final snapDestLabel = _destination?.nameZh.isNotEmpty == true
          ? _destination!.nameZh
          : (_destination?.nameEn ?? _destinationPlace?.displayName);
      final query = RoutingQuery(
        origin: origAnchor,
        destination: destAnchor,
        departureTime: effectiveDepart,
        isPublicHoliday: _effectiveIsPublicHoliday,
        fareProfile: _fareProfile,
        disruptionOverlay: _effectiveOverlay(snap),
        allowedModes: _allowedModes.length == kAllPlannerModes.length
            ? null
            : Set<String>.from(_allowedModes),
        config: RoutingConfig(
          walkSpeedMps: _walkSpeedMps,
          badWeather: _effectiveBadWeather,
        ),
      );

      // Run in a background isolate on large live-scale graphs to keep UI jank-free.
      final RoutingResult res;
      if (graph.stops.length > 200 && widget.walkEstimator == null) {
        final pen = _walkPenalties;
        final elev = _stopElevations;
        res = await planInIsolateWithPedGraph((graph, query, pen, elev, pf));
      } else {
        res = JourneyRouter(
          graph,
          walkPenalties: _walkPenalties,
          stopElevations: _stopElevations,
          walkEstimator: widget.walkEstimator ??
              (pf != null ? PedGraphWalkEstimator(pathfinder: pf) : null),
        ).plan(query);
      }

      if (!mounted || gen != _planGen) return;
      setState(() {
        _plannedOriginAnchor = origAnchor;
        _plannedDestAnchor = destAnchor;
        _plannedOriginLabel = snapOrigLabel;
        _plannedDestLabel = snapDestLabel;
        _result = res;
        _planning = false;
      });
      final prefs = AppPreferencesScope.maybeOf(context);
      final origEp = _toPlannerEndpoint(isOrigin: true);
      final destEp = _toPlannerEndpoint(isOrigin: false);
      if (prefs != null && origEp != null && destEp != null) {
        unawaited(prefs.savePlannerEndpoints(origEp, destEp));
        unawaited(prefs.recordPlannerHistory(origEp, destEp));
      }

      // Live ETA enrichment runs asynchronously after offline results render (never blocks!).
      if (widget.enableEtaEnrichment && res.itineraries.isNotEmpty) {
        _enrichTopItineraries(res.itineraries, gen);
        _startEtaRefreshTimer();
      } else {
        _stopEtaRefreshTimer();
      }
    } catch (e, st) {
      debugPrint('[JourneyPlanner] planning failed: $e\n$st');
      if (!mounted || gen != _planGen) return;
      setState(() {
        _planning = false;
        _error = '暫時無法計算路線，請稍後再試。';
      });
    }
  }

  String _etaKey(TransitLeg leg) => '${leg.routeUid}|${leg.fromStopUid}';

  Future<void> _enrichTopItineraries(
    List<JourneyItinerary> itineraries,
    int gen,
  ) async {
    if (_enrichingEta) return;
    final graph = _cachedGraph;
    final queryByKey = <String, EtaQuery>{};
    for (final it in itineraries) {
      for (final leg in it.transitLegs) {
        final key = _etaKey(leg);
        if (queryByKey.containsKey(key)) continue;
        final stop = graph?.stops[leg.fromStopUid];
        final route = graph?.routes[leg.routeUid];
        final stopCode = stop?.stopCode ?? leg.fromStopUid.split(':').last;
        final supportsEta = leg.operatorCode != 'LRTFeeder' &&
            (leg.operatorCode != 'FERRY' ||
                isFerryEtaSupported(
                  leg.routeCode,
                  leg.bound,
                  stopCode: stopCode,
                )) &&
            (leg.operatorCode != 'TRAM' || isTramEtaSupported(stopCode));
        queryByKey[key] = EtaQuery(
          operatorCode: leg.operatorCode,
          routeCode: leg.routeCode,
          bound: leg.bound,
          stopCode: stopCode,
          stopUid: leg.fromStopUid,
          svcType: route?.svcType ?? '1',
          hasEta: supportsEta,
          seq: leg.fromSeq,
          origEn: route?.origEn ?? '',
          destEn: route?.destEn ?? '',
          origZh: route?.origZh ?? '',
          destZh: route?.destZh ?? '',
        );
      }
    }
    if (queryByKey.isEmpty) return;
    if (mounted && gen == _planGen) setState(() => _enrichingEta = true);

    final keys = queryByKey.keys.toList(growable: false);
    final queries = keys.map((k) => queryByKey[k]!).toList(growable: false);
    try {
      final results = await widget.etaCoordinator.fetchBatch(queries);
      if (!mounted || gen != _planGen) return;
      final coord = widget.disruptionCoordinator;
      if (coord != null) {
        for (var i = 0; i < queries.length; i++) {
          final q = queries[i];
          final r = results[i];
          final op = q.operatorCode.toUpperCase();
          if (op == 'MTR' || op == 'AEL') {
            final delayed = r.entries.any((e) => e.isDelayed) ||
                (r.message?.toLowerCase().contains('service delayed') ?? false);
            if (delayed) {
              coord.recordMtrDelaySignal(
                lineCode: q.routeCode,
                operatorCode: op,
                isDelay: true,
              );
            }
          }
        }
      }
      setState(() {
        for (var i = 0; i < keys.length; i++) {
          final incoming = results[i];
          final existing = _legEtas[keys[i]];
          // Keep last good ETA on transient error so age grows instead of blanking.
          if (incoming.status == EtaStatus.error &&
              existing != null &&
              existing.entries.isNotEmpty) {
            continue;
          }
          _legEtas[keys[i]] = incoming;
        }
        if (coord != null) {
          _disruptionSnapshot = coord.currentSnapshot;
        }
        _enrichingEta = false;
      });
    } catch (_) {
      // Fault-isolated: offline journey results stay completely usable.
      if (mounted && gen == _planGen) setState(() => _enrichingEta = false);
    }
  }

  static String _fmtTime(DateTime dt) {
    final d = '${dt.month.toString().padLeft(2, '0')}/${dt.day.toString().padLeft(2, '0')}';
    final t = '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    return '$d $t';
  }

  static String _stopDisplay(TransitStop? stop, String placeholder) {
    if (stop == null) return placeholder;
    final raw = stop.nameZh.isNotEmpty ? stop.nameZh : stop.nameEn;
    return simplifyTransitDisplayName(stripConcessionParenthetical(raw));
  }

  /// Resolves a stop/place ID to its Traditional Chinese primary name when
  /// available in the loaded graph or selected origin/destination.
  String _zhStopLabel(String id, String fallback) {
    String clean(String raw) =>
        simplifyTransitDisplayName(stripConcessionParenthetical(raw));

    if (id.isNotEmpty) {
      final gStop = (_cachedGraph ?? widget.initialGraph)?.stops[id];
      if (gStop != null && gStop.nameZh.trim().isNotEmpty) {
        return clean(gStop.nameZh.trim());
      }
      if (_origin != null &&
          _origin!.stopUid == id &&
          _origin!.nameZh.trim().isNotEmpty) {
        return clean(_origin!.nameZh.trim());
      }
      if (_destination != null &&
          _destination!.stopUid == id &&
          _destination!.nameZh.trim().isNotEmpty) {
        return clean(_destination!.nameZh.trim());
      }
    }
    if (fallback.isNotEmpty) {
      if (_origin != null &&
          fallback == _origin!.nameEn &&
          _origin!.nameZh.trim().isNotEmpty) {
        return clean(_origin!.nameZh.trim());
      }
      if (_destination != null &&
          fallback == _destination!.nameEn &&
          _destination!.nameZh.trim().isNotEmpty) {
        return clean(_destination!.nameZh.trim());
      }
    }
    return clean(fallback);
  }

  Future<void> _refreshTyphoonWarning() async {
    final svc = widget.typhoonWarningService;
    if (svc == null) return;
    final state = await svc.fetchWarningSummary();
    if (!mounted) return;
    setState(() => _typhoonWarning = state);
  }

  String? _deriveLastSailingTime(RoutingGraph? graph, JourneyItinerary itin) {
    if (graph == null) return null;
    final hkt = toHktWallClock(_departureTime.toUtc());
    final date = DateTime.utc(hkt.year, hkt.month, hkt.day);
    final List<String> priorityTags;
    if (_effectiveIsPublicHoliday || date.weekday == DateTime.sunday) {
      priorityTags = const ['PH', 'SUN_PH', 'SUNDAY', 'SUN', 'WK_SUN', 'HOL', 'ALL'];
    } else if (date.weekday == DateTime.saturday) {
      priorityTags = const ['SAT', 'SATURDAY', 'WK_SAT', 'ALL'];
    } else {
      priorityTags = const ['WK', 'WEEKDAY', 'MON_FRI', 'ALL'];
    }

    for (final leg in itin.legs) {
      if (leg is! TransitLeg || leg.operatorCode.toUpperCase() != 'FERRY') continue;
      final rows = graph.firstLastByRoute[leg.routeUid];
      if (rows == null || rows.isEmpty) continue;
      List<RoutingFirstLast> matching = const [];
      for (final tag in priorityTags) {
        matching = rows.where((r) => r.dayType.trim().toUpperCase() == tag).toList(growable: false);
        if (matching.isNotEmpty) break;
      }
      if (matching.isEmpty) matching = rows;
      for (final r in matching) {
        final raw = r.lastTime.trim();
        if (raw.isEmpty) continue;
        final parts = raw.split(':');
        if (parts.length >= 2) {
          final h = int.tryParse(parts[0]);
          final m = int.tryParse(parts[1]);
          if (h != null && m != null) {
            if (h >= 24) {
              final nh = (h % 24).toString().padLeft(2, '0');
              final nm = m.toString().padLeft(2, '0');
              return '$nh:$nm (+1d) HKT';
            }
            return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')} HKT';
          }
        }
        final hhmm = raw.length >= 5 ? raw.substring(0, 5) : raw;
        return '$hhmm HKT';
      }
    }
    return null;
  }

  Widget _buildFavouritesBar(AppPreferencesController? prefs) {
    if (prefs == null) return const SizedBox.shrink();
    final favStops = prefs.favouriteStops;
    if (favStops.isEmpty) return const SizedBox.shrink();

    void applyAsDestination(FavouriteStop fav) {
      final matched = _cachedGraph?.stops[fav.stopUid];
      if (matched == null && (fav.lat == null || fav.lon == null)) {
        setState(() {
          _error = '已收藏的車站「${fav.displayName}」缺少座標，請重新開啟以更新。';
        });
        return;
      }
      final stop = matched != null
          ? TransitStop(
              stopUid: matched.stopUid,
              operatorCode: matched.operatorCode,
              mode: matched.mode,
              stopCode: fav.stopCode ?? '',
              nameZh: matched.nameZh,
              nameEn: matched.nameEn,
              lat: matched.lat,
              lon: matched.lon,
            )
          : TransitStop(
              stopUid: fav.stopUid,
              operatorCode: fav.operatorCode,
              mode: fav.mode,
              stopCode: fav.stopCode ?? '',
              nameZh: fav.nameZh,
              nameEn: fav.nameEn,
              lat: fav.lat!,
              lon: fav.lon!,
            );
      setState(() {
        _error = null;
        _destination = stop;
        _destinationPlace = null;
        _clearPlannedResults();
      });
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final fav in favStops.take(4))
            ActionChip(
              key: Key('planner_fav_stop_${fav.stopUid}'),
              avatar: const Icon(Icons.star, size: 16),
              label: Text(fav.displayName),
              onPressed: () => applyAsDestination(fav),
            ),
        ],
      ),
    );
  }

  Widget _buildTyphoonBanner() {
    final w = _typhoonWarning;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (w.isUnavailable) {
      return Container(
        key: const Key('planner_typhoon_unavailable_note'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: isDark ? HopHkDarkTokens.cardBorder : const Color(0xFFCBD5E1),
          ),
        ),
        child: Text(
          'HKO warning status unavailable (offline or timeout). Verify ferry/weather conditions before travel.',
          style: TextStyle(
            fontSize: 11,
            color: isDark ? HopHkDarkTokens.textSecondary : const Color(0xFF475569),
          ),
        ),
      );
    }
    if (!w.hasAnyAdvisory) return const SizedBox.shrink();
    final isSevere = w.isT8OrAbove;
    final bg = isSevere
        ? (isDark ? const Color(0xFF450A0A) : const Color(0xFFFEF2F2))
        : (isDark ? const Color(0xFF451A03) : const Color(0xFFFFFBEB));
    final border = isSevere
        ? (isDark ? const Color(0xFF991B1B) : const Color(0xFFFCA5A5))
        : (isDark ? const Color(0xFFB45309) : const Color(0xFFFCD34D));
    final iconColor = isSevere
        ? (isDark ? const Color(0xFFFCA5A5) : const Color(0xFFB91C1C))
        : (isDark ? const Color(0xFFFCD34D) : const Color(0xFFB45309));
    final textColor = isSevere
        ? (isDark ? const Color(0xFFFECACA) : const Color(0xFF991B1B))
        : (isDark ? const Color(0xFFFDE68A) : const Color(0xFF92400E));
    return Container(
      key: const Key('planner_typhoon_banner'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: border),
      ),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: iconColor,
          ),
          Text(
            isSevere
                ? 'T8+ Island-Return Advisory · ${w.shortLabel}: ferry legs demoted below sheltered routes.'
                : 'Weather Advisory · ${w.shortLabel}',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: textColor,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final evalNow = widget.disruptionCoordinator?.currentNow ?? DateTime.now().toUtc();
    final activeIncidents = _disruptionSnapshot?.activeAt(evalNow) ??
        const <TrafficIncident>[];
    final prefs = AppPreferencesScope.maybeOf(context);
    final activeGraph = _cachedGraph ?? widget.initialGraph;
    final departNow = _isDepartNow;
    return Scaffold(
      appBar: AppBar(
        title: const Text('路線規劃'),
        actions: [
          if (_enrichingEta)
            const Padding(
              padding: EdgeInsets.only(right: 8),
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              ),
            ),
          IconButton(
            key: const Key('planner_settings_button'),
            tooltip: '設定',
            icon: const Icon(Icons.settings_outlined),
            onPressed: widget.onOpenSettings ??
                () {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => SettingsScreen(
                        databaseManager: widget.databaseManager,
                        offlineMapManager: widget.offlineMapManager,
                        offlinePedGraphManager: widget.offlinePedGraphManager,
                        reminderController: _reminderController,
                      ),
                    ),
                  );
                },
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
            child: _buildInputCard(),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(14, 2, 14, 108),
              children: [
                _buildFavouritesBar(prefs),
                if (_typhoonWarning.hasAnyAdvisory || _typhoonWarning.isUnavailable) ...[
                  const SizedBox(height: 8),
                  _buildTyphoonBanner(),
                ],
                const SizedBox(height: 6),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(
                key: const Key('planner_error_banner'),
                children: [
                  Expanded(
                    child: Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).brightness == Brightness.dark
                            ? const Color(0xFFFCA5A5)
                            : const Color(0xFF991B1B),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const Key('planner_error_retry_button'),
                    onPressed: _planning ? null : _planJourney,
                    child: const Text('重試'),
                  ),
                ],
              ),
            ),
          if (_planning)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 28),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (result == null) ...[
            const Card(
              child: HopHkEmptyView(
                icon: Icons.route_rounded,
                title: '輸入起點及目的地即可規劃路線',
                subtitle: '選擇起終點後按「規劃路線」，或點選下方最近紀錄',
              ),
            ),
            if (prefs != null && prefs.plannerState.history.isNotEmpty) ...[
              const SizedBox(height: 10),
              _buildHistoryCard(prefs),
            ],
          ]
          else ...[
            if (result.itineraries.isEmpty)
              Card(
                child: HopHkEmptyView(
                  icon: Icons.search_off_rounded,
                  title: result.isTruncated ? '搜尋範圍已達上限' : '暫時找不到合適的路線',
                  subtitle: '請嘗試調整起點、目的地或出發時間。',
                ),
              )
            else ...[
              if (result.truncation != null || result.isTruncated)
                Container(
                  key: const Key('planner_truncation_banner'),
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: Theme.of(context).brightness == Brightness.dark
                        ? const Color(0xFF451A03)
                        : const Color(0xFFFFF7ED),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: Theme.of(context).brightness == Brightness.dark
                          ? const Color(0xFFB45309)
                          : const Color(0xFFFDBA74),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.info_outline_rounded,
                        size: 16,
                        color: Theme.of(context).brightness == Brightness.dark
                            ? const Color(0xFFFDE68A)
                            : const Color(0xFF9A3412),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '搜尋已達上限，僅顯示部分路線',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Theme.of(context).brightness == Brightness.dark
                                ? const Color(0xFFFDE68A)
                                : const Color(0xFF9A3412),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '建議路線（${result.itineraries.length}）'
                    '${result.itineraries.any((i) => i.fareProfile == FareProfile.joyYou) ? ' · 長者優惠 (\$2/20%)' : ''}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? HopHkDarkTokens.textSecondary
                          : const Color(0xFF475569),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ...(() {
                final entries = [
                  for (var idx = 0; idx < result.itineraries.length; idx++)
                    (
                      idx: idx,
                      itin: result.itineraries[idx],
                      adv: evaluateTyphoonReturn(
                        itinerary: result.itineraries[idx],
                        warning: _typhoonWarning,
                        lastSailingTime: _deriveLastSailingTime(
                          activeGraph,
                          result.itineraries[idx],
                        ),
                      ),
                    ),
                ];
                List<FerryVariantOption> loadFerryVariantsFor(
                  JourneyItinerary itin,
                  int ferryIdx,
                ) {
                  final preloaded = widget.initialFerryVariants?[itin.signature];
                  if (preloaded != null && preloaded.isNotEmpty) return preloaded;
                  if (ferryIdx < 0 || activeGraph == null) return const [];
                  final fLeg = itin.legs[ferryIdx];
                  if (fLeg is! TransitLeg) return const [];
                  final fromS = activeGraph.stops[fLeg.fromStopUid];
                  final toS = activeGraph.stops[fLeg.toStopUid];
                  if (fromS == null || toS == null) return const [];
                  final segKey =
                      '${fLeg.routeCode}|${fLeg.bound}|${fromS.stopCode}|${toS.stopCode}';
                  final segRows = activeGraph.ferryVariantsBySegment[segKey];
                  if (segRows == null || segRows.isEmpty) return const [];
                  final fDay = _effectiveIsPublicHoliday ||
                          _departureTime.weekday == DateTime.sunday
                      ? 'SUN_PH'
                      : (_departureTime.weekday == DateTime.saturday
                          ? 'SAT'
                          : 'WEEKDAY');
                  final dayRows = segRows.where((v) => v.dayType == fDay).toList();
                  final rowsToUse = dayRows.isNotEmpty ? dayRows : segRows;
                  var downstreamSec = 0;
                  for (var j = ferryIdx + 1; j < itin.legs.length; j++) {
                    downstreamSec += itin.legs[j].durationSec;
                  }
                  final isStar = fLeg.routeCode == '7030' || fLeg.routeCode == '7031';
                  final out = <FerryVariantOption>[];
                  final seenIds = <String>{};
                  for (final v in rowsToUse) {
                    final id =
                        '${v.variantCode.toUpperCase()}_${v.fareClass.toUpperCase()}';
                    if (!seenIds.add(id)) continue;
                    final sailingSec = (v.durationMinSec != null && v.durationMaxSec != null)
                        ? ((v.durationMinSec! + v.durationMaxSec!) ~/ 2)
                        : (v.durationMinSec ?? fLeg.inVehicleSec);
                    final waitSec = (v.headwayMinSec != null && v.headwayMinSec! > 0)
                        ? (v.headwayMinSec! ~/ 2)
                        : fLeg.waitSec;
                    final sched = (v.firstTime != null &&
                            v.firstTime!.isNotEmpty &&
                            v.lastTime != null &&
                            v.lastTime!.isNotEmpty)
                        ? '${formatShortHhMm(v.firstTime!)}–${formatShortHhMm(v.lastTime!)}'
                        : (v.headwayMinSec != null && v.headwayMinSec! > 0
                            ? '約 ${(v.headwayMinSec! / 60).round()} 分鐘一班'
                            : null);
                    out.add(
                      FerryVariantOption(
                        variantCode: v.variantCode,
                        fareClass: v.fareClass,
                        label: officialFerryVariantLabel(
                          variantCode: v.variantCode,
                          fareClass: v.fareClass,
                          isStarFerry: isStar,
                        ),
                        fareCents: v.fareFullCents,
                        waitSec: waitSec,
                        sailingSec: sailingSec,
                        downstreamSec: downstreamSec,
                        headwaySec: v.headwayMinSec,
                        nextSailingLabel: sched,
                        concessionEligible: v.concessionEligible,
                      ),
                    );
                  }
                  return out;
                }

                JourneyItinerary applyRefinedWalks(JourneyItinerary itin) {
                  if (_refinedWalkOverrides.isEmpty) return itin;
                  var changed = false;
                  final newLegs = <JourneyLeg>[];
                  var deltaSec = 0;
                  var totalWalkM = 0.0;
                  var totalWalkS = 0;
                  for (var li = 0; li < itin.legs.length; li++) {
                    final l = itin.legs[li];
                    if (l is WalkLeg) {
                      final ov = _refinedWalkOverrides['${itin.signature}|$li'];
                      if (ov != null) {
                        deltaSec += ov.durationSec - l.durationSec;
                        final updated = l.copyWith(
                          distanceMeters: ov.distanceM.toDouble(),
                          durationSec: ov.durationSec,
                          distanceSource: ov.source == WalkSource.pedGraph
                              ? WalkDistanceSource.verified
                              : l.distanceSource,
                          slopeFactor: ov.slopeFactor,
                          walkResult: ov,
                        );
                        newLegs.add(updated);
                        totalWalkM += updated.distanceMeters;
                        totalWalkS += updated.durationSec;
                        changed = true;
                        continue;
                      }
                      totalWalkM += l.distanceMeters;
                      totalWalkS += l.durationSec;
                    }
                    newLegs.add(l);
                  }
                  if (!changed) return itin;
                  return JourneyItinerary(
                    legs: newLegs,
                    totalTimeSec: math.max(60, itin.totalTimeSec + deltaSec),
                    totalWalkMeters: totalWalkM,
                    totalWalkSec: totalWalkS,
                    transfers: itin.transfers,
                    fareStatus: itin.fareStatus,
                    fareProfile: itin.fareProfile,
                    generalizedCostSec: itin.generalizedCostSec == null
                        ? null
                        : itin.generalizedCostSec! + deltaSec,
                    totalFareCents: itin.totalFareCents,
                    knownFareSubtotalCents: itin.knownFareSubtotalCents,
                    hasPremiumRoute: itin.hasPremiumRoute,
                    backtrackPenaltySec: itin.backtrackPenaltySec,
                    cautionBadges: itin.cautionBadges,
                    disruptionWarnings: itin.disruptionWarnings,
                    timeLabel: itin.timeLabel,
                    signature: itin.signature,
                    tags: itin.tags,
                  );
                }

                // Apply ferry variant selections & refined walk overrides FIRST so switching
                // vessel/class dynamically updates duration, fare, arrival clocks AND ranking (New #1).
                final resolved = entries.map((e) {
                  final baseWithWalk = applyRefinedWalks(e.itin);
                  final ferryIdx = baseWithWalk.legs.indexWhere(
                    (l) =>
                        l is TransitLeg &&
                        (l.mode.toLowerCase() == 'ferry' ||
                            l.operatorCode.toUpperCase() == 'FERRY'),
                  );
                  final rawVariants = loadFerryVariantsFor(baseWithWalk, ferryIdx);
                  final allowed = filterFerryVariantsForRankMode(
                    options: rawVariants,
                    rankMode: _rankMode,
                  );
                  FerryVariantOption? activeVar;
                  if (allowed.isNotEmpty) {
                    final chosenId = _selectedFerryVariantBySig[e.itin.signature];
                    final legVariantId = ferryIdx >= 0
                        ? () {
                            final fl = baseWithWalk.legs[ferryIdx] as TransitLeg;
                            final vc = fl.ferryVariantCode?.toUpperCase();
                            final fc = (fl.ferryFareClass ?? 'STD').toUpperCase();
                            return vc != null ? '${vc}_$fc' : null;
                          }()
                        : null;
                    activeVar = allowed.firstWhere(
                      (v) => v.id == chosenId,
                      orElse: () => allowed.firstWhere(
                        (v) => legVariantId != null && v.id == legVariantId,
                        orElse: () => allowed.first,
                      ),
                    );
                  }
                  final effectiveItin = (activeVar != null && ferryIdx >= 0)
                      ? applyFerryVariantToItinerary(
                          base: baseWithWalk,
                          ferryLegIndex: ferryIdx,
                          selected: activeVar,
                        )
                      : baseWithWalk;
                  return (
                    entry: e,
                    allowed: allowed,
                    activeVar: activeVar,
                    effective: effectiveItin,
                  );
                }).toList();

                resolved.sort((a, b) {
                  if (_typhoonWarning.isT8OrAbove &&
                      a.entry.adv.isDemoted != b.entry.adv.isDemoted) {
                    return a.entry.adv.isDemoted ? 1 : -1;
                  }
                  int walkSec(JourneyItinerary it) => it.legs
                      .whereType<WalkLeg>()
                      .fold<int>(0, (s, l) => s + l.durationSec);
                  switch (_rankMode) {
                    case PlannerRankMode.recommended:
                      final c = a.effective.rankingScoreSec
                          .compareTo(b.effective.rankingScoreSec);
                      if (c != 0) return c;
                      return a.effective.totalTimeSec
                          .compareTo(b.effective.totalTimeSec);
                    case PlannerRankMode.fastest:
                      final c = a.effective.totalTimeSec
                          .compareTo(b.effective.totalTimeSec);
                      return c != 0 ? c : a.entry.idx.compareTo(b.entry.idx);
                    case PlannerRankMode.cheapest:
                      final af = a.effective.totalFareCents ?? 999999;
                      final bf = b.effective.totalFareCents ?? 999999;
                      final c = af.compareTo(bf);
                      return c != 0
                          ? c
                          : a.effective.totalTimeSec
                              .compareTo(b.effective.totalTimeSec);
                    case PlannerRankMode.fewestTransfers:
                      final c = a.effective.transfers
                          .compareTo(b.effective.transfers);
                      return c != 0
                          ? c
                          : a.effective.totalTimeSec
                              .compareTo(b.effective.totalTimeSec);
                    case PlannerRankMode.leastWalking:
                      final c = walkSec(a.effective)
                          .compareTo(walkSec(b.effective));
                      return c != 0
                          ? c
                          : a.effective.totalTimeSec
                              .compareTo(b.effective.totalTimeSec);
                  }
                });

                final bounds = computeActiveFastestCheapest(
                  resolved.map((r) => r.effective).toList(growable: false),
                );

                return [
                  for (var i = 0; i < resolved.length; i++)
                    _buildLiveItineraryCard(
                      itinerary: resolved[i].effective,
                      activeGraph: activeGraph,
                      departNow: departNow,
                      isFastest: bounds.minTimeSec != null &&
                          resolved[i].effective.totalTimeSec ==
                              bounds.minTimeSec,
                      isCheapest: bounds.minFareCents != null &&
                          resolved[i].effective.totalFareCents ==
                              bounds.minFareCents,
                      initiallyExpanded: i == 0,
                      typhoonAdvisory: resolved[i].entry.adv,
                      ferryVariants: resolved[i].allowed,
                      selectedFerryVariant: resolved[i].activeVar,
                      onSelectFerryVariant: (v) => setState(() {
                        _selectedFerryVariantBySig[
                            resolved[i].entry.itin.signature] = v.id;
                      }),
                          onRefreshEta: () => unawaited(_planJourney()),
                          onRemindMe: (it) {
                        final tLegs = it.transitLegs;
                        if (tLegs.isEmpty) return;
                        final firstLeg = tLegs.first;
                        final targetStop =
                            activeGraph?.stops[firstLeg.toStopUid];
                        final estArr = _departureTime.add(
                          Duration(
                            seconds: firstLeg.waitSec + firstLeg.inVehicleSec,
                          ),
                        );
                        DateTime? nextTransferDep;
                        if (tLegs.length >= 2) {
                          nextTransferDep = estArr.add(
                            Duration(seconds: tLegs[1].waitSec),
                          );
                        }
                        unawaited(
                          _reminderController.startAlightingReminder(
                            journeyId: it.signature,
                            mode: firstLeg.mode,
                            alightingStopName: _zhStopLabel(
                              firstLeg.toStopUid,
                              firstLeg.toStopName,
                            ),
                            targetLat: targetStop?.lat ?? 22.2819,
                            targetLon: targetStop?.lon ?? 114.1580,
                            estimatedArrival: estArr,
                            nextTransferDeparture: nextTransferDep,
                          ),
                        );
                      },
                      onSetLeaveByAlarm: (it) {
                        final tLegs = it.transitLegs;
                        if (tLegs.isEmpty) return;
                        final firstLeg = tLegs.first;
                        final eta = _legEtas[_etaKey(firstLeg)] ??
                            EtaResult(
                              operatorCode: firstLeg.operatorCode,
                              status: EtaStatus.scheduled,
                              entries: const [],
                              fetchedAt: _now(),
                              dataTimestamp: _now(),
                            );
                        unawaited(
                          _reminderController.updateLeaveByForEta(
                            eta: eta,
                            departureTime: _departureTime,
                            walkToStop: Duration(
                              seconds:
                                  it.legs.isNotEmpty && it.legs.first is WalkLeg
                                      ? (it.legs.first as WalkLeg).durationSec
                                      : 300,
                            ),
                            buffer: Duration(minutes: _leaveByBufferMin),
                            scheduleNotification: true,
                          ),
                        );
                      },
                    ),
                ];
              })(),
            ],
            if (result.fallbackItineraries.isNotEmpty)
              Card(
                key: const Key('planner_fallbacks_tile'),
                child: ExpansionTile(
                  title: Text(
                    '其他備選路線（${result.fallbackItineraries.length}）',
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                  ),
                  subtitle: Text(
                    '車費較高、受服務調整影響或步行距離較長之路線',
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? HopHkDarkTokens.textSecondary
                          : const Color(0xFF64748B),
                    ),
                  ),
                  childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                  children: [
                    for (var i = 0; i < result.fallbackItineraries.length; i++) ...[
                      _buildLiveItineraryCard(
                        itinerary: result.fallbackItineraries[i],
                        activeGraph: activeGraph,
                        departNow: departNow,
                        isFallback: true,
                      ),
                    ],
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('planner_bbi_info_link'),
                  onPressed: _showInfoDialog,
                  icon: const Icon(Icons.info_outline, size: 16),
                  label: const Text('車費、轉乘優惠及班次說明'),
                ),
              ),
            ),
            if (prefs != null && prefs.plannerState.history.isNotEmpty) ...[
              const SizedBox(height: 10),
              _buildHistoryCard(prefs),
            ],
          ],
        ],
            ),
          ),
        ],
      ),
    );
  }

  String _formatClockHhMm(DateTime dt) =>
      '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

  LatLng? _resolveWalkEndpoint(String nodeId, RoutingGraph? activeGraph) {
    final g = activeGraph ?? _cachedGraph;
    final stop = g?.stops[nodeId];
    if (stop != null) {
      return LatLng(stop.lat, stop.lon);
    }
    LatLng? matchAnchor(VenueAnchor? anchor) {
      if (anchor == null) return null;
      for (final e in anchor.entrances) {
        if (e.id == nodeId) return LatLng(e.lat, e.lon);
      }
      if (nodeId == anchor.id || nodeId.startsWith('${anchor.id}:')) {
        final first = anchor.entrances.first;
        return LatLng(first.lat, first.lon);
      }
      return null;
    }

    final fromSnapOrig = matchAnchor(_plannedOriginAnchor);
    if (fromSnapOrig != null) return fromSnapOrig;
    final fromSnapDest = matchAnchor(_plannedDestAnchor);
    if (fromSnapDest != null) return fromSnapDest;
    final fromCurOrig = matchAnchor(_resolveEndpointAnchor(isOrigin: true));
    if (fromCurOrig != null) return fromCurOrig;
    final fromCurDest = matchAnchor(_resolveEndpointAnchor(isOrigin: false));
    if (fromCurDest != null) return fromCurDest;

    if (_origin != null &&
        (_origin!.stopUid == nodeId ||
            nodeId == 'orig:${_origin!.stopUid}' ||
            nodeId == 'orig:${_origin!.stopUid}:centroid')) {
      return LatLng(_origin!.lat, _origin!.lon);
    }
    if (_destination != null &&
        (_destination!.stopUid == nodeId ||
            nodeId == 'dest:${_destination!.stopUid}' ||
            nodeId == 'dest:${_destination!.stopUid}:centroid')) {
      return LatLng(_destination!.lat, _destination!.lon);
    }
    if (_originPlace != null &&
        (nodeId == 'origin' ||
            _originPlace!.id == nodeId ||
            nodeId.startsWith('place:orig:'))) {
      return LatLng(_originPlace!.lat, _originPlace!.lon);
    }
    if (_destinationPlace != null &&
        (nodeId == 'destination' ||
            _destinationPlace!.id == nodeId ||
            nodeId.startsWith('place:dest:'))) {
      return LatLng(_destinationPlace!.lat, _destinationPlace!.lon);
    }
    return null;
  }

  Widget _buildLiveItineraryCard({
    required JourneyItinerary itinerary,
    required RoutingGraph? activeGraph,
    required bool departNow,
    bool isFastest = false,
    bool isCheapest = false,
    bool initiallyExpanded = false,
    bool isFallback = false,
    TyphoonItineraryAdvisory? typhoonAdvisory,
    List<FerryVariantOption> ferryVariants = const [],
    FerryVariantOption? selectedFerryVariant,
    ValueChanged<FerryVariantOption>? onSelectFerryVariant,
    VoidCallback? onRefreshEta,
    void Function(JourneyItinerary)? onRemindMe,
    void Function(JourneyItinerary)? onSetLeaveByAlarm,
  }) {
    final sig = itinerary.signature;
    if (initiallyExpanded && _autoExpandedFirstSig != sig && !isFallback) {
      _autoExpandedFirstSig = sig;
      _expandedSignatures.add(sig);
    }
    final expanded = _expandedSignatures.contains(sig) ||
        (typhoonAdvisory?.isDemoted == true);
    final now = _now();
    final isJoyYou = itinerary.fareProfile == FareProfile.joyYou;
    final hasWikiBbi = itinerary.transitLegs.any(
      (l) => l.bbiAppliedCents > 0 && l.bbiConfidence == 'community_wiki',
    );
    final excludedLegs = itinerary.transitLegs
        .where((l) => l.concessionExcluded || l.deluxeConcessionExcluded)
        .toList(growable: false);

    // Evaluate cumulative catchable ETAs (access walk + ride + transfer walk + buffer + Leg-1 cascade)
    // so any uncatchable departure is strictly hidden from the timeline (#ETA-Hide).
    final evals = evaluateItineraryEtas(
      itinerary: itinerary,
      legEtas: _legEtas,
      etaKeyFor: _etaKey,
      departureTime: departNow ? now : _departureTime,
      isPublicHoliday: _effectiveIsPublicHoliday,
      isDepartNow: departNow,
      graph: activeGraph,
      config: RoutingConfig(
        walkSpeedMps: _walkSpeedMps,
        badWeather: _effectiveBadWeather,
      ),
    );
    final legEtaSnapshots = <String, LegEtaSnapshot>{};
    for (final tLeg in itinerary.transitLegs) {
      final k = _etaKey(tLeg);
      final etaRes = _legEtas[k];
      final eval = evals[k];
      if (etaRes == null || eval == null) continue;
      final catchableTimes = <DateTime>[];
      if (eval.usingLiveEta) {
        for (final entry in eval.catchableEntries) {
          final dt = entry.etaTime ??
              (entry.minutes != null
                  ? etaRes.fetchedAt.add(Duration(minutes: entry.minutes!))
                  : null);
          if (dt != null) catchableTimes.add(dt);
        }
      }
      final platform = eval.catchableEntries.isNotEmpty
          ? eval.catchableEntries.first.platform
          : (etaRes.entries.isNotEmpty ? etaRes.entries.first.platform : null);
      legEtaSnapshots[k] = LegEtaSnapshot(
        etaTimes: catchableTimes,
        isLive: etaRes.status == EtaStatus.live,
        checked: true,
        platform: platform,
        earliestBoardTime: eval.earliestBoardTimeUtc.toLocal(),
        estBoardTime: eval.usingLiveEta ? eval.estBoardTimeUtc.toLocal() : null,
        estArrivalTime:
            eval.usingLiveEta ? eval.estArrivalTimeUtc.toLocal() : null,
        isTight: eval.usingLiveEta ? eval.isTight : null,
      );
    }

    final originLabel = _plannedOriginLabel ??
        (_origin?.nameZh.isNotEmpty == true
            ? _origin!.nameZh
            : (_origin?.nameEn ?? _originPlace?.displayName));
    final destLabel = _plannedDestLabel ??
        (_destination?.nameZh.isNotEmpty == true
            ? _destination!.nameZh
            : (_destination?.nameEn ?? _destinationPlace?.displayName));

    final vm = const ItineraryPresenter().present(
      itinerary,
      PresentationContext(
        departTime: _departureTime,
        now: now,
        isCustomDeparture: !departNow,
        stopNameZh: _zhStopLabel,
        legEtas: legEtaSnapshots,
        selectedFerryVariant: selectedFerryVariant,
        originLabel: originLabel,
        destinationLabel: destLabel,
        isFastest: isFastest,
        isCheapest: isCheapest,
        isTyphoonDemoted: typhoonAdvisory?.isDemoted ?? false,
        walkPenalties: _walkPenalties,
        mtrExitsByStation: _mtrExitsByStation,
        resolveCoord: (nodeId) {
          final ll = _resolveWalkEndpoint(nodeId, activeGraph);
          return ll == null ? null : (lat: ll.latitude, lon: ll.longitude);
        },
      ),
    );
    final fareLabel = vm.fareLabel;
    final totalBbiCents = vm.totalBbiSavedCents;

    Widget? buildInlineFerryWidget(LegViewModel l) {
      if (l.mode != TransitMode.ferry || ferryVariants.isEmpty) return null;
      return Builder(
        builder: (ctx) {
          final dark = Theme.of(ctx).brightness == Brightness.dark;
          return Wrap(
            key: const Key('ferry_variant_selector'),
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final v in ferryVariants)
                ChoiceChip(
                  key: Key('ferry_variant_pill_${v.id}'),
                  showCheckmark: false,
                  label: Text(
                    v.pillLabel,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: (v.id == selectedFerryVariant?.id ||
                              (selectedFerryVariant == null && v == ferryVariants.first))
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: (v.id == selectedFerryVariant?.id ||
                              (selectedFerryVariant == null && v == ferryVariants.first))
                          ? (dark ? const Color(0xFFCCFBF1) : HopHkTheme.primaryInk)
                          : (dark ? HopHkDarkTokens.textSecondary : HopHkTheme.textSecondary),
                    ),
                  ),
                  selected: v.id == selectedFerryVariant?.id ||
                      (selectedFerryVariant == null && v == ferryVariants.first),
                  backgroundColor: dark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9),
                  selectedColor: dark ? const Color(0xFF134E4A) : const Color(0xFFCCFBF1),
                  side: BorderSide(
                    color: (v.id == selectedFerryVariant?.id ||
                            (selectedFerryVariant == null && v == ferryVariants.first))
                        ? (dark ? HopHkDarkTokens.accentTeal : HopHkTheme.accentTeal)
                        : (dark ? HopHkDarkTokens.cardBorder : HopHkTheme.cardBorder),
                    width: 1,
                  ),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  labelPadding: const EdgeInsets.symmetric(horizontal: 2),
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onSelected: onSelectFerryVariant == null
                      ? null
                      : (s) {
                          if (s) onSelectFerryVariant(v);
                        },
                ),
            ],
          );
        },
      );
    }

    VoidCallback? buildTapStops(LegViewModel l) {
      final tIdx = l.transitLegIndex;
      if (tIdx == null) return null;
      final tLeg = itinerary.transitLegs[tIdx];
      final etaRes = _legEtas[_etaKey(tLeg)];
      final estBoard = tLeg.boardClock ?? _departureTime;
      return () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => RouteDetailScreen(
                initialRouteUid: tLeg.routeUid,
                repository: widget.repository,
                etaCoordinator: widget.etaCoordinator,
                entrySource: RouteDetailEntrySource.planRoute,
                boardingStopUid: tLeg.fromStopUid,
                alightingStopUid: tLeg.toStopUid,
                estimatedBoardTime: estBoard,
                boardingStopEtaCount:
                    (etaRes != null && etaRes.status == EtaStatus.live)
                        ? etaRes.entries.length
                        : null,
                disruptionTone: tLeg.isSuspended
                    ? ServiceStatusTone.red
                    : (tLeg.disruptionWarnings.isNotEmpty || tLeg.disruptionDelaySec > 0
                        ? ServiceStatusTone.amber
                        : null),
                disruptionCoordinator: widget.disruptionCoordinator,
                offlineMapManager: widget.offlineMapManager,
                locationProvider: widget.locationProvider,
              ),
            ),
          );
    }

    VoidCallback? buildTapWalk(LegViewModel l) {
      if (!l.isWalk) return null;
      final raw = itinerary.legs[l.sourceLegIndex];
      if (raw is! WalkLeg) return null;
      final startCoord = _resolveWalkEndpoint(raw.fromId, activeGraph);
      final endCoord = _resolveWalkEndpoint(raw.toId, activeGraph);
      final showWalkMap = canShowWalkLegMap(
        isMtrInterchange: raw.isMtrInterchange,
        isSameStopTransfer: l.transferLabel == '同站',
        fromStopId: raw.fromId,
        toStopId: raw.toId,
        distanceMeters: raw.distanceMeters,
        startLat: startCoord?.latitude,
        startLon: startCoord?.longitude,
        endLat: endCoord?.latitude,
        endLon: endCoord?.longitude,
      );
      if (!showWalkMap || startCoord == null || endCoord == null) return null;
      final walkMin =
          ((raw.walkResult?.durationSec ?? raw.durationSec) / 60).round().clamp(1, 120);
      final distM = raw.walkResult?.distanceM ?? raw.distanceMeters.round();
      final hint = formatWalkLegHint(
        distanceMeters: raw.distanceMeters,
        hardSlope: raw.hardSlope,
      );
      final overrideKey = '${itinerary.signature}|${l.sourceLegIndex}';
      final ctx = WalkContext(
        config: RoutingConfig(
          walkSpeedMps: _walkSpeedMps,
          badWeather: _effectiveBadWeather,
        ),
        fromId: raw.fromId,
        toId: raw.toId,
        isElderly: _fareProfile == FareProfile.joyYou,
        walkPenalties: _walkPenalties,
        stopElevations: _stopElevations,
      );
      return () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => WalkLegMapScreen(
                fromLabel: _zhStopLabel(raw.fromId, raw.fromLabel),
                toLabel: _zhStopLabel(raw.toId, raw.toLabel),
                start: startCoord,
                end: endCoord,
                durationMinutes: walkMin,
                distanceMeters: distM,
                hint: hint.isNotEmpty ? hint : null,
                offlineMapManager: widget.offlineMapManager,
                offlinePedGraphManager: widget.offlinePedGraphManager,
                walkResult: raw.walkResult,
                walkContext: ctx,
                onWalkResultResolved: (resolvedWalk) {
                  if (!mounted) return;
                  setState(() {
                    _refinedWalkOverrides[overrideKey] = resolvedWalk;
                  });
                },
              ),
            ),
          );
    }

    final extraChildren = <Widget>[
      if (typhoonAdvisory != null &&
          (typhoonAdvisory.isShelteredFallback ||
              typhoonAdvisory.isDemoted ||
              typhoonAdvisory.lastSailingTime != null ||
              typhoonAdvisory.warnings.isNotEmpty))
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              if (typhoonAdvisory.isShelteredFallback)
                const Chip(
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: Text('替代路線（避開渡輪）', style: TextStyle(fontSize: 11)),
                ),
              if (typhoonAdvisory.isDemoted)
                const Chip(
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: Text('渡輪受天氣影響', style: TextStyle(fontSize: 11)),
                ),
              if (typhoonAdvisory.lastSailingTime != null &&
                  !typhoonAdvisory.warnings.any((w) => w.contains('Last sailing:')))
                Chip(
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: Text(
                    '尾班船：${typhoonAdvisory.lastSailingTime} HKT',
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
              for (final w in typhoonAdvisory.warnings)
                Text(
                  w,
                  style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).brightness == Brightness.dark
                        ? const Color(0xFFFCD34D)
                        : const Color(0xFF92400E),
                  ),
                ),
            ],
          ),
        ),
      if (hasWikiBbi)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Align(
            alignment: Alignment.centerLeft,
            child: ActionChip(
              key: const Key('itinerary_wiki_bbi_chip'),
              avatar: const Icon(Icons.info_outline, size: 14),
              label: const Text('Community BBI (CC BY-SA)'),
              onPressed: _showInfoDialog,
            ),
          ),
        ),
      if (itinerary.transitLegs.isNotEmpty)
        Builder(
          builder: (ctx) {
            final dark = Theme.of(ctx).brightness == Brightness.dark;
            final secText = dark
                ? HopHkDarkTokens.textSecondary
                : const Color(0xFF475569);
            final amberText =
                dark ? const Color(0xFFFCD34D) : const Color(0xFFB45309);
            final greenText =
                dark ? const Color(0xFF4ADE80) : const Color(0xFF15803D);
            return Container(
              key: const Key('itinerary_fare_breakdown'),
              margin: const EdgeInsets.only(top: 4),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: dark ? const Color(0xFF1E293B) : const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: dark ? HopHkDarkTokens.cardBorder : HopHkTheme.cardBorder,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < itinerary.transitLegs.length; i++)
                    Builder(
                      builder: (_) {
                        final tLeg = itinerary.transitLegs[i];
                        final legPrice = tLeg.fareKnown && tLeg.fareCents != null
                            ? formatFare(tLeg.fareCents)
                            : '--';
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Flexible(
                                    child: Text(
                                      modeStyles[resolveTransitMode(
                                        tLeg.operatorCode,
                                        tLeg.mode,
                                      )]!
                                          .labelFor(
                                        tLeg.operatorCode,
                                        tLeg.routeCode,
                                      ),
                                      key: Key('leg_est_arrival_${tLeg.routeCode}'),
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                  ),
                                  Text(
                                    legPrice,
                                    key: Key('fare_breakdown_leg_${tLeg.routeCode}'),
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                              if (tLeg.bbiAppliedCents > 0 ||
                                  (isJoyYou &&
                                      tLeg.adultFareCents != null &&
                                      tLeg.adultFareCents != tLeg.fareCents))
                                Text(
                                  [
                                    if (tLeg.bbiAppliedCents > 0)
                                      '轉乘優惠 -${formatFare(tLeg.bbiAppliedCents)}',
                                    if (isJoyYou && tLeg.adultFareCents != null)
                                      '成人 ${formatFare(tLeg.adultFareCents)}',
                                  ].join(' · '),
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: secText,
                                  ),
                                ),
                              if (tLeg.concessionExcluded)
                                Text(
                                  '全費（不適用優惠）',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: amberText,
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
                  if (totalBbiCents > 0)
                    Text(
                      '已扣轉乘優惠 ${formatFare(totalBbiCents)}',
                      key: const Key('fare_breakdown_bbi'),
                      style: TextStyle(
                        fontSize: 11,
                        color: greenText,
                      ),
                    ),
                  if (excludedLegs.isNotEmpty)
                    Text(
                      '長者優惠不適用：${excludedLegs.map((l) {
                        final code = stripGmbRegionPrefix(l.operatorCode, l.routeCode);
                        return l.deluxeConcessionExcluded
                            ? '$code 豪華位'
                            : (l.cautionBadges.isNotEmpty
                                ? l.cautionBadges.first
                                : '$code（除外路線）');
                      }).join('、')}',
                      key: const Key('fare_breakdown_joyyou_excluded'),
                      style: TextStyle(
                        fontSize: 11,
                        color: amberText,
                      ),
                    ),
                  const Divider(height: 10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Flexible(
                        child: Text(
                          '總車費',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          fareLabel,
                          key: const Key('fare_breakdown_total'),
                          textAlign: TextAlign.end,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
    ];

    return ItineraryCard.fromViewModel(
      viewModel: vm,
      expanded: expanded,
      onToggleExpanded: () => setState(() {
        if (!_expandedSignatures.remove(sig)) {
          _expandedSignatures.add(sig);
        }
      }),
      legTapStopsBuilder: buildTapStops,
      legTapWalkBuilder: buildTapWalk,
      legInlineWidgetBuilder: buildInlineFerryWidget,
      onRefreshEta: onRefreshEta,
      onSetAlightingReminder:
          onRemindMe != null ? () => onRemindMe(itinerary) : null,
      onSetLeaveByReminder:
          onSetLeaveByAlarm != null ? () => onSetLeaveByAlarm(itinerary) : null,
      alightingButtonKey: const Key('itinerary_remind_me_button'),
      leaveByButtonKey: const Key('itinerary_leave_by_alarm_button'),
      extraExpandedChildren: extraChildren,
      ferryVariants: ferryVariants,
      selectedFerryVariantId: selectedFerryVariant?.id,
      onSelectFerryVariant: onSelectFerryVariant,
    );
  }

  String _endpointDisplay({required bool isOrigin, required String placeholder}) {
    final stop = isOrigin ? _origin : _destination;
    final place = isOrigin ? _originPlace : _destinationPlace;
    if (stop != null) return _stopDisplay(stop, placeholder);
    if (place != null) return place.displayName;
    return placeholder;
  }

  Future<void> _locateOriginFromGps() async {
    final prefs = AppPreferencesScope.maybeOf(context);
    if (prefs != null && !prefs.gpsEnabled) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('GPS 定位已關閉，請於「設定」開啟')),
      );
      return;
    }
    final res = await widget.locationProvider.requestCurrentPosition();
    if (!mounted) return;
    if (!res.hasValidCoordinates) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message ?? '無法取得目前位置')),
      );
      return;
    }
    setState(() {
      _origin = null;
      _originPlace = PlaceResult(
        id: 'gps_current',
        nameEn: '目前位置',
        nameZh: '目前位置',
        addressEn: '${res.lat!.toStringAsFixed(5)}, ${res.lon!.toStringAsFixed(5)}',
        addressZh: '${res.lat!.toStringAsFixed(5)}, ${res.lon!.toStringAsFixed(5)}',
        districtEn: 'Hong Kong',
        districtZh: '香港',
        lat: res.lat!,
        lon: res.lon!,
        sourceId: 'gps',
        sourceLabel: 'GPS',
      );
      _clearPlannedResults();
      _error = null;
    });
  }

  Future<void> _toggleEndpointFavourite({required bool isOrigin}) async {
    final stop = isOrigin ? _origin : _destination;
    final prefs = AppPreferencesScope.maybeOf(context);
    if (stop == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(isOrigin ? '請先選擇起點車站' : '請先選擇目的地車站'),
        ),
      );
      return;
    }
    if (prefs == null) return;
    final wasFav = prefs.isFavouriteStop(stop.stopUid);
    await prefs.toggleFavouriteStop(
      FavouriteStop(
        stopUid: stop.stopUid,
        nameEn: stop.nameEn,
        nameZh: stop.nameZh,
        operatorCode: stop.operatorCode,
        mode: stop.mode,
        stopCode: stop.stopCode,
        lat: stop.lat,
        lon: stop.lon,
      ),
    );
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(wasFav ? '已從收藏移除' : '已加入收藏'),
      ),
    );
  }

  Widget _buildRankSegment({
    required Key key,
    required bool isDark,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final activeBg =
        isDark ? HopHkDarkTokens.accentTeal : HopHkTheme.accentTeal;
    final activeFg = isDark ? const Color(0xFF042F2E) : Colors.white;
    final inactiveFg =
        isDark ? HopHkDarkTokens.textSecondary : HopHkTheme.textSecondary;
    return Expanded(
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: BoxDecoration(
            color: selected ? activeBg : Colors.transparent,
            borderRadius: BorderRadius.circular(18),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.fade,
            style: TextStyle(
              fontSize: 13,
              fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
              color: selected ? activeFg : inactiveFg,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInputCard() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final prefs = AppPreferencesScope.maybeOf(context);
    final borderColor =
        isDark ? HopHkDarkTokens.cardBorder : HopHkTheme.cardBorder;
    final fieldBg = isDark ? HopHkDarkTokens.cardSurface : HopHkTheme.cardSurface;
    final iconFg =
        isDark ? HopHkDarkTokens.textSecondary : HopHkTheme.textSecondary;
    final starActive = const Color(0xFFFBBF24);
    final originIsFav =
        _origin != null && (prefs?.isFavouriteStop(_origin!.stopUid) ?? false);
    final destIsFav = _destination != null &&
        (prefs?.isFavouriteStop(_destination!.stopUid) ?? false);
    final depLabelCustom = _useCustomDeparture
        ? '自訂 ${_formatClockHhMm(_departureTime)}'
        : '自訂時間';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Equal-width Origin & Destination boxes with centered Swap button over dividing border.
        Stack(
          alignment: Alignment.center,
          children: [
            Column(
              children: [
                _StopField(
                  key: const Key('planner_origin_field'),
                  dotColor: isDark
                      ? const Color(0xFF10B981)
                      : HopHkTheme.accentTeal,
                  label: _originPlace != null
                      ? '起點'
                      : '起點',
                  value: _endpointDisplay(
                    isOrigin: true,
                    placeholder: '輸入起點或地點...',
                  ),
                  selected: _origin != null || _originPlace != null,
                  onTap: () => _pickStop(isOrigin: true),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        key: const Key('planner_origin_locate_button'),
                        tooltip: '使用目前位置',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 34,
                          minHeight: 34,
                        ),
                        padding: EdgeInsets.zero,
                        onPressed: _locateOriginFromGps,
                        icon: Icon(
                          Icons.my_location_rounded,
                          size: 18,
                          color: iconFg,
                        ),
                      ),
                      IconButton(
                        key: const Key('planner_origin_fav_button'),
                        tooltip: '收藏起點',
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 34,
                          minHeight: 34,
                        ),
                        padding: EdgeInsets.zero,
                        onPressed: () =>
                            unawaited(_toggleEndpointFavourite(isOrigin: true)),
                        icon: Icon(
                          originIsFav
                              ? Icons.star_rounded
                              : Icons.star_border_rounded,
                          size: 20,
                          color: originIsFav ? starActive : iconFg,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                _StopField(
                  key: const Key('planner_dest_field'),
                  dotColor: isDark
                      ? const Color(0xFFEF4444)
                      : const Color(0xFFDC2626),
                  label: _destinationPlace != null
                      ? '目的地'
                      : '目的地',
                  value: _endpointDisplay(
                    isOrigin: false,
                    placeholder: '輸入目的地或地點...',
                  ),
                  selected: _destination != null || _destinationPlace != null,
                  onTap: () => _pickStop(isOrigin: false),
                  trailing: IconButton(
                    key: const Key('planner_dest_fav_button'),
                    tooltip: '收藏目的地',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 34,
                      minHeight: 34,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: () =>
                        unawaited(_toggleEndpointFavourite(isOrigin: false)),
                    icon: Icon(
                      destIsFav
                          ? Icons.star_rounded
                          : Icons.star_border_rounded,
                      size: 20,
                      color: destIsFav ? starActive : iconFg,
                    ),
                  ),
                ),
              ],
            ),
            // Centered circular Swap button overlapping dividing border without shrinking boxes.
            Material(
              color: isDark ? const Color(0xFF1E293B) : Colors.white,
              shape: CircleBorder(
                side: BorderSide(color: borderColor, width: 1.2),
              ),
              elevation: 2,
              child: InkWell(
                key: const Key('planner_swap_button'),
                customBorder: const CircleBorder(),
                onTap: _swapEndpoints,
                child: SizedBox(
                  width: 34,
                  height: 34,
                  child: Tooltip(
                    message: '對調起點與目的地',
                    child: Icon(
                      Icons.swap_vert_rounded,
                      size: 18,
                      color: isDark
                          ? HopHkDarkTokens.textPrimary
                          : HopHkTheme.textPrimary,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        // Two equal-width side-by-side Dropdowns: 成人/長者 + 即時出發/自訂時間
        Row(
          children: [
            Expanded(
              child: Container(
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: fieldBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: borderColor),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<FareProfile>(
                    key: const Key('planner_fare_dropdown'),
                    isExpanded: true,
                    value: _fareProfile,
                    dropdownColor: fieldBg,
                    icon: Icon(
                      Icons.keyboard_arrow_down_rounded,
                      color: iconFg,
                      size: 20,
                    ),
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: isDark
                          ? HopHkDarkTokens.textPrimary
                          : HopHkTheme.textPrimary,
                    ),
                    items: const [
                      DropdownMenuItem(
                        value: FareProfile.adult,
                        child: Text('成人'),
                      ),
                      DropdownMenuItem(
                        value: FareProfile.joyYou,
                        child: Text('長者'),
                      ),
                    ],
                    onChanged: (next) {
                      if (next == null || next == _fareProfile) return;
                      setState(() {
                        _fareProfile = next;
                        _userOverrodeFareProfile = true;
                      });
                      _persistPlannerSettings();
                      if (_resolveEndpointAnchor(isOrigin: true) != null &&
                          _resolveEndpointAnchor(isOrigin: false) != null) {
                        unawaited(_planJourney());
                      }
                    },
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Container(
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: fieldBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: borderColor),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    key: const Key('planner_departure_dropdown'),
                    isExpanded: true,
                    value: _useCustomDeparture ? 'custom' : 'now',
                    dropdownColor: fieldBg,
                    icon: Icon(
                      Icons.keyboard_arrow_down_rounded,
                      color: iconFg,
                      size: 20,
                    ),
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: isDark
                          ? HopHkDarkTokens.textPrimary
                          : HopHkTheme.textPrimary,
                    ),
                    items: [
                      const DropdownMenuItem(
                        value: 'now',
                        child: Text('即時出發'),
                      ),
                      DropdownMenuItem(
                        value: 'custom',
                        child: Text(depLabelCustom),
                      ),
                    ],
                    onChanged: (next) {
                      if (next == null) return;
                      if (next == 'now') {
                        _selectDepartNow();
                      } else {
                        unawaited(_pickDateTime());
                      }
                    },
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Tooltip(
              message: _effectiveBadWeather
                  ? '惡劣天氣模式已開啟（減少戶外步行）'
                  : '惡劣天氣模式（減少戶外步行）',
              child: Material(
                color: _effectiveBadWeather
                    ? (isDark
                        ? HopHkDarkTokens.accentTeal.withValues(alpha: 0.2)
                        : HopHkTheme.accentTeal.withValues(alpha: 0.14))
                    : fieldBg,
                borderRadius: BorderRadius.circular(10),
                child: InkWell(
                  key: const Key('planner_bad_weather_toggle'),
                  borderRadius: BorderRadius.circular(10),
                  onTap: () {
                    setState(() {
                      _badWeatherOverride = !_effectiveBadWeather;
                    });
                    if (_resolveEndpointAnchor(isOrigin: true) != null &&
                        _resolveEndpointAnchor(isOrigin: false) != null) {
                      unawaited(_planJourney());
                    }
                  },
                  child: Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: _effectiveBadWeather
                            ? (isDark
                                ? HopHkDarkTokens.accentTeal
                                : HopHkTheme.accentTeal)
                            : borderColor,
                      ),
                    ),
                    child: Icon(
                      Icons.umbrella_rounded,
                      size: 18,
                      color: _effectiveBadWeather
                          ? (isDark
                              ? HopHkDarkTokens.accentTeal
                              : HopHkTheme.accentTeal)
                          : iconFg,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        // Persistent multi-select transport mode filter pills (#12, Filled = Selected Only).
        Wrap(
          key: const Key('planner_mode_filter_bar'),
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final spec in const [
              ('BUS', '巴士'),
              ('MTR', '港鐵'),
              ('GMB', '小巴'),
              ('LRT', '輕鐵'),
              ('TRAM', '電車'),
              ('FERRY', '渡輪'),
            ])
              () {
                final modeCode = spec.$1;
                final label = spec.$2;
                final selected = _allowedModes.contains(modeCode);
                final activeBg = isDark
                    ? HopHkDarkTokens.accentTeal
                    : HopHkTheme.accentTeal;
                final activeFg =
                    isDark ? const Color(0xFF042F2E) : Colors.white;
                final inactiveFg = isDark
                    ? HopHkDarkTokens.textSecondary
                    : HopHkTheme.textSecondary;
                return InkWell(
                  key: Key('planner_mode_$modeCode'),
                  borderRadius: BorderRadius.circular(16),
                  onTap: () {
                    final next = Set<String>.from(_allowedModes);
                    if (selected) {
                      if (next.length <= 1) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('請至少保留一種交通工具'),
                            duration: Duration(seconds: 2),
                          ),
                        );
                        return;
                      }
                      next.remove(modeCode);
                    } else {
                      next.add(modeCode);
                    }
                    setState(() => _allowedModes = next);
                    _persistPlannerSettings();
                    if (_result != null &&
                        (_origin != null || _originPlace != null) &&
                        (_destination != null || _destinationPlace != null)) {
                      unawaited(_planJourney());
                    }
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: selected ? activeBg : Colors.transparent,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: selected ? activeBg : borderColor,
                      ),
                    ),
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight:
                            selected ? FontWeight.w700 : FontWeight.w500,
                        color: selected ? activeFg : inactiveFg,
                      ),
                    ),
                  ),
                );
              }(),
          ],
        ),
        const SizedBox(height: 10),
        // Full-width sleek teal button
        FilledButton(
          key: const Key('planner_go_button'),
          style: FilledButton.styleFrom(
            backgroundColor:
                isDark ? HopHkDarkTokens.accentTeal : HopHkTheme.accentTeal,
            foregroundColor: isDark ? const Color(0xFF042F2E) : Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            padding: const EdgeInsets.symmetric(vertical: 12),
            textStyle: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
            ),
          ),
          onPressed: _planning ? null : _planJourney,
          child: const Text('規劃路線'),
        ),
        const SizedBox(height: 10),
        // Unified horizontal rounded segmented ranking bar (5 equal-width options: 推薦 + 4 modes)
        Container(
          key: const Key('planner_rank_bar'),
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: fieldBg,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: borderColor),
          ),
          child: Row(
            children: [
              _buildRankSegment(
                key: const Key('planner_rank_recommended'),
                isDark: isDark,
                label: '推薦',
                selected: _rankMode == PlannerRankMode.recommended,
                onTap: () {
                  setState(() => _rankMode = PlannerRankMode.recommended);
                  _persistPlannerSettings();
                },
              ),
              _buildRankSegment(
                key: const Key('planner_rank_fastest'),
                isDark: isDark,
                label: '最快',
                selected: _rankMode == PlannerRankMode.fastest,
                onTap: () {
                  setState(() => _rankMode = PlannerRankMode.fastest);
                  _persistPlannerSettings();
                },
              ),
              _buildRankSegment(
                key: const Key('planner_rank_cheapest'),
                isDark: isDark,
                label: '最平',
                selected: _rankMode == PlannerRankMode.cheapest,
                onTap: () {
                  setState(() => _rankMode = PlannerRankMode.cheapest);
                  _persistPlannerSettings();
                },
              ),
              _buildRankSegment(
                key: const Key('planner_rank_transfers'),
                isDark: isDark,
                label: '少轉車',
                selected: _rankMode == PlannerRankMode.fewestTransfers,
                onTap: () {
                  setState(() => _rankMode = PlannerRankMode.fewestTransfers);
                  _persistPlannerSettings();
                },
              ),
              _buildRankSegment(
                key: const Key('planner_rank_walk'),
                isDark: isDark,
                label: '少步行',
                selected: _rankMode == PlannerRankMode.leastWalking,
                onTap: () {
                  setState(() => _rankMode = PlannerRankMode.leastWalking);
                  _persistPlannerSettings();
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildHistoryCard(AppPreferencesController prefs) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final history = prefs.plannerState.history.take(10).toList(growable: false);
    final colors = HopHkColors.of(context);
    return Card(
      key: const Key('planner_history_list'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Text(
                  '最近規劃',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: colors.textSecondary,
                  ),
                ),
                const Spacer(),
                TextButton(
                  key: const Key('planner_clear_history_button'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: () => unawaited(prefs.clearPlannerHistory()),
                  child: const Text('清除'),
                ),
              ],
            ),
            for (final entry in history)
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => _applyHistoryEntry(entry),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.history_rounded,
                        size: 16,
                        color: isDark
                            ? HopHkDarkTokens.textSecondary
                            : const Color(0xFF64748B),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${entry.origin.displayLabel} → ${entry.dest.displayLabel}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: colors.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StopField extends StatelessWidget {
  const _StopField({
    super.key,
    required this.dotColor,
    required this.label,
    required this.value,
    required this.selected,
    required this.onTap,
    this.trailing,
  });

  final Color dotColor;
  final String label;
  final String value;
  final bool selected;
  final VoidCallback onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final large = HopHkTheme.isLargeText(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final primary = isDark ? HopHkDarkTokens.textPrimary : HopHkTheme.primaryInk;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        border: Border.all(
          color: isDark ? HopHkDarkTokens.cardBorder : HopHkTheme.cardBorder,
        ),
        borderRadius: BorderRadius.circular(12),
        color: isDark ? HopHkDarkTokens.cardSurface : HopHkTheme.cardSurface,
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.fromLTRB(12, large ? 10 : 9, 6, large ? 10 : 9),
          child: Row(
            children: [
              Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: dotColor,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: dotColor.withValues(alpha: 0.35),
                    width: 3,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label,
                      style: TextStyle(fontSize: 10, color: muted),
                    ),
                    Text(
                      value,
                      maxLines: large ? null : 1,
                      overflow: large ? null : TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w400,
                        color: selected ? primary : muted,
                      ),
                    ),
                  ],
                ),
              ),
              if (trailing != null) trailing!,
            ],
          ),
        ),
      ),
    );
  }
}

class _ServiceStatusDot extends StatelessWidget {
  const _ServiceStatusDot({required this.status});

  final ServiceDotStatus status;

  @override
  Widget build(BuildContext context) {
    final (color, label) = switch (status) {
      ServiceDotStatus.inService => (const Color(0xFF15803D), 'In service'),
      ServiceDotStatus.nearLastService => (const Color(0xFFD97706), 'Near last'),
      ServiceDotStatus.ended => (const Color(0xFF64748B), 'Ended'),
      ServiceDotStatus.disrupted => (const Color(0xFFB91C1C), 'Disrupted'),
    };
    return Tooltip(
      message: label,
      child: Semantics(
        label: 'Service status: $label',
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniTag extends StatelessWidget {
  const _MiniTag({required this.label, required this.bg, required this.fg});

  final String label;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: fg),
      ),
    );
  }
}

class _DisruptionSummaryBanner extends StatelessWidget {
  const _DisruptionSummaryBanner({
    required this.incidents,
    required this.attributionText,
  });

  final List<TrafficIncident> incidents;
  final String attributionText;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final hasSuspended = incidents.any(
      (i) => i.isMapped && i.severity == DisruptionSeverity.suspended,
    );
    final mappedCount = incidents.where((i) => i.isMapped).length;
    final infoCount = incidents.length - mappedCount;
    final bg = hasSuspended
        ? (isDark ? const Color(0xFF450A0A) : const Color(0xFFFEF2F2))
        : (isDark ? const Color(0xFF451A03) : const Color(0xFFFFF7ED));
    final border = hasSuspended
        ? (isDark ? const Color(0xFF991B1B) : const Color(0xFFFCA5A5))
        : (isDark ? const Color(0xFFB45309) : const Color(0xFFFDBA74));
    final fg = hasSuspended
        ? (isDark ? const Color(0xFFFECACA) : const Color(0xFF991B1B))
        : (isDark ? const Color(0xFFFDE68A) : const Color(0xFF9A3412));
    final primaryText = isDark ? HopHkDarkTokens.textPrimary : HopHkTheme.primaryInk;
    final secondaryText =
        isDark ? HopHkDarkTokens.textSecondary : const Color(0xFF475569);
    final mutedText = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

    return Card(
      key: const Key('planner_disruption_banner'),
      color: bg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: border),
      ),
      child: ExpansionTile(
        tilePadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
        childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
        leading: Icon(
          hasSuspended ? Icons.report_outlined : Icons.warning_amber_rounded,
          color: fg,
          size: 20,
        ),
        title: Text(
          'Active Traffic / Rail Notices (${incidents.length})',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: fg,
          ),
        ),
        subtitle: Text(
          '$mappedCount affecting routing · $infoCount info only',
          style: TextStyle(fontSize: 11, color: fg.withValues(alpha: 0.9)),
        ),
        children: [
          for (final inc in incidents) ...[
            const Divider(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          _MiniTag(
                            label: inc.mappingLabel,
                            bg: inc.isMapped
                                ? (inc.severity == DisruptionSeverity.suspended
                                    ? (isDark
                                        ? const Color(0xFF7F1D1D)
                                        : const Color(0xFFFEE2E2))
                                    : (isDark
                                        ? const Color(0xFF78350F)
                                        : const Color(0xFFFFEDD5)))
                                : (isDark
                                    ? const Color(0xFF334155)
                                    : const Color(0xFFE2E8F0)),
                            fg: inc.isMapped
                                ? fg
                                : (isDark
                                    ? HopHkDarkTokens.textPrimary
                                    : const Color(0xFF334155)),
                          ),
                          if (inc.isMapped)
                            _MiniTag(
                              label: inc.severity == DisruptionSeverity.suspended
                                  ? 'Suspended'
                                  : 'Delayed',
                              bg: inc.severity == DisruptionSeverity.suspended
                                  ? (isDark
                                      ? const Color(0xFF7F1D1D)
                                      : const Color(0xFFFEE2E2))
                                  : (isDark
                                      ? const Color(0xFF78350F)
                                      : const Color(0xFFFFEDD5)),
                              fg: fg,
                            ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        inc.displayTitle,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: primaryText,
                        ),
                      ),
                      if (inc.displaySummary.isNotEmpty &&
                          inc.displaySummary != inc.displayTitle)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            inc.displaySummary,
                            style: TextStyle(
                              fontSize: 11,
                              color: secondaryText,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              attributionText,
              key: const Key('planner_disruption_attribution'),
              style: TextStyle(fontSize: 10, color: mutedText),
            ),
          ),
        ],
      ),
    );
  }
}

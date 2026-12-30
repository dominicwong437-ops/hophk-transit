import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:latlong2/latlong.dart';
import 'package:material_ui/material_ui.dart';

import '../data/app_preferences.dart';
import '../data/database_manager.dart';
import '../data/models.dart';
import '../data/transit_repository.dart';
import '../disruptions/disruption_coordinator.dart';
import '../disruptions/disruption_models.dart';
import '../disruptions/typhoon_warning_service.dart';
import '../eta/eta_coordinator.dart';
import '../map/location_provider.dart';
import '../map/offline_map_manager.dart';
import '../map/offline_ped_graph_manager.dart';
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
import '../routing/walk_penalty.dart';
import 'route_detail_screen.dart';
import 'route_service_status.dart';
import 'settings_screen.dart';
import 'theme/hophk_theme.dart';
import '../places/smart_search_utils.dart';
import 'timeline_formatters.dart';
import 'widgets/itinerary_card.dart';
import 'widgets/operator_badge.dart';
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
    this.isPublicHoliday,
  });

  final DatabaseManager databaseManager;
  final TransitRepository repository;
  final EtaCoordinator etaCoordinator;
  final OfflineMapManager? offlineMapManager;
  final OfflinePedGraphManager? offlinePedGraphManager;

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
  bool _badWeather = false;
  PlannerRankMode _rankMode = PlannerRankMode.fastest;
  final Set<String> _expandedSignatures = <String>{};
  final Map<String, String> _selectedFerryVariantBySig = <String, String>{};
  String? _autoExpandedFirstSig;
  FareProfile _fareProfile = FareProfile.adult;
  bool _userOverrodeFareProfile = false;
  bool _lastLargeTextMode = false;

  RoutingGraph? _cachedGraph;
  String? _cachedVersion;
  Map<String, List<MtrExitPoint>> _mtrExitsByStation = const {};
  Map<String, WalkPenaltyProfile> _walkPenalties = const {};
  Map<String, double> _stopElevations = const {};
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
    final largeOn = prefs?.largeTextMode ?? false;
    if (largeOn && !_lastLargeTextMode && !_userOverrodeFareProfile) {
      _fareProfile = FareProfile.joyYou;
    }
    _lastLargeTextMode = largeOn;
  }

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
        _error = null;
      });
    }
  }

  Future<RoutingGraph> _getGraph() async {
    final version = widget.databaseManager.currentVersionInfo.dataVersion;
    if (_cachedGraph != null && (_cachedVersion == version || widget.initialGraph != null)) {
      return _cachedGraph!;
    }
    final loaded = await loadRoutingGraphFromDb(widget.databaseManager.database);
    final exits = await loadMtrExitsSafely(widget.databaseManager.database);
    final penalties = await loadWalkPenaltiesSafely(widget.databaseManager.database);
    final elevations = await loadStopElevationsSafely(widget.databaseManager.database);
    _cachedGraph = loaded;
    _mtrExitsByStation = exits;
    _walkPenalties = penalties;
    _stopElevations = elevations;
    _cachedVersion = version;
    return loaded;
  }

  VenueAnchor _stopToAnchor(TransitStop stop, String role) {
    return VenueAnchor.centroid(
      id: '$role:${stop.stopUid}',
      nameEn: stop.nameEn.isNotEmpty ? stop.nameEn : stop.stopUid,
      nameZh: stop.nameZh.isNotEmpty ? stop.nameZh : null,
      lat: stop.lat,
      lon: stop.lon,
    );
  }

  VenueAnchor? _resolveEndpointAnchor({required bool isOrigin}) {
    final stop = isOrigin ? _origin : _destination;
    final place = isOrigin ? _originPlace : _destinationPlace;
    final role = isOrigin ? 'orig' : 'dest';
    if (stop != null) return _stopToAnchor(stop, role);
    if (place != null) return place.toVenueAnchor(role);
    return null;
  }

  void _swapEndpoints() {
    setState(() {
      final tmpStop = _origin;
      final tmpPlace = _originPlace;
      _origin = _destination;
      _originPlace = _destinationPlace;
      _destination = tmpStop;
      _destinationPlace = tmpPlace;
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
    if (_resolveEndpointAnchor(isOrigin: true) != null &&
        _resolveEndpointAnchor(isOrigin: false) != null) {
      unawaited(_planJourney());
    }
  }

  Future<void> _planJourney() async {
    final origAnchor = _resolveEndpointAnchor(isOrigin: true);
    final destAnchor = _resolveEndpointAnchor(isOrigin: false);
    if (origAnchor == null || destAnchor == null) {
      setState(() => _error = '請先選擇起點及目的地。');
      return;
    }

    final gen = ++_planGen;
    setState(() {
      _planning = true;
      _error = null;
      _legEtas.clear();
      _enrichingEta = false;
    });

    try {
      final results = await Future.wait([
        _getGraph(),
        _refreshDisruptions(),
        _refreshTyphoonWarning(),
      ]);
      if (!mounted || gen != _planGen) return;
      final graph = results[0] as RoutingGraph;
      final snap = results[1] as DisruptionSnapshot?;
      final query = RoutingQuery(
        origin: origAnchor,
        destination: destAnchor,
        departureTime: _departureTime,
        isPublicHoliday: _effectiveIsPublicHoliday,
        fareProfile: _fareProfile,
        disruptionOverlay: _effectiveOverlay(snap),
        config: RoutingConfig(
          walkSpeedMps: _walkSpeedMps,
          badWeather: _badWeather,
        ),
      );

      // Run in a background isolate on large live-scale graphs to keep UI jank-free.
      final RoutingResult res;
      if (graph.stops.length > 200) {
        final pen = _walkPenalties;
        final elev = _stopElevations;
        res = await planInIsolate((graph, query, pen, elev));
      } else {
        res = JourneyRouter(
          graph,
          walkPenalties: _walkPenalties,
          stopElevations: _stopElevations,
        ).plan(query);
      }

      if (!mounted || gen != _planGen) return;
      setState(() {
        _result = res;
        _planning = false;
      });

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

  String _etaKey(TransitLeg leg) => '${leg.routeUid}@${leg.fromStopUid}';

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
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => SettingsScreen(
                    databaseManager: widget.databaseManager,
                    offlineMapManager: widget.offlineMapManager,
                    offlinePedGraphManager: widget.offlinePedGraphManager,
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
          else if (result == null)
            Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 22),
                child: Row(
                  children: [
                    Icon(
                      Icons.route_rounded,
                      size: 20,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? HopHkDarkTokens.accentTeal
                          : HopHkTheme.accentTeal,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '輸入起點及目的地即可規劃路線',
                        style: TextStyle(
                          fontSize: 14,
                          color: Theme.of(context).brightness == Brightness.dark
                              ? HopHkDarkTokens.textSecondary
                              : const Color(0xFF475569),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            )
          else ...[
            if (result.itineraries.isEmpty)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Text(
                    result.isTruncated
                        ? '搜尋範圍已達上限，暫時未能找出合適的路線。請嘗試調整起點、目的地或出發時間。'
                        : '暫時找不到合適的路線，請嘗試調整起點、目的地或出發時間。',
                    style: TextStyle(
                      color: Theme.of(context).brightness == Brightness.dark
                          ? HopHkDarkTokens.textSecondary
                          : const Color(0xFF475569),
                    ),
                  ),
                ),
              )
            else ...[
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
                entries.sort((a, b) {
                  if (_typhoonWarning.isT8OrAbove &&
                      a.adv.isDemoted != b.adv.isDemoted) {
                    return a.adv.isDemoted ? 1 : -1;
                  }
                  int walkSec(JourneyItinerary it) => it.legs
                      .whereType<WalkLeg>()
                      .fold<int>(0, (s, l) => s + l.durationSec);
                  switch (_rankMode) {
                    case PlannerRankMode.fastest:
                      final c = a.itin.totalTimeSec
                          .compareTo(b.itin.totalTimeSec);
                      return c != 0 ? c : a.idx.compareTo(b.idx);
                    case PlannerRankMode.cheapest:
                      final af = a.itin.totalFareCents ?? 999999;
                      final bf = b.itin.totalFareCents ?? 999999;
                      final c = af.compareTo(bf);
                      return c != 0
                          ? c
                          : a.itin.totalTimeSec.compareTo(b.itin.totalTimeSec);
                    case PlannerRankMode.fewestTransfers:
                      final c = a.itin.transfers.compareTo(b.itin.transfers);
                      return c != 0
                          ? c
                          : a.itin.totalTimeSec.compareTo(b.itin.totalTimeSec);
                    case PlannerRankMode.leastWalking:
                      final c = walkSec(a.itin).compareTo(walkSec(b.itin));
                      return c != 0
                          ? c
                          : a.itin.totalTimeSec.compareTo(b.itin.totalTimeSec);
                  }
                });
                final remSt = _reminderController.state;
                return [
                  if (remSt.isActive || remSt.status == ReminderStatus.triggered)
                    Builder(
                      builder: (ctx) {
                        final dark = Theme.of(ctx).brightness == Brightness.dark;
                        final triggered = remSt.status == ReminderStatus.triggered;
                        return Container(
                          key: const Key('active_reminder_banner'),
                          width: double.infinity,
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: triggered
                                ? (dark ? const Color(0xFF14532D) : const Color(0xFFDCFCE7))
                                : (dark ? const Color(0xFF1E3A8A) : const Color(0xFFEFF6FF)),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: triggered
                                  ? (dark ? const Color(0xFF22C55E) : const Color(0xFF86EFAC))
                                  : (dark ? const Color(0xFF3B82F6) : const Color(0xFF93C5FD)),
                            ),
                          ),
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            alignment: WrapAlignment.spaceBetween,
                            children: [
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    remSt.bannerMessage ??
                                        remSt.statusLabel ??
                                        '提醒已開啟',
                                    key: const Key('active_reminder_banner_text'),
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      color: dark
                                          ? HopHkDarkTokens.textPrimary
                                          : HopHkTheme.primaryInk,
                                    ),
                                  ),
                                  if (remSt.transferCountdown != null)
                                    Text(
                                      remSt.transferCountdown!,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: dark
                                            ? HopHkDarkTokens.textSecondary
                                            : const Color(0xFF334155),
                                      ),
                                    ),
                                  if (remSt.leaveByPlan != null)
                                    Text(
                                      '${remSt.leaveByPlan!.formattedCountdown(_now())}'
                                      ' (${remSt.leaveByPlan!.sourceLabel})',
                                      key: const Key('active_leave_by_text'),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: dark
                                            ? HopHkDarkTokens.textSecondary
                                            : const Color(0xFF334155),
                                      ),
                                    ),
                                ],
                              ),
                              TextButton.icon(
                                key: const Key('reminder_cancel_button'),
                                onPressed: () => _reminderController.cancel(),
                                icon: const Icon(Icons.close, size: 16),
                                label: const Text('取消'),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ...() {
                    final resolved = entries.map((e) {
                      final rawVariants =
                          widget.initialFerryVariants?[e.itin.signature] ??
                              const <FerryVariantOption>[];
                      final allowed = filterFerryVariantsForRankMode(
                        options: rawVariants,
                        rankMode: _rankMode,
                      );
                      final ferryIdx = e.itin.legs.indexWhere(
                        (l) =>
                            l is TransitLeg &&
                            (l.mode.toLowerCase() == 'ferry' ||
                                l.operatorCode.toUpperCase() == 'FERRY'),
                      );
                      FerryVariantOption? activeVar;
                      if (allowed.isNotEmpty) {
                        final chosenId =
                            _selectedFerryVariantBySig[e.itin.signature];
                        activeVar = allowed.firstWhere(
                          (v) => v.id == chosenId,
                          orElse: () => allowed.first,
                        );
                      }
                      final effectiveItin =
                          (activeVar != null && ferryIdx >= 0)
                              ? applyFerryVariantToItinerary(
                                  base: e.itin,
                                  ferryLegIndex: ferryIdx,
                                  selected: activeVar,
                                )
                              : e.itin;
                      return (
                        entry: e,
                        allowed: allowed,
                        activeVar: activeVar,
                        effective: effectiveItin,
                      );
                    }).toList(growable: false);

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
                  }(),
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

  Color _legColor(TransitLeg leg) {
    final op = leg.operatorCode.toUpperCase();
    if (op == 'MTR' || op == 'AEL') {
      return HopHkTheme.mtrLineColor(leg.routeCode);
    }
    return HopHkTheme.operatorColor(leg.operatorCode);
  }

  Color _legForeground(TransitLeg leg) {
    final op = leg.operatorCode.toUpperCase();
    if (op == 'MTR' || op == 'AEL') {
      return HopHkTheme.mtrLineForeground(leg.routeCode);
    }
    return HopHkTheme.operatorForeground(leg.operatorCode);
  }

  LatLng? _resolveWalkEndpoint(String nodeId, RoutingGraph? activeGraph) {
    final g = activeGraph ?? _cachedGraph;
    final stop = g?.stops[nodeId];
    if (stop != null) {
      return LatLng(stop.lat, stop.lon);
    }
    if (_origin != null && _origin!.stopUid == nodeId) {
      return LatLng(_origin!.lat, _origin!.lon);
    }
    if (_destination != null && _destination!.stopUid == nodeId) {
      return LatLng(_destination!.lat, _destination!.lon);
    }
    if (_originPlace != null &&
        (nodeId == 'origin' || _originPlace!.id == nodeId)) {
      return LatLng(_originPlace!.lat, _originPlace!.lon);
    }
    if (_destinationPlace != null &&
        (nodeId == 'destination' || _destinationPlace!.id == nodeId)) {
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
    final totalMinutes =
        (itinerary.totalTimeSec / 60).round().clamp(1, 999);
    final arrTime = _departureTime.add(Duration(seconds: itinerary.totalTimeSec));
    final isJoyYou = itinerary.fareProfile == FareProfile.joyYou;
    final fareLabel = itinerary.totalFareCents != null
        ? '${isJoyYou ? '長者優惠 ' : ''}HK\$${(itinerary.totalFareCents! / 100).toStringAsFixed(1)}'
        : '車費未提供';
    final hasSectionFare =
        itinerary.transitLegs.any((l) => l.fareSource == 'section');
    final hasWikiBbi = itinerary.transitLegs.any(
      (l) => l.bbiAppliedCents > 0 && l.bbiConfidence == 'community_wiki',
    );
    final totalBbiCents = itinerary.transitLegs.fold<int>(0, (sum, l) {
      if (l.bbiAppliedCents <= 0) return sum;
      if (isJoyYou &&
          !l.concessionExcluded &&
          !l.deluxeConcessionExcluded &&
          l.adultFareCents != null &&
          l.fareCents != null) {
        final noBbiJoy = computeJoyYouFareCents(l.adultFareCents!);
        final saving = noBbiJoy - l.fareCents!;
        return sum + (saving > 0 ? saving : 0);
      }
      return sum + l.bbiAppliedCents;
    });
    final excludedLegs = itinerary.transitLegs
        .where((l) => l.concessionExcluded || l.deluxeConcessionExcluded)
        .toList(growable: false);

    final segments = itinerary.legs.map((leg) {
      if (leg is WalkLeg) {
        return ItineraryBarSegment(
          durationSec: leg.durationSec,
          color: Colors.transparent,
          isWalk: true,
        );
      }
      final tLeg = leg as TransitLeg;
      final isFerrySeg = tLeg.mode.toLowerCase() == 'ferry' ||
          tLeg.operatorCode.toUpperCase() == 'FERRY';
      return ItineraryBarSegment(
        durationSec: tLeg.durationSec,
        color: _legColor(tLeg),
        foregroundColor: _legForeground(tLeg),
        isFerry: isFerrySeg,
        label: formatTransitBadgeLabel(
          operatorCode: tLeg.operatorCode,
          routeCode: tLeg.routeCode,
          mode: tLeg.mode,
        ),
        icon: transitModeIcon(
          operatorCode: tLeg.operatorCode,
          mode: tLeg.mode,
        ),
      );
    }).toList(growable: false);

    final firstTransit =
        itinerary.transitLegs.isNotEmpty ? itinerary.transitLegs.first : null;
    final firstWalk = itinerary.legs.isNotEmpty && itinerary.legs.first is WalkLeg
        ? itinerary.legs.first as WalkLeg
        : null;
    var statusTone = ServiceStatusTone.normal;
    var countdownLabel = '';
    var boardingStopName =
        _origin?.nameZh.isNotEmpty == true ? _origin!.nameZh : (_origin?.nameEn ?? '');
    final isCustomDeparture =
        _useCustomDeparture || _departureTime.difference(now).inMinutes.abs() >= 5;
    final firstWalkSec = firstWalk?.durationSec ?? 0;
    final firstArriveStopTime = _departureTime.add(Duration(seconds: firstWalkSec));
    if (firstTransit != null) {
      boardingStopName = _zhStopLabel(
        firstTransit.fromStopUid,
        firstTransit.fromStopName,
      );
      if (firstTransit.isSuspended) {
        statusTone = ServiceStatusTone.red;
      } else if (firstTransit.disruptionWarnings.isNotEmpty ||
          firstTransit.disruptionDelaySec > 0 ||
          (typhoonAdvisory?.isDemoted ?? false)) {
        statusTone = ServiceStatusTone.amber;
      }
      final firstEta = _legEtas[_etaKey(firstTransit)];
      final catchableThreshold =
          firstArriveStopTime.subtract(const Duration(seconds: 30));
      final catchableFirst = (!isCustomDeparture &&
              firstEta != null &&
              firstEta.entries.isNotEmpty)
          ? firstEta.entries
              .map((e) => e.etaTime)
              .whereType<DateTime>()
              .where((t) => !t.isBefore(catchableThreshold))
              .toList(growable: false)
          : const <DateTime>[];
      final firstBoardClocks = resolveLegTimelineClocks(
        arriveStopClock: firstArriveStopTime,
        catchableEtaClock:
            catchableFirst.isNotEmpty ? catchableFirst.first : null,
        fallbackWaitSec: firstTransit.waitSec,
        rideSec: firstTransit.inVehicleSec,
      );
      final waitMin = (firstBoardClocks.effectiveWaitSec / 60).round();
      if (catchableFirst.isNotEmpty) {
        countdownLabel = waitMin <= 1 ? '即將到站' : '$waitMin 分鐘後有車';
      } else if (firstBoardClocks.effectiveWaitSec > 0) {
        countdownLabel = waitMin <= 1 ? '即將開出' : '約 $waitMin 分鐘後有車';
      }
    }

    final transferSummary =
        itinerary.transfers == 0 ? '直達' : '轉乘 ${itinerary.transfers} 次';
    final summaryParts = <String>[
      if (firstWalk != null && boardingStopName.trim().isNotEmpty)
        '${(firstWalk.durationSec / 60).round().clamp(1, 120)} 分鐘到${boardingStopName.trim()}'
      else if (boardingStopName.trim().isNotEmpty)
        '於 ${boardingStopName.trim()} 上車',
      if (countdownLabel.isNotEmpty) countdownLabel,
      transferSummary,
    ];
    final summaryLine = summaryParts.join(' · ');

    var cursor = _departureTime;
    final timelineLegs = <ItineraryTimelineLeg>[];
    for (var i = 0; i < itinerary.legs.length; i++) {
      final leg = itinerary.legs[i];
      final startTime = cursor;
      final endTime = startTime.add(Duration(seconds: leg.durationSec));
      cursor = endTime;
      if (leg is WalkLeg) {
        final walkMin = (leg.durationSec / 60).round().clamp(1, 120);
        final distM = leg.distanceMeters.round();
        final transferLabel = leg.isTransfer || leg.isMtrInterchange
            ? formatTransferLabel(
                isMtrInterchange: leg.isMtrInterchange,
                isSameStopGroup: leg.isSameStopGroup,
                fromStopId: leg.fromId,
                toStopId: leg.toId,
              )
            : '';
        final penaltyTags = walkPenaltyHintTags(hardSlope: leg.hardSlope);
        final walkLine2 = formatWalkStepLine2(
          durationMinutes: walkMin,
          distanceMeters: distM,
          transferLabel: transferLabel,
          extraHints: penaltyTags,
        );
        final walkHintForMap = formatWalkLegHint(
          distanceMeters: leg.distanceMeters,
          hardSlope: leg.hardSlope,
        );
        final nextLeg = i + 1 < itinerary.legs.length ? itinerary.legs[i + 1] : null;
        final isTightWalk = leg.isTransfer &&
            nextLeg is TransitLeg &&
            isTightTransferWait(nextLeg.waitSec);
        final startCoord = _resolveWalkEndpoint(leg.fromId, activeGraph);
        final endCoord = _resolveWalkEndpoint(leg.toId, activeGraph);
        final showWalkMap = canShowWalkLegMap(
          isMtrInterchange: leg.isMtrInterchange,
          fromStopId: leg.fromId,
          toStopId: leg.toId,
          distanceMeters: leg.distanceMeters,
          startLat: startCoord?.latitude,
          startLon: startCoord?.longitude,
          endLat: endCoord?.latitude,
          endLon: endCoord?.longitude,
        );
        timelineLegs.add(
          ItineraryTimelineLeg(
            startTimeLabel: _formatClockHhMm(startTime),
            endTimeLabel: _formatClockHhMm(endTime),
            color: const Color(0xFF94A3B8),
            isWalk: true,
            badgeLabel: '步行',
            fareLabel: '',
            transferLabel: transferLabel.isNotEmpty ? transferLabel : null,
            directionLabel: '',
            durationLabel: walkLine2,
            fromStopName: _zhStopLabel(leg.fromId, leg.fromLabel),
            toStopName: _zhStopLabel(leg.toId, leg.toLabel),
            walkHint: null,
            isTight: isTightWalk,
            onTapWalk: showWalkMap && startCoord != null && endCoord != null
                ? () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => WalkLegMapScreen(
                          fromLabel: _zhStopLabel(leg.fromId, leg.fromLabel),
                          toLabel: _zhStopLabel(leg.toId, leg.toLabel),
                          start: startCoord,
                          end: endCoord,
                          durationMinutes: walkMin,
                          distanceMeters: distM,
                          hint: walkHintForMap.isNotEmpty ? walkHintForMap : null,
                          offlineMapManager: widget.offlineMapManager,
                          offlinePedGraphManager:
                              widget.offlinePedGraphManager,
                        ),
                      ),
                    )
                : null,
          ),
        );
      } else {
        final tLeg = leg as TransitLeg;
        // Guarantee a dedicated consistent walk/transfer step between any two consecutive transit legs.
        if (i > 0 && itinerary.legs[i - 1] is TransitLeg) {
          final prevLeg = itinerary.legs[i - 1] as TransitLeg;
          final sameId = prevLeg.toStopUid.isNotEmpty &&
              prevLeg.toStopUid == tLeg.fromStopUid;
          final isMtrTransfer = prevLeg.operatorCode.toUpperCase() == 'MTR' &&
              tLeg.operatorCode.toUpperCase() == 'MTR';
          final transferLabel = formatTransferLabel(
            isMtrInterchange: isMtrTransfer,
            isSameStopGroup: sameId,
            fromStopId: prevLeg.toStopUid,
            toStopId: tLeg.fromStopUid,
          );
          final waitMin = (tLeg.waitSec / 60).round().clamp(1, 60);
          timelineLegs.add(
            ItineraryTimelineLeg(
              startTimeLabel: _formatClockHhMm(startTime),
              endTimeLabel: _formatClockHhMm(startTime),
              color: const Color(0xFF94A3B8),
              isWalk: true,
              badgeLabel: '步行',
              fareLabel: '',
              transferLabel: transferLabel,
              directionLabel: '',
              durationLabel: formatWalkStepLine2(
                durationMinutes: isMtrTransfer ? waitMin : 1,
                distanceMeters: 0,
                transferLabel: transferLabel,
              ),
              fromStopName: _zhStopLabel(prevLeg.toStopUid, prevLeg.toStopName),
              toStopName: _zhStopLabel(tLeg.fromStopUid, tLeg.fromStopName),
              isTight: isTightTransferWait(tLeg.waitSec),
              onTapWalk: null,
            ),
          );
        }

        final etaRes = _legEtas[_etaKey(tLeg)];
        final isFerryLeg = tLeg.mode.toLowerCase() == 'ferry' ||
            tLeg.operatorCode.toUpperCase() == 'FERRY';
        final ferryScheduleNote = (isFerryLeg &&
                selectedFerryVariant?.nextSailingLabel != null &&
                selectedFerryVariant!.nextSailingLabel!.isNotEmpty)
            ? '${selectedFerryVariant.label} · ${selectedFerryVariant.nextSailingLabel}'
            : null;
        final catchableThreshold =
            startTime.subtract(const Duration(seconds: 30));
        final liveEtaTimes = (etaRes != null && etaRes.entries.isNotEmpty)
            ? etaRes.entries
                .map((e) => e.etaTime)
                .whereType<DateTime>()
                .toList(growable: false)
            : const <DateTime>[];
        final catchableLiveTimes = !isCustomDeparture
            ? liveEtaTimes
                .where((t) => !t.isBefore(catchableThreshold))
                .toList(growable: false)
            : const <DateTime>[];
        // Single source of truth for wait: live catchable ETA updates wait,
        // board clock, alight clock, and ETA chip atomically (or none).
        final effectiveWaitSec = catchableLiveTimes.isNotEmpty
            ? math.max(0, catchableLiveTimes.first.difference(startTime).inSeconds)
            : tLeg.waitSec;
        final estBoard = startTime.add(Duration(seconds: effectiveWaitSec));
        final estAlight = estBoard.add(Duration(seconds: tLeg.inVehicleSec));
        cursor = estAlight;
        final stopCount = (tLeg.toSeq - tLeg.fromSeq).abs();
        final inVehMin = (tLeg.inVehicleSec / 60).round().clamp(1, 240);
        final effectiveWaitMin = (effectiveWaitSec / 60).round();
        final waitDurationLabel = effectiveWaitSec >= 30
            ? '候車 $effectiveWaitMin 分鐘'
            : '即將開出';
        final liveEtaMinutes = liveEtaTimes
            .map((t) => (t.difference(now).inSeconds / 60).round())
            .toList(growable: false);
        final minEtaMin =
            (startTime.difference(now).inSeconds / 60).floor().clamp(0, 180);
        final headwayMin =
            (tLeg.headwaySec != null && tLeg.headwaySec! > 0)
                ? (tLeg.headwaySec! / 60).round()
                : null;
        final nextDepLabel = formatNextDeparturesLabel(
          isCustomDeparture: isCustomDeparture,
          etaChecked: etaRes != null,
          liveEtaMinutes: liveEtaMinutes,
          minEtaMinutes: minEtaMin,
          estimatedWaitMinutes: effectiveWaitMin,
          headwayEstimateMinutes: headwayMin,
          ferryScheduleNote: ferryScheduleNote,
        );
        // Build compact ETA pill strip strictly from real catchable live ETAs.
        final catchableLiveMins = catchableLiveTimes
            .map((t) => (t.difference(now).inSeconds / 60).round().clamp(0, 180))
            .take(3)
            .toList(growable: false);
        final List<String> etaPills;
        final String etaPrefix;
        if (catchableLiveMins.isNotEmpty && ferryScheduleNote == null) {
          etaPrefix = 'ETA';
          etaPills = catchableLiveMins.map((m) => "$m'").toList(growable: false);
        } else {
          etaPrefix = 'ETA';
          etaPills = const [];
        }

        final isRail = tLeg.operatorCode.toUpperCase() == 'MTR' ||
            tLeg.operatorCode.toUpperCase() == 'AEL' ||
            tLeg.operatorCode.toUpperCase() == 'LRT';
        final firstPlatform = (etaRes != null && etaRes.entries.isNotEmpty)
            ? etaRes.entries.first.platform
            : null;
        // STRICT DATA RULE: only show platform when live ETA reports a real platform.
        final String? realPlatformLabel =
            (isRail && firstPlatform != null && firstPlatform.trim().isNotEmpty)
                ? '${firstPlatform.trim()} 號月台'
                : null;
        final legFare = formatTransitLegFareLabel(
          fareKnown: tLeg.fareKnown,
          fareCents: tLeg.fareCents,
          bbiAppliedCents: tLeg.bbiAppliedCents,
        );
        final sectionNote = tLeg.fareSource == 'section'
            ? formatSectionFareNote(
                legFareCents: tLeg.fareCents,
                fullRouteFareCents: tLeg.adultFareCents != null &&
                        tLeg.fareCents != null &&
                        tLeg.adultFareCents! > tLeg.fareCents!
                    ? tLeg.adultFareCents
                    : null,
              )
            : null;
        final isTightLeg = i > 0 && isTightTransferWait(tLeg.waitSec);
        final legStatusTone = tLeg.isSuspended
            ? ServiceStatusTone.red
            : (tLeg.disruptionWarnings.isNotEmpty || tLeg.disruptionDelaySec > 0
                ? ServiceStatusTone.amber
                : ServiceStatusTone.normal);
        final Widget? inlineFerryWidget = (isFerryLeg && ferryVariants.isNotEmpty)
            ? Builder(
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
                                      (selectedFerryVariant == null &&
                                          v == ferryVariants.first))
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: (v.id == selectedFerryVariant?.id ||
                                      (selectedFerryVariant == null &&
                                          v == ferryVariants.first))
                                  ? (dark
                                      ? const Color(0xFFCCFBF1)
                                      : HopHkTheme.primaryInk)
                                  : (dark
                                      ? HopHkDarkTokens.textSecondary
                                      : HopHkTheme.textSecondary),
                            ),
                          ),
                          selected: v.id == selectedFerryVariant?.id ||
                              (selectedFerryVariant == null &&
                                  v == ferryVariants.first),
                          backgroundColor: dark
                              ? const Color(0xFF1E293B)
                              : const Color(0xFFF1F5F9),
                          selectedColor: dark
                              ? const Color(0xFF134E4A)
                              : const Color(0xFFCCFBF1),
                          side: BorderSide(
                            color: (v.id == selectedFerryVariant?.id ||
                                    (selectedFerryVariant == null &&
                                        v == ferryVariants.first))
                                ? (dark
                                    ? HopHkDarkTokens.accentTeal
                                    : HopHkTheme.accentTeal)
                                : (dark
                                    ? HopHkDarkTokens.cardBorder
                                    : HopHkTheme.cardBorder),
                            width: 1,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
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
              )
            : null;
        timelineLegs.add(
          ItineraryTimelineLeg(
            startTimeLabel: _formatClockHhMm(estBoard),
            endTimeLabel: _formatClockHhMm(estAlight),
            arriveStopTimeLabel: _formatClockHhMm(startTime),
            waitDurationLabel: waitDurationLabel,
            color: _legColor(tLeg),
            badgeForegroundColor: _legForeground(tLeg),
            modeIcon: transitModeIcon(
              operatorCode: tLeg.operatorCode,
              mode: tLeg.mode,
            ),
            statusTone: legStatusTone,
            isWalk: false,
            badgeLabel: formatTransitBadgeLabel(
              operatorCode: tLeg.operatorCode,
              routeCode: tLeg.routeCode,
              mode: tLeg.mode,
            ),
            fareLabel: legFare,
            directionLabel: '往 ${_zhStopLabel(tLeg.toStopUid, tLeg.toStopName)}',
            platformLabel: realPlatformLabel,
            durationLabel: '$inVehMin 分鐘',
            fromStopName: _zhStopLabel(tLeg.fromStopUid, tLeg.fromStopName),
            toStopName: _zhStopLabel(tLeg.toStopUid, tLeg.toStopName),
            stopCount: stopCount > 0 ? stopCount : 1,
            nextDeparturesLabel: nextDepLabel,
            etaPills: etaPills,
            etaPrefix: etaPrefix,
            sectionFareNote: sectionNote,
            isTight: isTightLeg,
            inlineWidget: inlineFerryWidget,
            onTapStops: () => Navigator.of(context).push(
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
                      : (tLeg.disruptionWarnings.isNotEmpty ||
                              tLeg.disruptionDelaySec > 0
                          ? ServiceStatusTone.amber
                          : null),
                  disruptionCoordinator: widget.disruptionCoordinator,
                  offlineMapManager: widget.offlineMapManager,
                  locationProvider: widget.locationProvider,
                ),
              ),
            ),
          ),
        );
      }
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
                            ? 'HK\$${(tLeg.fareCents! / 100).toStringAsFixed(1)}'
                            : '車費未明';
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
                                      '${tLeg.operatorCode} ${stripGmbRegionPrefix(tLeg.operatorCode, tLeg.routeCode)}',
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
                                      '轉乘優惠 -HK\$${(tLeg.bbiAppliedCents / 100).toStringAsFixed(1)}',
                                    if (isJoyYou && tLeg.adultFareCents != null)
                                      '成人 HK\$${(tLeg.adultFareCents! / 100).toStringAsFixed(1)}',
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
                      '已扣轉乘優惠 HK\$${(totalBbiCents / 100).toStringAsFixed(1)}',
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

    final originLabel = _origin?.nameZh.isNotEmpty == true
        ? _origin!.nameZh
        : (_origin?.nameEn ?? _originPlace?.displayName);
    final destLabel = _destination?.nameZh.isNotEmpty == true
        ? _destination!.nameZh
        : (_destination?.nameEn ?? _destinationPlace?.displayName);

    return ItineraryCard(
      totalMinutes: totalMinutes,
      arrivalClockLabel: _formatClockHhMm(arrTime),
      departureClockLabel: _formatClockHhMm(_departureTime),
      originLabel: originLabel,
      destinationLabel: destLabel,
      summaryLineOverride: summaryLine,
      fareLabel: fareLabel,
      isFastest: isFastest,
      isCheapest: isCheapest,
      hasSectionFare: hasSectionFare,
      hasBbiDiscount: totalBbiCents > 0,
      segments: segments,
      statusTone: statusTone,
      countdownLabel: countdownLabel,
      boardingStopName: boardingStopName,
      transferCount: itinerary.transfers,
      expanded: expanded,
      onToggleExpanded: () => setState(() {
        if (!_expandedSignatures.remove(sig)) {
          _expandedSignatures.add(sig);
        }
      }),
      timelineLegs: timelineLegs,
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
        // Unified horizontal rounded segmented ranking bar (4 equal-width options)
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
                key: const Key('planner_rank_fastest'),
                isDark: isDark,
                label: '最快',
                selected: _rankMode == PlannerRankMode.fastest,
                onTap: () => setState(() => _rankMode = PlannerRankMode.fastest),
              ),
              _buildRankSegment(
                key: const Key('planner_rank_cheapest'),
                isDark: isDark,
                label: '最平',
                selected: _rankMode == PlannerRankMode.cheapest,
                onTap: () =>
                    setState(() => _rankMode = PlannerRankMode.cheapest),
              ),
              _buildRankSegment(
                key: const Key('planner_rank_transfers'),
                isDark: isDark,
                label: '少轉車',
                selected: _rankMode == PlannerRankMode.fewestTransfers,
                onTap: () => setState(
                  () => _rankMode = PlannerRankMode.fewestTransfers,
                ),
              ),
              _buildRankSegment(
                key: const Key('planner_rank_walk'),
                isDark: isDark,
                label: '少步行',
                selected: _rankMode == PlannerRankMode.leastWalking,
                onTap: () =>
                    setState(() => _rankMode = PlannerRankMode.leastWalking),
              ),
            ],
          ),
        ),
      ],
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
